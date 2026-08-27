#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s nullglob

readonly SAMPLE_ROOT="/opt/offline_adas_sample"
readonly TRACKER_SCRIPT="/opt/offline_adas/tracking_farhad/python_tracker/run_tracker.py"
readonly PORTABLE_RUNNER="/opt/offline_adas/portable_pipeline_runner.py"
readonly ASSOCIATION_TOPIC="/multi_lidar_cam_association/groups"
readonly DEFAULT_BEVFUSION_IMAGE="run-all-bevfusion-a100:local"

usage() {
  cat >&2 <<'EOF'
Usage: offline_adas.sh INPUT_FASTLIO_BAG [pipeline options]

Creates or validates INPUT_FASTLIO_BAG_associated, then runs the installed
association-aware offline-ADAS pipeline. Runtime data must be mounted below
/mnt/data. Set RUN_ALL_BEVFUSION_IMAGE to select the self-contained A100 image.
EOF
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

if (( $# < 1 )); then
  usage
  exit 2
fi
if [[ "$1" == -h || "$1" == --help ]]; then
  usage
  exit 0
fi

INPUT_FASTLIO_BAG=$1
shift

# The portable image owns all artifact locations and association settings.
# Permit operational pipeline flags, but do not let callers redirect runtime
# data outside the mounted /mnt/data tree or disable association mode.
for PIPELINE_ARGUMENT in "$@"; do
  case "${PIPELINE_ARGUMENT%%=*}" in
    --bag|--sample-root|--dataset|--output-bag|--detections-json|\
    --tracking-json|--tracking-associations|--tracked-output-bag|\
    --tracker-script|--docker-image|--triton-log|\
    --use-sensor-associations|--association-topic)
      echo "Pipeline option is managed by the portable runtime and cannot be overridden: ${PIPELINE_ARGUMENT}" >&2
      exit 2
      ;;
  esac
done

if [[ "${INPUT_FASTLIO_BAG}" != /* ]]; then
  echo "INPUT_FASTLIO_BAG must be an absolute path: ${INPUT_FASTLIO_BAG}" >&2
  exit 2
fi
if [[ ! -d "${INPUT_FASTLIO_BAG}" ]]; then
  echo "INPUT_FASTLIO_BAG must be an existing rosbag directory: ${INPUT_FASTLIO_BAG}" >&2
  exit 2
fi
INPUT_FASTLIO_BAG=$(realpath -e -- "${INPUT_FASTLIO_BAG}")
case "${INPUT_FASTLIO_BAG}" in
  /mnt/data/*) ;;
  *)
    echo "INPUT_FASTLIO_BAG must resolve below /mnt/data so nested containers can read it: ${INPUT_FASTLIO_BAG}" >&2
    exit 2
    ;;
esac

if [[ ! -f "${INPUT_FASTLIO_BAG}/metadata.yaml" || ! -r "${INPUT_FASTLIO_BAG}/metadata.yaml" ]]; then
  echo "INPUT_FASTLIO_BAG has no readable metadata.yaml: ${INPUT_FASTLIO_BAG}" >&2
  exit 2
fi
MCAP_FILES=("${INPUT_FASTLIO_BAG}"/*.mcap)
if (( ${#MCAP_FILES[@]} == 0 )); then
  echo "INPUT_FASTLIO_BAG contains no MCAP file: ${INPUT_FASTLIO_BAG}" >&2
  exit 2
fi
for MCAP_FILE in "${MCAP_FILES[@]}"; do
  [[ -f "${MCAP_FILE}" && -r "${MCAP_FILE}" ]] || \
    fail "input MCAP is not a readable regular file: ${MCAP_FILE}"
done

for REQUIRED_FILE in \
  /opt/ros/jazzy/setup.bash \
  /opt/offline_adas_ws/install/setup.bash \
  "${TRACKER_SCRIPT}" \
  "${PORTABLE_RUNNER}" \
  "${SAMPLE_ROOT}/ds3d_lidar_plus_multi_cam_bev_fusion_with_label.yaml"; do
  [[ -f "${REQUIRED_FILE}" && -r "${REQUIRED_FILE}" ]] || \
    fail "required image runtime file is missing or unreadable: ${REQUIRED_FILE}"
done
[[ -d "${SAMPLE_ROOT}/bevfusion/model_root" ]] || \
  fail "sample-root model placeholder is missing: ${SAMPLE_ROOT}/bevfusion/model_root"
[[ -d "${SAMPLE_ROOT}/ros2/bevfusion_bag_converter" ]] || \
  fail "sample-root ROS package placeholder is missing: ${SAMPLE_ROOT}/ros2/bevfusion_bag_converter"

set +u
# shellcheck disable=SC1091
source /opt/ros/jazzy/setup.bash
# shellcheck disable=SC1091
source /opt/offline_adas_ws/install/setup.bash
set -u

for REQUIRED_COMMAND in date docker find mktemp mv python3 realpath rmdir ros2 sed stat; do
  command -v "${REQUIRED_COMMAND}" >/dev/null 2>&1 || \
    fail "required runtime command is unavailable: ${REQUIRED_COMMAND}"
done
[[ -S /var/run/docker.sock ]] || fail "Docker socket is not mounted: /var/run/docker.sock"
[[ -r /var/run/docker.sock && -w /var/run/docker.sock ]] || \
  fail "the container user cannot access /var/run/docker.sock"

BEVFUSION_IMAGE=${RUN_ALL_BEVFUSION_IMAGE:-${DEFAULT_BEVFUSION_IMAGE}}
if [[ -z "${BEVFUSION_IMAGE}" || "${BEVFUSION_IMAGE}" == *$'\n'* || "${BEVFUSION_IMAGE}" == *$'\r'* ]]; then
  echo "RUN_ALL_BEVFUSION_IMAGE must be a non-empty single-line image reference." >&2
  exit 2
fi

CACHE_ROOT=${RUN_ALL_BEVFUSION_CACHE_ROOT:-}
if [[ -z "${CACHE_ROOT}" ]]; then
  echo "RUN_ALL_BEVFUSION_CACHE_ROOT is required in the portable runtime." >&2
  exit 2
fi
if [[ "${CACHE_ROOT}" != /* ]]; then
  echo "RUN_ALL_BEVFUSION_CACHE_ROOT must be absolute: ${CACHE_ROOT}" >&2
  exit 2
fi
CACHE_ROOT=$(realpath -m -- "${CACHE_ROOT}")
case "${CACHE_ROOT}" in
  /mnt/data/*) ;;
  *)
    echo "RUN_ALL_BEVFUSION_CACHE_ROOT must resolve below /mnt/data: ${CACHE_ROOT}" >&2
    exit 2
    ;;
esac
[[ ! -L "${CACHE_ROOT}" ]] || \
  fail "BEVFusion cache root may not be a symbolic link: ${CACHE_ROOT}"
mkdir -p -- "${CACHE_ROOT}"
[[ -d "${CACHE_ROOT}" && -w "${CACHE_ROOT}" ]] || \
  fail "BEVFusion cache root is unavailable or read-only: ${CACHE_ROOT}"
[[ -d "${SAMPLE_ROOT}/data" && ! -L "${SAMPLE_ROOT}/data" ]] || \
  fail "the image must provide ${SAMPLE_ROOT}/data as a mounted directory"
if [[ "$(stat -c '%d:%i' -- "${SAMPLE_ROOT}/data")" != \
      "$(stat -c '%d:%i' -- "${CACHE_ROOT}")" ]]; then
  fail "the launcher did not bind ${CACHE_ROOT} at ${SAMPLE_ROOT}/data"
fi

ros2 pkg prefix multi_lidar_cam_association >/dev/null 2>&1 || \
  fail "installed multi_lidar_cam_association package is unavailable"
ros2 pkg prefix bevfusion_bag_converter >/dev/null 2>&1 || \
  fail "installed bevfusion_bag_converter package is unavailable"
ros2 pkg prefix bevfusion_full_pipeline >/dev/null 2>&1 || \
  fail "installed bevfusion_full_pipeline package is unavailable"
ros2 pkg prefix bevfusion_pipeline_runner >/dev/null 2>&1 || \
  fail "installed bevfusion_pipeline_runner package is unavailable"

ASSOCIATED_BAG="${INPUT_FASTLIO_BAG%/}_associated"
OUTPUT_BAG="${ASSOCIATED_BAG}_bev"
ASSOCIATED_PARENT=$(dirname -- "${ASSOCIATED_BAG}")
ASSOCIATED_NAME=$(basename -- "${ASSOCIATED_BAG}")

if [[ "${ASSOCIATED_BAG}" == "${INPUT_FASTLIO_BAG}" || \
      "${ASSOCIATED_BAG}" == "${INPUT_FASTLIO_BAG}/"* ]]; then
  fail "associated bag must be separate from the FastLIO input: ${ASSOCIATED_BAG}"
fi
[[ -d "${ASSOCIATED_PARENT}" && -w "${ASSOCIATED_PARENT}" ]] || \
  fail "associated-bag parent is unavailable or read-only: ${ASSOCIATED_PARENT}"

validate_associated_bag() {
  ros2 run multi_lidar_cam_association associate_bag \
    --validate-only \
    --input "${INPUT_FASTLIO_BAG}" \
    --output "${ASSOCIATED_BAG}"
}

ASSOCIATION_STAGING_ROOT=""
ASSOCIATION_VALIDATION_LOG=""

cleanup_association_staging() {
  if [[ -n "${ASSOCIATION_STAGING_ROOT}" && \
        -d "${ASSOCIATION_STAGING_ROOT}" && \
        ! -L "${ASSOCIATION_STAGING_ROOT}" ]]; then
    find "${ASSOCIATION_STAGING_ROOT}" -depth -delete
  fi
  if [[ -n "${ASSOCIATION_VALIDATION_LOG}" && \
        -f "${ASSOCIATION_VALIDATION_LOG}" && \
        ! -L "${ASSOCIATION_VALIDATION_LOG}" ]]; then
    find "${ASSOCIATION_VALIDATION_LOG}" -delete
  fi
}
trap cleanup_association_staging EXIT

generate_associated_bag() {
  local staging_bag

  ASSOCIATION_STAGING_ROOT=$(mktemp -d \
    --tmpdir="${ASSOCIATED_PARENT}" \
    ".${ASSOCIATED_NAME}.generating.XXXXXXXX")
  staging_bag="${ASSOCIATION_STAGING_ROOT}/${ASSOCIATED_NAME}"

  echo "Generating sensor associations from: ${INPUT_FASTLIO_BAG}"
  echo "Association staging bag: ${staging_bag}"
  ros2 run multi_lidar_cam_association associate_bag \
    --input "${INPUT_FASTLIO_BAG}" \
    --output "${staging_bag}"

  if [[ -e "${ASSOCIATED_BAG}" || -L "${ASSOCIATED_BAG}" ]]; then
    fail "associated bag appeared while generation was running: ${ASSOCIATED_BAG}"
  fi
  mv -- "${staging_bag}" "${ASSOCIATED_BAG}"
  rmdir -- "${ASSOCIATION_STAGING_ROOT}"
  ASSOCIATION_STAGING_ROOT=""

  echo "Validating generated associated bag: ${ASSOCIATED_BAG}"
  validate_associated_bag
}

GENERATE_ASSOCIATED_BAG=false
if [[ -e "${ASSOCIATED_BAG}" || -L "${ASSOCIATED_BAG}" ]]; then
  echo "Validating existing associated bag: ${ASSOCIATED_BAG}"
  ASSOCIATION_VALIDATION_LOG=$(mktemp \
    --tmpdir="${ASSOCIATED_PARENT}" \
    ".${ASSOCIATED_NAME}.validation.XXXXXXXX.log")
  if validate_associated_bag >"${ASSOCIATION_VALIDATION_LOG}" 2>&1; then
    sed -n '1,$p' "${ASSOCIATION_VALIDATION_LOG}"
    find "${ASSOCIATION_VALIDATION_LOG}" -delete
    ASSOCIATION_VALIDATION_LOG=""
    echo "Reusing validated associated bag: ${ASSOCIATED_BAG}"
  else
    QUARANTINE_BAG="${ASSOCIATED_BAG}.invalid-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    while [[ -e "${QUARANTINE_BAG}" || -L "${QUARANTINE_BAG}" ]]; do
      QUARANTINE_BAG="${QUARANTINE_BAG}-retry"
    done
    echo "Existing associated bag is stale or incomplete; regenerating it."
    echo "Preserving the previous artifact at: ${QUARANTINE_BAG}"
    mv -- "${ASSOCIATED_BAG}" "${QUARANTINE_BAG}"
    if [[ -d "${QUARANTINE_BAG}" && ! -L "${QUARANTINE_BAG}" ]]; then
      VALIDATION_REPORT="${QUARANTINE_BAG}/association_validation_failure.log"
    else
      VALIDATION_REPORT="${QUARANTINE_BAG}.validation.log"
    fi
    mv -- "${ASSOCIATION_VALIDATION_LOG}" "${VALIDATION_REPORT}"
    ASSOCIATION_VALIDATION_LOG=""
    echo "Validation details: ${VALIDATION_REPORT}"
    GENERATE_ASSOCIATED_BAG=true
  fi
else
  GENERATE_ASSOCIATED_BAG=true
fi

if [[ "${GENERATE_ASSOCIATED_BAG}" == true ]]; then
  generate_associated_bag
fi

echo "Offline-ADAS input bag: ${ASSOCIATED_BAG}"
echo "BEV bag: ${OUTPUT_BAG}"
echo "A100 image: ${BEVFUSION_IMAGE}"

exec python3 "${PORTABLE_RUNNER}" \
  --bag "${ASSOCIATED_BAG}" \
  --sample-root "${SAMPLE_ROOT}" \
  --tracker-script "${TRACKER_SCRIPT}" \
  --docker-image "${BEVFUSION_IMAGE}" \
  --output-bag "${OUTPUT_BAG}" \
  --use-sensor-associations \
  --association-topic "${ASSOCIATION_TOPIC}" \
  "$@"
