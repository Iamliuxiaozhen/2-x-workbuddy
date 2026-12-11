# Pitfalls

Everything here was hit for real while building this. Each entry states the
symptom first, because that is what you will actually observe, then the cause
and the fix.

---

## 0. Pointing two instances at different config directories does not work

**Symptom.** You launch a second copy with `WORKBUDDY_CONFIG_DIR=$HOME/.wb2`.
It starts, it shows a fresh-looking window, and it is logged in as the *first*
account. Signing out of the second one also signs out the first. The two data
directories are genuinely separate, yet the login is shared.

**Why.** WorkBuddy stores login credentials in a keyblob, and that keyblob is
wrapped by a "protector" that is derived from machine identity, not from the
config path. The evidence, gathered by diffing two independently created
profiles:

```
account1 account-snapshot.json   uid 0e548c4e-...   oneid 1493125167956623526
account2 account-snapshot.json   uid 0e548c4e-...   oneid 1493125167956623526
                                 ^ identical
```

The two `keyblob` files had different `keyId` values but the *same*
`protectorKeyId` (`9127dea1b44020a7`), and the second instance's startup log
showed `hasSession=false hasAccessToken=false` followed a few seconds later by
credentials arriving over the internal daemon:

```
[AuthenticationManager] AuthDoInitProbe stage=fastPathBeforeEmit uid=<none> hasAccessToken=false
[CredentialBootstrap] daemon delivery ... delivery-acknowledged
```

So the second process had nothing of its own locally and was handed the first
account's credentials.

**What does not fix it.** Changing `WORKBUDDY_CONFIG_DIR`, `HOME`,
`WORKBUDDY_USER_DATA_DIR`, or passing `--user-data-dir`. All of them leave the
process on the same machine identity, and therefore on the same protector.

**What does fix it.** Run each account in its own container with its own
`machine-id`. Verified with three concurrent instances:

```
host / account1   keyId=614ff470fb8822c9
container A       keyId=074e81b388645221
container B       keyId=0d3cd01d378205b7
```

Each container generated its own random master key, and none of them had an
`account-snapshot.json`, meaning none inherited the host login.

**A note on `protectorKeyId`.** It stays `9127dea1b44020a7` inside containers
too. That is expected and not a failure: it identifies a compiled-in static
key that decides *how* to wrap, not *which* session is being protected. The
thing that actually separates accounts is the per-container master key.

---

## 1. The app runs, logs look perfect, no window appears

**Symptom.** The process is alive and the log is full of healthy output --
network setup, telemetry, update checks, renderer bridge registration. There is
simply no window. Nothing reports an error at the application level.

**Why.** The image was missing `libEGL.so.1`. Chromium's GPU stack fails to
initialise and the window is never created. The only hint is buried in stderr:

```
Display.cpp:1079 (initialize): ANGLE Display::initialize error 12289:
  Could not dlopen native EGL: libEGL.so.1: cannot open shared object file
eglInitialize OpenGL failed with error EGL_NOT_INITIALIZED
GLDisplayEGL::Initialize failed
```

**Fix.** Install the full graphics stack, not just `libgbm1`:

```
libegl1 libgles2 libgl1 libglx-mesa0 libegl-mesa0 libvulkan1 mesa-vulkan-drivers
```

**How to tell a window exists.** Do not trust the log. Check for a window on
the display, or read back the saved geometry:

```bash
docker exec xwb-acct2 bash -c 'DISPLAY=:99 xdotool search --onlyvisible --name . | wc -l'
cat ~/.x-workbuddy/acct2/data/app/window-state.json
```

A `bounds` object with a real width and height means the window was created.

---

## 2. Window exists but the screen is solid black

**Symptom.** A window of the right size is present on the virtual display, but
a screenshot of it is entirely black.

**Why.** With no GPU, Chromium's GPU process starts, fails, and exits:

```
drmGetDevices2() has not found any devices
Exiting GPU process due to errors during initialization
```

After the GPU process dies the compositor has nothing to draw with.
`LIBGL_ALWAYS_SOFTWARE=1` alone is not enough, because it affects GL but not
Chromium's choice of GPU process.

**Fix.** Force Software rendering through ANGLE:

```
--use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader --disable-gpu-sandbox
```

**Reading screenshots correctly.** A black-looking preview does not prove the
frame is black. Verify by inspecting the actual pixel content:

