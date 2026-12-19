# Build System Architecture

This document describes the multi-stage Containerfile build pipelines, bootc validation mechanics, the kernel module distribution subsystem, internal build automation scripts, configuration files, and disk image generation recipes.

---

## Multi-Stage Containerfile Patterns

Multi-staging is utilized extensively across the repository to keep deployment container images minimal, decouple build tooling from runtime environments, and manage external dependencies cleanly.

### 1. Base AlmaLinux Multi-Stage Pipeline ([Containerfile](Containerfile))
The primary base image uses a four-stage build pipeline:

```mermaid
flowchart TD
    Base["Stage 1: base<br/>FROM quay.io/almalinuxorg/almalinux-bootc:10<br/>(Repositories, EPEL, Astral uv)"]
    Final["Stage 2: final<br/>FROM base AS final<br/>(Core system packages, Cockpit, DNF tools)"]
    Kmods["Stage 3: kmods<br/>FROM ${KMODS_IMAGE} AS kmods<br/>(Imports compiled ZFS RPMs)"]
    Assembly["Stage 4: Final Assembly<br/>FROM final<br/>(Install ZFS RPMs, depmod, dracut, rootfs overlays, bootc lint)"]

    Base --> Final
    Final --> Assembly
    Kmods -- "bind mount /zfs/alma -> /tmp/kmods" --> Assembly
```

Key stages:
- **`base`**: Initializes upstream AlmaLinux 10 repositories, EPEL, RPM Fusion, and installs Astral `uv` for isolated Python tool compilation.
- **`final`**: Installs core systemd services, Cockpit modules, and virtualization drivers.
- **`kmods`**: Parameterized import stage driven by `ARG KMODS_IMAGE=localhost/kmods:latest`.
- **Final Assembly**: Bind-mounts the kernel modules for the target architecture (`$TARGETARCH`), performs a kernel version compatibility check against `/tmp/kmods/<arch>/kernel-version.txt`, installs the matching ZFS RPMs, executes `depmod -a`, verifies the module resolves, runs `dracut -f`, copies filesystem overlays (`rootfs/non_btrfs/`, `rootfs/common/`), and runs `bootc container lint`.

### 2. Docker Host Multi-Stage Pipeline ([dockerhost.Containerfile](dockerhost.Containerfile))
- **Stage 1 (`base`)**: `FROM ghcr.io/braccae/alma:latest as base`.
- **Stage 2 (`builder`)**: Installs compilation dependencies (`nodejs`, `make`, `rpm-build`, `libappstream-glib`), clones `https://github.com/chabad360/cockpit-docker.git`, and builds the cockpit-docker RPM via `NODE_ENV=production make rpm`.
- **Stage 3 (`final`)**: Configures the upstream Docker CE repository, installs Docker engine packages, and installs the compiled Cockpit Docker RPM from the builder stage via a bind mount (`--mount=type=bind,from=builder,...`).

---

## Bootc Container Lint

Every bootable container image intended for bare-metal or virtualized installation must pass bootc validation during build time:

```dockerfile
RUN bootc container lint
```

