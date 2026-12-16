# Image Variants Reference

This repository maintains 13 Containerfiles across two primary OS families: **AlmaLinux** (bootc enterprise server and infrastructure variants) and **Bazzite** (gaming, desktop, and workstation variants).

---

## Complete Variant Matrix

| Containerfile | Base Image (`FROM`) | Purpose | Distribution Family | CI Workflow | Status / Constraints |
| :--- | :--- | :--- | :--- | :--- | :--- |
| [Containerfile](Containerfile) | `quay.io/almalinuxorg/almalinux-bootc:10` | Base bootc OS; server baseline with Cockpit, Tailscale, ZFS support | AlmaLinux | `.github/workflows/container.yml` | Base image. Published to `ghcr.io/braccae/alma:latest`. |
| [dockerhost.Containerfile](dockerhost.Containerfile) | `ghcr.io/braccae/alma:latest` | Dedicated Docker CE runtime node with Cockpit Docker UI | AlmaLinux | `.github/workflows/container-dockerhost.yml` | Multi-stage build compiles `cockpit-docker` RPM from git. |
| [dx.Containerfile](dx.Containerfile) | `ghcr.io/braccae/alma:latest` | Developer workstation variant with rootless Podman, dx-only Nix, and overlay sync | AlmaLinux | `.github/workflows/container-dx.yml` | Published as `ghcr.io/braccae/alma:dx`. Adds `rootfs/dx/`; Nix units are opt-in via `just setup-nix`. |
| [hci.Containerfile](hci.Containerfile) | `ghcr.io/braccae/alma:latest` | Hyperconverged infrastructure host (QEMU/KVM, Cockpit Machines, Samba sharing) | AlmaLinux | `.github/workflows/container-hci.yml` | Includes full libvirt virtualization stack and 45Drives cockpit plugins. |
| [installer.Containerfile](installer.Containerfile) | `ghcr.io/braccae/coreos:workstation`<br>*(configurable via `ARG installer_base`)* | Bootable Anaconda installer build environment for ISO production | AlmaLinux | `.github/workflows/container-installer.yml` | Installs anaconda runtime and lorax templates. |
| [k3s.Containerfile](k3s.Containerfile) | `ghcr.io/braccae/alma:latest` | Lightweight single-node or worker Kubernetes (k3s) appliance | AlmaLinux | `.github/workflows/container-k3s.yml` | Installs k3s SELinux policy and upstream k3s binary. |
| [kmods.Containerfile](kmods.Containerfile) | `quay.io/almalinuxorg/almalinux-bootc:10`<br>*(configurable via `ARG BASE_IMAGE`)* | Compiles OpenZFS kernel modules and signs binaries using Secure Boot MOK | AlmaLinux | `.github/workflows/container-kmods.yml` (build job) | Builds matrix targets (`alma-amd64`, `alma-arm64`, `bazzite-amd64`). |
| [kmods-bundle.Containerfile](kmods-bundle.Containerfile) | `scratch` | Aggregates compiled multi-arch ZFS RPM trees into a unified distribution container | AlmaLinux | `.github/workflows/container-kmods.yml` (bundle job) | Emits `ghcr.io/braccae/kmods:latest` containing `/zfs/`. |
| `test.Containerfile` | Configurable | Ephemeral test container definition for local validation | AlmaLinux | **None** | Explicitly git-ignored. Used for scratch builds. |
| [webtop.Containerfile](webtop.Containerfile) | `ghcr.io/ublue-os/bazzite:stable-45` | Containerized remote KDE Wayland desktop accessible over HTTP via Selkies | Bazzite | `.github/workflows/container-webtop.yml` | Experimental rootless desktop streaming container. Selkies 2.1 (pixelflux compositor, pcmflux audio), all units opt-in at boot. |
| [workstation.Containerfile](workstation.Containerfile) | `ghcr.io/ublue-os/bazzite:stable-45` | Primary desktop workstation image with KDE, ZFS, and virtualization tools | Bazzite | `.github/workflows/container-workstation.yml` | Production image; the previous modification freeze was lifted (migration to AlmaLinux is shelved). |
| [workstation-alma.Containerfile](workstation-alma.Containerfile) | `ghcr.io/braccae/alma:latest` | Bare-bones KDE Plasma 6 GUI base (Plasma Login Manager, Flatpak/Discover, hardware/filesystem/codec support) | AlmaLinux | `.github/workflows/container-workstation-alma.yml` | Base for derived GUI variants; applications come from Flatpak/AppImage. |
| [webtop-alma.Containerfile](webtop-alma.Containerfile) | `ghcr.io/braccae/workstation-alma:workstation-alma` | Rootless KDE Plasma desktop streamed over HTTP with Selkies 2.1, published through pasta on port 30000 | AlmaLinux | `.github/workflows/container-webtop-alma.yml` | Derived from `workstation-alma`; no browser beyond Konqueror, no nginx. |

---

## Detailed Variant Specifications

### AlmaLinux Family (11 Containerfiles)

