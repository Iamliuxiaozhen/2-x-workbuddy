# x-workbuddy

Run several WorkBuddy accounts at the same time, each in its own container,
each accessible from a normal browser tab.

WorkBuddy normally allows one instance per machine and ties login credentials to
the machine identity, so simply copying the config directory gives you two
windows logged into the *same* account. This project puts each account behind
its own machine identity and its own filesystem, then projects the app to a web
page so you are not fighting the host window manager.

---

## Requirements

- Linux host with Docker (no root needed, user must be in the `docker` group)
- WorkBuddy installed on the host at `/opt/WorkBuddy`
  (override with `WORKBUDDY_INSTALL_DIR=/path/to/WorkBuddy`)
- A browser

The image is built from `ubuntu:26.04`. Hosts on other distributions are fine;
the container only borrows the WorkBuddy install directory from the host.

---

## Quick start

```bash
make build
make start ACCOUNT=acct2
```

`make start` prints something like:

```
  acct2 is up

    local        http://127.0.0.1:6080/vnc.html
    network      http://192.168.1.20:6080/vnc.html
    password     k3Jd9xQm2Pfa
```

Open the URL, enter the password, and you have a working WorkBuddy window.

A second account at the same time:

```bash
make start ACCOUNT=acct3      # picks the next free port automatically
```

---

## Signing in

WorkBuddy uses an external-browser SSO flow: the app hands a login URL to the
system browser. There is no browser inside the container, so that step fails by
design -- you will see the login screen with **Copy Login Link**,
**Retry Sign In** buttons and nothing happening on its own.

That is expected. The login works like this:

1. Click **Copy Login Link** in the WorkBuddy window.
2. On the host, pull it into your clipboard:
   ```bash
   ./scripts/workbuddy-web.sh acct2 --clip
   ```
3. Paste into any browser on the host and finish signing in.

Check that the session landed inside the container:

```bash
cat ~/.x-workbuddy/acct2/data/storage/skeleton/account-snapshot.json
```

A `uid` field means success.

---

## How isolation actually works

Each account gets:

| What | Where |
| --- | --- |
| Data directory | `~/.x-workbuddy/<account>/data` |
| Machine identity | `~/.x-workbuddy/<account>/machine-id`, mounted over `/var/lib/dbus/machine-id` |
| Container | `xwb-<account>` |
| Web port | assigned once, then remembered in `~/.x-workbuddy/profiles.conf` |
| VNC password | `~/.x-workbuddy/<account>/.webpass` |

The machine identity is the part that matters. WorkBuddy wraps its stored
credentials with a protector derived from machine identity, so two processes on
the same machine can decrypt the same session regardless of which config
directory they are pointed at. Give each container a different identity and the
sessions separate for real.

Measured on three concurrent instances:

```
host / account1   keyId=614ff470fb8822c9
container A       keyId=074e81b388645221
container B       keyId=0d3cd01d378205b7
```

Details and the evidence behind that claim are in
[docs/PITFALLS.md](docs/PITFALLS.md), entry #0.

---

## Commands

```bash
./scripts/workbuddy-web.sh                    # start account "acct2"
./scripts/workbuddy-web.sh acct2              # named account
./scripts/workbuddy-web.sh acct2 --port 6081  # pin the web port
./scripts/workbuddy-web.sh acct2 --stop       # stop it
./scripts/workbuddy-web.sh acct2 --clip       # pull its clipboard to the host
./scripts/workbuddy-web.sh --list             # all accounts and their state
```

Or through `make`:

```
make build    build the image
make start    start an account        (ACCOUNT=acct2)
make stop     stop an account
make list     list accounts
make clip     copy an account's clipboard to the host
make logs     follow container logs
make shell    shell inside a running container
make check    syntax-check the scripts
make clean    remove the image (account data is kept)
```

Screen size is configurable per launch:

```bash
SCREEN_WIDTH=1920 SCREEN_HEIGHT=1080 make start ACCOUNT=acct2
```

---

## Clipboard

Text copy/paste works in both directions, with one caveat on the way out.

