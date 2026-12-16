#!/usr/bin/env bash
# Webtop (Alma) session launcher — KDE Plasma nested in Selkies' compositor.
#
# This unit runs as root so it can fix /dev/dri permissions and prepare the
# runtime directory, then drops to `core` for the actual session. The session
# model is the same as the current Fedora webtop and the Alma prototype:
# selkies/pixelflux owns wayland-1, KWin nests on it (wayland-0 + Xwayland),
# and plasmashell runs inside that session.
#
# startplasma-wayland is deliberately not used: in a container it asks the user
# systemd manager to start plasma-workspace-wayland.target, and a restart is
# refused ("TransactionIsDestructive"), leaving KWin without a session.
set -euo pipefail

export HOME="${HOME:-/home/core}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/1000}"
export XDG_CURRENT_DESKTOP=KDE
export XDG_SESSION_TYPE=wayland
export XDG_MENU_PREFIX=plasma-
export KDE_FULL_SESSION=true
export KDE_SESSION_VERSION=6
export QT_QPA_PLATFORM=wayland
export SHELL=/bin/bash
export MOZ_ENABLE_WAYLAND=0
export KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
export DISPLAY=:0

# Flatpak-installed applications export their desktop entries under these
# paths. A systemd service does not source /etc/profile.d/flatpak.sh, so add
# them explicitly for the KDE menu. This does not install anything.
for flatpak_dir in /var/lib/flatpak/exports/share "$HOME/.local/share/flatpak/exports/share"; do
    case ":${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:" in
        *":${flatpak_dir}:"*) ;;
        *) XDG_DATA_DIRS="${flatpak_dir}:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}" ;;
    esac
done
export XDG_DATA_DIRS

# --- streaming server settings ---------------------------------------------
export PIXELFLUX_WAYLAND=true
# Cloudflare TURN from the quadlet's [Container] Environment=CF_TURN_ID/CF_TURN_KEY.
# Map them to Selkies' native Cloudflare TURN settings and prefer WebRTC when
# both are present (an explicit SELKIES_MODE in session.env still wins).
CF_TURN_ID="${CF_TURN_ID:-}"
CF_TURN_KEY="${CF_TURN_KEY:-}"
if [ -n "$CF_TURN_ID" ] && [ -n "$CF_TURN_KEY" ]; then
    export SELKIES_ENABLE_CLOUDFLARE_TURN=true
    export SELKIES_CLOUDFLARE_TURN_TOKEN_ID="$CF_TURN_ID"
    export SELKIES_CLOUDFLARE_TURN_API_TOKEN="$CF_TURN_KEY"
    export SELKIES_MODE="${SELKIES_MODE:-webrtc}"
fi
export SELKIES_MODE="${SELKIES_MODE:-websockets}"
# Bind all interfaces so a plain `podman run -p 3000:3000` works too. When
# SELKIES_UNIX_SOCKET is set (socket-activated rootless mode), bind that Unix
# socket instead of TCP.
if [ -n "${SELKIES_UNIX_SOCKET:-}" ]; then
    export SELKIES_UNIX_SOCKET
else
    export SELKIES_ADDR="${SELKIES_ADDR:-0.0.0.0}"
    export SELKIES_PORT="${SELKIES_PORT:-3000}"
fi
# The host socket is bound to 127.0.0.1 by default, so no browser login is
# required. Set SELKIES_ENABLE_BASIC_AUTH=true in session.env when publishing
# the port beyond the host.
export SELKIES_ENABLE_BASIC_AUTH="${SELKIES_ENABLE_BASIC_AUTH:-false}"
export SELKIES_BASIC_AUTH_PASSWORD="${SELKIES_BASIC_AUTH_PASSWORD:-}"
# H.264 is the only codec every browser can decode. Override when all clients
# support HEVC or another codec.
export SELKIES_ENCODER="${SELKIES_ENCODER:-h264enc}"
export SELKIES_RATE_CONTROL_MODE="${SELKIES_RATE_CONTROL_MODE:-crf,cbr}"
# The nested-KWin session cannot grow a screen (KWin refuses the
# zkde_screencast virtual output), so hide the "add screen" section instead of
# offering a button that always errors.
export SELKIES_UI_SIDEBAR_SHOW_SCREEN_SETTINGS="${SELKIES_UI_SIDEBAR_SHOW_SCREEN_SETTINGS:-false}"
# Native interposers built against EL10 in the image.
export SELKIES_INTERPOSER=/usr/lib/selkies_input_interposer.so
export SELKIES_WEBCAM_INTERPOSER=/usr/lib/selkies_v4l2_interposer.so
if [ ! -e /dev/dri/renderD128 ]; then
    export SELKIES_USE_CPU=true
