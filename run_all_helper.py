#!/usr/bin/env python3
"""Validation and Segments.ai helpers for run_all.sh.

This file deliberately imports segment_ai_wrapper only for the three remote
operations.  List/config preparation therefore stays usable on the host,
where ROS Python packages are not installed.
"""

from __future__ import annotations

import argparse
import dataclasses
import fnmatch
import hashlib
import importlib
import json
import os
import re
import stat
import sys
import tempfile
import traceback
from pathlib import Path
from typing import Any

import yaml


DATASET_SUFFIX = "_pre-labelled"
FINAL_BAG_SUFFIX = "_fastlio_associated_bev_tracked"
SEGMENTS_ORGANIZATION = "UniversityofEdinburgh"
# This exists only in the generated effective config. Docker supplies the
# read-only file at this path inside each ephemeral uploader container.
CONTAINER_API_KEY_FILE = "/run/secrets/segments_ai_api_key"


def _atomic_write(path: Path, data: bytes, mode: int | None = None) -> None:
    path = path.expanduser()
    if path.is_symlink():
        raise RuntimeError(f"refusing to replace a symbolic link: {path}")
    path = path.resolve(strict=False)
    path.parent.mkdir(parents=True, exist_ok=True)
    if mode is None:
        mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.run-all-", dir=path.parent
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    except BaseException:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass
        raise


