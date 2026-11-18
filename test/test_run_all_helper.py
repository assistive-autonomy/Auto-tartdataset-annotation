from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import run_all_helper as helper


class TestPreparation(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.input_directory = self.root / "input"
        self.input_directory.mkdir()
        self.input_bag = self.input_directory / "example_7.mcap"
        self.input_bag.write_bytes(b"mcap")
        self.output_root = self.root / "output"
        self.bags_list = self.root / "bags_lists.txt"
        self.bags_list.write_text(
            f"# inputs\n{self.input_bag}\n",
            encoding="utf-8",
        )
        self.source_config = self.root / "segments_upload.yaml"
        self.source_config.write_text(
            yaml.safe_dump(
                {
                    "segments_ai": {
                        "organization": "UniversityofEdinburgh",
                    },
                    "rosbag": {
                        "bag_glob": "*_fastlio_associated_bev_tracked",
                    },
                },
                sort_keys=False,
            ),
            encoding="utf-8",
        )
        self.annotation_target = self.root / "upstream_bags_lists.txt"
        self.wrapper_target = self.root / "upstream_segments_upload.yaml"
        self.annotation_target.write_text("old-list\n", encoding="utf-8")
        self.wrapper_target.write_text("old: config\n", encoding="utf-8")
        self.manifest = self.root / "manifest.json"

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _arguments(self) -> SimpleNamespace:
        return SimpleNamespace(
            bags_list=self.bags_list,
            segments_config=self.source_config,
            annotation_list=self.annotation_target,
            wrapper_config=self.wrapper_target,
            dataset="test-data_pre-labelled_pre-labelled",
            output_root=str(self.output_root),
            manifest=self.manifest,
        )

    def test_prepares_exact_upstream_list_and_one_dataset(self) -> None:
        helper.prepare(self._arguments())

        self.assertEqual(
            self.annotation_target.read_bytes(), self.bags_list.read_bytes()
        )
        effective = yaml.safe_load(self.wrapper_target.read_text(encoding="utf-8"))
        self.assertEqual(
            effective["segments_ai"]["dataset"], "test-data_pre-labelled"
        )
        self.assertTrue(effective["segments_ai"]["create_dataset"])
        self.assertEqual(
            effective["segments_ai"]["api_key_file"],
            "/run/secrets/segments_ai_api_key",
        )
        self.assertEqual(effective["rosbag"]["root"], str(self.output_root))
        manifest = json.loads(self.manifest.read_text(encoding="utf-8"))
        self.assertEqual(
            manifest["dataset_id"],
            "UniversityofEdinburgh/test-data_pre-labelled",
        )
        self.assertEqual(
            manifest["items"][0]["sample_name"],
            "example_7_fastlio_associated_bev_tracked",
        )
        self.assertEqual(manifest["items"][0]["validation_error"], "")

    def test_portable_prepare_writes_only_an_effective_snapshot(self) -> None:
        effective_path = self.root / "effective.yaml"
        arguments = SimpleNamespace(
            bags_list=self.bags_list,
            segments_config=self.source_config,
            annotation_list=None,
            wrapper_config=None,
            effective_config=effective_path,
            dataset="test-data_pre-labelled_pre-labelled",
            output_root=str(self.output_root),
            manifest=self.manifest,
        )

        helper.prepare(arguments)

        effective = yaml.safe_load(effective_path.read_text(encoding="utf-8"))
        self.assertEqual(effective["rosbag"]["root"], str(self.output_root))
        self.assertEqual(
            effective["segments_ai"]["dataset"], "test-data_pre-labelled"
        )
        self.assertEqual(
            effective["segments_ai"]["api_key_file"],
            "/run/secrets/segments_ai_api_key",
        )
        source = yaml.safe_load(self.source_config.read_text(encoding="utf-8"))
        self.assertNotIn("dataset", source["segments_ai"])
        self.assertNotIn("api_key_file", source["segments_ai"])
        self.assertNotIn("root", source["rosbag"])
        self.assertEqual(self.annotation_target.read_text(), "old-list\n")
        self.assertEqual(self.wrapper_target.read_text(), "old: config\n")
        self.assertEqual(effective_path.stat().st_mode & 0o777, 0o600)

    def test_missing_input_is_an_item_failure_not_a_batch_parse_failure(self) -> None:
        missing = self.input_directory / "missing_8.mcap"
        self.bags_list.write_text(
            f"{self.input_bag}\n{missing}\n",
            encoding="utf-8",
        )

        helper.prepare(self._arguments())

        manifest = json.loads(self.manifest.read_text(encoding="utf-8"))
        self.assertEqual(len(manifest["items"]), 2)
        self.assertIn("does not exist", manifest["items"][1]["validation_error"])

    def test_duplicate_stems_are_rejected_before_processing(self) -> None:
        other = self.root / "other"
        other.mkdir()
        duplicate = other / self.input_bag.name
        duplicate.write_bytes(b"mcap")
        self.bags_list.write_text(
            f"{self.input_bag}\n{duplicate}\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(ValueError, "stem.*collides"):
            helper.prepare(self._arguments())

    def test_refuses_to_replace_a_symlink_target(self) -> None:
        actual = self.root / "actual.txt"
        actual.write_text("preserve", encoding="utf-8")
        link = self.root / "link.txt"
        link.symlink_to(actual)
        with self.assertRaisesRegex(RuntimeError, "symbolic link"):
            helper._atomic_write(link, b"replacement")
        self.assertEqual(actual.read_text(encoding="utf-8"), "preserve")

    def test_hidden_and_internal_output_stems_are_item_failures(self) -> None:
        hidden = self.input_directory / ".hidden.mcap"
        reserved = self.input_directory / "run_all_logs.mcap"
        hidden.write_bytes(b"mcap")
        reserved.write_bytes(b"mcap")
        self.bags_list.write_text(
            f"{hidden}\n{reserved}\n",
            encoding="utf-8",
        )

        helper.prepare(self._arguments())

        manifest = json.loads(self.manifest.read_text(encoding="utf-8"))
        self.assertIn("may not start", manifest["items"][0]["validation_error"])
        self.assertIn("reserved", manifest["items"][1]["validation_error"])

    def test_runtime_output_rejects_a_legacy_output_directive(self) -> None:
        self.bags_list.write_text(
            f'{self.input_bag}\noutput_root: "{self.output_root}"\n',
            encoding="utf-8",
        )
        with self.assertRaisesRegex(ValueError, "remove output_root"):
            helper.prepare(self._arguments())

    def test_fixed_organization_cannot_be_changed(self) -> None:
        config = yaml.safe_load(self.source_config.read_text(encoding="utf-8"))
        config["segments_ai"]["organization"] = "another-owner"
        self.source_config.write_text(
            yaml.safe_dump(config, sort_keys=False), encoding="utf-8"
        )
        with self.assertRaisesRegex(ValueError, "UniversityofEdinburgh"):
            helper.prepare(self._arguments())


class TestFinalBagValidation(unittest.TestCase):
    def test_requires_report_metadata_and_exactly_one_mcap(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            bag = Path(temporary) / "sample_fastlio_associated_bev_tracked"
            bag.mkdir()
            (bag / "metadata.yaml").write_text("metadata", encoding="utf-8")
            (bag / "tracking_annotation_report.json").write_text(
                json.dumps(
                    {"status": "complete", "verification": {"verified": True}}
                ),
                encoding="utf-8",
            )
            (bag / "sample_0.mcap").write_bytes(b"mcap")

            helper.validate_final_bag(SimpleNamespace(final_bag=bag))

            (bag / "sample_1.mcap").write_bytes(b"mcap")
            with self.assertRaisesRegex(RuntimeError, "exactly one MCAP"):
                helper.validate_final_bag(SimpleNamespace(final_bag=bag))
            (bag / "sample_1.mcap").unlink()

            (bag / "tracking_annotation_report.json").write_text(
                "{}", encoding="utf-8"
            )
            with self.assertRaisesRegex(RuntimeError, "status=complete"):
                helper.validate_final_bag(SimpleNamespace(final_bag=bag))

            (bag / "tracking_annotation_report.json").write_text(
                json.dumps(
                    {"status": "complete", "verification": {"verified": True}}
                ),
                encoding="utf-8",
            )
            (bag / "sample_0.mcap").write_bytes(b"")
            with self.assertRaisesRegex(RuntimeError, "MCAP is empty"):
                helper.validate_final_bag(SimpleNamespace(final_bag=bag))


class TestSingleSampleUpload(unittest.TestCase):
    def test_upload_verifies_only_current_sample(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bag_dir = root / "sample_fastlio_associated_bev_tracked"
            bag_dir.mkdir()
            mcap = bag_dir / "sample_0.mcap"
            mcap.write_bytes(b"mcap")
            settings = SimpleNamespace(
                state_dir=root / "state",
                work_dir=root / "work",
                dataset_id="owner/data_pre-labelled",
            )
            client = object()
            remote = SimpleNamespace(name=bag_dir.name)
            uploader = SimpleNamespace(
                discover_bags=mock.Mock(return_value=[(bag_dir.name, bag_dir, mcap)]),
                ensure_dataset=mock.Mock(),
                upload_one_bag=mock.Mock(),
                exact_remote_sample=mock.Mock(return_value=remote),
                sample_is_verified_prelabel=mock.Mock(return_value=True),
            )
            args = SimpleNamespace(bag_root=root, expected_name=bag_dir.name)
            with mock.patch.object(
                helper,
                "_segments_context",
                return_value=(uploader, settings, client, "private-key"),
            ):
                helper.upload_one(args)

            uploader.upload_one_bag.assert_called_once()
            uploader.sample_is_verified_prelabel.assert_called_once()
            self.assertFalse(hasattr(uploader, "verify_remote"))


class TestExactRemoteDataset(unittest.TestCase):
    def test_final_verification_detects_an_extra_on_second_page(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            expected_names = [f"sample_{index:04d}" for index in range(1000)]
            expected_file = root / "expected.txt"
            expected_file.write_text(
                "".join(f"{name}\n" for name in expected_names),
                encoding="utf-8",
            )
            first_page = [SimpleNamespace(name=name) for name in expected_names]
            hidden_extra = SimpleNamespace(name="unrelated_page_two_sample")

            def get_samples(_dataset_id, *, per_page, page):
                self.assertEqual(per_page, 1000)
                return {1: first_page, 2: [hidden_extra]}.get(page, [])

            client = SimpleNamespace(get_samples=mock.Mock(side_effect=get_samples))
            settings = SimpleNamespace(dataset_id="owner/data_pre-labelled")
            uploader = SimpleNamespace(
                ensure_dataset=mock.Mock(),
                sample_is_verified_prelabel=mock.Mock(return_value=True),
            )
            args = SimpleNamespace(expected_names=expected_file)
            with mock.patch.object(
                helper,
                "_segments_context",
                return_value=(uploader, settings, client, "private-key"),
            ):
                with self.assertRaisesRegex(RuntimeError, "unrelated_page_two_sample"):
                    helper.verify_batch(args)

            self.assertEqual(client.get_samples.call_count, 2)
            uploader.sample_is_verified_prelabel.assert_not_called()


class TestPortableLauncher(unittest.TestCase):
    def _fixture(self, root: Path) -> tuple[Path, Path, Path]:
        source = Path(__file__).resolve().parents[1]
        exposed = root / "Run_All"
        exposed.mkdir()
        for name in ("run_all.sh", "segments_upload.yaml"):
            shutil.copy2(source / name, exposed / name)
        (exposed / "bags_lists.txt").write_text(
            "/mnt/data/example.mcap\n", encoding="utf-8"
        )

        api_key = root / "segments_ai_api_key"
        api_key.write_text("private-test-key\n", encoding="utf-8")
        api_key.chmod(0o600)

        docker_log = root / "docker.log"
        fake_bin = root / "bin"
        fake_bin.mkdir()
        docker = fake_bin / "docker"
        docker.write_text(
            """#!/usr/bin/env bash
set -eu
printf '%s\\n' "$*" >> "${FAKE_DOCKER_LOG}"
exit 0
""",
            encoding="utf-8",
        )
        docker.chmod(0o755)
        return exposed, api_key, docker_log

    def test_default_run_only_reuses_images_and_mounts_public_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            exposed, api_key, docker_log = self._fixture(root)
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{root / 'bin'}:{environment['PATH']}",
                    "HOME": str(root),
                    "FAKE_DOCKER_LOG": str(docker_log),
                }
            )
            completed = subprocess.run(
                [
                    str(exposed / "run_all.sh"),
                    "--check",
                    "--dataset",
                    "test-data_pre-labelled_pre-labelled",
                    "--output-root",
                    "/mnt/data/test_data/output",
                ],
                cwd=exposed,
                env=environment,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=30,
                check=False,
            )

            self.assertEqual(completed.returncode, 0, completed.stdout)
            calls = docker_log.read_text(encoding="utf-8")
            self.assertNotIn(" build ", f" {calls} ")
            self.assertIn("image inspect run-all-orchestrator:local", calls)
            self.assertIn("image inspect run-all-segments-uploader:local", calls)
            self.assertIn("RUN_ALL_SEGMENTS_IMAGE=run-all-segments-uploader:local", calls)
            self.assertIn("target=/run/config/bags_lists.txt,readonly", calls)
            self.assertIn("target=/run/config/segments_upload.yaml,readonly", calls)
            self.assertIn("target=/run/secrets/segments_ai_api_key,readonly", calls)
            self.assertIn("RUN_ALL_DATASET=test-data_pre-labelled", calls)
            self.assertIn(
                "RUN_ALL_OUTPUT_ROOT=/mnt/data/test_data/output", calls
            )
            self.assertIn("source=/mnt/data,target=/mnt/data", calls)
            self.assertIn("source=/var/run/docker.sock,target=/var/run/docker.sock", calls)
            self.assertNotIn("private-test-key", calls)

    def test_rebuild_is_explicit(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            exposed, api_key, docker_log = self._fixture(root)
            marker = root / "built"
            builder = exposed / "build_images.sh"
            builder.write_text(
                f"#!/usr/bin/env bash\nset -eu\ntouch {marker}\n",
                encoding="utf-8",
            )
            builder.chmod(0o755)
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{root / 'bin'}:{environment['PATH']}",
                    "HOME": str(root),
                    "FAKE_DOCKER_LOG": str(docker_log),
                }
            )
            completed = subprocess.run(
                [
                    str(exposed / "run_all.sh"),
                    "--rebuild",
                    "--check",
                    "--dataset",
                    "test-data",
                    "--output-root",
                    "/mnt/data/test_data/output",
                ],
                cwd=exposed,
                env=environment,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=30,
                check=False,
            )
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertTrue(marker.is_file())

    def test_noninteractive_run_requires_the_two_batch_values(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            exposed, _api_key, docker_log = self._fixture(root)
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{root / 'bin'}:{environment['PATH']}",
                    "HOME": str(root),
                    "FAKE_DOCKER_LOG": str(docker_log),
                }
            )
            completed = subprocess.run(
                [str(exposed / "run_all.sh"), "--check"],
                cwd=exposed,
                env=environment,
                stdin=subprocess.DEVNULL,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(completed.returncode, 0)
            self.assertIn("Segments.ai dataset is required", completed.stdout)


class TestOneTimeSetup(unittest.TestCase):
    def test_reuses_home_key_without_building_or_changing_batch_configs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = Path(__file__).resolve().parents[1]
            exposed = root / "checkout"
            exposed.mkdir()
            for name in ("setup.sh", "bags_lists.txt", "segments_upload.yaml"):
                shutil.copy2(source / name, exposed / name)
            original_bags = (exposed / "bags_lists.txt").read_bytes()
            original_segments = (exposed / "segments_upload.yaml").read_bytes()

            home = root / "home"
            home.mkdir()
            api_key = home / "segments_ai_api_key"
            api_key.write_text("private-test-key\n", encoding="utf-8")
            api_key.chmod(0o644)

            docker_log = root / "docker.log"
            fake_bin = root / "bin"
            fake_bin.mkdir()
            docker = fake_bin / "docker"
            docker.write_text(
                """#!/usr/bin/env bash
set -eu
printf '%s\\n' "$*" >> "${FAKE_DOCKER_LOG}"
exit 0
""",
                encoding="utf-8",
            )
            docker.chmod(0o755)
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{fake_bin}:{environment['PATH']}",
                    "HOME": str(home),
                    "FAKE_DOCKER_LOG": str(docker_log),
                }
            )

            completed = subprocess.run(
                [str(exposed / "setup.sh")],
                cwd=exposed,
                env=environment,
                stdin=subprocess.DEVNULL,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=30,
                check=False,
            )

            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(api_key.read_text(encoding="utf-8"), "private-test-key\n")
            self.assertEqual(api_key.stat().st_mode & 0o777, 0o600)
            self.assertEqual((exposed / "bags_lists.txt").read_bytes(), original_bags)
            self.assertEqual(
                (exposed / "segments_upload.yaml").read_bytes(), original_segments
            )
            calls = docker_log.read_text(encoding="utf-8")
            self.assertNotIn(" build ", f" {calls} ")
            self.assertNotIn(" pull ", f" {calls} ")
            self.assertNotIn(" run ", f" {calls} ")
            self.assertEqual(calls.count("image inspect"), 5)


