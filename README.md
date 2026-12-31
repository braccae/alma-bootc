# AlmaLinux Bootc Custom Images Project

These are my custom AlmaLinux bootc-based container images tailored for different infrastructure use cases, including hyperconverged infrastructure (HCI), workstations, development environments, and specialized workloads. Fedora/Bazzite images are maintained separately in the `fedora-bootc` repository.

## Overview

This project builds upon bootc-compatible base images to create customized, immutable operating system images with pre-configured software stacks. The images are designed for modern container-native infrastructure with automatic updates and declarative configuration.

## Available Images

### 1. Base AlmaLinux bootc (`Containerfile`)
- **Base**: AlmaLinux bootc 10
- **Purpose**: General-purpose server image
- **Key Features**:
  - Tailscale VPN integration
  - Cockpit plugins for a remote cockpit-ws instance
  - Backup tools (Restic, Databasus, rclone, rsync)
  - QEMU guest agent for virtualization
  - Firewall and security tools, including the host-native `firewalld-dbus-rest` mTLS API (OpenBao PKI certificates; dormant until enrolled)

### 2. HCI Variant (`hci.Containerfile`)
- **Purpose**: Hyperconverged Infrastructure
- **Key Features**:
  - Complete QEMU/KVM virtualization stack
  - Cockpit Machines for VM management
  - File sharing capabilities
  - Comprehensive virtualization device support



### 5. Webtop (`webtop.Containerfile`)
- **Base**: `ghcr.io/braccae/workstation-alma:workstation-alma`
- **Purpose**: Rootless KDE Plasma 6 desktop streamed with Selkies 2.1, published through pasta on host port 30000.
- **Key Features**:
  - Inherits Plasma 6.6.x, KWin, Discover, Flatpak, portals, PipeWire, VA-API/Vulkan and the base browser (Konqueror) from `workstation-alma`
  - Selkies 2.1 serves its own dashboard and websocket; no nginx front-end
  - systemd is PID 1; the rootless container starts at boot under the lingering host user and publishes `127.0.0.1:30000` → container `3000`
  - Pasta keeps a fixed container address (`192.0.2.2/24`) so NetworkManager and the tray indicator have a stable uplink
  - Patched `plasma-nm` and `webtop-nm-uplink.service` for the container network indicator; EL10-built Selkies input, V4L2 and fake-udev interposers
  - Supports WebSockets (default) or WebRTC with Cloudflare TURN via `CF_TURN_ID`/`CF_TURN_KEY` or `/etc/webtop/session.env`
- See [docs/webtop.md](docs/webtop.md) for deployment, TURN, and troubleshooting details.

### 6. Workstation (Alma) (`workstation-alma.Containerfile`)
- **Base**: AlmaLinux bootc 10 (`ghcr.io/braccae/alma:latest`)
- **Purpose**: Bare-bones KDE Plasma 6 GUI base for derived workstation variants — the AlmaLinux GUI base layer, not a full application bundle.
- **Key Features**:
  - Full KDE Plasma Workspaces environment from EPEL: Plasma, KWin, Plasma Login Manager (Wayland), Dolphin, Dolphin plugins, Konsole, Ark, Spectacle, KWrite, System Settings, and Discover
  - Flatpak + Discover Flatpak backend, with a system-wide Flathub remote baked into `/etc/flatpak/remotes.d/`
  - Konqueror as the native KDE browser
  - Hardware/filesystem/codec support that cannot come from Flatpak or AppImage: Intel VA-API, Mesa/Vulkan, full firmware breadth (`amd-gpu-firmware`, `intel-gpu-firmware`, `nvidia-gpu-firmware`, Intel Wi-Fi/USB-Wi-Fi/WWAN/DVB/camera firmware), dual-vendor CPU microcode (`microcode_ctl` + `amd-ucode-firmware`), ALSA UCM/SOF firmware, exFAT/NTFS/APFS (read-only) userspace drivers, MTP, Apple iOS device support, CUPS driverless printing and SANE/airscan scanning, and Samba/CIFS clients
  - Networking and mobile hardware: `NetworkManager-wifi`/`-bluetooth`/`-wwan` plugins, `wpa_supplicant`, `wireless-regdb`, and `ModemManager`
  - Laptop hardware: fingerprint (`fprintd` + `authselect with-fingerprint`), IIO sensors, Wacom, Thunderbolt (`bolt`), smartcards (`pcsc-lite`/`opensc`), camera tooling (`v4l-utils`, `libcamera-tools`), and `smartmontools`
  - KIO integration: Google Drive, MTP, SMB, NFS, SFTP, and AFC via `kio-extras`
  - Zeroconf/mDNS via `kdnssd`, Avahi, and `nss-mdns`
  - Game-controller support: in-kernel PS3/PS4, Wii, Logitech, and generic joysticks, plus ELRepo `kmod-game-controllers` for Xbox, PS5, and Switch via weak-modules
  - `waypipe` for remote applications
  - ZFS kernel modules inherited from the AlmaLinux base image