def _load_yaml_mapping(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as stream:
        value = yaml.safe_load(stream)
    if not isinstance(value, dict):
        raise ValueError(f"YAML document must be a mapping: {path}")
    return value


def _normalized_dataset_name(value: Any) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError("segments_ai.dataset must be a non-empty string")
    name = value.strip()
    while name.endswith(DATASET_SUFFIX):
        name = name[: -len(DATASET_SUFFIX)]
    if not name:
        raise ValueError("segments_ai.dataset needs a name before _pre-labelled")
    return f"{name}{DATASET_SUFFIX}"


def _parse_workflow(
    path: Path, output_root_override: str | None = None
) -> tuple[Path, list[dict[str, Any]]]:
    output_root_value: str | None = None
    raw_inputs: list[tuple[int, str]] = []
    with path.open(encoding="utf-8") as stream:
        for line_number, raw_line in enumerate(stream, start=1):
            line = raw_line.rstrip("\r\n").strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("output_root:"):
                if output_root_override is not None:
                    raise ValueError(
                        f"{path}:{line_number}: remove output_root; "
                        "run_all.sh asks for it at run time"
                    )
                if output_root_value is not None:
                    raise ValueError(f"{path}:{line_number}: duplicate output_root")
                directive = yaml.safe_load(line)
                if not isinstance(directive, dict) or set(directive) != {"output_root"}:
                    raise ValueError(
                        f"{path}:{line_number}: invalid output_root directive"
                    )
                value = directive["output_root"]
                if not isinstance(value, str) or not value.strip():
                    raise ValueError(
                        f"{path}:{line_number}: output_root must be a non-empty string"
                    )
                output_root_value = value
                continue
            raw_inputs.append((line_number, line))

    if output_root_override is not None:
        output_root_value = str(output_root_override).strip()
    if output_root_value is None:
        raise ValueError(f"{path}: missing output_root directive")
    if not raw_inputs:
        raise ValueError(f"{path}: no input MCAP paths were found")
    if not output_root_value.startswith("/"):
        raise ValueError(f"{path}: output_root must be absolute")
    if any(character in output_root_value for character in ("\0", "\n", "\r", ":", ",")):
        raise ValueError(f"{path}: output_root contains an unsupported character")
    output_root = Path(os.path.realpath(output_root_value))
    if output_root == Path("/"):
        raise ValueError("refusing to use the filesystem root as output_root")

    seen_inputs: dict[Path, int] = {}
    seen_stems: dict[str, int] = {}
    items: list[dict[str, Any]] = []
    for line_number, input_value in raw_inputs:
        error: str | None = None
        if not input_value.startswith("/"):
            error = "input MCAP path is not absolute"
        elif any(
            character in input_value
            for character in ("\0", "\n", "\r", "\t", "|", ":", ",")
        ):
            error = "input MCAP path contains an unsupported character"
        elif not input_value.lower().endswith(".mcap"):
            error = "input path does not end in .mcap"

        input_path = Path(os.path.realpath(input_value))
        filename = input_path.name
        stem = filename[:-5] if filename.lower().endswith(".mcap") else filename
        if not stem or stem in {".", ".."}:
            error = error or "input MCAP has an unsafe empty filename stem"
        elif stem.startswith("."):
            error = error or "input MCAP filename stem may not start with '.'"
        elif stem == "run_all_logs":
            error = error or "input MCAP filename stem is reserved by Run_All"

        if input_path in seen_inputs:
            raise ValueError(
                f"{path}:{line_number}: duplicate input also listed on line "
                f"{seen_inputs[input_path]}: {input_path}"
            )
        if stem in seen_stems:
            raise ValueError(
                f"{path}:{line_number}: input stem {stem!r} collides with line "
                f"{seen_stems[stem]}; sample names must be unique"
            )
        seen_inputs[input_path] = line_number
        seen_stems[stem] = line_number

        if error is None:
            if not input_path.exists():
                error = "input MCAP does not exist"
            elif not input_path.is_file():
                error = "input MCAP is not a regular file"
            elif not os.access(input_path, os.R_OK):
                error = "input MCAP is not readable"

        result_directory = output_root / stem
        final_bag = result_directory / f"{stem}{FINAL_BAG_SUFFIX}"
        items.append(
            {
                "line_number": line_number,
                "input_bag": str(input_path),
                "input_stem": stem,
                "result_directory": str(result_directory),
                "final_bag": str(final_bag),
                "sample_name": final_bag.name,
                "validation_error": error or "",
            }
        )
    return output_root, items


def prepare(args: argparse.Namespace) -> None:
    bags_list = args.bags_list.resolve(strict=True)
    source_config = args.segments_config.resolve(strict=True)
    output_root, items = _parse_workflow(
        bags_list, getattr(args, "output_root", None)
    )
    config = _load_yaml_mapping(source_config)
    segments_ai = config.get("segments_ai")
    rosbag = config.get("rosbag")
    if not isinstance(segments_ai, dict) or not isinstance(rosbag, dict):
        raise ValueError("segments_upload.yaml requires segments_ai and rosbag mappings")
    organization = segments_ai.get("organization")
    if organization != SEGMENTS_ORGANIZATION:
        raise ValueError(
            "segments_ai.organization must remain "
            f"{SEGMENTS_ORGANIZATION!r}"
        )
    dataset_value = getattr(args, "dataset", None)
    if dataset_value is None:
        dataset_value = segments_ai.get("dataset")
    dataset = _normalized_dataset_name(dataset_value)
    if "/" in organization or "/" in dataset:
        raise ValueError("Segments.ai organization and dataset cannot contain '/'")
    segments_ai["organization"] = organization
    segments_ai["dataset"] = dataset
    segments_ai["api_key_file"] = CONTAINER_API_KEY_FILE
    segments_ai["create_dataset"] = True
    rosbag["root"] = str(output_root)
    pattern = rosbag.get("bag_glob")
    if (
        not isinstance(pattern, str)
        or not pattern
        or pattern in {".", ".."}
        or "/" in pattern
        or "\\" in pattern
    ):
        raise ValueError("rosbag.bag_glob must be a directory-name pattern")
    unmatched = [
        item["sample_name"]
        for item in items
        if not fnmatch.fnmatchcase(item["sample_name"], pattern)
    ]
    if unmatched:
        raise ValueError(
            f"rosbag.bag_glob={pattern!r} does not match generated samples: {unmatched}"
        )
    if len(items) > 1000:
        raise ValueError("a Run_All batch is currently limited to 1000 samples")

    dataset_id = f"{organization}/{dataset}"
    digest = hashlib.sha256(dataset_id.encode("utf-8")).hexdigest()[:12]
    readable = re.sub(r"[^A-Za-z0-9_.-]+", "_", dataset_id)[:48].strip("._-")
    dataset_key = f"{readable or 'dataset'}_{digest}"
    manifest = {
        "version": 1,
        "bags_list": str(bags_list),
        "segments_config": str(source_config),
        "output_root": str(output_root),
        "organization": organization,
        "dataset": dataset,
        "dataset_id": dataset_id,
        "dataset_key": dataset_key,
        "items": items,
    }

    rendered = yaml.safe_dump(config, sort_keys=False, allow_unicode=True).encode("utf-8")

    # The original workspace workflow temporarily populated two upstream files.
    # Keep that interface for the standalone workflow, but portable Docker runs
    # write only an immutable effective config below the mounted output root.
    destination_list = getattr(args, "annotation_list", None)
    destination_config = getattr(args, "wrapper_config", None)
    effective_config = getattr(args, "effective_config", None)
    if (destination_list is None) != (destination_config is None):
        raise ValueError(
            "--annotation-list and --wrapper-config must be supplied together"
        )
    if destination_list is not None:
        if not destination_list.exists() or not destination_list.is_file():
            raise FileNotFoundError(
                f"annotation list target is missing: {destination_list}"
            )
        if not destination_config.exists() or not destination_config.is_file():
            raise FileNotFoundError(
                f"Segments config target is missing: {destination_config}"
            )
        _atomic_write(
            destination_list,
            bags_list.read_bytes(),
            stat.S_IMODE(destination_list.stat().st_mode),
        )
        _atomic_write(
            destination_config,
            rendered,
            stat.S_IMODE(destination_config.stat().st_mode),
        )
    if effective_config is not None:
        _atomic_write(effective_config, rendered, 0o600)
    if destination_config is None and effective_config is None:
        raise ValueError(
            "prepare requires --effective-config or the two legacy upstream targets"
        )
    _atomic_write(
        args.manifest,
        (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        0o600,
    )


def _read_manifest(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as stream:
        value = json.load(stream)
    if not isinstance(value, dict) or value.get("version") != 1:
        raise ValueError(f"invalid Run_All manifest: {path}")
    return value


def emit_manifest(args: argparse.Namespace) -> None:
    manifest = _read_manifest(args.manifest)
    values: list[str] = [
        str(manifest["output_root"]),
        str(manifest["organization"]),
        str(manifest["dataset"]),
        str(manifest["dataset_id"]),
        str(manifest["dataset_key"]),
        str(len(manifest["items"])),
    ]
    for item in manifest["items"]:
        values.extend(
            str(item[key])
            for key in (
                "input_bag",
                "input_stem",
                "result_directory",
                "final_bag",
                "sample_name",
                "validation_error",
            )
        )
    sys.stdout.buffer.write(b"".join(value.encode("utf-8") + b"\0" for value in values))


def write_expected_names(args: argparse.Namespace) -> None:
    manifest = _read_manifest(args.manifest)
    data = "".join(f"{item['sample_name']}\n" for item in manifest["items"])
    _atomic_write(args.output, data.encode("utf-8"), 0o600)


def write_single_workflow(args: argparse.Namespace) -> None:
    manifest = _read_manifest(args.manifest)
    items = manifest["items"]
    if args.index < 0 or args.index >= len(items):
        raise IndexError(f"manifest item index is out of range: {args.index}")
    item = items[args.index]
    data = (
        f"# Generated by Run_All for item {args.index + 1}\n"
        f"{item['input_bag']}\n\n"
        f"output_root: {json.dumps(manifest['output_root'])}\n"
    )
    _atomic_write(args.output, data.encode("utf-8"), 0o600)


def validate_final_bag(args: argparse.Namespace) -> None:
    path = args.final_bag
    if path.is_symlink() or not path.is_dir():
        raise RuntimeError(f"final output is not a regular bag directory: {path}")
    for required in ("metadata.yaml", "tracking_annotation_report.json"):
        candidate = path / required
        if candidate.is_symlink() or not candidate.is_file():
            raise RuntimeError(f"final bag is missing {required}: {path}")
    report_path = path / "tracking_annotation_report.json"
    try:
        report = json.loads(report_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RuntimeError(f"final bag has an invalid tracking report: {error}") from error
    if not isinstance(report, dict) or report.get("status") != "complete":
        raise RuntimeError("final bag tracking report does not have status=complete")
    verification = report.get("verification")
    if not isinstance(verification, dict) or verification.get("verified") is not True:
        raise RuntimeError("final bag tracking report is not verified")
    mcaps = [
        item
        for item in path.iterdir()
        if item.is_file() and not item.is_symlink() and item.suffix == ".mcap"
    ]
    if len(mcaps) != 1:
        raise RuntimeError(f"expected exactly one MCAP in {path}, found {len(mcaps)}")
    if mcaps[0].stat().st_size == 0:
        raise RuntimeError(f"final-bag MCAP is empty: {mcaps[0]}")


def _expected_names(path: Path) -> set[str]:
    names = [
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if not names:
        raise ValueError(f"expected-sample list is empty: {path}")
    if len(names) != len(set(names)):
        raise ValueError(f"expected-sample list contains duplicates: {path}")
    return set(names)


def _load_uploader(wrapper_root: Path) -> Any:
    wrapper_root = wrapper_root.resolve(strict=True)
    module_path = wrapper_root / "upload_segments_multisensor.py"
    if not module_path.is_file():
        raise FileNotFoundError(f"multisensor uploader is missing: {module_path}")
    sys.path.insert(0, str(wrapper_root))
    return importlib.import_module("upload_segments_multisensor")


def _segments_context(
    args: argparse.Namespace, *, bag_root: Path | None = None
) -> tuple[Any, Any, Any, str]:
    uploader = _load_uploader(args.wrapper_root)
    settings = uploader.load_settings(args.config.resolve(strict=True))
    settings = dataclasses.replace(
        settings,
        api_key_file=args.api_key_file.resolve(strict=True),
        state_dir=args.state_dir.resolve(strict=False),
        work_dir=args.work_dir.resolve(strict=False),
        **({"bag_root": bag_root.resolve(strict=True)} if bag_root is not None else {}),
    )
    if not settings.dataset.endswith(DATASET_SUFFIX):
        raise RuntimeError(
            f"effective dataset must end in {DATASET_SUFFIX}: {settings.dataset}"
        )
    api_key = uploader.read_api_key(settings.api_key_file)
    client = uploader.make_client(api_key)
    return uploader, settings, client, api_key


def _all_remote_samples(client: Any, dataset_id: str) -> list[Any]:
    """Fetch every sample page so exact-set checks are genuinely exact."""
    samples: list[Any] = []
    page = 1
    per_page = 1000
    while True:
        batch = list(
            client.get_samples(dataset_id, per_page=per_page, page=page)
        )
        if not batch:
            break
        samples.extend(batch)
        if len(batch) < per_page:
            break
        page += 1
    return samples


def _samples_by_unique_name(samples: list[Any], dataset_id: str) -> dict[str, Any]:
    by_name: dict[str, Any] = {}
    duplicates: set[str] = set()
    for sample in samples:
        name = str(sample.name)
        if name in by_name:
            duplicates.add(name)
        else:
            by_name[name] = sample
    if duplicates:
        raise RuntimeError(
            f"remote dataset contains duplicate sample names in {dataset_id}: "
            f"{sorted(duplicates)}"
        )
    return by_name


def prepare_dataset(args: argparse.Namespace) -> None:
    expected = _expected_names(args.expected_names)
    uploader, settings, client, _api_key = _segments_context(args)
    uploader.ensure_dataset(settings, client)
    by_name = _samples_by_unique_name(
        _all_remote_samples(client, settings.dataset_id), settings.dataset_id
    )
    extras = sorted(set(by_name) - expected)
    if extras:
        raise RuntimeError(
            "target dataset already contains samples outside this bags_lists.txt; "
            f"refusing to mix batches: {extras}"
        )
    print(
        f"Dataset ready: {settings.dataset_id} "
        f"({len(by_name)} existing expected samples, {len(expected)} intended)"
    )


def upload_one(args: argparse.Namespace) -> None:
    uploader, settings, client, api_key = _segments_context(
        args, bag_root=args.bag_root
    )
    discovered = uploader.discover_bags(settings)
    if len(discovered) != 1:
        raise RuntimeError(
            f"per-bag upload root must discover exactly one sample, found {len(discovered)}"
        )
    sample_name, bag_dir, mcap = discovered[0]
    if sample_name != args.expected_name:
        raise RuntimeError(
            f"discovered sample {sample_name!r}, expected {args.expected_name!r}"
        )
    settings.state_dir.mkdir(parents=True, exist_ok=True)
    settings.work_dir.mkdir(parents=True, exist_ok=True)
    uploader.ensure_dataset(settings, client)
    uploader.upload_one_bag(
        settings, client, api_key, sample_name, bag_dir, mcap
    )
    sample = uploader.exact_remote_sample(client, settings.dataset_id, sample_name)
    if sample is None or not uploader.sample_is_verified_prelabel(
        client, settings, sample
    ):
        raise RuntimeError(f"remote single-sample verification failed: {sample_name}")
    print(f"Verified current PRELABELED sample: {sample_name}")


def verify_batch(args: argparse.Namespace) -> None:
    expected = _expected_names(args.expected_names)
    uploader, settings, client, _api_key = _segments_context(args)
    uploader.ensure_dataset(settings, client, allow_create=False)
    by_name = _samples_by_unique_name(
        _all_remote_samples(client, settings.dataset_id), settings.dataset_id
    )
    missing = sorted(expected - set(by_name))
    extra = sorted(set(by_name) - expected)
    if missing or extra:
        raise RuntimeError(
            f"remote sample set mismatch; missing={missing}, extra={extra}"
        )
    for name in sorted(expected):
        if not uploader.sample_is_verified_prelabel(client, settings, by_name[name]):
            raise RuntimeError(f"sample is not PRELABELED: {name}")
    print(f"Verified exactly {len(expected)} PRELABELED samples in {settings.dataset_id}")
    for name in sorted(expected):
        print(f"  {name}")


def _add_segments_common(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--wrapper-root", type=Path, required=True)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--api-key-file", type=Path, required=True)
    parser.add_argument("--state-dir", type=Path, required=True)
    parser.add_argument("--work-dir", type=Path, required=True)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    subparsers = parser.add_subparsers(dest="command", required=True)

    command = subparsers.add_parser("prepare", allow_abbrev=False)
    command.add_argument("--bags-list", type=Path, required=True)
    command.add_argument("--segments-config", type=Path, required=True)
    command.add_argument("--dataset")
    command.add_argument("--output-root")
    command.add_argument("--annotation-list", type=Path)
    command.add_argument("--wrapper-config", type=Path)
    command.add_argument("--effective-config", type=Path)
    command.add_argument("--manifest", type=Path, required=True)
    command.set_defaults(function=prepare)

    command = subparsers.add_parser("emit-manifest", allow_abbrev=False)
    command.add_argument("--manifest", type=Path, required=True)
    command.set_defaults(function=emit_manifest)

    command = subparsers.add_parser("write-expected-names", allow_abbrev=False)
    command.add_argument("--manifest", type=Path, required=True)
    command.add_argument("--output", type=Path, required=True)
    command.set_defaults(function=write_expected_names)

    command = subparsers.add_parser("write-single-workflow", allow_abbrev=False)
    command.add_argument("--manifest", type=Path, required=True)
    command.add_argument("--index", type=int, required=True)
    command.add_argument("--output", type=Path, required=True)
    command.set_defaults(function=write_single_workflow)

    command = subparsers.add_parser("validate-final-bag", allow_abbrev=False)
    command.add_argument("--final-bag", type=Path, required=True)
    command.set_defaults(function=validate_final_bag)

    command = subparsers.add_parser("segments-prepare-dataset", allow_abbrev=False)
    _add_segments_common(command)
    command.add_argument("--expected-names", type=Path, required=True)
    command.set_defaults(function=prepare_dataset)

    command = subparsers.add_parser("segments-upload-one", allow_abbrev=False)
    _add_segments_common(command)
    command.add_argument("--bag-root", type=Path, required=True)
    command.add_argument("--expected-name", required=True)
    command.set_defaults(function=upload_one)

    command = subparsers.add_parser("segments-verify-batch", allow_abbrev=False)
    _add_segments_common(command)
    command.add_argument("--expected-names", type=Path, required=True)
    command.set_defaults(function=verify_batch)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    try:
        args.function(args)
    except KeyboardInterrupt:
        return 130
    except Exception as error:
        print(f"ERROR: {error}", file=sys.stderr)
        if args.command.startswith("segments-"):
            traceback.print_exc()
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
