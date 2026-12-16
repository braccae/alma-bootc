# Webtop (Alma): KDE Plasma streamed with Selkies

`webtop-alma` is a rootless Podman container built on
[`workstation-alma`](../workstation-alma.Containerfile). It streams a KDE Plasma
6.6.4 desktop with Selkies 2.1 and is the Alma replacement for the Fedora
`webtop` image.

The image adds no browser. **Konqueror is the only browser in the base image.**
Flatpak and Discover are available if you want to install another browser or
application yourself; nothing is installed automatically.

---

## 1. Architecture

```text
host 127.0.0.1:30000  (pasta port forward)
        │
        ▼
container :3000  Selkies (dashboard + /api/websockets)
        │
        └── webtop.service
              └── selkies/pixelflux     (wayland-1)
                    └── kwin_wayland    (wayland-0, Xwayland :0)
                          └── plasmashell
```

- **Pasta ingress:** the host publishes `127.0.0.1:30000` and pasta forwards it
  to container port 3000. The container keeps a fixed pasta address,
  `192.0.2.2/24`, so `webtop-nm-uplink` and the network indicator see a stable
  uplink.
- **systemd is PID 1:** the image `ENTRYPOINT` is `/usr/lib/systemd/systemd`.
- **No nginx:** Selkies 2.1 bundles its dashboard (`selkies/selkies_web`) and
  serves it plus the websocket (`/api/websockets`) from the same aiohttp
  listener.
- **Audio:** PipeWire only. The session starts `pipewire`, `wireplumber` and
  `pipewire-pulse`; there is no PulseAudio daemon. Selkies' pcmflux uses
  PipeWire's PulseAudio compatibility socket.
- **Networking:** NetworkManager gets ownership of the pasta uplink through
  `webtop-nm-uplink.service`, and `plasma-nm` is rebuilt from the EPEL SRPM with
  the Tun/Veth patch so the tray shows a wired connection.
- **Flatpak:** Discover, Flathub and `xdg-desktop-portal-kde` are inherited from
  `workstation-alma`. `49-webtop-flatpak.rules` lets the desktop user install
  Flatpaks without a logind seat. No Flatpak application is installed by the
  image.

> The Unix-socket socket-activation variant is preserved on
> `feature/webtop-alma-unix-socket`; this branch uses the pasta-published port.

---

## 2. Build

The base image is `ghcr.io/braccae/workstation-alma:latest`. For a local build,
build or load that image first and override `BASE_IMAGE`:

```bash
podman build -f workstation-alma.Containerfile -t localhost/workstation-alma:test .

podman build -f webtop-alma.Containerfile \
    --build-arg BASE_IMAGE=localhost/workstation-alma:test \
    -t localhost/webtop-alma:test .
```

The build has three stages:

| Stage | Purpose |
| :--- | :--- |
| `selkies-addons` | Builds the input, V4L2 and fake-udev interposers from the Selkies 2.1.0 `addons/` sources against EL10. |
| `plasma-nm-builder` | Rebuilds the EPEL `plasma-nm` SRPM with the Tun/Veth patch. |
| final | Adds the webtop-only packages, Selkies venv, patched `plasma-nm`, `core` user and session overlay. |

Then lint:

```bash
podman run --rm --entrypoint bootc localhost/webtop-alma:test container lint
```

---

## 3. Install and run (rootless)

Install the user quadlet:

```bash
mkdir -p ~/.config/containers/systemd
install -m 0644 webtop-alma.container ~/.config/containers/systemd/
systemctl --user daemon-reload
systemctl --user enable --now webtop-alma.service
```

Enable lingering so the container starts at boot without a login:

```bash
loginctl enable-linger "$USER"
```

Open the dashboard:

```bash
curl --max-time 300 http://127.0.0.1:30000/
```

The first request may wait while the desktop cold starts (typically 10–60 s).
Port 30000 is published on loopback; the container's Selkies listener is on
port 3000.

A plain `podman run` equivalent:

```bash
podman run -d --name webtop-alma --systemd=always \
  --network 'pasta:--ns-ifname=eth0,--address=192.0.2.2,--netmask=24,--gateway=192.0.2.1' \
  --device /dev/dri --device /dev/fuse --device /dev/net/tun \
  --cap-add SYS_ADMIN --cap-add NET_ADMIN \
  --security-opt seccomp=unconfined --security-opt label=disable \
  --security-opt unmask=all --shm-size 1g --pids-limit 8192 \
  -p 127.0.0.1:30000:3000 \
  ghcr.io/braccae/webtop-alma:latest
```