**Host to container** works directly: copy on the host, press Ctrl+V in
WorkBuddy.

**Container to host** needs one extra step. noVNC only writes received
clipboard text into its own sidebar panel, because browsers forbid clipboard
writes without a user gesture. Use:

```bash
./scripts/workbuddy-web.sh acct2 --clip
```

which reads the value out of the container and puts it on your host clipboard
(`wl-copy` on Wayland, `xclip` on X11).

Only text is transferred. Images and files do not cross the VNC clipboard; use
`docker cp` for those.

---

## Troubleshooting

**The page loads but the screen is blank or black**

Check whether a window exists at all:

```bash
docker exec xwb-acct2 bash -c 'DISPLAY=:99 xdotool search --onlyvisible --name . | wc -l'
```

Non-zero means a window is there. Then capture what is actually being drawn:

```bash
docker exec xwb-acct2 bash -c 'DISPLAY=:99 import -window root /tmp/s.png'
docker cp xwb-acct2:/tmp/s.png ./s.png
```

Look at the histogram before concluding the frame is empty -- a dark theme
thumbnail can look black when it is fine:

```bash
convert s.png -format %c -depth 8 histogram:info:- | sort -rn | head
```

**The container exits immediately**

```bash
docker logs xwb-acct2
```

**Authentication is rejected**

The password is in `~/.x-workbuddy/<account>/.webpass`. To set a fixed one:

```bash
VNC_PASSWORD=yourpassword ./scripts/workbuddy-web.sh acct2
```

**Everything else**

Read [docs/PITFALLS.md](docs/PITFALLS.md). It is organised by symptom.

---

## Releases

Images are published to two registries:

```bash
docker pull ghcr.io/iamliuxiaozhen/2-x-workbuddy:1.0.0
docker pull oliverzhen/2-x-workbuddy:1.0.0
```

`latest` follows the newest stable release. Prereleases (tags containing a
hyphen, and anything tagged `v0.*`) are published under their exact version
only, so `latest` cannot point at a release candidate.

Only `linux/amd64` is published. The container mounts the WorkBuddy install from
the host, and that binary is x86-64; an arm64 image would start and immediately
fail with an exec format error.

### Cutting a release

```bash
git tag v1.0.0
git push origin v1.0.0
```

That produces a **draft** release carrying the image as a tarball and a
checksum. Review the notes, then publish. Publishing is what pushes to the
registries -- nothing is uploaded to a public registry before that point.

To re-push a release whose publish job failed, run the *Publish image* workflow
manually and give it the tag.

### Continuous integration

| Workflow | Trigger | Does |
| --- | --- | --- |
| `build-check.yml` | push to `main`, pull requests | syntax, shellcheck, hadolint, image build, smoke test |
| `release.yml` | tag `v*.*.*` | builds the image, opens a draft release with the tarball |
| `publish-image.yml` | release published | builds the tag and pushes to GHCR and Docker Hub |

The smoke test in `build-check.yml` asserts the specific failures documented in
[docs/PITFALLS.md](docs/PITFALLS.md) -- the graphics stack is present, the
display tools exist, and `/opt/WorkBuddy` is *absent*. That last check keeps the
proprietary application out of the published artifact.

## Notes and limits

- Login state lives on the host under `~/.x-workbuddy`, so restarting or
  recreating a container does not log you out. Deleting an account directory
  does.
- Do not regenerate `machine-id` for an account that is already signed in; the
  stored session becomes undecryptable and you will have to log in again.
- Each container costs roughly 400-600 MB of RAM. Two or three is comfortable;
  more than that and you will notice.
- The web UI is exposed on `0.0.0.0` so it is reachable from other devices on
  your network. It is protected by the VNC password. If you only want local
  access, change the `-p` flag in `scripts/workbuddy-web.sh` to
  `-p "127.0.0.1:${PORT}:6080"`.
- This is not affiliated with Tencent. It is a wrapper around an installed copy
  of their desktop application.

---

## License

MIT. See [LICENSE](LICENSE).