- **Not included**: browsers other than Konqueror, office suites, KDE PIM/multimedia application groups, developer tooling, virtualization, and gaming stacks. Install applications via Flatpak/AppImage, run containerised tooling through the bundled `distrobox`/`toolbox`, or build a derived variant (`workstation-dx`, gaming, webtop).
- **Notes**: Gearlever is Flathub-only (`it.mijorus.gearlever`); install it from Discover or with `flatpak install flathub it.mijorus.gearlever`. HFS+ and write-capable APFS are not available in EL10; AMD VA-API (`mesa-va-drivers`) is not packaged for x86_64 EL10, so host-side AMD video decode is unavailable (Flatpak runtimes still provide it). CPU microcode for both Intel and AMD is embedded in the initramfs at build time. CUPS, Avahi, `tuned-ppd`, ModemManager, and `pcscd` sockets are enabled, mDNS is allowed in the public firewalld zone for printer/scanner discovery, and fingerprint login is preconfigured via `authselect enable-feature with-fingerprint`. Xbox, PS5, and Switch controllers are provided by ELRepo's `kmod-game-controllers` and linked into the image kernel through weak-modules.

## Project Structure

```
├── Containerfile              # Main AlmaLinux bootc image
├── hci.Containerfile         # HCI image (AlmaLinux-based)
├── workstation-alma.Containerfile # Workstation image (AlmaLinux-based)
├── dockerhost.Containerfile  # Docker Host image
├── webtop.Containerfile      # AlmaLinux Selkies desktop in container
├── rootfs/                   # Filesystem overlays
│   ├── common/              # Shared configurations
│   ├── hci/                 # HCI-specific files
│   ├── workstation-alma/    # AlmaLinux workstation overlay (Flathub remote, ZRAM, polkit)
│   └── webtop/              # Selkies session, units, and helpers
├── build/                    # Build artifacts
├── scripts/                  # Build and deployment scripts
└── .github/                  # CI/CD workflows
```

## Key Features

### Security & Networking
- **Tailscale**: Zero-config VPN mesh networking
- **Firewalld**: Advanced firewall management
- **SSH**: Ed25519 key authentication for `core` user

### Management & Monitoring
- **Cockpit**: Web-based system administration
  - Network management
  - Container/Podman integration
  - OSTree/bootc updates
  - SELinux management
  - Storage management
  - File management

### Backup & Storage
- **Restic & Databasus**: Automated, deduplicated file and database backups
- **Rclone**: Cloud storage synchronization
- **ZFS**: Advanced filesystem with snapshots (HCI images)
- **Btrfs**: Copy-on-write filesystem support

### Virtualization (HCI Images)
- **QEMU/KVM**: Full virtualization stack
- **Cockpit Machines**: VM management interface
- **Multiple architectures**: x86, ARM, RISC-V support
- **GPU passthrough**: Virtio-GPU support

## Getting Started

### Prerequisites
- Container runtime (Podman/Docker)
- bootc-compatible system for deployment

### Building Images

```bash
# Build base AlmaLinux image
podman build -f Containerfile -t my-alma:latest .

# Build HCI image
podman build -f hci.Containerfile -t my-hci:latest .

# Build Webtop image
podman build -f webtop.Containerfile -t localhost/webtop:latest .

# Build Workstation (Alma) image
podman build -f workstation-alma.Containerfile -t localhost/workstation-alma:latest .
```

