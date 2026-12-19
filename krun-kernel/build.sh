#!/usr/bin/env bash
# Build libkrunfw with the krun guest-kernel fragment applied.
#
# Pinned via krun.env (currently libkrunfw v5.6.4, ABI 5, guest kernel
# 6.12.115) on purpose: the hosts ship libkrun ABI 5. Do not track main
# (ABI 6) until libkrun is bumped.
#
# Usage:
#   ./build.sh                 # native arch
#   ARCH=aarch64 ./build.sh    # cross arch (needs aarch64 cross toolchain)
#
# Environment overrides: LIBKRUNFW_VERSION, KERNEL_VERSION, SRC, OUT, JOBS, ARCH.
set -euo pipefail

LIBKRUNFW_VERSION="${LIBKRUNFW_VERSION:-}"
KERNEL_VERSION="${KERNEL_VERSION:-}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Pins live in krun.env; explicit environment variables win.
pin() {
    sed -n "s/^$1=//p" "${HERE}/krun.env" 2>/dev/null | tail -1
}
LIBKRUNFW_VERSION="${LIBKRUNFW_VERSION:-$(pin LIBKRUNFW_VERSION)}"
LIBKRUNFW_VERSION="${LIBKRUNFW_VERSION:-5.6.4}"
KERNEL_VERSION="${KERNEL_VERSION:-$(pin KERNEL_VERSION)}"
KERNEL_VERSION="${KERNEL_VERSION:-6.12.115}"

SRC="${SRC:-${HERE}/libkrunfw}"
OUT="${OUT:-${HERE}/out}"
FRAGMENT="${HERE}/config-krun.fragment"
JOBS="${JOBS:-$(nproc)}"

ARCH="${ARCH:-$(uname -m)}"
case "${ARCH}" in
    x86_64|amd64)  GUESTARCH="x86_64" ;;
    aarch64|arm64) GUESTARCH="aarch64" ;;
    *) echo "error: unsupported ARCH '${ARCH}'" >&2; exit 1 ;;
esac

mkdir -p "${OUT}"

if [ ! -f "${SRC}/Makefile" ]; then
    rm -rf "${SRC}"
    git clone --depth 1 --branch "v${LIBKRUNFW_VERSION}" \
        https://github.com/libkrun/libkrunfw.git "${SRC}"
fi

KERNEL_SRC="${SRC}/linux-${LIBKRUNFW_VERSION}-${KERNEL_VERSION}"

# The upstream Makefile downloads the kernel with a bare curl, which GitHub
# rate-limits (HTTP 429) often enough to break CI. Clone the tag instead (git
# over HTTPS is not affected) and run make with -o so it never touches it.
if [ ! -d "${KERNEL_SRC}" ]; then
    echo "==> cloning kernel v${LIBKRUNFW_VERSION}-${KERNEL_VERSION}"
    git clone --depth 1 --branch "v${LIBKRUNFW_VERSION}-${KERNEL_VERSION}" \
        https://github.com/libkrun/linux.git "${KERNEL_SRC}"
    # Avoid a localversion suffix from setlocalversion in the build tree.
    rm -rf "${KERNEL_SRC}/.git"
fi

CONFIG="${SRC}/config-libkrunfw_${GUESTARCH}"
if [ ! -f "${CONFIG}" ]; then
    echo "error: ${CONFIG} not found" >&2
    exit 1
fi

# The libkrunfw Makefile normally copies this file to .config and runs
# olddefconfig. Appending the fragment means the last assignment wins and
# olddefconfig resolves dependencies - the same effect as merge_config.sh.
cp -f "${CONFIG}" "${CONFIG}.upstream"
trap 'mv -f "${CONFIG}.upstream" "${CONFIG}"' EXIT
cat "${FRAGMENT}" >> "${CONFIG}"

cp -f "${CONFIG}" "${KERNEL_SRC}/.config"
make -C "${KERNEL_SRC}" olddefconfig

# -o: the kernel tree is already prepared, never let make download it.
# The target name is relative to ${SRC}, so pass the basename (an absolute
# path does not match the make target and -o would be ignored).
make -C "${SRC}" -j"${JOBS}" -o "$(basename "${KERNEL_SRC}")"

SO="${SRC}/libkrunfw.so.${LIBKRUNFW_VERSION}"
if [ ! -f "${SO}" ]; then
    echo "error: ${SO} not found" >&2
    exit 1
fi

# --- assertions -------------------------------------------------------------
# Capture command output before grep -q: under `set -o pipefail`, grep -q
# exiting early sends SIGPIPE to readelf/grep and fails the pipeline.
dyn="$(readelf -d "${SO}")"
grep -q 'SONAME.*libkrunfw\.so\.5' <<< "${dyn}"

version_line="$(grep -a -m1 -o 'Linux version [^ ]*' "${SO}" || true)"
if [[ "${version_line}" != *"${KERNEL_VERSION}"* ]]; then
    echo "error: embedded kernel is '${version_line}', expected ${KERNEL_VERSION}" >&2
    exit 1
fi

KCONFIG="${KERNEL_SRC}/.config"
for sym in NETFILTER_XTABLES NFT_COMPAT NETFILTER_XT_MATCH_ADDRTYPE \
           NETFILTER_XT_MATCH_CONNTRACK NETFILTER_XT_MATCH_COMMENT \
           NETFILTER_XT_MATCH_MULTIPORT NETFILTER_XT_TARGET_MASQUERADE; do
    if ! grep -q "^CONFIG_${sym}=y$" "${KCONFIG}"; then
        echo "error: CONFIG_${sym} missing from ${KCONFIG}" >&2
        exit 1
    fi
done

cp -f "${SO}" "${OUT}/"
(
    cd "${OUT}"
    sha256sum "$(basename "${SO}")" > "$(basename "${SO}").sha256"
)
echo "==> built ${OUT}/$(basename "${SO}")"
