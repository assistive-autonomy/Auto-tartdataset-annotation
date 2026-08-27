#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

# Runtime containers may use any host UID/GID. Give Python and the SDK a
# writable, container-private HOME without embedding a host account in image.
if [[ -z "${HOME:-}" || ! -d "${HOME}" || ! -w "${HOME}" ]]; then
  export HOME=/tmp/run-all-segments-home
  mkdir -p -- "${HOME}"
  chmod 0700 "${HOME}"
fi

set +u
# shellcheck disable=SC1091
source /opt/ros/jazzy/setup.bash
# shellcheck disable=SC1091
source /opt/segments_ws/install/setup.bash
set -u

exec /opt/segments-venv/bin/python \
  /opt/run_all/run_all_helper.py \
  "$@"