1. **[Containerfile](Containerfile) (Base)**
   - **Build Source**: `FROM quay.io/almalinuxorg/almalinux-bootc:10 AS base` (Line 2).
   - **Published Tag**: `ghcr.io/braccae/alma:latest`.
   - **Role**: Foundational bootc base for all Alma derivatives. Integrates Tailscale, the Cloudflare WARP client (installed, disabled by default), Cockpit management plugins, EPEL/RPM Fusion repositories, ZFS module ingestion, and rootless Podman user provisioning.
   - **Overlay**: Copies `rootfs/non_btrfs/` and `rootfs/common/`.

2. **[dockerhost.Containerfile](dockerhost.Containerfile)**
   - **Build Source**: `FROM ghcr.io/braccae/alma:latest as base`.
   - **Role**: Optimized Docker runtime environment. Installs Docker CE, containerd, and builds the Cockpit Docker management module from source.

3. **[dx.Containerfile](dx.Containerfile)**
   - **Build Source**: `FROM ghcr.io/braccae/alma:latest AS base`.
   - **Role**: Lightweight developer image equipped with Podman, Docker CLI compatibility, Compose, and the dx-only Nix stack (installed with every unit disabled; `just setup-nix` opts in), plus transient `/etc` overlay synchronization.
   - **Overlay**: `rootfs/dx/` (Nix units, config and tmpfiles) on top of the inherited `rootfs/common/`.
   - **CI Note**: Built and published by `.github/workflows/container-dx.yml` as `ghcr.io/braccae/alma:dx`.

4. **[hci.Containerfile](hci.Containerfile)**
   - **Build Source**: `FROM ghcr.io/braccae/alma:latest`.
   - **Role**: Hyperconverged infrastructure host. Bundles QEMU/KVM hardware virtualization, libvirt daemon drivers, Cockpit Machines web UI, Samba file sharing, and 45Drives identities/sharing extensions.
   - **Overlay**: Copies `rootfs/hci/`.

5. **[installer.Containerfile](installer.Containerfile)**
   - **Build Source**: `ARG installer_base=ghcr.io/braccae/coreos:workstation`, `FROM $installer_base`.
   - **Role**: Utility environment providing Anaconda installer binaries, dracut network tooling, and Lorax templates used to produce bootable installation media.

6. **[k3s.Containerfile](k3s.Containerfile)**
   - **Build Source**: `FROM ghcr.io/braccae/alma:latest`.
   - **Role**: Single-binary Kubernetes host. Pre-configures k3s SELinux policy RPM and installs the official k3s binary into `/usr/bin`.

7. **[kmods.Containerfile](kmods.Containerfile)**
   - **Build Source**: `ARG BASE_IMAGE=quay.io/almalinuxorg/almalinux-bootc:10`, `FROM ${BASE_IMAGE} AS kmods-builder`.
   - **Role**: Kernel module compiler. Clones OpenZFS source, compiles the ZFS kmods against target kernel headers, signs the binaries with the Secure Boot MOK key (when the `LOCALMOK` secret is provided), writes `kernel-version.txt`, and emits a minimal scratch container with RPM artifacts.

8. **[kmods-bundle.Containerfile](kmods-bundle.Containerfile)**
   - **Build Source**: `FROM scratch`.
   - **Role**: Aggregator image. Copies multi-architecture directory trees (`zfs/alma/amd64/`, `zfs/alma/arm64/`, `zfs/bazzite/amd64/`) into a single container tag (`ghcr.io/braccae/kmods:latest`) consumed by downstream builds.

9. **`test.Containerfile`**
   - **Build Source**: User-configurable.
   - **Role**: Local developer scratchpad. Git-ignored in `.gitignore` to prevent accidental commits of local experimentation.

10. **[workstation-alma.Containerfile](workstation-alma.Containerfile)**
    - **Build Source**: `FROM ghcr.io/braccae/alma:latest`.
    - **Role**: Bare-bones KDE Plasma 6 GUI base. Installs the KDE Plasma Workspaces environment from EPEL, Plasma Login Manager (Wayland), Flatpak + Discover Flatpak backend, Konqueror, Dolphin/Dolphin plugins, and the hardware/filesystem/codec layer that cannot come from Flatpak/AppImage: Intel VA-API, Mesa/Vulkan, full firmware breadth (GPU, Intel Wi-Fi, USB Wi-Fi, WWAN, DVB, Intel camera), dual-vendor CPU microcode, `NetworkManager-wifi`/`-bluetooth`/`-wwan`, ModemManager, fingerprint/sensor/Thunderbolt/smartcard support, CUPS driverless printing and SANE/airscan scanning, exFAT/NTFS/APFS, MTP, iOS, Samba/CIFS, `distrobox`, and game controllers via ELRepo `kmod-game-controllers`. Applications, dev tooling, virtualization, and gaming belong in derived variants.
    - **Overlay**: Copies `rootfs/workstation-alma/`.
    - **CI Note**: Automated CI workflow `.github/workflows/container-workstation-alma.yml`.