```bash
docker exec xwb-acct2 bash -c 'DISPLAY=:99 import -window root /tmp/s.png'
docker cp xwb-acct2:/tmp/s.png ./s.png
```

A histogram is a faster check than looking at the image:

```bash
convert s.png -format %c -depth 8 histogram:info:- | sort -rn | head
```

This is worth doing before chasing a rendering bug that is not there -- a
thumbnail of a dark-themed UI can read as "black" when the frame is fine.

---

## 3. `EACCES: permission denied, mkdir '/root/WorkBuddy/Claw'`

**Symptom.** WorkBuddy starts and then the daemon dies with:

```
[DaemonAppServer] Fatal error: All Claw workspace paths failed.
  Failed to create Claw workspace directory "/root/WorkBuddy/Claw"
  (EACCES: permission denied)
```

**Why.** The container drops from root to uid 1000 with `runuser`, but only the
uid changed. `HOME` was still `/root`, so WorkBuddy derived its workspace path
from `/root` and could not create anything there.

**Fix.** Switch `HOME` in the same step as the user:

```bash
exec /usr/sbin/runuser -u "$(id -nu 1000)" -- \
     /usr/bin/env HOME=/home/ubuntu USER=ubuntu LOGNAME=ubuntu ... /bin/bash /tmp/.wbstart.sh
```

Changing the uid without changing `HOME` produces this error every time.

---

## 4. Non-root exec of a shell script fails with a security violation

**Symptom.** Starting the container as a non-root user fails immediately with:

```
Security violation: Requested utility `entrypoint` does not match executable name:
  /usr/lib/cargo/bin/coreutils/env
```

Renaming the script produces the same message with the new name, so it looks
like the filename is checked.

**Why.** Two separate constraints stack up here. Under this environment's
policy, a non-root user cannot exec scripts out of `/usr/local/bin` at all.
The `Security violation` message is how that surfaces.

**Fix.** Start the container as root and drop privileges inside the
entrypoint, after copying the script somewhere the target user can read:

```bash
cp -f "$0" /tmp/.wbstart.sh && chmod 755 /tmp/.wbstart.sh
exec /usr/sbin/runuser -u ... /bin/bash /tmp/.wbstart.sh
```

Running the copy with an explicit `bash` matters too -- relying on the
shebang and exec bit is what failed in the first place.

---

## 5. Login never completes; the page sits on "Sign In"

**Symptom.** The login screen shows a spinner and the three buttons
"Copy Login Link", "Retry Sign In". Clicking Sign In does nothing visible.

**Why.** WorkBuddy uses an external-browser SSO flow. Clicking Sign In calls
`shell.openExternal`, which shells out to `xdg-open`, which tries every browser
it knows about. In a container there are none:

```
xdg-open: x-www-browser: not found
xdg-open: firefox: not found
xdg-open: chromium: not found
... 17 candidates, all missing
xdg-open: no method available for opening 'https://www.workbuddy.cn/login?...'
```

This is expected. The flow is designed to hand the URL to a browser on your
machine, and in this design that browser is on the host.

**Fix.** Use the link, do not fight it:

1. In the WorkBuddy window, click **Copy Login Link**.
2. On the host, run `./workbuddy-web.sh acct2 --clip`.
3. Paste into any host browser and finish signing in.

Confirm the login landed inside the container:

```bash
cat ~/.x-workbuddy/acct2/data/storage/skeleton/account-snapshot.json
```

A `uid` field means it worked.

If you would rather not leave it to manual copy/paste, install a real browser
inside the image and open the login URL with it -- the callback then returns to
the same container. That is heavier (a few hundred MB) and was not the approach
taken here, but nothing in the design prevents it.

---

## 6. Clipboard: copying inside the app never reaches the host

This one has two independent causes and it is easy to fix one and assume the
other is broken too.

**(a) Nothing holds the X selection.** X11 clipboard content is owned by a live
process. With no clipboard manager, text written by the app disappears as soon
as the writing process exits, and `x11vnc` never sees a stable value. The
container had neither `xclip` nor `autocutsel`, so this was always the case.

Fix: install both and run one `autocutsel` per selection:

```bash
autocutsel -selection CLIPBOARD -fork
autocutsel -selection PRIMARY   -fork
```