Present in:
- [Containerfile](Containerfile#L166)
- [dx.Containerfile](dx.Containerfile#L15)
- [hci.Containerfile](hci.Containerfile#L89)
- [k3s.Containerfile](k3s.Containerfile#L34)

### Verification Contract
`bootc container lint` ensures the image adheres to the bootable container specification:
- `/usr` contains valid kernel modules and initramfs files matching the active kernel.
- State directories like `/var` and configuration directories like `/etc` are structured for ostree 3-way merging.
- No invalid hardlinks cross boundary directories.
- System initialization entries (such as `/sbin/init` or `/usr/lib/systemd/systemd`) are configured as valid entrypoints.

---

## Kernel Modules Architecture: `kmods.Containerfile` and `kmods-bundle.Containerfile`

Because upstream bootc distributions update kernels independently, kernel modules (specifically OpenZFS) cannot be compiled generically. This repository decouples kmod building from base image builds.

```mermaid
flowchart TD
    subgraph CI["GitHub Actions: container-kmods.yml"]
        subgraph Matrix["Build Matrix: kmods.Containerfile"]
            A1["Alma Linux (amd64)<br/>quay.io/almalinuxorg/almalinux-bootc:10"]
            A2["Alma Linux (arm64)<br/>quay.io/almalinuxorg/almalinux-bootc:10"]
        end
        Artifacts["Uploaded Artifacts:<br/>zfs-rpms-alma-amd64<br/>zfs-rpms-alma-arm64"]
        Bundle["Bundle Job: kmods-bundle.Containerfile<br/>FROM scratch<br/>COPY zfs/ /zfs/"]
    end

    Downstream["Downstream Image Build<br/>(Containerfile)"]

    Matrix --> Artifacts
    Artifacts --> Bundle
    Bundle -->|"ghcr.io/braccae/kmods:latest"| Downstream
```

### 1. `kmods.Containerfile`
- **Base**: `ARG BASE_IMAGE=quay.io/almalinuxorg/almalinux-bootc:10`
- **Mechanism**: Copies the MOK public key (`keys/mok/LOCALMOK.der`) and mounts the MOK private signing key via Buildah secret `--secret id=LOCALMOK`.
- Runs `build/scripts/build-zfs.sh` to compile OpenZFS against the specific kernel version in `BASE_IMAGE` and signs the resulting kernel modules.
- Records the compiled kernel version into `/tmp/zfs-rpms/kernel-version.txt`.
- Outputs a minimal scratch image containing `/zfs/`.

### 2. `kmods-bundle.Containerfile`
- Contains:
  ```dockerfile
  FROM scratch
  COPY zfs/ /zfs/
  ```
- In GitHub Actions (`.github/workflows/container-kmods.yml`), the `bundle` job downloads all matrix artifacts into:
  - `zfs/alma/amd64/`
  - `zfs/alma/arm64/`
- Assembles them into a single distribution image: `ghcr.io/braccae/kmods:latest`.

### 3. The `KMODS_IMAGE` Build ARG and Safe Ingestion
Downstream builds declare:
```dockerfile
ARG KMODS_IMAGE=localhost/kmods:latest
FROM ${KMODS_IMAGE} AS kmods
FROM final
ARG TARGETARCH
RUN --mount=type=bind,from=kmods,source=/zfs/alma,target=/tmp/kmods \
    just -f /tmp/build.justfile install-zfs-kmods "/tmp/kmods/${TARGETARCH}" "Alma ${TARGETARCH}"
```
`install-zfs-kmods` (in [build/justfile](build/justfile)) verifies that `/tmp/kmods/<arch>/kernel-version.txt` exists and matches the active kernel reported by `get-active-kernel`. On a match it installs the RPMs, runs `depmod`, verifies that `kmod-zfs` is installed and `modinfo` resolves the `zfs` module, and rebuilds the initramfs with dracut.

A missing bundle or a kernel mismatch **fails the build**. ZFS is a hard requirement of these images (HCI hosts boot from it), so a ZFS-less image must never be published. When upstream `almalinux-bootc:10` moves its kernel, re-run the Kmods Container workflow and then rebuild the downstream image.

---

## Build Automation: `build/justfile`

The [build/justfile](build/justfile) contains specialized modular recipes invoked inside the container build context. Fedora/Bazzite-specific recipes moved to the separate `fedora-bootc` repository:

- `get-active-kernel`: Finds the active kernel release directory under `/usr/lib/modules/*/` containing `vmlinuz`.
- `get-active-kernel-base`: Extracts the semver base string of the active kernel.
- `install-ansible`: Installs the Ansible automation engine, linter, and core collections.
- `install-cloudflare-warp`: Installs the Cloudflare WARP client and leaves `warp-svc` disabled (registration is an operator step). Creates `/var/opt` first because Bazzite's `/opt` is a symlink to `var/opt`.

---

## Build Scripts: `build/scripts/`

The [build/scripts/](build/scripts/) directory houses reusable shell and Python scripts:

- **`build-zfs.sh`**: Clones and builds OpenZFS RPMs. Auto-detects kernel header locations, configures kmod build parameters, generates RPM packages, and signs all `.ko` binaries using the provided MOK private key.
- **`get-latest-release.sh`**: Queries GitHub API to locate and download release assets by substring matching (used in [hci.Containerfile](hci.Containerfile) to fetch 45Drives Cockpit plugin RPMs).
- **`validate-selinux.py`**: Python script that parses targeted SELinux policies using `setfiles -c`. Tests policy files line-by-line against the system file context database to identify and isolate policy syntax errors before image deployment.
- **`wazuh-agent.sh`**: Configures Wazuh repositories and installs the host security agent.

---

## krun Guest Kernel: `krun-kernel/`

The base Alma image ships a custom `libkrunfw` guest kernel so that `krun` (crun in libkrun mode) can run Docker-in-Docker sandboxes with working iptables. The stock guest kernel enables `nf_tables` but not the `x_tables` compatibility layer, so dockerd fails with `failed to add jump rules to ipv4 NAT table ... addrtype ... missing kernel module`.

- [krun-kernel/krun.env](krun-kernel/krun.env) - pinned libkrunfw ABI, version and guest kernel version.
- [krun-kernel/config-krun.fragment](krun-kernel/config-krun.fragment) - kconfig fragment appended to the upstream defconfig. It sets `CONFIG_NETFILTER_XTABLES` explicitly because `CONFIG_NFT_COMPAT` only *depends on* it, plus the addrtype/conntrack/comment/multiport matches and the MASQUERADE target, and a small set of edge-case extras (XFS quota, WireGuard, macvlan/ipvlan/vxlan, ipset).
- [krun-kernel/build.sh](krun-kernel/build.sh) - clones libkrunfw at the pinned tag, applies the fragment, builds, and asserts the resulting SONAME, kernel version and required symbols.
- [Containerfile](Containerfile) builds it in the `krunfw-builder` stage and copies only `libkrunfw.so` into the final image, so the kernel toolchain (gcc/flex/bison/libelf) never reaches the image. The final stage recreates the SONAME symlinks and asserts that the ABI expected by `libkrun.so.1` matches - `libkrun.so.1` dlopens `libkrunfw.so.<abi>`, so the symlink chain is the runtime contract.
- [.github/workflows/update-krun-kernel.yml](.github/workflows/update-krun-kernel.yml) runs weekly: it resolves the newest libkrunfw in the pinned ABI line, rebuilds both architectures as a gate, and opens a PR updating `krun.env`.

See [krun-kernel/README.md](krun-kernel/README.md) for the full rationale and maintenance notes.

---

## Disk and Installer Image Configurations

Located in `build/`, these TOML configuration files define how `quay.io/centos-bootc/bootc-image-builder:latest` partitions and initializes bare-metal and VM disk images:

### 1. `build/config-img.toml` (VM Disk Configuration)
Used when generating `.qcow2` virtual machine disks:
```toml
[[customizations.user]]
name = "core"
key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBa+WBLGQyn4d/0y0Z2YIB/C7FXO0b7lGveWSAA3A7Zj"
groups = ["wheel"]

[[customizations.filesystem]]
mountpoint = "/"
minsize = "16 GiB"
```
Configures the default administrative user (`core`), injects the authorized Ed25519 public SSH key, grants passwordless sudo access via the `wheel` group, and sets a minimum root filesystem boundary of 16 GiB.

### 2. `build/config-iso.toml` (Installer ISO Configuration)
Used when generating bare-metal Anaconda bootc installation media:
```toml
[customizations.installer.modules]
enable = [
  "org.fedoraproject.Anaconda.Modules.Storage",
  "org.fedoraproject.Anaconda.Modules.Runtime",
  "org.fedoraproject.Anaconda.Modules.Network",
  "org.fedoraproject.Anaconda.Modules.Security",
  "org.fedoraproject.Anaconda.Modules.Services",
  "org.fedoraproject.Anaconda.Modules.Users",
  "org.fedoraproject.Anaconda.Modules.Timezone"
]

disable = [
  "org.fedoraproject.Anaconda.Modules.Subscription",
]
```
Enables essential Anaconda installer modules for automated storage partitioning, network initialization, and user creation, while explicitly disabling Red Hat enterprise subscription prompts.

---

## The `build-disk-image` Recipe

Defined in [justfile](justfile#L56), this recipe encapsulates the call to `bootc-image-builder`:

```bash
just build-disk-image [image='alma'] [image_tag='latest']
```

### Exact Execution Sequence
```bash
sudo podman pull ghcr.io/braccae/{{image}}:{{image_tag}}
sudo mkdir -p ./output/{{image}}/{{image_tag}}
sudo podman run \
    --rm \
    -it \
    --privileged \
    --pull=newer \
    --security-opt label=type:unconfined_t \
    -v ./build/config-img.toml:/config.toml:ro \
    -v ./output/{{image}}/{{image_tag}}:/output \
    -v /var/lib/containers/storage:/var/lib/containers/storage \
    quay.io/centos-bootc/bootc-image-builder:latest \
    --type qcow2 \
    --use-librepo=True \
    --rootfs xfs \
    ghcr.io/braccae/{{image}}:{{image_tag}}
sudo chown -fR ${SUDO_UID:-${CALLING_UID:-$(id -u)}}:${SUDO_GID:-${CALLING_GID:-$(id -g)}} ./output
```

Key arguments:
- `--privileged` & `--security-opt label=type:unconfined_t`: Required because `bootc-image-builder` creates loopback devices and mounts disk partitions inside the builder container.
- `-v /var/lib/containers/storage:/var/lib/containers/storage`: Reuses the host's container image cache, preventing repeated multi-gigabyte downloads.
- `--type qcow2`: Emits a QEMU copy-on-write disk image under `./output/<image>/<image_tag>/qcow2/disk.qcow2`.
- `--rootfs xfs`: Formats the sysroot with XFS (matching `rootfs/non_btrfs/` configuration).
- The companion recipe `just build-iso` uses `--type bootc-installer`, `--rootfs btrfs`, and `build/config-iso.toml`.
