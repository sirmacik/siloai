#!/usr/bin/env bash
# AIDEV-NOTE: Shared utility functions for image preparation scripts (T002)

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ----------------------------------------------------------------------------- 
# Error trapping
# -----------------------------------------------------------------------------
function _catch_err() {
  local exit_code="$1"
  local line_no="$2"
  _log_error "Unhandled error (exit ${exit_code}) at line ${line_no}"
}
trap '_catch_err $? $LINENO' ERR

# ----------------------------------------------------------------------------- 
# Logging helpers
# -----------------------------------------------------------------------------
function _ts()           { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
function _log()          { echo "$(_ts) [INFO]  $*"  1>&2; }
function _log_warn()     { echo "$(_ts) [WARN]  $*"  1>&2; }
function _log_error()    { echo "$(_ts) [ERROR] $*"  1>&2; }

# ----------------------------------------------------------------------------- 
# retry <max_attempts> <cmd…>
# Retries a command with exponential back-off.
# -----------------------------------------------------------------------------
function retry() {
  local attempts="${1:-3}"
  shift
  local n=0
  until "$@"; do
    n=$((n+1))
    if [[ "${n}" -ge "${attempts}" ]]; then
      _log_error "Command failed after ${attempts} attempts: $*"
      return 1
    fi
    _log_warn "Retry ${n}/${attempts} failed – sleeping $((n*2))s"
    sleep $((n*2))
  done
}

export -f _log _log_warn _log_error retry