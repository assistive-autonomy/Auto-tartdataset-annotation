#!/usr/bin/env bash
set -Eeuo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options]

One-time setup for the current user. With no options, values are prompted.

  --organization NAME   Segments.ai organization
  --dataset NAME        Dataset name; _pre-labelled is added automatically
  --output-root PATH    Output directory below /mnt/data
  --no-edit             Do not open bags_lists.txt after setup
  -h, --help            Show this help
EOF
}

ORGANIZATION=""
DATASET_NAME=""
OUTPUT_INPUT=""
EDIT_BAGS=true
while (( $# > 0 )); do
  case "$1" in
    --organization)
      (( $# >= 2 )) || fail "--organization requires a value"
      ORGANIZATION=$2
      shift
      ;;
    --dataset)
      (( $# >= 2 )) || fail "--dataset requires a value"
      DATASET_NAME=$2
      shift
      ;;
    --output-root)
      (( $# >= 2 )) || fail "--output-root requires a value"
      OUTPUT_INPUT=$2
      shift
      ;;
    --no-edit)
      EDIT_BAGS=false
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
readonly DATA_ROOT=/mnt/data
readonly ORCHESTRATOR_IMAGE="${RUN_ALL_ORCHESTRATOR_IMAGE:-run-all-orchestrator:local}"
readonly CURRENT_USER=$(id -un)
readonly CURRENT_UID=$(id -u)
readonly CURRENT_GID=$(id -g)
readonly USER_HOME="${HOME:-}"
readonly KEY_FILE="${USER_HOME}/segments_ai_api_key"
readonly DEFAULT_OUTPUT_ROOT="${DATA_ROOT}/run_all_outputs/${CURRENT_USER}"

for command_name in cat chmod dirname docker id mkdir mktemp mv python3 realpath rm stat; do
  command -v "${command_name}" >/dev/null 2>&1 || \
    fail "required command is unavailable: ${command_name}"
done

[[ -n "${USER_HOME}" && "${USER_HOME}" == /* && -d "${USER_HOME}" ]] || \
  fail "HOME must identify an existing absolute directory"
[[ -d "${DATA_ROOT}" && ! -L "${DATA_ROOT}" ]] || \
  fail "required data root is unavailable or is a symbolic link: ${DATA_ROOT}"
[[ "$(realpath -e -- "${DATA_ROOT}")" == "${DATA_ROOT}" ]] || \
  fail "${DATA_ROOT} must resolve to itself"

for file in "${BAGS_LIST}" "${SEGMENTS_CONFIG}"; do
  [[ -f "${file}" && -r "${file}" && -w "${file}" && ! -L "${file}" ]] || \
    fail "configuration must be a writable regular file: ${file}"
done

if ! docker info >/dev/null 2>&1; then
  cat >&2 <<EOF
ERROR: the current login cannot access Docker.
Ask an administrator to run:
  sudo usermod -aG docker "${CURRENT_USER}"
Then log out, log back in, and rerun ./setup.sh.
EOF
  exit 1
fi

docker image inspect "${ORCHESTRATOR_IMAGE}" >/dev/null 2>&1 || \
  fail "shared image is missing: ${ORCHESTRATOR_IMAGE}; contact the maintainer"

declare -a EDITOR_COMMAND=()
if [[ "${EDIT_BAGS}" == true ]]; then
  [[ -t 0 && -t 1 ]] || fail "interactive setup requires a terminal; use --no-edit"
  editor_value=${VISUAL:-${EDITOR:-}}
  if [[ -z "${editor_value}" ]]; then
    if command -v nano >/dev/null 2>&1; then
      editor_value=nano
    elif command -v vi >/dev/null 2>&1; then
      editor_value=vi
    else
      fail "no text editor is available; set EDITOR or use --no-edit"
    fi
  fi
  read -r -a EDITOR_COMMAND <<< "${editor_value}"
  (( ${#EDITOR_COMMAND[@]} > 0 )) || fail "EDITOR is empty"
  command -v "${EDITOR_COMMAND[0]}" >/dev/null 2>&1 || \
    fail "configured editor is unavailable: ${EDITOR_COMMAND[0]}"
fi

trim() {
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  printf '%s' "${value}"
}

prompt_required() {
  local label=$1
  local value=""
  [[ -t 0 ]] || fail "${label} is required; pass it as a command-line option"
  while [[ -z "${value}" ]]; do
    IFS= read -r -p "${label}: " value || fail "could not read ${label}"
    value=$(trim "${value}")
  done
  printf '%s' "${value}"
}

ORGANIZATION=$(trim "${ORGANIZATION}")
DATASET_NAME=$(trim "${DATASET_NAME}")
if [[ -z "${ORGANIZATION}" ]]; then
  ORGANIZATION=$(prompt_required "Segments.ai organization")
fi
if [[ -z "${DATASET_NAME}" ]]; then
  DATASET_NAME=$(prompt_required "Segments.ai dataset name")
fi

for value_name in ORGANIZATION DATASET_NAME; do
  value=${!value_name}
  [[ "${value}" != *'/'* && "${value}" != *$'\n'* && "${value}" != *$'\r'* ]] || \
    fail "${value_name} cannot contain '/', CR, or LF"
done
[[ "${ORGANIZATION}" != YOUR_* ]] || fail "replace the organization placeholder"
[[ "${DATASET_NAME}" != YOUR_* ]] || fail "replace the dataset placeholder"
while [[ "${DATASET_NAME}" == *"_pre-labelled" ]]; do
  DATASET_NAME=${DATASET_NAME%_pre-labelled}
done
[[ -n "${DATASET_NAME}" ]] || fail "dataset needs a name before _pre-labelled"

OUTPUT_INPUT=$(trim "${OUTPUT_INPUT}")
if [[ -z "${OUTPUT_INPUT}" ]]; then
  if [[ -t 0 ]]; then
    IFS= read -r -p "Output root [${DEFAULT_OUTPUT_ROOT}]: " OUTPUT_INPUT || \
      fail "could not read output root"
  fi
  OUTPUT_INPUT=$(trim "${OUTPUT_INPUT}")
  OUTPUT_INPUT=${OUTPUT_INPUT:-${DEFAULT_OUTPUT_ROOT}}
fi
[[ "${OUTPUT_INPUT}" == /* ]] || fail "output root must be absolute"
[[ "${OUTPUT_INPUT}" != *:* && "${OUTPUT_INPUT}" != *,* && \
   "${OUTPUT_INPUT}" != *$'\n'* && "${OUTPUT_INPUT}" != *$'\r'* ]] || \
  fail "output root contains an unsupported character"
[[ ! -L "${OUTPUT_INPUT}" ]] || fail "output root must not be a symbolic link"
OUTPUT_ROOT=$(realpath -m -- "${OUTPUT_INPUT}")
readonly OUTPUT_ROOT
[[ "${OUTPUT_ROOT}" == "${DATA_ROOT}/"* ]] || \
  fail "output root must be strictly below ${DATA_ROOT}: ${OUTPUT_ROOT}"

created_output=false
if [[ -e "${OUTPUT_ROOT}" || -L "${OUTPUT_ROOT}" ]]; then
  [[ -d "${OUTPUT_ROOT}" && ! -L "${OUTPUT_ROOT}" ]] || \
    fail "output root is not a regular directory: ${OUTPUT_ROOT}"
else
  if mkdir -p -m 0700 -- "${OUTPUT_ROOT}" 2>/dev/null; then
    created_output=true
  else
    echo "Creating the user-owned output directory through the shared Docker daemon."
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
      -d -o "${CURRENT_UID}" -g "${CURRENT_GID}" -m 0700 -- "${OUTPUT_ROOT}"
    created_output=true
  fi
fi

[[ -d "${OUTPUT_ROOT}" && ! -L "${OUTPUT_ROOT}" && -w "${OUTPUT_ROOT}" ]] || \
  fail "output root is not writable by ${CURRENT_USER}: ${OUTPUT_ROOT}"
if [[ "${created_output}" == true ]]; then
  [[ "$(stat -c '%u' -- "${OUTPUT_ROOT}")" == "${CURRENT_UID}" ]] || \
    fail "new output root is not owned by ${CURRENT_USER}: ${OUTPUT_ROOT}"
fi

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
  echo "Reusing existing API key: ${KEY_FILE}"
else
  [[ -t 0 ]] || fail "API key is missing; rerun interactively"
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

python3 - "${BAGS_LIST}" "${SEGMENTS_CONFIG}" "${OUTPUT_ROOT}" \
  "${ORGANIZATION}" "${DATASET_NAME}" <<'PY'
from __future__ import annotations

import json
import os
import re
import stat
import sys
import tempfile
from pathlib import Path


bags_path = Path(sys.argv[1])
segments_path = Path(sys.argv[2])
output_root, organization, dataset = sys.argv[3:]


def ending(line: str) -> str:
    if line.endswith("\r\n"):
        return "\r\n"
    if line.endswith("\n"):
        return "\n"
    return ""


bags_text = bags_path.read_text(encoding="utf-8")
output_pattern = re.compile(r"(?m)^[ \t]*output_root[ \t]*:[^\r\n]*$")
if len(output_pattern.findall(bags_text)) != 1:
    raise RuntimeError("bags_lists.txt must contain exactly one output_root")
bags_text = output_pattern.sub(
    f"output_root: {json.dumps(output_root, ensure_ascii=False)}", bags_text
)

segments_lines = segments_path.read_text(encoding="utf-8").splitlines(keepends=True)
section_starts = [
    index
    for index, line in enumerate(segments_lines)
    if re.match(r"^segments_ai[ \t]*:[ \t]*(?:#.*)?(?:\r?\n)?$", line)
]
if len(section_starts) != 1:
    raise RuntimeError("segments_upload.yaml must contain exactly one segments_ai section")
start = section_starts[0] + 1
stop = len(segments_lines)
for index in range(start, len(segments_lines)):
    line = segments_lines[index]
    if line.strip() and not line[0].isspace() and not line.lstrip().startswith("#"):
        stop = index
        break

targets = {"organization": organization, "dataset": dataset}
found: dict[str, list[int]] = {name: [] for name in targets}
for index in range(start, stop):
    match = re.match(r"^([ \t]+)(organization|dataset)[ \t]*:", segments_lines[index])
    if match:
        found[match.group(2)].append(index)
for name, indices in found.items():
    if len(indices) != 1:
        raise RuntimeError(
            f"segments_ai.{name} must appear exactly once in segments_upload.yaml"
        )
    index = indices[0]
    indentation = re.match(r"^([ \t]+)", segments_lines[index]).group(1)
    segments_lines[index] = (
        f"{indentation}{name}: {json.dumps(targets[name], ensure_ascii=False)}"
        f"{ending(segments_lines[index])}"
    )
segments_text = "".join(segments_lines)


def stage(path: Path, content: str) -> Path:
    if path.is_symlink():
        raise RuntimeError(f"refusing to replace symbolic link: {path}")
    mode = stat.S_IMODE(path.stat().st_mode)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.setup-", dir=path.parent
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, mode)
        return temporary
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise


staged: list[tuple[Path, Path]] = []
try:
    staged.append((stage(bags_path, bags_text), bags_path))
    staged.append((stage(segments_path, segments_text), segments_path))
    for temporary, destination in staged:
        os.replace(temporary, destination)
finally:
    for temporary, _ in staged:
        temporary.unlink(missing_ok=True)
PY

echo
echo "Setup complete."
echo "Output root: ${OUTPUT_ROOT}"
echo "API key:    ${KEY_FILE} (mode 600)"
echo "Dataset:    ${ORGANIZATION}/${DATASET_NAME}_pre-labelled"
echo
if [[ "${EDIT_BAGS}" == true ]]; then
  echo "Replace the example MCAP lines, save the file, and close the editor."
  "${EDITOR_COMMAND[@]}" "${BAGS_LIST}"
fi
echo "Next run:"
echo "  ./run_all.sh --check"