Remote access needs HTTPS or an SSH tunnel; browsers only expose the video
decoder in a secure context:

```bash
ssh -N -L 127.0.0.1:30000:127.0.0.1:30000 user@host
```

### 3.1 Dedicated host user (production)

Run the container under its own rootless account, separate from the login user.
On AlmaLinux, `video` and `render` can exist only through systemd-sysusers and
are missing from `/etc/group`; `useradd` validates `/etc/group` directly, so
materialize them first:

```bash
sudo sh -c 'grep -q "^video:"  /etc/group  || echo "video:x:39:"   >> /etc/group'
sudo sh -c 'grep -q "^render:" /etc/group  || echo "render:x:105:" >> /etc/group'
sudo sh -c 'grep -q "^video:"  /etc/gshadow || echo "video:!::"    >> /etc/gshadow'
sudo sh -c 'grep -q "^render:" /etc/gshadow || echo "render:!::"   >> /etc/gshadow'

sudo useradd -m -s /bin/bash -G video,render webtop
sudo passwd -l webtop
sudo loginctl enable-linger webtop

# Verify useradd allocated a rootless Podman range:
grep '^webtop:' /etc/subuid /etc/subgid
```

Install the user quadlet into that account:

```bash
sudo install -d -o webtop -g webtop \
    /home/webtop/.config/containers/systemd
sudo install -o webtop -g webtop -m 0644 \
    webtop-alma.container /home/webtop/.config/containers/systemd/webtop-alma.container
```

Make the image available in the `webtop` user's rootless storage. If it was
built under another account:

```bash
podman save --format oci-archive ghcr.io/braccae/webtop-alma:latest \
    | run0 --user webtop podman load
```

Then use `run0 --user webtop` for the user-manager operations. `run0` sets
`XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` for the target user:

```bash
run0 --user webtop systemctl --user daemon-reload
run0 --user webtop systemctl --user enable --now webtop-alma.service
run0 --user webtop podman ps
```

Stop any previous user's `webtop-alma.service` first: both publish
`127.0.0.1:30000`, so they cannot run at the same time.

To roll back, stop the `webtop` user's service and re-enable the previous user's
service. The image remains in both users' rootless storage until removed.

> The host user is `webtop`; the desktop user inside the container is still
> `core` (uid 1000). `run0 --user webtop` switches the host account only.


---

## 4. Flatpak and applications

The image ships `flatpak`, the system Flathub remote, Discover's Flatpak backend
and the portals. It installs no Flatpak application, including no browser.

Install one yourself from the streamed desktop's Konsole:

```bash
sudo flatpak install -y flathub org.mozilla.firefox
```

or use Discover. Newly installed applications appear in the KDE menu because the
launcher adds `/var/lib/flatpak/exports/share` to `XDG_DATA_DIRS`.

Flatpak needs the quadlet's `SYS_ADMIN`, `SecurityLabelDisable`, `SeccompProfile=
unconfined` and `unmask=all`. Without them `bwrap` fails with
`Creating new namespace failed` or `Can't mount proc on /proc`.

---

## 5. Audio (PipeWire)

The session runs PipeWire only:

```bash
podman exec -u core -e XDG_RUNTIME_DIR=/run/user/1000 \
    webtop-alma pactl info
```

Expected: `Server Name: PulseAudio (on PipeWire 1.4.x)`. There is no PulseAudio
daemon in the image. `pulseaudio-utils` is installed only for `pactl`;
`pipewire-pulseaudio` provides the compatibility server that Selkies uses.

---

## 5.1 Transport: WebSockets vs WebRTC and Cloudflare TURN

Two transports are available:

- `websockets` (default): dashboard and stream share `/api/websockets` on port
  3000. Simple through a reverse proxy, but some Cloudflare Tunnel paths show
  decoder corruption (green frames) or frequent reconnects.
- `webrtc`: generally smoother through the Cloudflare tunnel, but media needs a
  TURN server. Selkies has native Cloudflare TURN support.

Edit `/etc/webtop-alma/session.env` inside the container (or the persisted
`/etc` volume), then restart the session unit:

```bash
run0 --user webtop podman exec -it webtop-alma \
    vi /etc/webtop-alma/session.env
run0 --user webtop podman exec webtop-alma systemctl restart webtop.service
```

The template contains the commented block:

