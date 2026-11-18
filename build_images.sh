#!/usr/bin/env bash
set -Eeuo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./build_images.sh

Maintainer-only, one-time build of the portable Run_All image set. The build
uses an explicit temporary allowlist of the current EIDF working-tree files.
It preserves every checkout and never regenerates TensorRT plans.
EOF
}

if (( $# > 0 )); then
  if [[ $# -eq 1 && ( "$1" == -h || "$1" == --help ) ]]; then
    usage
    exit 0
  fi
  usage >&2
  fail "this command accepts no arguments"
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly SCRIPT_DIR

if [[ -n "${RUN_ALL_WORKSPACES_ROOT:-}" ]]; then
  WORKSPACES_ROOT=$(realpath -e -- "${RUN_ALL_WORKSPACES_ROOT}")
elif [[ -d "${SCRIPT_DIR}/../offline-adas-MOT" ]]; then
  WORKSPACES_ROOT=$(cd -- "${SCRIPT_DIR}/.." && pwd -P)
elif [[ -d "${HOME}/workspaces/offline-adas-MOT" ]]; then
  WORKSPACES_ROOT=$(realpath -e -- "${HOME}/workspaces")
else
  fail "maintainer sources are unavailable; set RUN_ALL_WORKSPACES_ROOT"
fi
readonly WORKSPACES_ROOT

readonly FAST_LIO_ROOT="${WORKSPACES_ROOT}/FAST_LIO"
readonly OFFLINE_ADAS_ROOT="${WORKSPACES_ROOT}/offline-adas-MOT"
readonly ASSOCIATION_ROOT="${WORKSPACES_ROOT}/multi_lidar_cam_association"
readonly SEGMENTS_ROOT="${WORKSPACES_ROOT}/segment_ai_wrapper"

# Preserve the validated moving-start executable when rewrapping FAST_LIO.
readonly FAST_LIO_BASE_IMAGE="${RUN_ALL_FAST_LIO_BASE_IMAGE:-run-all-fast-lio:local}"
readonly ROS_BASE_IMAGE="${RUN_ALL_ROS_BASE_IMAGE:-offline-adas-ros-jazzy:local}"
readonly BEVFUSION_BASE_IMAGE="${RUN_ALL_BEVFUSION_BASE_IMAGE:-deepstream-triton-bevfusion:9.1-a100}"
readonly SEGMENTS_BASE_IMAGE="${RUN_ALL_SEGMENTS_BASE_IMAGE:-segment-ai-ros-jazzy:local}"

readonly ORCHESTRATOR_IMAGE="${RUN_ALL_ORCHESTRATOR_IMAGE:-run-all-orchestrator:local}"
readonly FAST_LIO_IMAGE="${RUN_ALL_FAST_LIO_IMAGE:-run-all-fast-lio:local}"
readonly OFFLINE_ADAS_IMAGE="${RUN_ALL_OFFLINE_ADAS_IMAGE:-run-all-offline-adas-ros-jazzy:local}"
readonly BEVFUSION_IMAGE="${RUN_ALL_BEVFUSION_IMAGE:-run-all-bevfusion-a100:local}"
readonly SEGMENTS_IMAGE="${RUN_ALL_SEGMENTS_IMAGE:-run-all-segments-uploader:local}"

for command_name in cp cut docker find git mkdir mktemp realpath sha256sum sort xargs; do
  command -v "${command_name}" >/dev/null 2>&1 || fail "required command is unavailable: ${command_name}"
done
docker info >/dev/null 2>&1 || fail "Docker daemon is unavailable"

for image in "${FAST_LIO_BASE_IMAGE}" "${ROS_BASE_IMAGE}" "${BEVFUSION_BASE_IMAGE}" "${SEGMENTS_BASE_IMAGE}"; do
  docker image inspect "${image}" >/dev/null 2>&1 || \
    fail "required base image is missing: ${image}"
done

required_files=(
  "${FAST_LIO_ROOT}/src/headless.cpp"
  "${FAST_LIO_ROOT}/config/top_autoware_front_imu.yaml"
  "${OFFLINE_ADAS_ROOT}/ds3d/deepstream-3d-lidar-sensor-fusion/ds3d_lidar_plus_multi_cam_bev_fusion_with_label.yaml"
  "${OFFLINE_ADAS_ROOT}/tracking_farhad/python_tracker/run_tracker.py"
  "${OFFLINE_ADAS_ROOT}/ds3d/deepstream-3d-lidar-sensor-fusion/python/triton_lmm/triton_model_repo/bevfusion/1/model.py"
  "${ASSOCIATION_ROOT}/package.xml"
  "${SEGMENTS_ROOT}/upload_segments_multisensor.py"
  "${SEGMENTS_ROOT}/upload_segments_ros2_mcap.py"
  "${SEGMENTS_ROOT}/lidar_deskew.py"
  "${SEGMENTS_ROOT}/camera_motion.py"
  "${SEGMENTS_ROOT}/repair_camera_geometry.py"
  "${SEGMENTS_ROOT}/trajectory_quality.py"
)
for file in "${required_files[@]}"; do
  [[ -f "${file}" && -r "${file}" ]] || fail "required source asset is unreadable: ${file}"
done

MODEL_ROOT="${OFFLINE_ADAS_ROOT}/ds3d/deepstream-3d-lidar-sensor-fusion/bevfusion/model_root/model/resnet50int8"
readonly MODEL_ROOT
model_files=(
  "build/camera.backbone.plan"
  "build/camera.vtransform.plan"
  "build/fuser.plan"
  "build/head.bbox.plan"
  "lidar.backbone.xyz.onnx"
)
for relative in "${model_files[@]}"; do
  [[ -f "${MODEL_ROOT}/${relative}" && -s "${MODEL_ROOT}/${relative}" ]] || \
    fail "required existing A100 runtime artifact is missing: ${MODEL_ROOT}/${relative}"
done

STAGING_ROOT=$(mktemp -d)
readonly STAGING_ROOT
cleanup() {
  local original_status=$?
  trap - EXIT INT TERM HUP
  if [[ -d "${STAGING_ROOT}" && ! -L "${STAGING_ROOT}" ]]; then
    find "${STAGING_ROOT}" -depth -delete
  fi
  exit "${original_status}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

ASSETS="${STAGING_ROOT}/assets"
mkdir -p \
  "${ASSETS}/offline/ros2" \
  "${ASSETS}/offline/tracking_farhad" \
  "${ASSETS}/offline/python" \
  "${ASSETS}/offline/model/build" \
  "${ASSETS}/segments"

for package in bevfusion_bag_converter bevfusion_full_pipeline bevfusion_pipeline_runner; do
  cp -a -- \
    "${OFFLINE_ADAS_ROOT}/ds3d/deepstream-3d-lidar-sensor-fusion/ros2/${package}" \
    "${ASSETS}/offline/ros2/${package}"
done
cp -a -- "${OFFLINE_ADAS_ROOT}/tracking_farhad/python_tracker" \
  "${ASSETS}/offline/tracking_farhad/python_tracker"
cp -a -- "${OFFLINE_ADAS_ROOT}/ds3d/deepstream-3d-lidar-sensor-fusion/python/triton_lmm" \
  "${ASSETS}/offline/python/triton_lmm"
cp -a -- \
  "${OFFLINE_ADAS_ROOT}/ds3d/deepstream-3d-lidar-sensor-fusion/ds3d_lidar_plus_multi_cam_bev_fusion_with_label.yaml" \
  "${ASSETS}/offline/sample_config.yaml"
cp -a -- "${ASSOCIATION_ROOT}" "${ASSETS}/association"
cp -a -- "${SEGMENTS_ROOT}/upload_segments_multisensor.py" \
  "${SEGMENTS_ROOT}/upload_segments_ros2_mcap.py" \
  "${SEGMENTS_ROOT}/lidar_deskew.py" \
  "${SEGMENTS_ROOT}/camera_motion.py" \
  "${SEGMENTS_ROOT}/repair_camera_geometry.py" \
  "${SEGMENTS_ROOT}/trajectory_quality.py" \
  "${ASSETS}/segments/"

for relative in "${model_files[@]}"; do
  cp -a -- "${MODEL_ROOT}/${relative}" "${ASSETS}/offline/model/${relative}"
done

# Remove only generated/source-control material from the disposable staging
# tree. No command below mutates any checkout.
while IFS= read -r -d '' generated_directory; do
  find "${generated_directory}" -depth -delete
done < <(
  find "${ASSETS}" -type d \
    \( -name .git -o -name __pycache__ -o -name .pytest_cache \
       -o -name build -o -name install -o -name log \) \
    ! -path "${ASSETS}/offline/model/build" -prune -print0
)
find "${ASSETS}" -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete

asset_digest=$(
  cd -- "${ASSETS}"
  find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1
)
run_all_digest=$(
  cd -- "${SCRIPT_DIR}"
  sha256sum run_all_helper.py docker/run_all_container.sh docker/entrypoints/*.sh \
    docker/portable_pipeline_runner.py docker/Dockerfile.* | sha256sum | cut -d' ' -f1
)

fast_commit=$(git -C "${FAST_LIO_ROOT}" rev-parse HEAD)
offline_commit=$(git -C "${OFFLINE_ADAS_ROOT}" rev-parse HEAD)
association_commit=$(git -C "${ASSOCIATION_ROOT}" rev-parse HEAD)
segments_commit=$(git -C "${SEGMENTS_ROOT}" rev-parse HEAD)
readonly fast_commit offline_commit association_commit segments_commit
readonly offline_revision="${offline_commit}-snapshot-${asset_digest:0:12}"
readonly segments_revision="${segments_commit}-snapshot-${asset_digest:0:12}"
readonly run_all_revision="snapshot-${run_all_digest:0:16}"

camera_backbone_sha=$(sha256sum "${ASSETS}/offline/model/build/camera.backbone.plan" | cut -d' ' -f1)
camera_vtransform_sha=$(sha256sum "${ASSETS}/offline/model/build/camera.vtransform.plan" | cut -d' ' -f1)
fuser_sha=$(sha256sum "${ASSETS}/offline/model/build/fuser.plan" | cut -d' ' -f1)
head_bbox_sha=$(sha256sum "${ASSETS}/offline/model/build/head.bbox.plan" | cut -d' ' -f1)
lidar_backbone_sha=$(sha256sum "${ASSETS}/offline/model/lidar.backbone.xyz.onnx" | cut -d' ' -f1)

echo "Building portable images from an allowlisted snapshot."
echo "  FAST_LIO:    ${fast_commit}"
echo "  offline-ADAS:${offline_revision}"
echo "  association: ${association_commit}"
echo "  Segments:    ${segments_revision}"
echo "  assets:      ${asset_digest}"

docker build --pull=false --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.fast-lio" \
  --build-arg "FAST_LIO_BASE_IMAGE=${FAST_LIO_BASE_IMAGE}" \
  --build-arg "FAST_LIO_SOURCE_REVISION=${fast_commit}" \
  --build-arg "FAST_LIO_BASE_IMAGE_ID=$(docker image inspect --format '{{.Id}}' "${FAST_LIO_BASE_IMAGE}")" \
  --tag "${FAST_LIO_IMAGE}" \
  "${SCRIPT_DIR}"

docker build --pull=false --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.offline-adas" \
  --build-context "assets=${ASSETS}" \
  --build-arg "OFFLINE_ADAS_ROS_BASE_IMAGE=${ROS_BASE_IMAGE}" \
  --build-arg "OFFLINE_ADAS_SOURCE_REVISION=${offline_revision}" \
  --build-arg "ASSOCIATION_SOURCE_REVISION=${association_commit}" \
  --tag "${OFFLINE_ADAS_IMAGE}" \
  "${SCRIPT_DIR}"

docker build --pull=false --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.bevfusion-a100" \
  --build-context "assets=${ASSETS}" \
  --build-arg "BEVFUSION_A100_BASE_IMAGE=${BEVFUSION_BASE_IMAGE}" \
  --build-arg "OFFLINE_ADAS_SOURCE_REVISION=${offline_revision}" \
  --build-arg "CAMERA_BACKBONE_PLAN_SHA256=${camera_backbone_sha}" \
  --build-arg "CAMERA_VTRANSFORM_PLAN_SHA256=${camera_vtransform_sha}" \
  --build-arg "FUSER_PLAN_SHA256=${fuser_sha}" \
  --build-arg "HEAD_BBOX_PLAN_SHA256=${head_bbox_sha}" \
  --build-arg "LIDAR_BACKBONE_ONNX_SHA256=${lidar_backbone_sha}" \
  --tag "${BEVFUSION_IMAGE}" \
  "${SCRIPT_DIR}"

docker build --pull=false --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.segments-uploader" \
  --build-context "assets=${ASSETS}" \
  --build-arg "SEGMENTS_UPLOADER_BASE_IMAGE=${SEGMENTS_BASE_IMAGE}" \
  --build-arg "SEGMENTS_WRAPPER_SOURCE_REVISION=${segments_revision}" \
  --build-arg "ASSOCIATION_SOURCE_REVISION=${association_commit}" \
  --build-arg "RUN_ALL_SOURCE_REVISION=${run_all_revision}" \
  --tag "${SEGMENTS_IMAGE}" \
  "${SCRIPT_DIR}"

docker build --pull=false --provenance=false \
  --file "${SCRIPT_DIR}/docker/Dockerfile.orchestrator" \
  --build-arg "RUN_ALL_SOURCE_REVISION=${run_all_revision}" \
  --tag "${ORCHESTRATOR_IMAGE}" \
  "${SCRIPT_DIR}"

echo
echo "Portable image set built successfully:"
for image in \
  "${ORCHESTRATOR_IMAGE}" \
  "${FAST_LIO_IMAGE}" \
  "${OFFLINE_ADAS_IMAGE}" \
  "${BEVFUSION_IMAGE}" \
  "${SEGMENTS_IMAGE}"; do
  compatibility=$(docker image inspect --format '{{index .Config.Labels "io.assistive-autonomy.run-all.compat"}}' "${image}")
  [[ "${compatibility}" == 1 ]] || fail "built image lacks compatibility label: ${image}"
  printf '  %-48s %s\n' "${image}" "$(docker image inspect --format '{{.Id}}' "${image}")"
done
