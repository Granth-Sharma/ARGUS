#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="${ARGUS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export ARGUS_ROOT

source "${ARGUS_ROOT}/lib/common.sh"
source "${ARGUS_ROOT}/lib/json.sh"
source "${ARGUS_ROOT}/lib/config.sh"
source "${ARGUS_ROOT}/lib/db.sh"
source "${ARGUS_ROOT}/lib/state.sh"
source "${ARGUS_ROOT}/lib/normalize.sh"
source "${ARGUS_ROOT}/lib/correlate.sh"
source "${ARGUS_ROOT}/lib/replay.sh"
source "${ARGUS_ROOT}/lib/activity.sh"
source "${ARGUS_ROOT}/lib/exercises.sh"
source "${ARGUS_ROOT}/lib/files.sh"
source "${ARGUS_ROOT}/lib/actions.sh"
source "${ARGUS_ROOT}/lib/api.sh"

config_load "${ARGUS_ROOT}/config/argus.conf" >/dev/null
api_handle_request