fi

# --- runtime sockets --------------------------------------------------------
# /tmp/.X11-unix is usually created by tmpfiles as root; a non-root service
# cannot chmod it, so treat all of this as best effort.
rm -f /tmp/.X11-unix/X0 2>/dev/null || true
mkdir -p /tmp/.X11-unix 2>/dev/null || true
chmod 1777 /tmp/.X11-unix 2>/dev/null || true
mkdir -p "$XDG_RUNTIME_DIR"
chown core:core "$XDG_RUNTIME_DIR" 2>/dev/null || true
rm -f "$XDG_RUNTIME_DIR"/wayland-*
chmod 0700 "$XDG_RUNTIME_DIR" 2>/dev/null || true

# Rendering device permissions. Rootless Podman maps the container root to the
# host user, so chown may be refused; renderD* is normally 0666 anyway.
for dev in /dev/dri/renderD*; do
    [ -e "$dev" ] || continue
    chown core:video "$dev" 2>/dev/null || true
    chmod 660 "$dev" 2>/dev/null || true
done

# --- audio: use the user manager's PipeWire units ---------------------------
# workstation-alma enables pipewire.socket, pipewire-pulse.socket and
# wireplumber.service for the lingering user. Starting another PipeWire here
# races with them: the pulse socket ends up owned by a client with no live core
# and pactl times out. Start/reset the user units first, then let the session
# wait for their sockets. The fallback below only runs if they never appear.
audio_user() {
    setpriv --reuid=core --regid=core --init-groups -- \
        env XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus" \
            systemctl --user "$@" 2>/dev/null || true
}
if [ -S "$XDG_RUNTIME_DIR/bus" ]; then
    audio_user reset-failed pipewire.socket pipewire.service \
        pipewire-pulse.socket pipewire-pulse.service wireplumber.service
    audio_user start pipewire.socket pipewire-pulse.socket wireplumber.service
fi

# --- session (unprivileged user, private session bus) ----------------------
# The session shell deliberately runs without `set -u`: KDE's own
# plasma-workspace env scripts reference unset variables and would abort.
#
# exec (rather than a background pipeline) makes systemd's MainPID the session
# itself, and guarantees the whole desktop runs under `core`. Logs are copied
# to /tmp/webtop.log by tee and also reach the journal.
rm -f /tmp/webtop.log
exec setpriv --reuid=core --regid=core --init-groups -- dbus-run-session bash -c '
set -eo pipefail
exec > >(tee /tmp/webtop.log) 2>&1
export XDG_RUNTIME_DIR=/run/user/1000
export KDE_SESSION_UID="$(id -u)"

mkdir -p "$HOME/.config"