class TestStableImageTags(unittest.TestCase):
    def test_uploader_uses_one_stable_tag_in_every_launcher(self) -> None:
        source = Path(__file__).resolve().parents[1]
        for name in ("run_all.sh", "setup.sh", "build_images.sh", "docker/run_all_container.sh"):
            with self.subTest(name=name):
                self.assertIn(
                    "RUN_ALL_SEGMENTS_IMAGE:-run-all-segments-uploader:local",
                    (source / name).read_text(encoding="utf-8"),
                )

    def test_fastlio_rewrap_keeps_the_validated_executable(self) -> None:
        source = Path(__file__).resolve().parents[1]
        self.assertIn(
            "RUN_ALL_FAST_LIO_BASE_IMAGE:-run-all-fast-lio:local",
            (source / "build_images.sh").read_text(encoding="utf-8"),
        )
        self.assertIn(
            "ARG FAST_LIO_BASE_IMAGE=run-all-fast-lio:local",
            (source / "docker/Dockerfile.fast-lio").read_text(encoding="utf-8"),
        )

    def test_patch_builds_do_not_overwrite_the_stable_images(self) -> None:
        source = Path(__file__).resolve().parents[1]
        for name, image in (
            ("build_uploader_image.sh", "run-all-segments-uploader"),
            ("build_tracker_image.sh", "run-all-offline-adas-ros-jazzy"),
        ):
            with self.subTest(name=name):
                script = (source / name).read_text(encoding="utf-8")
                self.assertIn(f"{image}:local", script)
                self.assertIn(f"{image}:candidate", script)
                self.assertIn('[[ "${TARGET_IMAGE}" != "${BASE_IMAGE}" ]]', script)


if __name__ == "__main__":
    unittest.main()
