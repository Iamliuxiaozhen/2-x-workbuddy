#!/usr/bin/env bash
# Container entrypoint: brings up the display stack, then WorkBuddy.
#
# Order matters and is not arbitrary:
#   Xvfb   -> nothing can render without a display
#   openbox-> window manager, so windows get frames and can be moved
#   autocutsel -> holds the X selections so clipboard contents survive
#   x11vnc -> exports the display over VNC
#   websockify/noVNC -> turns that into a web page
#   WorkBuddy -> the actual payload
set -uo pipefail

SCREEN_W="${SCREEN_WIDTH:-1440}"
SCREEN_H="${SCREEN_HEIGHT:-900}"
SCREEN_D="${SCREEN_DEPTH:-24}"
DISPLAY_NUM="${DISPLAY_NUM:-99}"
VNC_PORT="${VNC_PORT:-5900}"
WEB_PORT="${WEB_PORT:-6080}"
VNC_PASS="${VNC_PASSWORD:-}"

export DISPLAY=":${DISPLAY_NUM}"

log() { echo "[wbstart] $*"; }

# ---------------------------------------------------------------------------
# Privilege drop.
#
# The container starts as root, then drops to uid 1000 before launching any
# GUI process. Two reasons:
#   * Electron misbehaves when run as root.
#   * The bind-mounted data directory belongs to the host user.
#
# Two subtleties, both learned the hard way (docs/PITFALLS.md #3 and #4):
#   * HOME must be switched together with the user id. runuser alone leaves
#     HOME=/root, and WorkBuddy then tries to mkdir /root/WorkBuddy/Claw and
#     dies with EACCES.
#   * Some hardened environments refuse to exec shell scripts from
#     /usr/local/bin for a non-root user. Copying the script to /tmp and
#     running it explicitly through bash sidesteps that.
# ---------------------------------------------------------------------------
RUN_AS_UID="${RUN_AS_UID:-1000}"
if [[ "$(id -u)" -eq 0 ]]; then
  chmod 1777 /tmp 2>/dev/null || true
  cp -f "$0" /tmp/.wbstart.sh 2>/dev/null && chmod 755 /tmp/.wbstart.sh

  mkdir -p /home/ubuntu/.workbuddy /home/ubuntu/WorkBuddy
  chown -R "${RUN_AS_UID}:${RUN_AS_UID}" \
        /home/ubuntu/.workbuddy /home/ubuntu/WorkBuddy 2>/dev/null || true

  exec /usr/sbin/runuser -u "$(id -nu "${RUN_AS_UID}")" -- \
       /usr/bin/env HOME=/home/ubuntu USER=ubuntu LOGNAME=ubuntu \
       XDG_RUNTIME_DIR=/tmp/runtime-ubuntu \
       WORKBUDDY_CONFIG_DIR=/home/ubuntu/.workbuddy \
       /bin/bash /tmp/.wbstart.sh "$@"
fi

cleanup() {
  log "shutting down"
  pkill -TERM -f workbuddy  2>/dev/null
  pkill -TERM x11vnc        2>/dev/null
  pkill -TERM autocutsel    2>/dev/null
  pkill -TERM openbox       2>/dev/null
  pkill -TERM Xvfb          2>/dev/null
  sleep 1
  pkill -KILL -f workbuddy  2>/dev/null
  pkill -KILL x11vnc        2>/dev/null
  pkill -KILL autocutsel    2>/dev/null
  pkill -KILL Xvfb          2>/dev/null
  exit 0
}
trap cleanup TERM INT

# --- 1. Virtual display ----------------------------------------------------
# -ac              disable X access control (the container is the boundary)
# -nolisten tcp    never expose the X socket over the network
# -noreset         keep the server alive if the last client disconnects
log "starting Xvfb ${SCREEN_W}x${SCREEN_H}x${SCREEN_D} on ${DISPLAY}"
Xvfb "${DISPLAY}" -screen 0 "${SCREEN_W}x${SCREEN_H}x${SCREEN_D}" \
     -ac -nolisten tcp -noreset > /tmp/xvfb.log 2>&1 &

for _ in $(seq 1 50); do
  [[ -S "/tmp/.X11-unix/X${DISPLAY_NUM}" ]] && break
  sleep 0.2
done
if [[ ! -S "/tmp/.X11-unix/X${DISPLAY_NUM}" ]]; then
  log "ERROR: Xvfb failed to start"
  cat /tmp/xvfb.log
  exit 1
fi
log "Xvfb ready"

# --- 2. Window manager -----------------------------------------------------
# Without a WM, windows have no decoration and cannot be moved or resized.
log "starting openbox"
openbox > /tmp/openbox.log 2>&1 &

