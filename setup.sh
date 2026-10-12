#!/usr/bin/env bash
set -Eeuo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./setup.sh

One-time setup for the current user. It checks Docker and the shared images,
then creates or reuses $HOME/segments_ai_api_key with mode 600.

No Docker image is built, rebuilt, pulled, or downloaded.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      fail "setup.sh does not accept batch parameters: $1"
      ;;
  esac
done

for command_name in chmod docker id mktemp mv rm stat; do
  command -v "${command_name}" >/dev/null 2>&1 || \
    fail "required command is unavailable: ${command_name}"
done

readonly USER_HOME="${HOME:-}"
readonly CURRENT_USER=$(id -un)
readonly CURRENT_UID=$(id -u)
readonly KEY_FILE="${USER_HOME}/segments_ai_api_key"

[[ -n "${USER_HOME}" && "${USER_HOME}" == /* && -d "${USER_HOME}" ]] || \
  fail "HOME must identify an existing absolute directory"

if ! docker info >/dev/null 2>&1; then
  cat >&2 <<EOF
ERROR: the current login cannot access Docker.
Ask an administrator to run:
  sudo usermod -aG docker "${CURRENT_USER}"
Then log out, log back in, and rerun ./setup.sh.
EOF
  exit 1
fi

readonly ORCHESTRATOR_IMAGE="${RUN_ALL_ORCHESTRATOR_IMAGE:-run-all-orchestrator:local}"
readonly FAST_LIO_IMAGE="${RUN_ALL_FAST_LIO_IMAGE:-run-all-fast-lio:local}"
readonly OFFLINE_ADAS_IMAGE="${RUN_ALL_OFFLINE_ADAS_IMAGE:-run-all-offline-adas-ros-jazzy:local}"
readonly BEVFUSION_IMAGE="${RUN_ALL_BEVFUSION_IMAGE:-run-all-bevfusion-a100:local}"
readonly SEGMENTS_IMAGE="${RUN_ALL_SEGMENTS_IMAGE:-run-all-segments-uploader:motion-guard-v1}"

for image in \
  "${ORCHESTRATOR_IMAGE}" \
  "${FAST_LIO_IMAGE}" \
  "${OFFLINE_ADAS_IMAGE}" \
  "${BEVFUSION_IMAGE}" \
  "${SEGMENTS_IMAGE}"; do
  docker image inspect "${image}" >/dev/null 2>&1 || \
    fail "shared image is missing: ${image}; contact the maintainer"
done

TEMPORARY_KEY=""
cleanup() {
  if [[ -n "${TEMPORARY_KEY}" && -f "${TEMPORARY_KEY}" && ! -L "${TEMPORARY_KEY}" ]]; then
    rm -f -- "${TEMPORARY_KEY}"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [[ -e "${KEY_FILE}" || -L "${KEY_FILE}" ]]; then
  [[ -f "${KEY_FILE}" && ! -L "${KEY_FILE}" ]] || \
    fail "API key must be a regular non-symbolic-link file: ${KEY_FILE}"
  [[ "$(stat -c '%u' -- "${KEY_FILE}")" == "${CURRENT_UID}" ]] || \
    fail "API key must be owned by ${CURRENT_USER}: ${KEY_FILE}"
  [[ -s "${KEY_FILE}" ]] || fail "API key file is empty: ${KEY_FILE}"
  chmod 600 -- "${KEY_FILE}"
  echo "Reusing ${KEY_FILE}"
else
  [[ -t 0 ]] || fail "API key is missing; rerun ./setup.sh in a terminal"
  api_key=""
  while [[ -z "${api_key}" ]]; do
    IFS= read -r -s -p "Segments.ai API key: " api_key || fail "could not read API key"
    echo
  done
  TEMPORARY_KEY=$(mktemp --tmpdir="${USER_HOME}" .segments_ai_api_key.XXXXXXXX)
  chmod 600 -- "${TEMPORARY_KEY}"
  printf '%s\n' "${api_key}" > "${TEMPORARY_KEY}"
  unset api_key
  mv -- "${TEMPORARY_KEY}" "${KEY_FILE}"
  TEMPORARY_KEY=""
fi

[[ "$(stat -c '%a' -- "${KEY_FILE}")" == 600 ]] || \
  fail "API key must have mode 600: ${KEY_FILE}"

echo "One-time setup complete. No Docker images were changed."