# Plasma environment scripts.
for ENV_SCRIPT in /etc/xdg/plasma-workspace/env/*.sh "$HOME"/.config/plasma-workspace/env/*.sh; do
    [ -r "$ENV_SCRIPT" ] && . "$ENV_SCRIPT"
done

kbuildsycoca6 > /dev/null 2>&1 || true

# --- audio: PipeWire only ---------------------------------------------------
# Prefer the user-manager stack started above. Only fall back to a
# session-local stack if its sockets never appear.
for _ in $(seq 1 100); do [ -S "$XDG_RUNTIME_DIR/pipewire-0" ] && break; sleep 0.1; done
if [ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ]; then
    echo "user PipeWire unavailable; starting a session-local stack" >&2
    pipewire &
    for _ in $(seq 1 100); do [ -S "$XDG_RUNTIME_DIR/pipewire-0" ] && break; sleep 0.1; done
fi
for _ in $(seq 1 100); do [ -S "$XDG_RUNTIME_DIR/pulse/native" ] && break; sleep 0.1; done
if [ ! -S "$XDG_RUNTIME_DIR/pulse/native" ]; then
    LD_PRELOAD= wireplumber &
    pipewire-pulse &
    for _ in $(seq 1 100); do [ -S "$XDG_RUNTIME_DIR/pulse/native" ] && break; sleep 0.1; done
fi

# --- selkies: built-in compositor and dashboard on wayland-1 ---------------
if [ -n "${SELKIES_UNIX_SOCKET:-}" ]; then
    selkies_listen=(--unix-socket="$SELKIES_UNIX_SOCKET")
else
    selkies_listen=(--addr="$SELKIES_ADDR" --port="$SELKIES_PORT")
fi
/opt/selkies/bin/selkies "${selkies_listen[@]}" \
    --mode="$SELKIES_MODE" &
SELKIES_PID=$!

for _ in $(seq 1 600); do [ -S "$XDG_RUNTIME_DIR/wayland-1" ] && break; sleep 0.1; done
if [ ! -S "$XDG_RUNTIME_DIR/wayland-1" ]; then
    echo "selkies compositor socket wayland-1 never appeared" >&2
    exit 1
fi

# --- KWin nested on wayland-1 ----------------------------------------------
WAYLAND_DISPLAY=wayland-1 kwin_wayland --no-lockscreen --xwayland &
KWIN_PID=$!

for _ in $(seq 1 600); do [ -S "$XDG_RUNTIME_DIR/wayland-0" ] && break; sleep 0.1; done
if [ ! -S "$XDG_RUNTIME_DIR/wayland-0" ]; then
    echo "KWin wayland socket wayland-0 never appeared" >&2
    exit 1
fi
export WAYLAND_DISPLAY=wayland-0
dbus-update-activation-environment --all 2>/dev/null || true

# --- secrets: KWallet + Secret Service compatibility -----------------------
if [ -x /usr/bin/kwalletd6 ]; then
    kwalletd6 &
fi
if [ -x /usr/bin/ksecretd ]; then
    ksecretd &
fi

# --- polkit agent ----------------------------------------------------------
for agent in \
    /usr/libexec/kf6/polkit-kde-authentication-agent-1 \
    /usr/libexec/polkit-kde-authentication-agent-1 \
    /usr/lib/libexec/polkit-kde-authentication-agent-1; do
    if [ -x "$agent" ]; then
        "$agent" &
        break
    fi
done

# --- desktop ---------------------------------------------------------------
kcminit_startup &
kded6 &
xembedsniproxy &
gmenudbusmenuproxy &
plasmashell &
PLASMA_PID=$!

for _ in $(seq 1 300); do
    if dbus-send --session --print-reply --dest=org.freedesktop.DBus \
        /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner \
        string:org.kde.plasmashell 2>/dev/null | grep -q true; then
        break
    fi
    sleep 0.1
done
xdg-user-dirs-update || true
command -v xhost >/dev/null 2>&1 && xhost +si:localuser:root >/dev/null 2>&1 || true

for ENTRY in "$HOME"/.config/autostart/*.desktop; do
    [ -f "$ENTRY" ] || continue
    grep -q "^Hidden=true" "$ENTRY" && continue
    ENTRY_CMD=$(grep -m1 "^Exec=" "$ENTRY" | cut -d= -f2- | sed "s/ %[a-zA-Z]//g")
    [ -n "$ENTRY_CMD" ] && bash -c "$ENTRY_CMD" &
done

wait "$PLASMA_PID"
kill "$KWIN_PID" "$SELKIES_PID" 2>/dev/null || true
'
