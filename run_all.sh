#!/usr/bin/env bash
set -Eeuo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./run_all.sh [--check] [--rebuild] [--dataset NAME] [--output-root PATH]

Run every MCAP in bags_lists.txt through annotation and upload using the
self-contained image set. Dataset and output are prompted when omitted.
Images are never built implicitly.

  --check    Validate Docker, mounts, key permissions, configs, and images only.
  --rebuild  Maintainer mode: rebuild the portable image set once before running.
  --dataset NAME
             Segments.ai dataset; _pre-labelled is added exactly once.
  --output-root PATH
             Batch output directory below /mnt/data; created when absent.

Environment overrides:
  RUN_ALL_*_IMAGE   Override one of the five image tags.
EOF
}

CHECK_ONLY=false
REBUILD=false
DATASET_INPUT=""
OUTPUT_INPUT=""
while (( $# > 0 )); do
  case "$1" in
    --check)
      CHECK_ONLY=true
      ;;
    --rebuild)
      REBUILD=true
      ;;
    --dataset)
      (( $# >= 2 )) || fail "--dataset requires a value"
      DATASET_INPUT=$2
      shift
      ;;
    --output-root)
      (( $# >= 2 )) || fail "--output-root requires a value"
      OUTPUT_INPUT=$2
      shift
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

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly SCRIPT_DIR
readonly BAGS_LIST="${SCRIPT_DIR}/bags_lists.txt"
readonly SEGMENTS_CONFIG="${SCRIPT_DIR}/segments_upload.yaml"
readonly BUILD_SCRIPT="${SCRIPT_DIR}/build_images.sh"

readonly ORCHESTRATOR_IMAGE="${RUN_ALL_ORCHESTRATOR_IMAGE:-run-all-orchestrator:local}"
readonly FAST_LIO_IMAGE="${RUN_ALL_FAST_LIO_IMAGE:-run-all-fast-lio:local}"
readonly OFFLINE_ADAS_IMAGE="${RUN_ALL_OFFLINE_ADAS_IMAGE:-run-all-offline-adas-ros-jazzy:local}"
readonly BEVFUSION_IMAGE="${RUN_ALL_BEVFUSION_IMAGE:-run-all-bevfusion-a100:local}"
readonly SEGMENTS_IMAGE="${RUN_ALL_SEGMENTS_IMAGE:-run-all-segments-uploader:motion-guard-v1}"

for file in "${BAGS_LIST}" "${SEGMENTS_CONFIG}"; do
  [[ -f "${file}" && -r "${file}" ]] || fail "required file is unreadable: ${file}"
  [[ ! -L "${file}" ]] || fail "configuration must not be a symbolic link: ${file}"
done

for command_name in docker id mkdir realpath stat date; do
  command -v "${command_name}" >/dev/null 2>&1 || fail "required command is unavailable: ${command_name}"
done

readonly DOCKER_SOCKET=/var/run/docker.sock
[[ -S "${DOCKER_SOCKET}" ]] || fail "Docker socket is unavailable: ${DOCKER_SOCKET}"
[[ -r "${DOCKER_SOCKET}" && -w "${DOCKER_SOCKET}" ]] || \
  fail "current user cannot access ${DOCKER_SOCKET}; Docker-group access is required"
docker info >/dev/null 2>&1 || fail "Docker daemon is unavailable"

[[ -n "${HOME:-}" && "${HOME}" == /* ]] || fail "HOME must be an absolute path"
API_KEY_FILE=$(realpath -e -- "${HOME}/segments_ai_api_key" 2>/dev/null) || \
  fail "Segments.ai API-key file does not exist; run ./setup.sh once"
readonly API_KEY_FILE
[[ -f "${API_KEY_FILE}" && -r "${API_KEY_FILE}" ]] || \
  fail "Segments.ai API-key file is unreadable: ${API_KEY_FILE}"
[[ "$(stat -c '%a' -- "${API_KEY_FILE}")" == 600 ]] || \
  fail "Segments.ai API-key file must have mode 600: chmod 600 '${API_KEY_FILE}'"

DATA_ROOT=$(realpath -e -- /mnt/data 2>/dev/null) || \
  fail "required data root does not exist: /mnt/data"
readonly DATA_ROOT
[[ -d "${DATA_ROOT}" && -r "${DATA_ROOT}" ]] || fail "data root is unreadable: ${DATA_ROOT}"
[[ "${DATA_ROOT}" == /mnt/data ]] || fail "/mnt/data must not be a symbolic link"

for path in "${SCRIPT_DIR}" "${BAGS_LIST}" "${SEGMENTS_CONFIG}" "${API_KEY_FILE}" "${DATA_ROOT}"; do
  [[ "${path}" != *:* && "${path}" != *$'\n'* ]] || \
    fail "Docker bind path contains an unsupported character: ${path}"
done

if [[ "${REBUILD}" == true ]]; then
  [[ -x "${BUILD_SCRIPT}" ]] || fail "maintainer build script is unavailable: ${BUILD_SCRIPT}"
  "${BUILD_SCRIPT}"
fi

for image in \
  "${ORCHESTRATOR_IMAGE}" \
  "${FAST_LIO_IMAGE}" \
  "${OFFLINE_ADAS_IMAGE}" \
  "${BEVFUSION_IMAGE}" \
  "${SEGMENTS_IMAGE}"; do
  docker image inspect "${image}" >/dev/null 2>&1 || \
    fail "required image is missing: ${image}; ask the maintainer to run ./build_images.sh"
done

readonly CALLER_UID=$(id -u)
readonly CALLER_GID=$(id -g)
readonly SOCKET_GID=$(stat -c '%g' -- "${DOCKER_SOCKET}")

trim() {
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  printf '%s' "${value}"
}

prompt_required() {
  local label=$1
  local value=""
  [[ -t 0 ]] || \
    fail "${label} is required in non-interactive mode; use the corresponding option"
  while [[ -z "${value}" ]]; do
    IFS= read -r -p "${label}: " value || fail "could not read ${label}"
    value=$(trim "${value}")
  done
  printf '%s' "${value}"
}

DATASET_INPUT=$(trim "${DATASET_INPUT}")
if [[ -z "${DATASET_INPUT}" ]]; then
  DATASET_INPUT=$(prompt_required "Segments.ai dataset")
fi
[[ "${DATASET_INPUT}" != *'/'* && "${DATASET_INPUT}" != *$'\n'* && \
   "${DATASET_INPUT}" != *$'\r'* ]] || \
  fail "dataset cannot contain '/', CR, or LF"
while [[ "${DATASET_INPUT}" == *"_pre-labelled" ]]; do
  DATASET_INPUT=${DATASET_INPUT%_pre-labelled}
done
[[ -n "${DATASET_INPUT}" ]] || fail "dataset needs a name before _pre-labelled"
readonly DATASET="${DATASET_INPUT}_pre-labelled"

OUTPUT_INPUT=$(trim "${OUTPUT_INPUT}")
if [[ -z "${OUTPUT_INPUT}" ]]; then
  OUTPUT_INPUT=$(prompt_required "Output directory")
fi
[[ "${OUTPUT_INPUT}" == /* ]] || fail "output directory must be absolute"
[[ "${OUTPUT_INPUT}" != *:* && "${OUTPUT_INPUT}" != *,* && \
   "${OUTPUT_INPUT}" != *$'\n'* && "${OUTPUT_INPUT}" != *$'\r'* ]] || \
  fail "output directory contains an unsupported character"
[[ ! -L "${OUTPUT_INPUT}" ]] || fail "output directory must not be a symbolic link"
OUTPUT_ROOT=$(realpath -m -- "${OUTPUT_INPUT}")
readonly OUTPUT_ROOT
[[ "${OUTPUT_ROOT}" == "${DATA_ROOT}/"* ]] || \
  fail "output directory must be strictly below ${DATA_ROOT}: ${OUTPUT_ROOT}"

created_output=false
if [[ -e "${OUTPUT_ROOT}" || -L "${OUTPUT_ROOT}" ]]; then
  [[ -d "${OUTPUT_ROOT}" && ! -L "${OUTPUT_ROOT}" ]] || \
    fail "output path is not a regular directory: ${OUTPUT_ROOT}"
else
  if mkdir -p -m 0700 -- "${OUTPUT_ROOT}" 2>/dev/null; then
    created_output=true
  else
    echo "Creating the user-owned output directory through Docker."
    docker run --rm --pull never --network none --read-only \
      --security-opt no-new-privileges:true \
      --cap-drop ALL \
      --cap-add CHOWN \
      --cap-add DAC_OVERRIDE \
      --cap-add FOWNER \
      --user 0:0 \
      --mount "type=bind,source=${DATA_ROOT},target=${DATA_ROOT}" \
      --entrypoint /usr/bin/install \
      "${ORCHESTRATOR_IMAGE}" \
      -d -o "${CALLER_UID}" -g "${CALLER_GID}" -m 0700 -- "${OUTPUT_ROOT}"
    created_output=true
  fi
fi
[[ -d "${OUTPUT_ROOT}" && ! -L "${OUTPUT_ROOT}" && -w "${OUTPUT_ROOT}" ]] || \
  fail "output directory is not writable by UID ${CALLER_UID}: ${OUTPUT_ROOT}"
if [[ "${created_output}" == true ]]; then
  [[ "$(stat -c '%u' -- "${OUTPUT_ROOT}")" == "${CALLER_UID}" ]] || \
    fail "new output directory is not owned by UID ${CALLER_UID}: ${OUTPUT_ROOT}"
fi

declare -A SEEN_GROUPS=()
GROUP_OPTIONS=()
for group_id in $(id -G) "${SOCKET_GID}"; do
  if [[ -z "${SEEN_GROUPS[${group_id}]+present}" ]]; then
    GROUP_OPTIONS+=(--group-add "${group_id}")
    SEEN_GROUPS[${group_id}]=1
  fi
done

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-${CALLER_UID}-${RANDOM}${RANDOM}"
CONTAINER_NAME="run-all-${RUN_ID,,}"
readonly RUN_ID CONTAINER_NAME

TTY_OPTIONS=()
if [[ -t 0 && -t 1 ]]; then
  TTY_OPTIONS=(--interactive --tty)
fi

COMMAND_OPTIONS=()
if [[ "${CHECK_ONLY}" == true ]]; then
  COMMAND_OPTIONS=(--check-only)
fi

echo "Run_All image:       ${ORCHESTRATOR_IMAGE}"
echo "FAST_LIO image:      ${FAST_LIO_IMAGE}"
echo "Offline-ADAS image:  ${OFFLINE_ADAS_IMAGE}"
echo "A100 image:          ${BEVFUSION_IMAGE}"
echo "Segments image:      ${SEGMENTS_IMAGE}"
echo "Segments dataset:    UniversityofEdinburgh/${DATASET}"
echo "Output directory:    ${OUTPUT_ROOT}"
echo "Data root:           ${DATA_ROOT}"
echo "API key:             ${API_KEY_FILE} (mode 600; mounted read-only)"

exec docker run --rm --pull never --init \
  "${TTY_OPTIONS[@]}" \
  --name "${CONTAINER_NAME}" \
  --label "io.assistive-autonomy.run-all.run-id=${RUN_ID}" \
  --network none \
  --read-only \
  --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  --security-opt no-new-privileges:true \
  --cap-drop ALL \
  --user "${CALLER_UID}:${CALLER_GID}" \
  "${GROUP_OPTIONS[@]}" \
  --env HOME=/tmp/run-all-home \
  --env PYTHONDONTWRITEBYTECODE=1 \
  --env PYTHONUNBUFFERED=1 \
  --env "RUN_ALL_CALLER_UID=${CALLER_UID}" \
  --env "RUN_ALL_CALLER_GID=${CALLER_GID}" \
  --env "RUN_ALL_HOST_API_KEY_FILE=${API_KEY_FILE}" \
  --env "RUN_ALL_DATA_ROOT=${DATA_ROOT}" \
  --env "RUN_ALL_DATASET=${DATASET}" \
  --env "RUN_ALL_OUTPUT_ROOT=${OUTPUT_ROOT}" \
  --env "RUN_ALL_FAST_LIO_IMAGE=${FAST_LIO_IMAGE}" \
  --env "RUN_ALL_OFFLINE_ADAS_IMAGE=${OFFLINE_ADAS_IMAGE}" \
  --env "RUN_ALL_BEVFUSION_IMAGE=${BEVFUSION_IMAGE}" \
  --env "RUN_ALL_SEGMENTS_IMAGE=${SEGMENTS_IMAGE}" \
  --mount "type=bind,source=${BAGS_LIST},target=/run/config/bags_lists.txt,readonly" \
  --mount "type=bind,source=${SEGMENTS_CONFIG},target=/run/config/segments_upload.yaml,readonly" \
  --mount "type=bind,source=${API_KEY_FILE},target=/run/secrets/segments_ai_api_key,readonly" \
  --mount "type=bind,source=${DATA_ROOT},target=${DATA_ROOT}" \
  --mount "type=bind,source=${DOCKER_SOCKET},target=${DOCKER_SOCKET}" \
  --workdir /opt/run_all \
  "${ORCHESTRATOR_IMAGE}" \
  "${COMMAND_OPTIONS[@]}"
