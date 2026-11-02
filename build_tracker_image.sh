#!/usr/bin/env bash
# Maintainer-only: create a candidate without changing the shared image tag.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
WORKSPACES_ROOT=${RUN_ALL_WORKSPACES_ROOT:-$(dirname -- "${SCRIPT_DIR}")}
SOURCE_ROOT=${RUN_ALL_TRACKER_SOURCE_ROOT:-${WORKSPACES_ROOT}/offline-adas-MOT/tracking_farhad/python_tracker}
BASE_IMAGE=${RUN_ALL_TRACKER_PATCH_BASE:-run-all-offline-adas-ros-jazzy:local}
TARGET_IMAGE=${RUN_ALL_TRACKER_PATCH_IMAGE:-run-all-offline-adas-ros-jazzy:pedestrian-prefix-v1}
if (( $# )); then
  echo 'Usage: ./build_tracker_image.sh (maintainer only; Python tracker update)' >&2
  exit 2
fi
base_id=$(docker image inspect --format '{{.Id}}' "${BASE_IMAGE}")
[[ "${TARGET_IMAGE}" != "${BASE_IMAGE}" ]] || {
  echo 'Use a separate candidate tag before validating and deploying this update.' >&2
  exit 1
}
staging=$(mktemp -d)
trap 'find "${staging}" -depth -delete' EXIT
cp -- "${SOURCE_ROOT}/tracking_farhad/tracker.py" "${staging}/tracker.py"
mkdir "${staging}/test"
cp -- "${SOURCE_ROOT}/tests/test_static_pedestrian_prefix.py" "${staging}/test/"
revision=$(sha256sum "${staging}/tracker.py" | cut -d' ' -f1)
docker build --pull=false --network=none --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.tracker-prefix-update" \
  --build-arg "TRACKER_BASE=${BASE_IMAGE}" \
  --build-arg "TRACKER_REVISION=${revision}" \
  --tag "${TARGET_IMAGE}" "${staging}"
[[ "$(docker image inspect --format '{{.Id}}' "${BASE_IMAGE}")" == "${base_id}" ]] || {
  echo 'Base image changed during build; do not deploy this candidate.' >&2
  exit 1
}
echo "Built ${TARGET_IMAGE}; shared ROS and A100 image tags preserved."