With that in place, a value written in the container is readable back:

```bash
docker exec xwb-acct2 bash -c 'DISPLAY=:99 printf test | xclip -selection clipboard'
docker exec xwb-acct2 bash -c 'DISPLAY=:99 xclip -selection clipboard -o'
```

**(b) noVNC will not write the host clipboard.** Even when the value is sitting
in the container's clipboard, noVNC only copies it into its own sidebar
textarea:

```js
clipboardReceive(e) {
    document.getElementById('noVNC_clipboard_text').value = e.detail.text;
}
```

There is no `navigator.clipboard.writeText` there, because browsers block
clipboard writes that happen without a user gesture. This is not a bug to fix;
it is a platform rule.

Fix: pull the value out of the container directly.

```bash
./workbuddy-web.sh acct2 --clip
```

Manual fallback: open the noVNC clipboard panel in the left sidebar, the text
is in the box, select and copy it.

---

## 7. Wayland host: `xclip` hangs instead of copying

**Symptom.** `--clip` prints nothing and the command never returns. It looks
like the script is stuck, or like the container side hung.

**Why.** The host session is Wayland. `xclip` speaks X11 and blocks waiting for
an X clipboard manager that will never answer. There is no error and no
timeout by default.

**Fix.** Prefer `wl-copy` when `WAYLAND_DISPLAY` is set, fall back to `xclip`,
then `xsel`, and put a timeout on every attempt so a wrong choice degrades
instead of hanging:

```bash
[[ -n "${WAYLAND_DISPLAY:-}" ]] && timeout 3 wl-copy <<< "$content"
```

---

## 8. VNC password protects the framebuffer, not the web page

**Symptom.** You add an HTTP auth option to websockify expecting the page to
require a password, and a request without credentials still returns `200`.

**Why.** `--auth-plugin=BasicHTTPAuth` did not take effect in the version
shipped by the distribution; requests were served regardless. Even when it does
work it only guards the HTML shell, not the framebuffer, and the shell alone
contains nothing worth hiding.

**Fix.** Authenticate at the VNC protocol layer with `x11vnc -rfbauth`. A client
without the password cannot complete the handshake at all. Verified by reading
the security types from a raw socket:

```
RFB 003.008
security types: [2]      # 2 = password required, 1 = none
```

The trade-off is that the password prompt appears after the page loads, which
is a slightly worse experience than an HTTP auth dialog but is the version that
actually gates the pixels.

---

## 9. Port mapping edits with `sed` fail on account names

**Symptom.**

```
sed: -e expression #1, char 13: unknown option to `s'
```

**Why.** The rewrite used `|` as the sed delimiter while also using `|` in the
replacement text, unescaped. It only triggers on the branch that updates an
existing account, so the first run looks fine and the second one breaks.

**Fix.** Do not build a regex out of user input. Rewrite the file with `awk`
field-wise into a temp file and move it into place:

```bash
awk -F'|' -v OFS='|' -v n="$PROFILE" -v p="$PORT" -v v="$VNC_PORT" \
  '$1==n { $1=n; $2=p; $3=v } { print }' "$CONFIG_FILE" > "$tmp"
mv -f "$tmp" "$CONFIG_FILE"
```

The temp file also means a failure midway cannot leave the config truncated.

---

## 10. Container naming and shared machine-id across identical containers

**Symptom.** Two containers started from the same image report the same
`/var/lib/dbus/machine-id`, so whatever is derived from it is shared.

**Why.** Docker reuses the image's own machine-id value; it is not regenerated
per container the way one might assume.

**Fix.** Do not rely on it. Generate one identity file per account on the host
and bind-mount it read-only:

```bash
-v "$PROFILE_DIR/machine-id:/var/lib/dbus/machine-id:ro"
```

The file must be stable across restarts. Regenerating it logs that account out,
because the derived protector can no longer unwrap the stored session.

---

## 11. `--init` versus a bundled tini

**Symptom.** With an `ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]`
the container exits immediately with a security violation naming
`.../coreutils/env`.

**Why.** The bundled tini path interacts badly with the same non-root exec
policy described in #4; it ends up invoking the script through a wrapper that
the policy rejects.

**Fix.** Drop the bundled `tini` from the entrypoint and let Docker provide the
init process with `docker run --init`. Same reaping behaviour, no extra exec
layer to trip over.
