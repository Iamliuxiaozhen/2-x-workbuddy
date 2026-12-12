#!/usr/bin/env bash
# x-workbuddy -- run several WorkBuddy accounts side by side, in a browser.
#
# Each account gets its own container, its own data directory, and its own
# machine identity. That combination is what actually isolates the login
# sessions; a shared config directory alone does NOT work. See
# docs/PITFALLS.md #0 for the evidence.
#
# Usage:
#   ./workbuddy-web.sh                     # account "acct2"
#   ./workbuddy-web.sh acct2               # named account
#   ./workbuddy-web.sh acct2 --port 6081   # pin the web port
#   ./workbuddy-web.sh acct2 --stop        # stop it
#   ./workbuddy-web.sh acct2 --clip        # pull its clipboard to the host
#   ./workbuddy-web.sh --list              # show every account
set -euo pipefail

IMAGE="${XWB_IMAGE:-x-workbuddy:latest}"
BASE_DIR="${XWB_HOME:-${HOME}/.x-workbuddy}"
CONFIG_FILE="${BASE_DIR}/profiles.conf"
DEFAULT_PORT="${XWB_DEFAULT_PORT:-6080}"
WB_INSTALL_DIR="${WORKBUDDY_INSTALL_DIR:-/opt/WorkBuddy}"

mkdir -p "${BASE_DIR}"
touch "${CONFIG_FILE}" 2>/dev/null || true

log() { printf '[x-workbuddy] %s\n' "$*" >&2; }

die() { log "$*"; exit 1; }

# --- helpers ---------------------------------------------------------------
random_hex() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import uuid; print(uuid.uuid4().hex)'
  else
    od -An -tx1 -N16 /dev/urandom | tr -d ' \n'
  fi
}

random_password() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(12)))'
  else
    od -An -tx1 -N9 /dev/urandom | tr -d ' \n'
  fi
}

port_in_use() {
  local port="$1" listeners
  # Capture first, then match. Under `set -o pipefail`, `grep -q` closing the
  # pipe early can kill the upstream command with SIGPIPE and report failure
  # even when the pattern matched -- an intermittent bug that is very hard to
  # reproduce. Feeding grep from a variable avoids the pipeline entirely.
  listeners=$(ss -tln 2>/dev/null | awk '{print $4}') || return 1
  grep -q ":${port}$" <<< "${listeners}"
}

# --- subcommands -----------------------------------------------------------
if [[ "${1:-}" == "--list" ]]; then
  printf '%-16s %-8s %-8s %-22s %s\n' ACCOUNT WEB VNC CONTAINER STATUS
  while IFS='|' read -r name port vport; do
    [[ -z "${name}" ]] && continue
    status=$(docker inspect -f '{{.State.Status}}' "xwb-${name}" 2>/dev/null || echo absent)
    printf '%-16s %-8s %-8s %-22s %s\n' \
      "${name}" "${port}" "${vport}" "xwb-${name}" "${status}"
  done < "${CONFIG_FILE}"
  exit 0
fi

PROFILE="${1:-acct2}"
shift || true

PORT=""
STOP=0
CLIP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) PORT="${2:-}"; shift 2 ;;
    --stop) STOP=1; shift ;;
    --clip) CLIP=1; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done

CONTAINER="xwb-${PROFILE}"
PROFILE_DIR="${BASE_DIR}/${PROFILE}"

container_running() {
  local state
  # Same pipefail/SIGPIPE caveat as port_in_use above.
  state=$(docker inspect -f '{{.State.Running}}' "${CONTAINER}" 2>/dev/null) || return 1
  [[ "${state}" == "true" ]]
}

