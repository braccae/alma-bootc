#!/usr/bin/env bash
# Resolve the newest libkrunfw release for the pinned ABI and update krun.env.
#
# Used by .github/workflows/update-krun-kernel.yml. Within an ABI line this
# keeps the guest kernel current; a libkrun ABI bump is a deliberate, tested
# change (the base image build fails loudly if the ABI no longer matches).
#
# Usage: ./sync-upstream.sh [--write]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${HERE}/krun.env"

pin() {
    sed -n "s/^$1=//p" "${ENV_FILE}" | tail -1
}

ABI="$(pin LIBKRUNFW_ABI)"
CURRENT="$(pin LIBKRUNFW_VERSION)"
if [ -z "${ABI}" ] || [ -z "${CURRENT}" ]; then
    echo "error: LIBKRUNFW_ABI/LIBKRUNFW_VERSION missing from ${ENV_FILE}" >&2
    exit 1
fi

LATEST="$(git ls-remote --tags --refs https://github.com/libkrun/libkrunfw.git "refs/tags/v${ABI}.*" \
    | awk -F/ '{print $3}' \
    | sed 's/^v//' \
    | sort -V \
    | tail -1)"
if [ -z "${LATEST}" ]; then
    echo "error: no libkrunfw v${ABI}.* tags found" >&2
    exit 1
fi

KERNEL="$(curl -fsSL "https://raw.githubusercontent.com/libkrun/libkrunfw/v${LATEST}/Makefile" \
    | sed -n 's/^KERNEL_VERSION = //p')"
if [ -z "${KERNEL}" ]; then
    echo "error: could not read KERNEL_VERSION for libkrunfw v${LATEST}" >&2
    exit 1
fi

echo "pinned ABI:      ${ABI}"
echo "pinned version:  ${CURRENT}"
echo "latest version:  ${LATEST} (guest kernel ${KERNEL})"

if [ "${1:-}" = "--write" ]; then
    sed -i \
        -e "s/^LIBKRUNFW_VERSION=.*/LIBKRUNFW_VERSION=${LATEST}/" \
        -e "s/^KERNEL_VERSION=.*/KERNEL_VERSION=${KERNEL}/" \
        "${ENV_FILE}"
fi