11. **[webtop-alma.Containerfile](webtop-alma.Containerfile)**
    - **Build Source**: `FROM ghcr.io/braccae/workstation-alma:workstation-alma` (overridable with `ARG BASE_IMAGE`).
    - **Role**: Rootless remote KDE Plasma 6 desktop streamed with Selkies 2.1. Inherits Plasma, Flatpak/Discover, portals, PipeWire and the VA-API/Vulkan stack from `workstation-alma`; adds the Selkies venv, EL10-built input/V4L2/fake-udev interposers, patched `plasma-nm`, a `core` user, and the KDE session overlay.
    - **Session model**: systemd is PID 1. Selkies/pixelflux owns `wayland-1`, KWin nests on it (`wayland-0` + Xwayland), and plasmashell runs inside. Selkies serves its own bundled dashboard; there is no nginx. Pasta publishes `127.0.0.1:30000` to container port 3000 with a fixed container address (`192.0.2.2/24`).
    - **Browsers**: Konqueror only. No Firefox/Chromium RPM or Flatpak is installed automatically; Flatpak/Discover are available for manual installs.
    - **Overlay**: Copies `rootfs/webtop-alma/`.
    - **CI Note**: Automated CI workflow `.github/workflows/container-webtop-alma.yml`.

---

### Bazzite Family (2 Containerfiles)

11. **[webtop.Containerfile](webtop.Containerfile)**
    - **Build Source**: `FROM ghcr.io/ublue-os/bazzite:stable-45 as base`.
    - **Role**: Browser-accessible KDE Wayland desktop streaming environment running inside an unprivileged rootless container. Selkies 2.1 provides the compositor (pixelflux) and audio engine (pcmflux); nginx reverse-proxies the dashboard and websocket on port 3000, and KWin runs nested on Selkies' compositor.
    - **Overlay**: Copies `rootfs/common/` and `rootfs/webtop/`.
    - **CI Note**: Automated CI workflow `.github/workflows/container-webtop.yml`.

12. **[workstation.Containerfile](workstation.Containerfile)**
    - **Build Source**: `FROM ghcr.io/ublue-os/bazzite:stable-45 AS base`.
    - **Role**: Primary desktop workstation operating system with KDE Plasma, ZFS filesystem support via kmods, virtualization tools, and development tooling.
    - **Overlay**: Copies `rootfs/btrfs_config/` and `rootfs/workstation/`.
    - **Production image**: a live machine depends on this specification, so changes must be verified in a VM before publishing. The former modification freeze was lifted when the AlmaLinux migration was shelved.

---

## CI Workflow Cross-Reference

| Workflow File | Target Containerfile | Trigger Branches / Conditions | Downstream Triggers |
| :--- | :--- | :--- | :--- |
| `.github/workflows/container.yml` | [Containerfile](Containerfile) | Push to `main`, `Containerfile`, `rootfs/**` | Triggers downstream image builds |
| `.github/workflows/container-dockerhost.yml` | [dockerhost.Containerfile](dockerhost.Containerfile) | Push to `main`, `dockerhost.Containerfile` | None |
| `.github/workflows/container-hci.yml` | [hci.Containerfile](hci.Containerfile) | Push to `main`, `hci.Containerfile`, `rootfs/hci/**` | None |
| `.github/workflows/container-installer.yml` | [installer.Containerfile](installer.Containerfile) | Push to `main`, `installer.Containerfile` | None |
| `.github/workflows/container-k3s.yml` | [k3s.Containerfile](k3s.Containerfile) | Push to `main`, `k3s.Containerfile` | None |
| `.github/workflows/container-kmods.yml` | [kmods.Containerfile](kmods.Containerfile)<br>[kmods-bundle.Containerfile](kmods-bundle.Containerfile) | Push to `main`, `kmods*.Containerfile`, `build-zfs.sh` | Dispatches `container.yml` and `container-workstation.yml` |
| `.github/workflows/container-workstation.yml` | [workstation.Containerfile](workstation.Containerfile) | Push to `main`, `workstation.Containerfile`, `rootfs/workstation/**` | None |
| `.github/workflows/container-workstation-alma.yml` | [workstation-alma.Containerfile](workstation-alma.Containerfile) | Push to `main`, `workstation-alma.Containerfile`, `rootfs/workstation-alma/**` | Triggers `container-webtop-alma.yml` |
| `.github/workflows/container-webtop-alma.yml` | [webtop-alma.Containerfile](webtop-alma.Containerfile) | Push to `main`, `webtop-alma.Containerfile`, `webtop-alma.container`, `rootfs/webtop-alma/**`, `build/plasma-nm/**`, `build/justfile` | None |
| `.github/workflows/container-dx.yml` | [dx.Containerfile](dx.Containerfile) | Push to `main`, `dx.Containerfile`, `rootfs/common/**` | None |
| `.github/workflows/container-webtop.yml` | [webtop.Containerfile](webtop.Containerfile) | Push to `main`, `webtop.Containerfile`, `rootfs/webtop/**` | None |