# --- clipboard -------------------------------------------------------------
# noVNC cannot write the host clipboard on its own: browsers block clipboard
# writes made without a user gesture. Reading the value out of the container is
# the dependable path.
if [[ "${CLIP}" -eq 1 ]]; then
  container_running || die "container ${CONTAINER} is not running"

  content=$(timeout 10 docker exec "${CONTAINER}" \
      bash -c 'DISPLAY=:99 timeout 5 xclip -selection clipboard -o 2>/dev/null' \
      2>/dev/null || true)
  [[ -z "${content}" ]] && die "clipboard in ${PROFILE} is empty"

  # Order matters. On Wayland, xclip speaks X11 and blocks forever waiting on
  # an X clipboard manager, so wl-copy must be tried first.
  copied=0
  if [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v wl-copy >/dev/null 2>&1; then
    timeout 3 wl-copy <<< "${content}" 2>/dev/null && copied=1
  fi
  if [[ "${copied}" -eq 0 ]] && command -v xclip >/dev/null 2>&1 && [[ -n "${DISPLAY:-}" ]]; then
    timeout 3 xclip -selection clipboard -loops 0 <<< "${content}" 2>/dev/null && copied=1
  fi
  if [[ "${copied}" -eq 0 ]] && command -v xsel >/dev/null 2>&1 && [[ -n "${DISPLAY:-}" ]]; then
    timeout 3 xsel --clipboard --input <<< "${content}" 2>/dev/null && copied=1
  fi

  if [[ "${copied}" -eq 1 ]]; then
    log "copied to host clipboard"
  else
    log "could not write host clipboard; printing instead"
  fi
  printf '%s\n' "${content}"
  exit 0
fi

# --- stop ------------------------------------------------------------------
if [[ "${STOP}" -eq 1 ]]; then
  docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
  log "stopped ${PROFILE}"
  exit 0
fi

# --- port allocation -------------------------------------------------------
# Reuse whatever the account was given before; otherwise take the first free
# port from DEFAULT_PORT upward.
if [[ -z "${PORT}" ]]; then
  PORT=$(awk -F'|' -v n="${PROFILE}" '$1==n {print $2}' "${CONFIG_FILE}")
fi
if [[ -z "${PORT}" ]]; then
  PORT="${DEFAULT_PORT}"
  while port_in_use "${PORT}" || grep -q "|${PORT}|" "${CONFIG_FILE}" 2>/dev/null; do
    PORT=$((PORT + 1))
  done
fi
VNC_PORT=$((5900 + PORT - DEFAULT_PORT))

# Persist the mapping. awk rather than sed: account names may contain
# characters that are special in a regex.
if ! grep -q "^${PROFILE}|" "${CONFIG_FILE}" 2>/dev/null; then
  printf '%s|%s|%s\n' "${PROFILE}" "${PORT}" "${VNC_PORT}" >> "${CONFIG_FILE}"
else
  tmp_file="${CONFIG_FILE}.tmp.$$"
  awk -F'|' -v OFS='|' -v n="${PROFILE}" -v p="${PORT}" -v v="${VNC_PORT}" \
    '$1==n { $1=n; $2=p; $3=v } { print }' "${CONFIG_FILE}" > "${tmp_file}"
  mv -f "${tmp_file}" "${CONFIG_FILE}"
fi

# --- per-account state -----------------------------------------------------
mkdir -p "${PROFILE_DIR}/data"

# A stable, unique machine-id per account:
#   stable -> the session stays decryptable across restarts
#   unique -> accounts, and the host, cannot decrypt each other's keys
MID_FILE="${PROFILE_DIR}/machine-id"
if [[ ! -s "${MID_FILE}" ]]; then
  # Write via a temp file: a failed redirect leaves a missing or empty file,
  # and Docker reports that much later as a confusing "not a directory" mount
  # error. Fail here instead, where the cause is obvious.
  tmp_mid="${MID_FILE}.tmp.$$"
  random_hex > "${tmp_mid}" || die "could not write ${tmp_mid}"
  chmod 644 "${tmp_mid}"
  mv -f "${tmp_mid}" "${MID_FILE}" || die "could not create ${MID_FILE}"
fi
[[ -s "${MID_FILE}" ]] || die "${MID_FILE} is empty; delete it and retry"

PASS_FILE="${PROFILE_DIR}/.webpass"
if [[ -n "${VNC_PASSWORD:-}" ]]; then
  printf '%s' "${VNC_PASSWORD}" > "${PASS_FILE}"
elif [[ ! -s "${PASS_FILE}" ]]; then
  random_password > "${PASS_FILE}"
fi
chmod 600 "${PASS_FILE}"
PASSWORD="$(cat "${PASS_FILE}")"

# --- launch ----------------------------------------------------------------
[[ -d "${WB_INSTALL_DIR}" ]] || die "WorkBuddy not found at ${WB_INSTALL_DIR} (set WORKBUDDY_INSTALL_DIR)"

docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true

log "starting ${PROFILE} on web port ${PORT}"
docker run -d --init \
  --name "${CONTAINER}" \
  -p "0.0.0.0:${PORT}:6080" \
  --ipc=host \
  --security-opt seccomp=unconfined \
  -v "${WB_INSTALL_DIR}:/opt/WorkBuddy:ro" \
  -v "${PROFILE_DIR}/data:/home/ubuntu/.workbuddy:rw" \
  -v "${MID_FILE}:/var/lib/dbus/machine-id:ro" \
  -e "WORKBUDDY_CONFIG_DIR=/home/ubuntu/.workbuddy" \
  -e "VNC_PASSWORD=${PASSWORD}" \
  -e "SCREEN_WIDTH=${SCREEN_WIDTH:-1440}" \
  -e "SCREEN_HEIGHT=${SCREEN_HEIGHT:-900}" \
  "${IMAGE}" >/dev/null || die "docker run failed"

log "waiting for the web UI..."
ready=0
for _ in $(seq 1 60); do
  code=$(curl -s -o /dev/null -w '%{http_code}' \
         "http://127.0.0.1:${PORT}/vnc.html" 2>/dev/null || echo 000)
  if [[ "${code}" == "200" ]]; then ready=1; break; fi
  sleep 1
done
[[ "${ready}" -eq 1 ]] || log "warning: web UI did not respond within 60s (docker logs ${CONTAINER})"

HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
cat <<EOF

  ${PROFILE} is up

    local        http://127.0.0.1:${PORT}/vnc.html
    network      http://${HOST_IP:-<host-ip>}:${PORT}/vnc.html
    password     ${PASSWORD}

    clipboard    ./workbuddy-web.sh ${PROFILE} --clip
    stop         ./workbuddy-web.sh ${PROFILE} --stop
    all accounts ./workbuddy-web.sh --list

EOF
