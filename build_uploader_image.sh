#!/usr/bin/env bash
# Maintainer-only candidate build; leaves the stable :local image untouched.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
WORKSPACES_ROOT=${RUN_ALL_WORKSPACES_ROOT:-$(dirname -- "${SCRIPT_DIR}")}
SOURCE_ROOT=${RUN_ALL_SEGMENTS_SOURCE_ROOT:-${WORKSPACES_ROOT}/segment_ai_wrapper}
BASE_IMAGE=${RUN_ALL_UPLOADER_PATCH_BASE:-run-all-segments-uploader:local}
TARGET_IMAGE=${RUN_ALL_SEGMENTS_IMAGE:-run-all-segments-uploader:candidate}
if (( $# )); then
  echo 'Usage: ./build_uploader_image.sh (maintainer only; builds the uploader only)' >&2
  exit 2
fi
base_id=$(docker image inspect --format '{{.Id}}' "${BASE_IMAGE}")
[[ "${TARGET_IMAGE}" != "${BASE_IMAGE}" ]] || {
  echo 'Use a separate candidate tag before validating and deploying this update.' >&2
  exit 1
}
staging=$(mktemp -d)
trap 'find "${staging}" -depth -delete' EXIT
files=(upload_segments_multisensor.py upload_segments_ros2_mcap.py lidar_deskew.py camera_motion.py repair_camera_geometry.py trajectory_quality.py)
for file in "${files[@]}"; do
  cp -- "${SOURCE_ROOT}/${file}" "${staging}/${file}"
done
mkdir "${staging}/test"
cp -- "${SOURCE_ROOT}"/test/test_*.py "${staging}/test/"
revision=$(cd -- "${staging}"; sha256sum "${files[@]}" | sha256sum | cut -d' ' -f1)
docker build --pull=false --network=none --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.uploader-camera-sync" \
  --build-arg "UPLOADER_BASE=${BASE_IMAGE}" \
  --build-arg "CAMERA_SYNC_REVISION=${revision}" \
  --tag "${TARGET_IMAGE}" "${staging}"
[[ "$(docker image inspect --format '{{.Id}}' "${BASE_IMAGE}")" == "${base_id}" ]] || {
  echo 'Base image changed during build; do not deploy this candidate.' >&2
  exit 1
}
echo "Built ${TARGET_IMAGE}; stable uploader and all processing images preserved."