# --- 3. Clipboard bridge ---------------------------------------------------
# X11 has two independent selections: CLIPBOARD (explicit copy) and PRIMARY
# (select-to-copy). Neither retains content on its own -- an owning process
# must stay alive. autocutsel holds both and mirrors them, which is what makes
# copy/paste survive between the browser and WorkBuddy.
log "starting autocutsel (clipboard bridge)"
autocutsel -selection CLIPBOARD -fork > /tmp/autocutsel-cb.log  2>&1
autocutsel -selection PRIMARY   -fork > /tmp/autocutsel-pri.log 2>&1

# --- 4. VNC server ---------------------------------------------------------
# Password auth happens at the VNC protocol layer (-rfbauth), not at the HTTP
# layer. This is deliberate: a client without the password cannot reach the
# framebuffer at all. See docs/PITFALLS.md #7.
VNC_AUTH_ARGS=(-nopw)
if [[ -n "${VNC_PASS}" ]]; then
  mkdir -p /home/ubuntu/.vnc
  x11vnc -storepasswd "${VNC_PASS}" /home/ubuntu/.vnc/passwd >/dev/null 2>&1
  VNC_AUTH_ARGS=(-rfbauth /home/ubuntu/.vnc/passwd)
  log "VNC password enabled"
fi

log "starting x11vnc on port ${VNC_PORT}"
x11vnc -display "${DISPLAY}" -rfbport "${VNC_PORT}" -forever -shared \
       -noxdamage -repeat -wait 50 -defer 20 "${VNC_AUTH_ARGS[@]}" \
       > /tmp/x11vnc.log 2>&1 &

for _ in $(seq 1 50); do
  (echo > /dev/tcp/127.0.0.1/"${VNC_PORT}") 2>/dev/null && break
  sleep 0.2
done
log "x11vnc ready"

# --- 5. noVNC web frontend -------------------------------------------------
log "starting noVNC on 0.0.0.0:${WEB_PORT}"
websockify --web /usr/share/novnc \
           "0.0.0.0:${WEB_PORT}" "127.0.0.1:${VNC_PORT}" \
           > /tmp/websockify.log 2>&1 &

# Best-effort clipboard hand-off.
#
# noVNC only ever writes received clipboard text into its sidebar textarea; it
# does not touch the real system clipboard, because browsers forbid that
# without a user gesture. This shim mirrors that textarea into
# navigator.clipboard whenever a gesture has already unlocked it. It is an
# improvement, not a guarantee -- scripts/workbuddy-web.sh --clip is the
# reliable path (docs/PITFALLS.md #6).
if [[ -w /usr/share/novnc ]]; then
  cat > /usr/share/novnc/clip-sync.js <<'JSEOF'
(function () {
  var last = "";
  function tryWrite(text) {
    if (!text || text === last) return;
    last = text;
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).catch(function () {});
    }
  }
  document.addEventListener("DOMContentLoaded", function () {
    var box = document.getElementById("noVNC_clipboard_text");
    if (!box) return;
    var sync = function () { tryWrite(box.value); };
    box.addEventListener("input", sync);
    box.addEventListener("change", sync);
    // Assignments by noVNC do not always fire input events.
    setInterval(function () {
      if (box.value && box.value !== last) tryWrite(box.value);
    }, 1500);
  });
})();
JSEOF
  if ! grep -q "clip-sync.js" /usr/share/novnc/vnc.html 2>/dev/null; then
    sed -i 's#</body>#<script src="clip-sync.js"></script></body>#' \
        /usr/share/novnc/vnc.html 2>/dev/null || true
  fi
fi

sleep 1
log "noVNC ready -> http://<host>:${WEB_PORT}/vnc.html"

# --- 6. WorkBuddy ----------------------------------------------------------
# Software rendering is mandatory here. There is no GPU in the container, and
# Chromium's GPU process retries, fails, and tears down the compositor, which
# leaves a real window with a black surface. See docs/PITFALLS.md #2.
log "starting WorkBuddy"
export LIBGL_ALWAYS_SOFTWARE=1
export GALLIUM_DRIVER=llvmpipe

GPU_ARGS=(--disable-gpu --disable-gpu-compositing)
if [[ "${ELECTRON_USE_SWIFTSHADER:-1}" == "1" ]]; then
  GPU_ARGS=(--use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader
            --disable-gpu-sandbox)
fi

/opt/WorkBuddy/workbuddy --no-sandbox --ozone-platform=x11 \
    "${GPU_ARGS[@]}" "${ENV_EXTRA_ARGS:-}" \
    > /tmp/workbuddy.log 2>&1 &

WB_PID=$!
log "WorkBuddy pid=${WB_PID}"

# Keep the container alive exactly as long as the app is.
wait "${WB_PID}"
log "WorkBuddy exited, stopping container"
cleanup
