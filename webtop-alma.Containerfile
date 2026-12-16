# Webtop (Alma) — remote KDE Plasma desktop streamed with Selkies 2.1.
#
# This image is a derived variant of workstation-alma: it inherits Plasma 6.6.x,
# KWin, Discover, Flatpak, the portals, PipeWire, the VA-API/Vulkan stack and the
# only browser in the base (Konqueror). It deliberately adds no other browser.
#
# Architecture:
#   * systemd is PID 1.
#   * Selkies/pixelflux owns the outer compositor (wayland-1); KWin nests on it
#     (wayland-0 + Xwayland); plasmashell runs inside that session.
#   * Selkies 2.1 serves its own bundled web dashboard (selkies/selkies_web) and
#     websocket from the same aiohttp listener, so there is no nginx front-end.
#   * Ingress uses pasta port publishing: the host forwards 127.0.0.1:30000 to
#     container port 3000, where Selkies serves the dashboard and websocket.
#
# The Selkies native interposers are built against EL10 from the upstream
# addons/ sources instead of copying Fedora-built .so files into the image.
#
# Base image: published workstation-alma image. For a local build, pass
# --build-arg BASE_IMAGE=localhost/workstation-alma:test.
ARG BASE_IMAGE=ghcr.io/braccae/workstation-alma:workstation-alma
# Use the smaller Alma base (which workstation-alma itself is built on) for
# compile stages so buildah doesn't snapshot/commit the 13 GB desktop tree.
ARG BUILDER_IMAGE=ghcr.io/braccae/alma:latest

# --- Selkies native addons (input / webcam / fake udev) ---------------------
FROM ${BUILDER_IMAGE} AS selkies-addons

ARG SELKIES_VERSION=2.1.0

RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile build-selkies-addons "${SELKIES_VERSION}" && \
    just -f /tmp/build.justfile cleanup-dnf

# --- plasma-nm: treat the container uplink as wired -------------------------
FROM ${BUILDER_IMAGE} AS plasma-nm-builder

RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    --mount=type=bind,source=build/plasma-nm,target=/tmp/plasma-nm \
    just -f /tmp/build.justfile build-plasma-nm-el10 /tmp/plasma-nm && \
    just -f /tmp/build.justfile cleanup-dnf

# --- final webtop layer -----------------------------------------------------
FROM ${BASE_IMAGE}

LABEL containers.bootc 1

USER root

# --- Webtop-specific deps and patched plasma-nm -----------------------------
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    --mount=type=bind,from=plasma-nm-builder,source=/tmp/rpmbuild/RPMS,target=/tmp/plasma-nm-rpms \
    just -f /tmp/build.justfile install-webtop-alma-deps && \
    just -f /tmp/build.justfile install-plasma-nm /tmp/plasma-nm-rpms && \
    just -f /tmp/build.justfile cleanup-dnf

# --- Optional Cua KWin target helper (webtop-alma only) ---------------------
# Built against this image's KWin/Qt/KF6 development files and installed as
# KWin's cua_kwin_target_helper effect plugin. Not present in the Fedora
# webtop, workstation, or workstation-alma images.
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    --mount=type=bind,source=build/cua-kwin-target-helper,target=/tmp/cua-kwin-target-helper \
    just -f /tmp/build.justfile install-cua-kwin-target-helper /tmp/cua-kwin-target-helper && \
    just -f /tmp/build.justfile cleanup-dnf

# --- Selkies streaming server (from PyPI via uv; bundles web dashboard) -----
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile install-selkies 2.1.0 true

# --- Native interposers built against EL10 ----------------------------------
COPY --from=selkies-addons \
    /tmp/selkies/addons/input-interposer/selkies_input_interposer.so /usr/lib/
COPY --from=selkies-addons \
    /tmp/selkies/addons/v4l2-interposer/selkies_v4l2_interposer.so /usr/lib/
COPY --from=selkies-addons \
    /tmp/selkies/addons/fake-udev/libudev.so.1.0.0-fake /opt/lib/

# --- Local session overlay (late for optimal layer caching) -----------------
COPY rootfs/webtop-alma/ /

# --- Final configuration: core user, factory /etc sync, KDE defaults, units -
RUN --mount=type=bind,source=build/justfile,target=/tmp/build.justfile \
    just -f /tmp/build.justfile configure-webtop-alma && \
    just -f /tmp/build.justfile cleanup-dnf

RUN bootc container lint

ENTRYPOINT ["/usr/lib/systemd/systemd"]
