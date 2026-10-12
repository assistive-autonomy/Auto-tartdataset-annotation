#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s nullglob

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: run_all_container.sh [--check-only]

This is the entry point of run-all-orchestrator. Use the host ./run_all.sh;
do not invoke this file directly.
EOF
}

CHECK_ONLY=false
while (( $# > 0 )); do
  case "$1" in
    --check-only)
      CHECK_ONLY=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      fail "unknown argument: $1"
      ;;
  esac
  shift
done

readonly BAGS_LIST=/run/config/bags_lists.txt
readonly SOURCE_SEGMENTS_CONFIG=/run/config/segments_upload.yaml
readonly API_KEY_FILE=/run/secrets/segments_ai_api_key
readonly DOCKER_SOCKET=/var/run/docker.sock
readonly HELPER=/opt/run_all/run_all_helper.py
readonly DATA_ROOT=/mnt/data
readonly HOST_API_KEY_FILE="${RUN_ALL_HOST_API_KEY_FILE:-}"
readonly REQUESTED_DATASET="${RUN_ALL_DATASET:-}"
readonly REQUESTED_OUTPUT_ROOT="${RUN_ALL_OUTPUT_ROOT:-}"
readonly FAST_LIO_IMAGE="${RUN_ALL_FAST_LIO_IMAGE:-run-all-fast-lio:local}"
readonly OFFLINE_ADAS_IMAGE="${RUN_ALL_OFFLINE_ADAS_IMAGE:-run-all-offline-adas-ros-jazzy:local}"
readonly BEVFUSION_IMAGE="${RUN_ALL_BEVFUSION_IMAGE:-run-all-bevfusion-a100:local}"
readonly SEGMENTS_IMAGE="${RUN_ALL_SEGMENTS_IMAGE:-run-all-segments-uploader:motion-guard-v1}"
readonly FAST_LIO_CONFIG=/opt/fast_lio_ws/src/FAST_LIO/config/top_autoware_front_imu.yaml
readonly RUN_INSTANCE="${HOSTNAME:-run-all}-$$"

for command_name in bash chmod cp date docker find flock id mapfile mkdir mktemp python3 realpath stat tee; do
  command -v "${command_name}" >/dev/null 2>&1 || fail "required command is unavailable: ${command_name}"
done
python3 -c 'import yaml' >/dev/null 2>&1 || fail "PyYAML is unavailable in the orchestrator image"

for file in "${BAGS_LIST}" "${SOURCE_SEGMENTS_CONFIG}" "${API_KEY_FILE}" "${HELPER}"; do
  [[ -f "${file}" && -r "${file}" ]] || fail "required mounted file is unreadable: ${file}"
done
[[ "$(stat -c '%a' -- "${API_KEY_FILE}")" == 600 ]] || \
  fail "mounted Segments.ai API key must have mode 600"
[[ -n "${HOST_API_KEY_FILE}" && "${HOST_API_KEY_FILE}" == /* ]] || \
  fail "RUN_ALL_HOST_API_KEY_FILE must contain the key's absolute host path"
[[ "${HOST_API_KEY_FILE}" != *:* && "${HOST_API_KEY_FILE}" != *$'\n'* ]] || \
  fail "API-key host path contains an unsupported character"
[[ -n "${REQUESTED_DATASET}" && "${REQUESTED_DATASET}" != *'/'* && \
   "${REQUESTED_DATASET}" != *$'\n'* && "${REQUESTED_DATASET}" != *$'\r'* ]] || \
  fail "RUN_ALL_DATASET must be a non-empty dataset name without '/'"
[[ "${REQUESTED_OUTPUT_ROOT}" == "${DATA_ROOT}/"* && \
   "${REQUESTED_OUTPUT_ROOT}" != *:* && "${REQUESTED_OUTPUT_ROOT}" != *,* && \
   "${REQUESTED_OUTPUT_ROOT}" != *$'\n'* && "${REQUESTED_OUTPUT_ROOT}" != *$'\r'* ]] || \
  fail "RUN_ALL_OUTPUT_ROOT must be strictly below ${DATA_ROOT}"
[[ -d "${DATA_ROOT}" && -r "${DATA_ROOT}" ]] || fail "identity-mounted data root is unavailable: ${DATA_ROOT}"
[[ "${DATA_ROOT}" == /* && "${DATA_ROOT}" != / ]] || fail "RUN_ALL_DATA_ROOT must be an absolute non-root path"
[[ -S "${DOCKER_SOCKET}" && -r "${DOCKER_SOCKET}" && -w "${DOCKER_SOCKET}" ]] || \
  fail "Docker socket is unavailable to the orchestrator"
docker info >/dev/null 2>&1 || fail "Docker daemon is unavailable to the orchestrator"

for image in "${FAST_LIO_IMAGE}" "${OFFLINE_ADAS_IMAGE}" "${BEVFUSION_IMAGE}" "${SEGMENTS_IMAGE}"; do
  docker image inspect "${image}" >/dev/null 2>&1 || fail "required processing image is missing: ${image}"
  compatibility=$(docker image inspect --format '{{index .Config.Labels "io.assistive-autonomy.run-all.compat"}}' "${image}")
  [[ "${compatibility}" == 1 ]] || fail "image is not a compatible Run_All image: ${image}"
done

readonly CALLER_UID="${RUN_ALL_CALLER_UID:-$(id -u)}"
readonly CALLER_GID="${RUN_ALL_CALLER_GID:-$(id -g)}"
[[ "${CALLER_UID}" =~ ^[0-9]+$ && "${CALLER_GID}" =~ ^[0-9]+$ ]] || \
  fail "caller UID/GID must be numeric"

declare -A SEEN_GROUPS=()
CHILD_GROUP_OPTIONS=()
for group_id in $(id -G); do
  if [[ -z "${SEEN_GROUPS[${group_id}]+present}" ]]; then
    CHILD_GROUP_OPTIONS+=(--group-add "${group_id}")
    SEEN_GROUPS[${group_id}]=1
  fi
done

path_is_below_data_root() {
  local candidate=$1
  [[ "${candidate}" == "${DATA_ROOT}/"* ]]
}

is_rosbag_directory() {
  local bag_path=$1
  local mcap_files
  [[ -d "${bag_path}" && ! -L "${bag_path}" && -f "${bag_path}/metadata.yaml" ]] || return 1
  mcap_files=("${bag_path}"/*.mcap)
  (( ${#mcap_files[@]} == 1 )) && [[ -s "${mcap_files[0]}" ]]
}

TEMPORARY_ROOT=""
cleanup() {
  local original_status=$?
  local container_id
  trap - EXIT INT TERM HUP
  set +e
  if [[ -n "${TEMPORARY_ROOT:-}" && -d "${TEMPORARY_ROOT}" && ! -L "${TEMPORARY_ROOT}" ]]; then
    find "${TEMPORARY_ROOT}" -depth -delete 2>/dev/null || true
  fi
  while IFS= read -r container_id; do
    [[ -n "${container_id}" ]] || continue
    docker rm --force "${container_id}" >/dev/null 2>&1 || true
  done < <(
    docker ps --all --quiet \
      --filter "label=io.assistive-autonomy.run-all.instance=${RUN_INSTANCE}" 2>/dev/null
  )
  exit "${original_status}"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

TEMPORARY_ROOT=$(mktemp -d)
readonly TEMPORARY_ROOT
readonly MANIFEST="${TEMPORARY_ROOT}/run_manifest.json"
readonly TEMP_EFFECTIVE_CONFIG="${TEMPORARY_ROOT}/segments_upload.effective.yaml"

python3 "${HELPER}" prepare \
  --bags-list "${BAGS_LIST}" \
  --segments-config "${SOURCE_SEGMENTS_CONFIG}" \
  --dataset "${REQUESTED_DATASET}" \
  --output-root "${REQUESTED_OUTPUT_ROOT}" \
  --effective-config "${TEMP_EFFECTIVE_CONFIG}" \
  --manifest "${MANIFEST}"

mapfile -d '' -t MANIFEST_FIELDS < <(
  python3 "${HELPER}" emit-manifest --manifest "${MANIFEST}"
)
(( ${#MANIFEST_FIELDS[@]} >= 6 )) || fail "could not decode generated run manifest"
OUTPUT_ROOT=${MANIFEST_FIELDS[0]}
ORGANIZATION=${MANIFEST_FIELDS[1]}
DATASET=${MANIFEST_FIELDS[2]}
DATASET_ID=${MANIFEST_FIELDS[3]}
DATASET_KEY=${MANIFEST_FIELDS[4]}
ITEM_COUNT=${MANIFEST_FIELDS[5]}
[[ "${ITEM_COUNT}" =~ ^[1-9][0-9]*$ ]] || fail "invalid manifest item count"
(( ${#MANIFEST_FIELDS[@]} == 6 + ITEM_COUNT * 6 )) || fail "manifest field count is inconsistent"
readonly OUTPUT_ROOT ORGANIZATION DATASET DATASET_ID DATASET_KEY ITEM_COUNT

[[ "${OUTPUT_ROOT}" == "${REQUESTED_OUTPUT_ROOT}" ]] || \
  fail "effective output root does not match the requested output root"
[[ "${DATASET}" == "${REQUESTED_DATASET}" ]] || \
  fail "effective dataset does not match the requested dataset"

path_is_below_data_root "${OUTPUT_ROOT}" || \
  fail "output_root must be strictly below the identity-mounted data root ${DATA_ROOT}: ${OUTPUT_ROOT}"
mkdir -p -- "${OUTPUT_ROOT}"
[[ -d "${OUTPUT_ROOT}" && -w "${OUTPUT_ROOT}" ]] || \
  fail "output_root is not writable by UID ${CALLER_UID}: ${OUTPUT_ROOT}"

declare -a INPUT_BAGS=()
declare -a INPUT_STEMS=()
declare -a RESULT_DIRECTORIES=()
declare -a FINAL_BAGS=()
declare -a SAMPLE_NAMES=()
declare -a VALIDATION_ERRORS=()
for ((index = 0; index < ITEM_COUNT; index += 1)); do
  offset=$((6 + index * 6))
  input_bag=${MANIFEST_FIELDS[offset]}
  validation_error=${MANIFEST_FIELDS[offset + 5]}
  if ! path_is_below_data_root "${input_bag}"; then
    validation_error="input is outside identity-mounted data root ${DATA_ROOT}"
  fi
  INPUT_BAGS+=("${input_bag}")
  INPUT_STEMS+=("${MANIFEST_FIELDS[offset + 1]}")
  RESULT_DIRECTORIES+=("${MANIFEST_FIELDS[offset + 2]}")
  FINAL_BAGS+=("${MANIFEST_FIELDS[offset + 3]}")
  SAMPLE_NAMES+=("${MANIFEST_FIELDS[offset + 4]}")
  VALIDATION_ERRORS+=("${validation_error}")
done

LOG_PARENT="${OUTPUT_ROOT}/run_all_logs"
mkdir -p -- "${LOG_PARENT}"
[[ -d "${LOG_PARENT}" && ! -L "${LOG_PARENT}" ]] || fail "unsafe log directory: ${LOG_PARENT}"
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LOG_DIR=$(mktemp -d --tmpdir="${LOG_PARENT}" "${RUN_STAMP}.XXXXXXXX")
readonly LOG_DIR
readonly BATCH_LOG="${LOG_DIR}/run_all.log"
readonly SUMMARY_FILE="${LOG_DIR}/summary.tsv"
readonly EXPECTED_NAMES_FILE="${LOG_DIR}/expected_samples.txt"
readonly EFFECTIVE_SEGMENTS_CONFIG="${LOG_DIR}/segments_upload.effective.yaml"
readonly PER_BAG_LOG_DIR="${LOG_DIR}/bags"
mkdir -p -- "${PER_BAG_LOG_DIR}"
cp -p -- "${BAGS_LIST}" "${LOG_DIR}/bags_lists.txt"
cp -p -- "${MANIFEST}" "${LOG_DIR}/run_manifest.json"
cp -p -- "${TEMP_EFFECTIVE_CONFIG}" "${EFFECTIVE_SEGMENTS_CONFIG}"
chmod 600 "${LOG_DIR}/run_manifest.json" "${EFFECTIVE_SEGMENTS_CONFIG}"
python3 "${HELPER}" write-expected-names \
  --manifest "${MANIFEST}" \
  --output "${EXPECTED_NAMES_FILE}"

readonly DATASET_RUNTIME="${OUTPUT_ROOT}/.run_all_state/${DATASET_KEY}"
readonly SEGMENTS_STATE_DIR="${DATASET_RUNTIME}/segments_upload_state"
readonly SEGMENTS_WORK_DIR="${DATASET_RUNTIME}/segments_upload_work"
readonly BEVFUSION_CACHE_ROOT="${OUTPUT_ROOT}/.run_all_runtime/bevfusion_data"
mkdir -p -- "${DATASET_RUNTIME}" "${SEGMENTS_STATE_DIR}" "${SEGMENTS_WORK_DIR}"
mkdir -p -- "${BEVFUSION_CACHE_ROOT}"
chmod 700 \
  "${DATASET_RUNTIME}" \
  "${SEGMENTS_STATE_DIR}" \
  "${SEGMENTS_WORK_DIR}" \
  "${OUTPUT_ROOT}/.run_all_runtime" \
  "${BEVFUSION_CACHE_ROOT}"

readonly DATASET_LOCK="${DATASET_RUNTIME}/run_all.lock"
exec 8>"${DATASET_LOCK}"
flock -n 8 || fail "another Run_All process is using ${DATASET_ID} under ${OUTPUT_ROOT}"
readonly GPU_LOCK="${OUTPUT_ROOT}/.run_all_state/a100_bevfusion.lock"

touch "${BATCH_LOG}"
exec > >(tee -a "${BATCH_LOG}") 2>&1
printf 'index\tinput_bag\tsample_name\tannotation\tupload\tdetail\n' > "${SUMMARY_FILE}"

image_id() {
  docker image inspect --format '{{.Id}}' "$1"
}

echo "Portable Run_All:    image-only mode (no workspace source mounts)"
echo "Items:               ${ITEM_COUNT}"
echo "Output root:         ${OUTPUT_ROOT}"
echo "Segments dataset:    ${DATASET_ID}"
echo "FAST_LIO image:      ${FAST_LIO_IMAGE} ($(image_id "${FAST_LIO_IMAGE}"))"
echo "Offline-ADAS image:  ${OFFLINE_ADAS_IMAGE} ($(image_id "${OFFLINE_ADAS_IMAGE}"))"
echo "A100 image:          ${BEVFUSION_IMAGE} ($(image_id "${BEVFUSION_IMAGE}"))"
echo "Segments image:      ${SEGMENTS_IMAGE} ($(image_id "${SEGMENTS_IMAGE}"))"
echo "Batch log:           ${BATCH_LOG}"
echo "Summary:             ${SUMMARY_FILE}"

invalid_count=0
for validation_error in "${VALIDATION_ERRORS[@]}"; do
  [[ -z "${validation_error}" ]] || ((invalid_count += 1))
done

if [[ "${CHECK_ONLY}" == true ]]; then
  echo "Local configuration and all five images passed portable preflight."
  if (( invalid_count != 0 )); then
    echo "ERROR: ${invalid_count}/${ITEM_COUNT} listed inputs are invalid:" >&2
    for ((index = 0; index < ITEM_COUNT; index += 1)); do
      if [[ -n "${VALIDATION_ERRORS[index]}" ]]; then
        echo "  $((index + 1)): ${INPUT_BAGS[index]}: ${VALIDATION_ERRORS[index]}" >&2
      fi
    done
    exit 1
  fi
  exit 0
fi

segment_driver() {
  local operation=$1
  shift
  local child_name="run-all-segments-${RUN_INSTANCE//[^A-Za-z0-9_.-]/-}-${operation}"
  docker run --rm --pull never --init \
    --name "${child_name:0:120}" \
    --label "io.assistive-autonomy.run-all.instance=${RUN_INSTANCE}" \
    --user "${CALLER_UID}:${CALLER_GID}" \
    "${CHILD_GROUP_OPTIONS[@]}" \
    --read-only \
    --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
    --security-opt no-new-privileges:true \
    --cap-drop ALL \
    --env HOME=/tmp/segments-home \
    --env PYTHONDONTWRITEBYTECODE=1 \
    --env PYTHONUNBUFFERED=1 \
    --mount "type=bind,source=${DATA_ROOT},target=${DATA_ROOT}" \
    --mount "type=bind,source=${HOST_API_KEY_FILE},target=${API_KEY_FILE},readonly" \
    "${SEGMENTS_IMAGE}" "$@"
}

SEGMENTS_COMMON=(
  --wrapper-root /opt/segment_ai_wrapper
  --config "${EFFECTIVE_SEGMENTS_CONFIG}"
  --api-key-file "${API_KEY_FILE}"
  --state-dir "${SEGMENTS_STATE_DIR}"
  --work-dir "${SEGMENTS_WORK_DIR}"
)

echo "Checking that the target dataset contains no unrelated samples."
segment_driver prepare \
  segments-prepare-dataset \
  "${SEGMENTS_COMMON[@]}" \
  --expected-names "${EXPECTED_NAMES_FILE}"

run_fast_lio() {
  local input_bag=$1
  local result_directory=$2
  local fast_lio_bag=$3
  local output_name
  output_name=$(basename -- "${fast_lio_bag}")
  docker run --rm --pull never --init \
    --name "run-all-fastlio-${RUN_INSTANCE//[^A-Za-z0-9_.-]/-}" \
    --label "io.assistive-autonomy.run-all.instance=${RUN_INSTANCE}" \
    --network none \
    --security-opt no-new-privileges:true \
    --user "${CALLER_UID}:${CALLER_GID}" \
    "${CHILD_GROUP_OPTIONS[@]}" \
    --env HOME=/tmp/fast-lio-home \
    --env XDG_RUNTIME_DIR=/tmp/runtime \
    --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
    --mount "type=bind,source=${input_bag},target=/input/bag,readonly" \
    --mount "type=bind,source=${result_directory},target=/output" \
    "${FAST_LIO_IMAGE}" \
    ros2 run fast_lio fastlio_headless \
      --input /input/bag \
      --output "/output/${output_name}" \
      --config "${FAST_LIO_CONFIG}"
}

run_offline_adas() {
  local fast_lio_bag=$1
  local safe_instance=${RUN_INSTANCE//[^A-Za-z0-9_.-]/-}
  (
    flock -x 7
    docker run --rm --pull never --init \
      --name "run-all-offline-${safe_instance}" \
      --label "io.assistive-autonomy.run-all.instance=${RUN_INSTANCE}" \
      --network host \
      --read-only \
      --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
      --security-opt no-new-privileges:true \
      --user "${CALLER_UID}:${CALLER_GID}" \
      "${CHILD_GROUP_OPTIONS[@]}" \
      --env HOME=/tmp/offline-adas-home \
      --env PYTHONDONTWRITEBYTECODE=1 \
      --env PYTHONUNBUFFERED=1 \
      --env ROS_LOG_DIR=/tmp/ros-logs \
      --env "RUN_ALL_DATA_ROOT=${DATA_ROOT}" \
      --env "RUN_ALL_BEVFUSION_CACHE_ROOT=${BEVFUSION_CACHE_ROOT}" \
      --env "RUN_ALL_BEVFUSION_IMAGE=${BEVFUSION_IMAGE}" \
      --env "RUN_ALL_RUN_ID=${RUN_INSTANCE}" \
      --env "RUN_ALL_TRITON_CONTAINER_NAME=run-all-triton-${safe_instance}" \
      --mount "type=bind,source=${DATA_ROOT},target=${DATA_ROOT}" \
      --mount "type=bind,source=${BEVFUSION_CACHE_ROOT},target=/opt/offline_adas_sample/data" \
      --mount "type=bind,source=${DOCKER_SOCKET},target=${DOCKER_SOCKET}" \
      "${OFFLINE_ADAS_IMAGE}" "${fast_lio_bag}"
  ) 7>"${GPU_LOCK}"
}

annotation_successes=0
upload_successes=0
bag_failures=0

for ((index = 0; index < ITEM_COUNT; index += 1)); do
  item_number=$((index + 1))
  input_bag=${INPUT_BAGS[index]}
  input_stem=${INPUT_STEMS[index]}
  result_directory=${RESULT_DIRECTORIES[index]}
  final_bag=${FINAL_BAGS[index]}
  sample_name=${SAMPLE_NAMES[index]}
  validation_error=${VALIDATION_ERRORS[index]}
  fast_lio_bag="${result_directory}/${input_stem}_fastlio"
  item_log="${PER_BAG_LOG_DIR}/bag_$(printf '%04d' "${item_number}").log"
  annotation_status=FAILED
  upload_status=NOT_ATTEMPTED
  detail=""

  echo
  echo "================================================================"
  echo "Bag ${item_number}/${ITEM_COUNT}"
  echo "Input:         ${input_bag}"
  echo "Result folder: ${result_directory}"
  echo "Final bag:     ${final_bag}"
  echo "Remote sample: ${sample_name}"
  echo "================================================================"

  if [[ -n "${validation_error}" ]]; then
    detail="input validation: ${validation_error}"
    echo "ERROR: ${detail}" | tee -a "${item_log}"
    ((bag_failures += 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${item_number}" "${input_bag}" "${sample_name}" \
      "${annotation_status}" "${upload_status}" "${detail}" >> "${SUMMARY_FILE}"
    continue
  fi

  if [[ -L "${result_directory}" ]]; then
    detail="result folder may not be a symbolic link"
    echo "ERROR: ${detail}: ${result_directory}; continuing to the next bag." | tee -a "${item_log}"
    ((bag_failures += 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${item_number}" "${input_bag}" "${sample_name}" \
      "${annotation_status}" "${upload_status}" "${detail}" >> "${SUMMARY_FILE}"
    continue
  fi
  if ! mkdir -p -- "${result_directory}"; then
    detail="could not create result folder"
    echo "ERROR: ${detail}: ${result_directory}; continuing to the next bag." | tee -a "${item_log}"
    ((bag_failures += 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${item_number}" "${input_bag}" "${sample_name}" \
      "${annotation_status}" "${upload_status}" "${detail}" >> "${SUMMARY_FILE}"
    continue
  fi
  if [[ ! -d "${result_directory}" || ! -w "${result_directory}" ]]; then
    detail="result folder is not a writable directory"
    echo "ERROR: ${detail}; continuing to the next bag." | tee -a "${item_log}"
    ((bag_failures += 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${item_number}" "${input_bag}" "${sample_name}" \
      "${annotation_status}" "${upload_status}" "${detail}" >> "${SUMMARY_FILE}"
    continue
  fi

  echo "[1/2] Automatic annotation" | tee -a "${item_log}"
  set +e
  (
    set -Eeuo pipefail
    if python3 "${HELPER}" validate-final-bag --final-bag "${final_bag}" >/dev/null 2>&1; then
      echo "Reusing verified final bag: ${final_bag}"
    else
      if [[ -e "${final_bag}" || -L "${final_bag}" ]]; then
        echo "ERROR: final output exists but is incomplete: ${final_bag}" >&2
        exit 1
      fi
      if [[ -e "${fast_lio_bag}" || -L "${fast_lio_bag}" ]]; then
        is_rosbag_directory "${fast_lio_bag}" || {
          echo "ERROR: FAST_LIO output exists but is incomplete: ${fast_lio_bag}" >&2
          exit 1
        }
        echo "Reusing completed FAST_LIO bag: ${fast_lio_bag}"
      else
        echo "Running FAST_LIO"
        run_fast_lio "${input_bag}" "${result_directory}" "${fast_lio_bag}"
        is_rosbag_directory "${fast_lio_bag}" || {
          echo "ERROR: FAST_LIO returned without a complete bag: ${fast_lio_bag}" >&2
          exit 1
        }
      fi
      echo "Running association and offline-ADAS"
      run_offline_adas "${fast_lio_bag}"
    fi
    python3 "${HELPER}" validate-final-bag --final-bag "${final_bag}"
  ) 2>&1 | tee -a "${item_log}"
  command_statuses=("${PIPESTATUS[@]}")
  set -e
  (( command_statuses[1] == 0 )) || fail "could not write per-bag log: ${item_log}"
  annotation_code=${command_statuses[0]}
  if (( annotation_code == 130 || annotation_code == 143 || annotation_code == 129 )); then
    exit "${annotation_code}"
  fi
  if (( annotation_code != 0 )); then
    detail="annotation command exited ${annotation_code}"
    echo "ERROR: ${detail}; continuing to the next bag." | tee -a "${item_log}"
    ((bag_failures += 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${item_number}" "${input_bag}" "${sample_name}" \
      "${annotation_status}" "${upload_status}" "${detail}" >> "${SUMMARY_FILE}"
    continue
  fi
  annotation_status=OK
  ((annotation_successes += 1))

  echo "[2/2] Immediate Segments.ai upload" | tee -a "${item_log}"
  set +e
  segment_driver "upload-${item_number}" \
    segments-upload-one \
    "${SEGMENTS_COMMON[@]}" \
    --bag-root "${result_directory}" \
    --expected-name "${sample_name}" 2>&1 | tee -a "${item_log}"
  command_statuses=("${PIPESTATUS[@]}")
  set -e
  (( command_statuses[1] == 0 )) || fail "could not write per-bag log: ${item_log}"
  upload_code=${command_statuses[0]}
  if (( upload_code == 130 || upload_code == 143 || upload_code == 129 )); then
    exit "${upload_code}"
  fi
  if (( upload_code != 0 )); then
    upload_status=FAILED
    detail="Segments upload exited ${upload_code}"
    echo "ERROR: ${detail}; continuing to the next bag." | tee -a "${item_log}"
    ((bag_failures += 1))
  else
    upload_status=OK
    detail="processed and remotely verified"
    ((upload_successes += 1))
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "${item_number}" "${input_bag}" "${sample_name}" \
    "${annotation_status}" "${upload_status}" "${detail}" >> "${SUMMARY_FILE}"
done

echo
echo "Running exact final dataset verification for all ${ITEM_COUNT} intended samples."
set +e
segment_driver verify \
  segments-verify-batch \
  "${SEGMENTS_COMMON[@]}" \
  --expected-names "${EXPECTED_NAMES_FILE}"
final_verification_status=$?
set -e

echo
echo "Run_All complete."
echo "  Annotation successes: ${annotation_successes}/${ITEM_COUNT}"
echo "  Upload successes:     ${upload_successes}/${ITEM_COUNT}"
echo "  Per-bag failures:     ${bag_failures}"
echo "  Dataset:              ${DATASET_ID}"
echo "  Final verification:   $([[ ${final_verification_status} -eq 0 ]] && echo OK || echo FAILED)"
echo "  Batch log:            ${BATCH_LOG}"
echo "  Summary:              ${SUMMARY_FILE}"

if (( bag_failures != 0 || final_verification_status != 0 )); then
  exit 1
fi
