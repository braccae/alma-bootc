ARG KMODS_IMAGE=localhost/kmods:latest
FROM quay.io/almalinuxorg/almalinux-bootc:10 AS base

FROM ${KMODS_IMAGE} AS kmods

# --- krun guest kernel (libkrunfw) builder ----------------------------------
# Compiled in its own stage so the kernel toolchain (gcc, flex, bison, libelf)
# never reaches the final image. The pins live in krun-kernel/krun.env.
# See krun-kernel/README.md.
FROM quay.io/almalinuxorg/almalinux-bootc:10 AS krunfw-builder
RUN dnf install -y \
        bc \
        bison \
        cpio \
        curl \
        diffutils \
        elfutils-libelf-devel \
        findutils \
        flex \
        gawk \
        gcc \
        git \
        gzip \
        make \
        perl \
        python3 \
        python3-pip \
        tar \
    && dnf clean all \
    && python3 -m pip install --no-cache-dir --target /opt/krun-python pyelftools
ENV PYTHONPATH=/opt/krun-python
WORKDIR /krun-kernel
COPY krun-kernel/build.sh krun-kernel/config-krun.fragment krun-kernel/krun.env ./
RUN JOBS="$(nproc)" ./build.sh \
    && install -d /krunfw \
    && cp out/libkrunfw.so.*.* /krunfw/ \
    && so="$(basename /krunfw/libkrunfw.so.*.*)" \
    && readelf -d "/krunfw/${so}" | sed -n 's/.*SONAME.*\[\(libkrunfw\.so\.[0-9]*\)\].*/\1/p' > /krunfw/abi \
    && test -s /krunfw/abi

FROM base AS final
ARG TARGETARCH
LABEL containers.bootc 1

# --- Repositories & build runner (just) -------------------------------------
# Bootstrap EPEL + `just` first, then configure RPMFusion, Tailscale, WARP,
# CrowdSec, and Wazuh repos via build/justfile.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    --mount=type=bind,source=repos,target=/tmp/repos \
    dnf install -y --nogpgcheck \
        "https://dl.fedoraproject.org/pub/epel/epel-release-latest-$(rpm -E %rhel).noarch.rpm" && \
    dnf install -y just && \
    just -f /tmp/build.justfile setup-repos alma /tmp/repos && \
    just -f /tmp/build.justfile cleanup-dnf

# --- Core OS RPMs: base utilities, Cockpit, SELinux tools, Podman + krun ----
# Chained in one RUN so all RPM groups share a single DNF metadata pass.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile install-base-packages && \
    just -f /tmp/build.justfile install-cockpit base && \
    just -f /tmp/build.justfile install-selinux-tools && \
    just -f /tmp/build.justfile install-podman-krun && \
    just -f /tmp/build.justfile cleanup-dnf

# --- krun guest kernel (libkrunfw) ------------------------------------------
# Built in the krunfw-builder stage above; only the shared library is copied
# here. The stock libkrunfw guest kernel has nf_tables but no x_tables, which
# breaks Docker's iptables-nft path inside krun VMs. libkrun dlopens
# libkrunfw.so.<abi> at runtime, so the SONAME symlink chain is the runtime
# contract; `abi` is written by the builder stage.
COPY --from=krunfw-builder /krunfw/ /usr/lib64/
RUN set -e; \
    so="$(basename /usr/lib64/libkrunfw.so.*.*)"; \
    abi="$(cat /usr/lib64/abi)"; \
    rm -f /usr/lib64/abi; \
    ln -sf "${so}" "/usr/lib64/${abi}"; \
    ln -sf "${abi}" /usr/lib64/libkrunfw.so; \
    (restorecon -RF /usr/lib64/libkrunfw.so* || true); \
    ldconfig; \
    krun_abi="$(grep -ao 'libkrunfw\.so\.[0-9]*' /usr/lib64/libkrun.so.1 | head -1)"; \
    if [ "${krun_abi}" != "${abi}" ]; then \
        echo "libkrun expects ${krun_abi}, installed ${abi}; update krun-kernel/krun.env" >&2; \
        exit 1; \
    fi; \
    ldconfig -p | grep -qF "${abi}"

# --- Third-party security & networking RPMs (Wazuh, CrowdSec, WARP) ---------
# Separated from core OS RPMs so third-party repo updates don't invalidate the
# core OS layer; warp-svc is left disabled until an operator opts in.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile install-wazuh && \
    just -f /tmp/build.justfile install-crowdsec && \
    just -f /tmp/build.justfile install-cloudflare-warp false && \
    just -f /tmp/build.justfile cleanup-dnf

# --- OpenBao agent (EPEL; packaged server unit masked) ----------------------
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile install-openbao && \
    just -f /tmp/build.justfile cleanup-dnf

# --- firewalld-dbus-rest API daemon (mTLS, OpenBao-issued certificates) -----
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile install-firewalld-rest "${TARGETARCH}"

# --- Upstream CLI installers (uv, rclone, Hermes Agent CLI) -----------------
# HERMES_HOME is baked into the image env so the sealed dependency environment
# resolves for a bare `podman run ... hermes`, not just a login shell.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile install-uv && \
    just -f /tmp/build.justfile install-rclone && \
    just -f /tmp/build.justfile install-hermes
ENV HERMES_HOME=/usr/local/lib/hermes-agent

# --- ZFS kernel modules, Cockpit ZFS Manager, and initramfs rebuild ---------
# Bind-mount the prebuilt kmods tree so RPMs are never copied into a layer.
# install-zfs-kmods runs depmod and rebuild-initramfs only when kmods match
# the active kernel.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    --mount=type=bind,from=kmods,source=/zfs/alma,target=/tmp/kmods \
    just -f /tmp/build.justfile install-zfs-kmods "/tmp/kmods/${TARGETARCH}" "Alma ${TARGETARCH}" && \
    just -f /tmp/build.justfile install-cockpit zfs && \
    just -f /tmp/build.justfile cleanup-dnf

# --- sshd host-key SELinux policy -------------------------------------------
# The image keeps host keys at /var/lib/sshd (persistent /var), which the stock
# targeted policy does not label. Compile and install the context-only module
# so /var/lib/sshd is labelled etc_t and generated keys transition to sshd_key_t.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    --mount=type=bind,source=build/selinux/sshd,target=/tmp/sshd-selinux \
    just -f /tmp/build.justfile install-selinux-module /tmp/sshd-selinux sshd /var/lib/sshd

# --- Local rootfs overlays (late for optimal layer caching) -----------------
COPY rootfs/non_btrfs/ /
COPY rootfs/common/ /

# --- Final configuration, factory /etc snapshot, and bootc lint -------------
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    chmod +x /usr/sbin/setup-podman-user /usr/sbin/openbao-enroll-firewalld-rest && \
    systemctl enable firewalld.service tailscaled podman.socket etc-overlay-sync.service \
        openbao-container-trust.service openbao-container-trust.path \
        openbao-host-identity.service openbao-agent@host.service \
        openbao-cert-install@host.service openbao-cert-install@host.path \
        openbao-agent@firewalld-rest.service \
        openbao-cert-install@firewalld-rest.service \
        openbao-cert-install@firewalld-rest.path \
        firewalld-dbus-rest.service && \
    just -f /tmp/build.justfile snapshot-factory-etc && \
    bootc container lint

ENTRYPOINT [ "/sbin/init" ]