```ini
#SELKIES_MODE=webrtc
#SELKIES_ENABLE_CLOUDFLARE_TURN=true
#SELKIES_CLOUDFLARE_TURN_TOKEN_ID=
#SELKIES_CLOUDFLARE_TURN_API_TOKEN=
#SELKIES_USE_BROWSER_CURSORS=false
```

Get the token ID and API token from a Cloudflare TURN key
(<https://developers.cloudflare.com/calls/turn/>). Keep the file mode `0600`;
the API token is a secret and must not be committed.

If you prefer to keep the secret on the quadlet instead, add it to the
`[Container]` section:

```ini
Environment=CF_TURN_ID=<token-id>
Environment=CF_TURN_KEY=<api-token>
```

`webtop.service` passes those two variables through and `start-webtop.sh` maps
them to `SELKIES_CLOUDFLARE_TURN_TOKEN_ID` / `SELKIES_CLOUDFLARE_TURN_API_TOKEN`,
sets `SELKIES_ENABLE_CLOUDFLARE_TURN=true`, and selects WebRTC unless
`SELKIES_MODE` is set explicitly in `session.env`. Recreate the container after
changing the quadlet:

```bash
systemctl --user daemon-reload
systemctl --user restart webtop-alma.service
```

If the cursor disappears under WebRTC, try
`SELKIES_USE_BROWSER_CURSORS=false` (canvas-rendered cursor) or
`SELKIES_ENABLE_CURSORS=true` (the default).

---

## 6. GPU and VA-API

Pass `/dev/dri`:

```ini
AddDevice=/dev/dri
```

Verify:

```bash
podman exec webtop-alma webtop-gpu-report
```

- Intel: `Driver version: Intel iHD driver ...`
- AMD: `radeonsi` / Mesa, with `VAProfileH264...` and `VAProfileHEVC...`
- `llvmpipe` means software rendering; check that the render node was passed and
  is readable.

> [!NOTE]
> EL10 does not package Mesa's AMD VA-API driver (`mesa-va-drivers`). On AMD,
> KWin/OpenGL/Vulkan use `radeonsi`/RADV, but Selkies' pixelflux cannot open a
> VA-API driver and falls back to CPU encoding
> (`No hardware encoder on render node 0`). Flatpak runtimes can still provide
> their own VA-API driver inside the sandbox. Intel (iHD) hardware encoding works.


Selkies selects hardware encoding when `/dev/dri/renderD128` exists; otherwise
the launcher sets `SELKIES_USE_CPU=true`. Check `/tmp/webtop.log` for
`no hardware encoder opened`.

---

## 7. VPN clients

`tailscaled` and `warp-svc` are enabled. The quadlet passes `/dev/net/tun` and
`NET_ADMIN`.

- Tailscale: authenticate once with `tailscale up` (or `--authkey`).
- WARP: register once with `warp-cli registration new` (or a token), then
  `warp-cli connect`. Registration lives in `/var` and persists.
- `webtop-tailscale-first.service` runs before `warp-svc` and waits up to 30 s
  for Tailscale to come online, because WARP's DoH resolver can return AAAA-only
  answers before its IPv6 route exists.
- Keep IPv6 enabled; WARP's Onoma DNS binds an IPv6 address.

---

## 8. Persistence

The image follows the bootc layout: `/home` is a symlink to `/var/home`, and only
`/var` and `/etc` are writable. The quadlet persists exactly those:

```ini
Volume=webtop-alma-var:/var
Volume=webtop-alma-etc:/etc
```

Do **not** mount a separate `/home` volume; it shadows `/var/home` and breaks the
layout. `etc-overlay-sync.service` seeds `/etc` from
`/usr/share/factory/etc` at boot and merges image updates into the persisted
copy while leaving `machine-id`, `hostname` and `resolv.conf` alone.

---

## 9. Known limitations

- **Multi-monitor / "Add screen":** the session runs KWin nested on Selkies'
  compositor. KWin refuses the `zkde_screencast_unstable_v1` virtual output when
  nested, so the dashboard's screen-settings section is hidden.
- **Network indicator:** requires `webtop-nm-uplink.service` and the patched
  `plasma-nm`. Without `NET_ADMIN` the service logs a warning and leaves
  networking untouched.
- **Only Konqueror is preinstalled.** Install a Flatpak browser manually if you
  need one.
- **Info Center is not installed; fwupd is disabled.** `kinfocenter` is removed.
  EL10's `shim-x64` requires the virtual `dbxtool` provide from `fwupd`, so the
  `fwupd` package remains, but `fwupd.service`, `fwupd-refresh.timer` and the
  D-Bus activation file are disabled. Firmware updates are not available in a
  container. Discover remains available for Flatpak apps.
- **Remote access:** plain HTTP shows "requires a secure connection" for the
  video decoder; terminate HTTPS or use an SSH tunnel.

---

## 9.1 Cua KWin target helper

The `webtop-alma` image (and only this image) ships the optional **Cua KWin
target helper** effect. The image builds it from
[`build/cua-kwin-target-helper/`](../build/cua-kwin-target-helper/) against its
own KWin/Qt/KF6 development files and installs exactly one plugin:

```text
/usr/lib64/qt6/plugins/kwin/effects/plugins/cua_kwin_target_helper.so
```

The helper exposes `org.cua.KWinTarget` while the effect is loaded and provides
trusted KWin window identity/state metadata plus the protocol 2 input gate that
binds Cua Driver's libei input to one exact window. It never creates, injects,
or changes input, and exposes no window activation. The development packages
used to compile it are removed in the same image layer.

Enable and check it from the session with `cua-driver kwin-capture on` and
`cua-driver kwin-capture status`; `cua-driver kwin-capture off` disarms the
gate (through `CloseInput`) and unloads the effect. The helper is ABI-specific
to the image's KWin/Qt build, so rebuild/replace the image after a KWin or Qt
upgrade. See the helper's [README](../build/cua-kwin-target-helper/README.md)
and opt-in container test (`build/cua-kwin-target-helper/tests/run.sh`) for the
full protocol and gate test suite.

---

## 10. Troubleshooting

| Symptom | Cause / fix |
| :--- | :--- |
| First connection hangs, then resets | Desktop is cold-booting; wait and refresh. Check `systemctl --user status webtop-alma.service` and `podman ps`. |
| Container does not start at boot | Ensure `loginctl enable-linger "$USER"` and `systemctl --user enable webtop-alma.service`; the quadlet has `[Install] WantedBy=default.target`. |
| `127.0.0.1:30000` connection refused | Check `ss -ltn | grep 30000`, `podman ps` shows `127.0.0.1:30000->3000/tcp`, and `systemctl --user restart webtop-alma.service`. |
| `bwrap: Creating new namespace failed` | Missing `--cap-add SYS_ADMIN` or `--security-opt seccomp=unconfined`. |
| `bwrap: Can't mount proc on /proc` | Missing `--security-opt unmask=all`. |
| `bwrap: Can't mount devpts ... Permission denied` | Missing `--security-opt label=disable`. |
| `webtop-gpu-report` shows `llvmpipe` | No usable render node; pass `/dev/dri`. |
| Network icon shows a red cross | Missing `NET_ADMIN`, or the uplink is not `eth0`; check `nmcli device status` and `journalctl -u webtop-nm-uplink`. |
| Panel freezes with a browser open | `TasksMax`/pids limit; the unit sets `TasksMax=infinity` and the quadlet `PidsLimit=8192`. |
| `ping: socket: Operation not permitted` | Keep `50-webtop-ping.conf`; verify `sysctl net.ipv4.ping_group_range`. |
| `kwallet` prompt / no `org.freedesktop.secrets` | The session starts `kwalletd6` and `ksecretd` from `kf6-kwallet`; the first store may prompt once. |
| `org.freedesktop.fwupd` / GDBus error from Info Center | `kinfocenter` is not installed; `fwupd` remains only for the `shim-x64` `dbxtool` provide, with its service/D-Bus activation masked. Discover remains for Flatpak. |
| WebSocket stream shows green/corrupt frames or reconnects through Cloudflare | Prefer WebRTC with Cloudflare TURN (`SELKIES_MODE=webrtc`, `SELKIES_ENABLE_CLOUDFLARE_TURN=true`). As a WebSocket fallback try `SELKIES_ENCODER=vp8enc` or `SELKIES_USE_CPU=true`. |
| Mouse cursor disappears under WebRTC | Try `SELKIES_USE_BROWSER_CURSORS=false` (canvas cursor) or ensure `SELKIES_ENABLE_CURSORS=true` (default). |
| Flatpak install fails with authorization error | Check `49-webtop-flatpak.rules` and `pkcheck --action-id org.freedesktop.Flatpak.app-install --process $$`. |
