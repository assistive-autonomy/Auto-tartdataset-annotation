#!/usr/bin/env python3
"""Run the installed pipeline with a self-contained managed Triton image."""

from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import Optional, Sequence

from bevfusion_pipeline_runner import pipeline


CALIBRATION_TARGET = "/tmp/bevfusion_calibration.json"
DATA_MOUNT_ROOT = Path("/mnt/data")
RUN_ID_LABEL = "io.assistive-autonomy.run-all.instance"
CONTAINER_NAME_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}")


def _resolved_data_file(path: Path) -> Path:
    """Return an existing readable file whose resolved path is below /mnt/data."""
    try:
        resolved = path.resolve(strict=True)
        data_root = DATA_MOUNT_ROOT.resolve(strict=True)
    except OSError as error:
        raise ValueError(f"could not resolve Triton calibration path: {error}") from error
    try:
        resolved.relative_to(data_root)
    except ValueError as error:
        raise ValueError(
            "Triton calibration must resolve below /mnt/data so the host Docker "
            f"daemon can mount it: {resolved}"
        ) from error
    if not resolved.is_file():
        raise ValueError(f"BEVFusion calibration is not a regular file: {resolved}")
    if not os.access(resolved, os.R_OK):
        raise ValueError(f"BEVFusion calibration is not readable: {resolved}")
    if "," in str(resolved) or "\n" in str(resolved) or "\r" in str(resolved):
        raise ValueError(
            f"BEVFusion calibration path cannot contain commas or newlines: {resolved}"
        )
    return resolved


def _host_calibration(paths: pipeline.PipelinePaths) -> Path:
    """Map the image's sample-data mount back to its host-visible source."""
    cache_value = os.environ.get("RUN_ALL_BEVFUSION_CACHE_ROOT")
    if not cache_value:
        raise ValueError("RUN_ALL_BEVFUSION_CACHE_ROOT is required")
    resolved_cache = Path(cache_value).resolve(strict=True)
    data_root = DATA_MOUNT_ROOT.resolve(strict=True)
    try:
        resolved_cache.relative_to(data_root)
    except ValueError as error:
        raise ValueError(
            f"BEVFusion cache root must resolve below /mnt/data: {resolved_cache}"
        ) from error
    if not resolved_cache.is_dir():
        raise ValueError(f"BEVFusion cache root is not a directory: {resolved_cache}")

    local_calibration = paths.dataset_root / "bevfusion_calibration.json"
    host_calibration = (
        resolved_cache / paths.dataset_root.name / "bevfusion_calibration.json"
    )
    host_calibration = _resolved_data_file(host_calibration)
    try:
        same_file = os.path.samefile(local_calibration, host_calibration)
    except OSError as error:
        raise ValueError(f"could not validate the mounted calibration: {error}") from error
    if not same_file:
        raise ValueError(
            "offline sample data is not backed by RUN_ALL_BEVFUSION_CACHE_ROOT"
        )
    return host_calibration


def _portable_triton_start(self: pipeline.ManagedTriton) -> None:
    """Start Triton without bind-mounting source, models, or Docker itself."""
    if self.base_url.rstrip("/") != pipeline.DEFAULT_TRITON_URL:
        raise ValueError(
            "automatic Triton startup supports only http://127.0.0.1:8000"
        )
    if not isinstance(self.image, str) or not self.image.strip():
        raise ValueError("the self-contained A100 Docker image name is empty")
    if "\n" in self.image or "\r" in self.image:
        raise ValueError("the self-contained A100 Docker image must be one line")

    requested_name = os.environ.get("RUN_ALL_TRITON_CONTAINER_NAME")
    if requested_name is not None:
        if not CONTAINER_NAME_PATTERN.fullmatch(requested_name):
            raise ValueError(
                "RUN_ALL_TRITON_CONTAINER_NAME must start with an alphanumeric "
                "character and contain only letters, numbers, dot, underscore, "
                "or hyphen (maximum 128 characters)"
            )
        self.container_name = requested_name

    label_options = []
    run_id = os.environ.get("RUN_ALL_RUN_ID")
    if run_id is not None:
        if not run_id or "\n" in run_id or "\r" in run_id:
            raise ValueError("RUN_ALL_RUN_ID must be a non-empty single-line value")
        label_options = ["--label", f"{RUN_ID_LABEL}={run_id}"]

    calibration = _host_calibration(self.paths)
    print(f"Checking self-contained Docker image: {self.image}", flush=True)
    subprocess.run(
        ("docker", "image", "inspect", self.image),
        check=True,
        stdout=subprocess.DEVNULL,
    )

    target_workspace = pipeline.TARGET_WORKSPACE
    target_model_root = f"{target_workspace}/bevfusion/model_root"
    command = [
        "docker",
        "run",
        "--name",
        self.container_name,
        "--gpus",
        "all",
        "--rm",
        "--net=host",
        "--ipc=host",
        "--privileged",
        *label_options,
        "--mount",
        (
            f"type=bind,source={calibration},"
            f"target={CALIBRATION_TARGET},readonly"
        ),
        "-w",
        f"{target_workspace}/python",
        "-e",
        (
            f"PYTHONPATH={target_workspace}/python:"
            f"{target_workspace}/bevfusion/Lidar_AI_Solution/"
            "CUDA-BEVFusion/build:"
        ),
        "-e",
        f"BEVFUSION_MODEL={target_model_root}/model/resnet50int8",
        "-e",
        "BEVFUSION_PRECISION=int8",
        "-e",
        f"BEVFUSION_CALIBRATION={CALIBRATION_TARGET}",
        self.image,
        "tritonserver",
        f"--model-repository={target_workspace}/python/triton_lmm/triton_model_repo",
    ]

    self.paths.triton_log.parent.mkdir(parents=True, exist_ok=True)
    self.log_stream = self.paths.triton_log.open("wb")
    print(
        "Starting managed Triton from the self-contained A100 image; "
        f"log: {self.paths.triton_log}",
        flush=True,
    )
    try:
        self.process = subprocess.Popen(
            command,
            cwd=str(self.paths.sample_root),
            stdin=subprocess.DEVNULL,
            stdout=self.log_stream,
            stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + self.startup_timeout_sec
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise RuntimeError(
                    f"Triton exited with code {self.process.returncode}; "
                    f"inspect {self.paths.triton_log}"
                )
            if pipeline._triton_ready(self.base_url):
                print("Triton BEVFusion is ready", flush=True)
                return
            time.sleep(2.0)
        raise RuntimeError(
            "Triton did not become ready within "
            f"{self.startup_timeout_sec:g}s; inspect {self.paths.triton_log}"
        )
    except BaseException:
        self.stop()
        raise


def main(arguments: Optional[Sequence[str]] = None) -> int:
    pipeline.ManagedTriton.start = _portable_triton_start
    return pipeline.main(arguments)


if __name__ == "__main__":
    sys.exit(main())