### Running the Webtop Container

#### 1. Direct Podman CLI (Unprivileged & Secure)
You can run the container securely without the `--privileged` flag by passing `--systemd=always` and mapping the GPU device:

```bash
podman run -d \
  --name webtop \
  --systemd=always \
  --network 'pasta:--ns-ifname=eth0,--address=192.0.2.2,--netmask=24,--gateway=192.0.2.1' \
  --device /dev/dri \
  --device /dev/fuse \
  --device /dev/net/tun \
  --cap-add SYS_ADMIN \
  --cap-add NET_ADMIN \
  --security-opt seccomp=unconfined \
  --security-opt label=disable \
  --security-opt unmask=all \
  --shm-size 1g \
  --pids-limit 8192 \
  --volume webtop-var:/var \
  --volume webtop-etc:/etc \
  -p 127.0.0.1:30000:3000 \
  ghcr.io/braccae/webtop:latest
```

`/dev/dri` enables hardware capture/encode (omit it for software rendering).
`/dev/fuse` + `SYS_ADMIN` + `seccomp=unconfined` + `label=disable` +
`unmask=all` are required for Flatpak and FUSE AppImages. See [docs/webtop.md](docs/webtop.md) for GPU passthrough, Flatpak,
AppImage, TURN and virgl details, and verify the result with
`podman exec webtop webtop-gpu-report`.

After starting, navigate to `http://127.0.0.1:30000` in your web browser to access the interactive KDE Plasma desktop. Sessions run as `core` inside the container; `/var` and `/etc` are persisted.

#### 2. Running as a Rootless User Quadlet with Systemd
To manage the Webtop container automatically via systemd, copy the provided [webtop.container](webtop.container) file to your rootless Quadlet directory (`~/.config/containers/systemd/`), enable lingering, and start it:

```bash
mkdir -p ~/.config/containers/systemd
install -m 0644 webtop.container ~/.config/containers/systemd/
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now webtop.service
```

### Deployment

#### Using bootc
```bash
# Switch to custom image
sudo bootc switch ghcr.io/yourusername/your-image:latest
sudo systemctl reboot
```

### Configuration

#### User Configuration (`config.toml`)
- Default user: `core`
- SSH key authentication
- Wheel group membership for sudo access
- Minimum root filesystem: 48 GiB

## Development
### Adding Custom Configurations
1. Place files in appropriate `rootfs/` subdirectory
2. Update relevant Containerfile to copy files
3. Enable systemd services as needed

### System-wide just recipes

The base image ships a **system-wide justfile** at `/justfile`
(source: [`rootfs/common/justfile`](rootfs/common/justfile)) plus the `just`
command runner. Because `just` walks up to `/`, these recipes work from **any**
working directory. A closer justfile (`~/justfile`, a project justfile) takes
precedence.

```bash
just          # list the base recipes
just be       # become root in a login shell (run0-backed)
just be core  # become the `core` user
just setup-nix  # enable Nix (dx image only; units ship disabled)
```

Full details, precedence rules, and verification evidence:
[docs/system-justfile.md](docs/system-justfile.md).

### Testing
```bash
# Lint container before deployment
bootc container lint
```

## Services & Integrations

### Enabled Services
- `qemu-guest-agent`: VM integration
- `tailscaled`: VPN mesh networking
- `firewalld`: host firewall
- `firewalld-dbus-rest`: host-native mTLS firewalld REST API (skipped until the `firewalld-rest` OpenBao service instance is enrolled; see [docs/openbao-agent.md](docs/openbao-agent.md))

### Installed Clients (disabled by default)
- `cloudflare-warp`: WARP client (`warp-cli`, `warp-svc`). Enable with
  `sudo systemctl enable --now warp-svc`, then register with
  `warp-cli registration new`.

### Web Interfaces
- **Cockpit**: `https://your-host:9090` (only on hci images)

## Security Considerations

- Images use immutable, atomic updates via bootc/OSTree
- SSH key-only authentication (no password login)
- Firewall enabled by default
- SELinux enforcing mode
- Regular security updates through base image updates

## Contributing

1. Fork the repository
2. Create feature branch
3. Test changes with `bootc container lint` and `just test-vm`
4. Submit pull request
