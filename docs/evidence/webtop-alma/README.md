# Webtop (Alma) test evidence

Built and tested on 2026-11-01 from branch `feature/webtop-alma-rebuild`.

## Image

Initial test build:

```text
localhost/webtop-alma:test
sha256:088acb9e573e30a0cd5077cd0f7f61ba52c8f9625c96f1878a84954082f5a4ff
~12.8 GB
```

Production rebuild (hostname, Info Center/fwupd changes, port-mode image,
Cloudflare TURN/transport template and CF_TURN mapping):

```text
ghcr.io/braccae/webtop-alma:latest
sha256:fa3be9e13efb698b0597b932ab4d00e13a6a32252c50a8f025256cf53b1e6755
~12.8 GB
```

Base build:

```bash
podman build -f workstation-alma.Containerfile -t localhost/workstation-alma:test .
podman build -f webtop-alma.Containerfile \
    --build-arg BASE_IMAGE=localhost/workstation-alma:test \
    -t localhost/webtop-alma:test .
```

`bootc container lint`: 10 checks passed, 1 skipped, 3 warnings (all inherited
base-image hygiene warnings). See [lint.txt](lint.txt).

The 122.1/16.235 captures below were taken on the initial `088acb` build. The
production rebuild adds `kinfocenter` removal, fwupd masking/D-Bus removal, the
`webtop` hostname, pasta port publishing, removal of the socket-activation
entrypoint, and the WebRTC/Cloudflare TURN template. The port-mode capture below
is from the `4ea7ebd` build; the final `fa3be9e` image also maps the quadlet
`CF_TURN_ID`/`CF_TURN_KEY` variables to Selkies and verified `--mode=webrtc`
with a live WebRTC peer connection.

## Hosts

| Host | OS | GPU | SELinux | Podman | Result |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `192.168.122.1` | AlmaLinux 10.2 | Intel Arc A380 | Enforcing | 5.8.2 rootless | PASS |
| `192.168.16.235` | CachyOS | AMD Radeon RX 5600 XT (Navi 10) | not present | 6.1.4 rootless | PASS, CPU encode on AMD |

On `192.168.16.235` the Alma image was tested as `webtop-alma-test` on
`127.0.0.1:3100` so the existing Fedora `webtop` on port 3000 was left running.
The initial 088acb captures used socket activation and the local 3100 test port.
The production deployment now uses pasta port publishing on
`127.0.0.1:30000`; see the production section below.

## Acceptance checks

Both hosts:

- rootless Podman, systemd is PID 1
- user socket activation on the initial build: `LISTEN_FDS=1`, `LISTEN_PID=1`
  (the production port-mode capture uses pasta port publishing instead)
- dashboard `HTTP 200` through the socket
- `webtop.service` active; `plasmalogin` disabled; `firewalld` and zram masked
- `systemctl --failed` empty
- KWin, plasmashell, Selkies, PipeWire and WirePlumber all run as `core`
- PipeWire PulseAudio compatibility server reports
  `PulseAudio (on PipeWire 1.4.11)`
- NetworkManager owns `eth0` as the `pod-uplink` connection
- `ping` works as the desktop user
- only Konqueror is installed; no Firefox/Chromium/Falkon
- no Flatpak application is installed
- no Bluetooth/obex log storm (`bluedevil` and `bluez-obexd` removed)

Per host:

- **122.1 (Intel):** Intel iHD VA-API, Vulkan Arc A380, Selkies logs
  `Render node 0 encodes H264, VP9, AV1, H265 on vaapi`; no SELinux AVCs.
- **16.235 (AMD):** Vulkan RADV Navi 10 works; `radeonsi_drv_video.so` is not
  packaged for EL10, so Selkies logs `No hardware encoder on render node 0` and
  falls back to CPU encoding. This is the documented EL10 limitation.

Detailed captures:

- [122.1-intel-selinux.txt](122.1-intel-selinux.txt)
- [16.235-amd.txt](16.235-amd.txt)

## Production cutover (`192.168.122.1`)

The production host runs the Alma webtop under a dedicated rootless account with
pasta port publishing:

- `webtop` host user: uid/gid `2801`, groups `video` and `render`
- `/etc/subuid` and `/etc/subgid`: `webtop:655360:65536`
- `loginctl enable-linger webtop`: enabled
- image loaded into the `webtop` user's rootless storage with
  `podman save --format oci-archive ... | run0 --user webtop podman load`
- quadlet installed under `/home/webtop/.config/containers/systemd/`
- `PublishPort=127.0.0.1:30000:3000`; container address remains
  `192.0.2.2/24` on pasta
- `run0 --user webtop systemctl --user enable --now webtop-alma.service`;
  `[Install] WantedBy=default.target` and lingering start it at boot
- dashboard HTTP 200 at `http://127.0.0.1:30000/`
- container hostname is `webtop`; PID 1 systemd; `webtop.service` active;
  no failed units
- `webtop-nm-uplink.service` succeeded; `eth0` is `192.0.2.2/24`,
  `pod-uplink` connected
- `webtop-tailscale-first.service` succeeded; `tailscaled`, `warp-svc` and
  `NetworkManager` active
- PipeWire, Intel iHD, Vulkan Arc A380 and ping all pass; 0 SELinux AVCs
- `kinfocenter` is not installed; `fwupd` remains installed only for the
  `shim-x64` `dbxtool` provide, with `fwupd.service`/`fwupd-refresh.timer`
  masked and the fwupd D-Bus activation file removed
- `plasma-discover` is installed and Flatpak-ready

The Unix-socket socket-activation variant was tested earlier and is preserved on
`feature/webtop-alma-unix-socket`; the historical capture is
[prod-webtop-user.txt](prod-webtop-user.txt). The port-mode capture is
[prod-port-30000.txt](prod-port-30000.txt).

Capture: [prod-webtop-user.txt](prod-webtop-user.txt)
