#!/usr/bin/env bash
set -euo pipefail

# Build a bootable UEFI qcow2 disk image with an LVM2 layout using
# `bootc install to-filesystem`.
#
# Partition & LVM layout:
#   GPT p1: 512M EFI System Partition (/boot/efi, FAT32)
#   GPT p2: 1G   /boot (ext4)
#   GPT p3: rest LVM2 PV -> VG (default: vg_alma)
#             - lv_root (/,    XFS,   default: 16G)
#             - lv_var  (/var, Btrfs, default: 100%FREE)
#   /etc remains inside / (standard bootc/ostree 3-way merge semantics).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

# Defaults (all overridable via environment variables or CLI flags)
IMAGE_REF="${IMAGE_REF:-ghcr.io/braccae/alma:dx}"
TARGET_IMGREF="${TARGET_IMGREF:-}"
OUTPUT_PATH="${OUTPUT_PATH:-./output/qcow2/disk.qcow2}"
DISK_SIZE="${DISK_SIZE:-36G}"
ROOT_SIZE="${ROOT_SIZE:-16G}"
VAR_SIZE="${VAR_SIZE:-100%FREE}"
VAR_MOUNT_OPTS="${VAR_MOUNT_OPTS:-defaults,noatime,compress=zstd:3}"
VG_NAME="${VG_NAME:-vg_alma}"
CONFIG_TOML="${CONFIG_TOML:-${REPO_ROOT}/build/config-img.toml}"
ADMIN_USER="${ADMIN_USER-__DEFAULT__}"
ADMIN_GROUPS="${ADMIN_GROUPS-__DEFAULT__}"
SSH_AUTHORIZED_KEY="${SSH_AUTHORIZED_KEY-__DEFAULT__}"
SKIP_PULL="${SKIP_PULL:-0}"
COMPRESS_QCOW2="${COMPRESS_QCOW2:-1}"
EXTRA_KARGS=()

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Build a UEFI bootable qcow2 disk image with an LVM2 layout (separate lv_root and
lv_var) using 'bootc install to-filesystem'. Must be run as root (sudo).

Options:
  --image REF          Container image reference (env: IMAGE_REF)
                       Default: ghcr.io/braccae/alma:dx
  --target-imgref REF  Target image reference recorded for future bootc
                       upgrades (env: TARGET_IMGREF). Defaults to --image.
  --output PATH        Output qcow2 file path (env: OUTPUT_PATH)
                       Default: ./output/qcow2/disk.qcow2
  --disk-size SIZE     Total sparse raw disk size (env: DISK_SIZE)
                       Default: 36G
  --root-size SIZE     LVM lv_root size (env: ROOT_SIZE)
                       Default: 16G
  --var-size SIZE      LVM lv_var size, fixed or %FREE (env: VAR_SIZE)
                       Default: 100%FREE
  --var-mount-opts OPT Mount options for Btrfs /var LV (env: VAR_MOUNT_OPTS)
                       Default: defaults,noatime,compress=zstd:3
  --vg-name NAME       LVM volume group name (env: VG_NAME)
                       Default: vg_alma
  --admin-user NAME    Admin username to provision (env: ADMIN_USER).
                       Defaults to [[customizations.user]] name in
                       build/config-img.toml (fallback: core). Empty disables.
  --admin-groups CSV   Comma-separated supplementary groups for admin user
                       (env: ADMIN_GROUPS). Defaults to config-img.toml
                       groups (fallback: wheel).
  --ssh-key KEY|FILE   SSH public key string or path to authorized_keys file
                       (env: SSH_AUTHORIZED_KEY). Defaults to key in
                       build/config-img.toml if present; skipped if empty.
  --no-ssh-key         Skip injecting an SSH authorized key.
  --config-toml PATH   Path to config-img.toml for default SSH key lookup
                       (env: CONFIG_TOML).
                       Default: <repo>/build/config-img.toml
  --karg ARG           Additional kernel argument (repeatable).
  --no-pull            Do not run 'podman pull' before installing.
  --no-compress        Create sparse qcow2 without zlib compression (-c).
  -h, --help           Show this help message and exit.

Examples:
  sudo $(basename "$0") --image ghcr.io/braccae/alma:dx --output ./output/alma/dx/qcow2/disk.qcow2
  sudo $(basename "$0") --disk-size 40G --root-size 20G --var-size 100%FREE --vg-name vg_alma
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --image)
            IMAGE_REF="${2:?--image requires a value}"
            shift 2
            ;;
        --target-imgref)
            TARGET_IMGREF="${2:?--target-imgref requires a value}"
            shift 2
            ;;
        --output)
            OUTPUT_PATH="${2:?--output requires a value}"
            shift 2
            ;;
        --disk-size)
            DISK_SIZE="${2:?--disk-size requires a value}"
            shift 2
            ;;
        --root-size)
            ROOT_SIZE="${2:?--root-size requires a value}"
            shift 2
            ;;
        --var-size)
            VAR_SIZE="${2:?--var-size requires a value}"
            shift 2
            ;;
        --var-mount-opts)
            VAR_MOUNT_OPTS="${2:?--var-mount-opts requires a value}"
            shift 2
            ;;
        --vg-name)
            VG_NAME="${2:?--vg-name requires a value}"
            shift 2
            ;;
        --admin-user)
            ADMIN_USER="${2-}"
            shift 2
            ;;
        --admin-groups)
            ADMIN_GROUPS="${2-}"
            shift 2
            ;;
        --ssh-key)
            SSH_AUTHORIZED_KEY="${2-}"
            shift 2
            ;;
        --no-ssh-key)
            SSH_AUTHORIZED_KEY=""
            shift
            ;;
        --config-toml)
            CONFIG_TOML="${2:?--config-toml requires a value}"
            shift 2
            ;;
        --karg)
            EXTRA_KARGS+=("${2:?--karg requires a value}")
            shift 2
            ;;
        --no-pull)
            SKIP_PULL=1
            shift
            ;;
        --no-compress)
            COMPRESS_QCOW2=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Error: This script must be run as root (e.g. via sudo)." >&2
    exit 1
fi

# Verify required host tools are available
REQUIRED_CMDS=(
    podman
    losetup
    sgdisk
    partprobe
    pvcreate
    vgcreate
    lvcreate
    vgchange
    vgs
    mkfs.vfat
    mkfs.ext4
    mkfs.xfs
    mkfs.btrfs
    btrfs
    blkid
    mount
    umount
    mountpoint
    qemu-img
    truncate
)
missing_cmds=()
for cmd in "${REQUIRED_CMDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        missing_cmds+=("$cmd")
    fi
done
if [[ ${#missing_cmds[@]} -gt 0 ]]; then
    echo "Error: Missing required host commands: ${missing_cmds[*]}" >&2
    exit 1
fi

# Guard against colliding with an existing host LVM volume group
if vgs "$VG_NAME" >/dev/null 2>&1; then
    echo "Error: LVM volume group '${VG_NAME}' already exists on this host. Pass --vg-name to choose another." >&2
    exit 1
fi

# Resolve admin user, groups, and SSH authorized key (default from build/config-img.toml)
if [[ "$ADMIN_USER" == "__DEFAULT__" ]]; then
    ADMIN_USER="core"
    if [[ -f "$CONFIG_TOML" ]]; then
        parsed_user="$(sed -n '/^\[\[customizations\.user\]\]/,/^\[/ s/^[[:space:]]*name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_TOML" | head -n 1 || true)"
        if [[ -n "$parsed_user" ]]; then
            ADMIN_USER="$parsed_user"
        fi
    fi
fi

if [[ "$ADMIN_GROUPS" == "__DEFAULT__" ]]; then
    ADMIN_GROUPS="wheel"
    if [[ -f "$CONFIG_TOML" ]]; then
        parsed_groups="$(sed -n '/^\[\[customizations\.user\]\]/,/^\[/ s/^[[:space:]]*groups[[:space:]]*=[[:space:]]*\[\(.*\)\].*/\1/p' "$CONFIG_TOML" | head -n 1 | tr -d '"[:space:]' || true)"
        if [[ -n "$parsed_groups" ]]; then
            ADMIN_GROUPS="$parsed_groups"
        fi
    fi
fi

if [[ "$SSH_AUTHORIZED_KEY" == "__DEFAULT__" ]]; then
    SSH_AUTHORIZED_KEY=""
    if [[ -f "$CONFIG_TOML" ]]; then
        SSH_AUTHORIZED_KEY="$(sed -n 's/^[[:space:]]*key[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_TOML" | head -n 1 || true)"
    fi
fi

OUTPUT_DIR="$(dirname "$OUTPUT_PATH")"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
OUTPUT_PATH="${OUTPUT_DIR}/$(basename "$OUTPUT_PATH")"

WORK_BASE="${TMPDIR:-${OUTPUT_DIR}}"
WORK_DIR="$(mktemp -d "${WORK_BASE}/build-qcow2-lvm.XXXXXX")"
TARGET_ROOT="${WORK_DIR}/target"
TARGET_VAR="${WORK_DIR}/target-var"
RAW_IMG="${WORK_DIR}/disk.raw"
LOOP_DEV=""
VG_CREATED=0

teardown_storage() {
    set +e
    if [[ -n "${TARGET_VAR:-}" ]] && mountpoint -q "${TARGET_VAR}" 2>/dev/null; then
        umount "${TARGET_VAR}"
    fi
    if [[ -n "${TARGET_ROOT:-}" ]]; then
        if mountpoint -q "${TARGET_ROOT}/boot/efi" 2>/dev/null; then
            umount "${TARGET_ROOT}/boot/efi"
        fi
        if mountpoint -q "${TARGET_ROOT}/boot" 2>/dev/null; then
            umount "${TARGET_ROOT}/boot"
        fi
        if mountpoint -q "${TARGET_ROOT}" 2>/dev/null; then
            umount -R "${TARGET_ROOT}"
        fi
    fi
    sync
    if [[ "${VG_CREATED:-0}" -eq 1 ]] && [[ -n "${VG_NAME:-}" ]]; then
        vgchange -an "${VG_NAME}" >/dev/null 2>&1 || true
        VG_CREATED=0
    fi
    if [[ -n "${LOOP_DEV:-}" ]]; then
        losetup -d "${LOOP_DEV}" >/dev/null 2>&1 || true
        LOOP_DEV=""
    fi
}

cleanup() {
    local rc=$?
    teardown_storage
    if [[ -n "${WORK_DIR:-}" ]] && [[ -d "${WORK_DIR}" ]]; then
        rm -rf "${WORK_DIR}"
    fi
    exit "$rc"
}
trap cleanup EXIT INT TERM

echo "=== Building qcow2 image with LVM2 ==="
echo "  Image:      ${IMAGE_REF}"
echo "  Output:     ${OUTPUT_PATH}"
echo "  Disk size:  ${DISK_SIZE}"
echo "  VG name:    ${VG_NAME}"
echo "  lv_root:    ${ROOT_SIZE} (XFS, /)"
echo "  lv_var:     ${VAR_SIZE} (Btrfs, /var, ${VAR_MOUNT_OPTS})"
echo "  Admin user: ${ADMIN_USER:-<none>} (groups: ${ADMIN_GROUPS:-<none>})"

if [[ "$SKIP_PULL" -eq 0 ]]; then
    echo "--- Pulling container image ${IMAGE_REF} ---"
    podman pull "$IMAGE_REF"
fi

echo "--- Creating sparse raw disk image (${DISK_SIZE}) ---"
truncate -s "$DISK_SIZE" "$RAW_IMG"
LOOP_DEV="$(losetup --find --show --partscan "$RAW_IMG")"
echo "Attached loop device: ${LOOP_DEV}"

echo "--- Partitioning ${LOOP_DEV} (GPT: EFI 512M, /boot 1G, LVM rest) ---"
sgdisk --zap-all "$LOOP_DEV"
if [[ "$(uname -m)" == "x86_64" ]]; then
    echo "  (x86_64: adding 2M BIOS Boot Partition ef02 for bootupd GRUB BIOS+UEFI)"
    sgdisk -n 1:0:+2M   -t 1:ef02 -c 1:bios_boot "$LOOP_DEV"
    sgdisk -n 2:0:+512M -t 2:ef00 -c 2:EFI "$LOOP_DEV"
    sgdisk -n 3:0:+1G   -t 3:8300 -c 3:boot "$LOOP_DEV"
    sgdisk -n 4:0:0     -t 4:8e00 -c 4:lvm "$LOOP_DEV"
    EFI_PART="${LOOP_DEV}p2"
    BOOT_PART="${LOOP_DEV}p3"
    LVM_PART="${LOOP_DEV}p4"
else
    sgdisk -n 1:0:+512M -t 1:ef00 -c 1:EFI "$LOOP_DEV"
    sgdisk -n 2:0:+1G   -t 2:8300 -c 2:boot "$LOOP_DEV"
    sgdisk -n 3:0:0     -t 3:8e00 -c 3:lvm "$LOOP_DEV"
    EFI_PART="${LOOP_DEV}p1"
    BOOT_PART="${LOOP_DEV}p2"
    LVM_PART="${LOOP_DEV}p3"
fi
partprobe "$LOOP_DEV" || true
if command -v udevadm >/dev/null 2>&1; then
    udevadm settle || true
fi

for part in "$EFI_PART" "$BOOT_PART" "$LVM_PART"; do
    for _ in $(seq 1 20); do
        [[ -b "$part" ]] && break
        sleep 0.25
    done
    if [[ ! -b "$part" ]]; then
        echo "Error: Partition device ${part} did not appear." >&2
        exit 1
    fi
done

echo "--- Creating LVM2 PV, VG (${VG_NAME}), and LVs (lv_root, lv_var) ---"
pvcreate --yes --force "$LVM_PART"
vgcreate --yes "$VG_NAME" "$LVM_PART"
VG_CREATED=1

lvcreate --yes -L "$ROOT_SIZE" -n lv_root "$VG_NAME"
if [[ "$VAR_SIZE" == *%* ]]; then
    lvcreate --yes -l "$VAR_SIZE" -n lv_var "$VG_NAME"
else
    lvcreate --yes -L "$VAR_SIZE" -n lv_var "$VG_NAME"
fi
vgchange -ay "$VG_NAME"
if command -v udevadm >/dev/null 2>&1; then
    udevadm settle || true
fi

LV_ROOT_DEV="/dev/${VG_NAME}/lv_root"
LV_VAR_DEV="/dev/${VG_NAME}/lv_var"

echo "--- Formatting filesystems ---"
mkfs.vfat -F 32 -n EFI "$EFI_PART"
mkfs.ext4 -F -L boot "$BOOT_PART"
mkfs.xfs -f -L root "$LV_ROOT_DEV"
mkfs.btrfs -f -L var "$LV_VAR_DEV"

EFI_UUID="$(blkid -s UUID -o value "$EFI_PART")"
BOOT_UUID="$(blkid -s UUID -o value "$BOOT_PART")"
ROOT_UUID="$(blkid -s UUID -o value "$LV_ROOT_DEV")"
VAR_UUID="$(blkid -s UUID -o value "$LV_VAR_DEV")"

echo "  EFI  UUID: ${EFI_UUID}"
echo "  boot UUID: ${BOOT_UUID}"
echo "  root UUID: ${ROOT_UUID}"
echo "  var  UUID: ${VAR_UUID}"

echo "--- Mounting target filesystems under ${TARGET_ROOT} ---"
mkdir -p "$TARGET_ROOT"
mount "$LV_ROOT_DEV" "$TARGET_ROOT"
mkdir -p "${TARGET_ROOT}/boot"
mount "$BOOT_PART" "${TARGET_ROOT}/boot"
mkdir -p "${TARGET_ROOT}/boot/efi"
mount "$EFI_PART" "${TARGET_ROOT}/boot/efi"

# Prepare optional SSH authorized_keys mount for bootc install
SSH_MOUNTS=()
SSH_BOOTC_ARGS=()
if [[ -n "$SSH_AUTHORIZED_KEY" ]]; then
    SSH_KEY_FILE="${WORK_DIR}/authorized_keys"
    if [[ -f "$SSH_AUTHORIZED_KEY" ]]; then
        cp "$SSH_AUTHORIZED_KEY" "$SSH_KEY_FILE"
    else
        printf '%s\n' "$SSH_AUTHORIZED_KEY" > "$SSH_KEY_FILE"
    fi
    chmod 0600 "$SSH_KEY_FILE"
    SSH_MOUNTS=(-v "${SSH_KEY_FILE}:/tmp/root_authorized_keys:ro")
    SSH_BOOTC_ARGS=(--root-ssh-authorized-keys /tmp/root_authorized_keys)
    echo "--- Injecting SSH authorized key for root ---"
fi

KARG_ARGS=(
    --karg "rd.lvm.lv=${VG_NAME}/lv_root"
    --karg "rd.lvm.lv=${VG_NAME}/lv_var"
)
if [[ "$(uname -m)" == "x86_64" ]]; then
    KARG_ARGS+=(--karg "console=tty0" --karg "console=ttyS0,115200n8")
elif [[ "$(uname -m)" == "aarch64" ]]; then
    KARG_ARGS+=(--karg "console=tty0" --karg "console=ttyAMA0,115200n8")
fi
for karg in "${EXTRA_KARGS[@]}"; do
    KARG_ARGS+=(--karg "$karg")
done

echo "--- Running bootc install to-filesystem ---"
# Use `bootc install to-filesystem` (NOT `to-existing-root`) so bootc
# generates BLS root=/boot= arguments from the target filesystems rather than
# inheriting the build host's /proc/cmdline (which leaks host root=PARTUUID=...
# and ext4 rootflags= onto the XFS LVM target).
podman run \
    --rm \
    --privileged \
    --pid=host \
    --security-opt label=disable \
    -v /var/lib/containers:/var/lib/containers \
    -v /dev:/dev \
    -v "${TARGET_ROOT}:/target" \
    "${SSH_MOUNTS[@]}" \
    --entrypoint "" \
    "$IMAGE_REF" \
    bootc install to-filesystem \
        --root-mount-spec "UUID=${ROOT_UUID}" \
        --boot-mount-spec "UUID=${BOOT_UUID}" \
        --generic-image \
        --target-imgref "${TARGET_IMGREF:-$IMAGE_REF}" \
        --skip-fetch-check \
        --skip-finalize \
        "${KARG_ARGS[@]}" \
        "${SSH_BOOTC_ARGS[@]}" \
        /target

echo "--- Verifying generated BLS entries ---"
shopt -s nullglob
BLS_ENTRIES=("${TARGET_ROOT}"/boot/loader/entries/*.conf)
shopt -u nullglob
if [[ ${#BLS_ENTRIES[@]} -eq 0 ]]; then
    echo "Error: No BLS entries found under ${TARGET_ROOT}/boot/loader/entries/" >&2
    exit 1
fi
for bls in "${BLS_ENTRIES[@]}"; do
    echo "BLS entry: ${bls}"
    cat "$bls"
    bls_opts="$(awk '/^options[[:space:]]+/ { sub(/^options[[:space:]]+/, ""); print }' "$bls")"
    if [[ "$bls_opts" != *"root=UUID=${ROOT_UUID}"* ]]; then
        echo "Error: BLS entry ${bls} missing expected root=UUID=${ROOT_UUID}" >&2
        exit 1
    fi
    if [[ "$bls_opts" == *"root=PARTUUID="* ]]; then
        echo "Error: BLS entry ${bls} contains leaked host root=PARTUUID=" >&2
        exit 1
    fi
    if [[ "$bls_opts" == *"rootflags="* ]]; then
        echo "Error: BLS entry ${bls} contains unexpected rootflags= (possible host karg leak)" >&2
        exit 1
    fi
    if [[ "$bls_opts" != *"rd.lvm.lv=${VG_NAME}/lv_root"* ]]; then
        echo "Error: BLS entry ${bls} missing rd.lvm.lv=${VG_NAME}/lv_root" >&2
        exit 1
    fi
done

echo "--- Ensuring /etc/fstab entries in deployed ostree root ---"
DEPLOY_ETC="$(find "${TARGET_ROOT}/ostree/deploy" -maxdepth 4 -type d -path "*/deploy/*.0/etc" | head -n 1)"
if [[ -z "$DEPLOY_ETC" ]] || [[ ! -d "$DEPLOY_ETC" ]]; then
    echo "Error: Could not locate deployed ostree etc directory under ${TARGET_ROOT}/ostree/deploy." >&2
    exit 1
fi
FSTAB_PATH="${DEPLOY_ETC}/fstab"
touch "$FSTAB_PATH"

ensure_fstab_entry() {
    local mount_point="$1"
    local line="$2"
    if ! awk -v mp="$mount_point" '$1 !~ /^#/ && $2 == mp { found=1 } END { exit !found }' "$FSTAB_PATH"; then
        echo "$line" >> "$FSTAB_PATH"
    fi
}

ensure_fstab_entry "/boot"     "UUID=${BOOT_UUID} /boot ext4 defaults 0 2"
ensure_fstab_entry "/boot/efi" "UUID=${EFI_UUID} /boot/efi vfat umask=0077,shortname=winnt 0 2"
ensure_fstab_entry "/var"      "UUID=${VAR_UUID} /var btrfs ${VAR_MOUNT_OPTS} 0 0"

echo "Resulting ${FSTAB_PATH}:"
cat "$FSTAB_PATH"

DEPLOY_ROOT="$(dirname "$DEPLOY_ETC")"

if [[ -n "$ADMIN_USER" ]]; then
    echo "--- Provisioning admin user '${ADMIN_USER}' (groups: ${ADMIN_GROUPS:-<none>}) ---"
    mkdir -p "${DEPLOY_ETC}/sysusers.d" "${DEPLOY_ETC}/tmpfiles.d"

    SYSUSERS_FILE="${DEPLOY_ETC}/sysusers.d/99-bootc-admin-user.conf"
    {
        printf 'g %s 1000\n' "$ADMIN_USER"
        printf 'u %s 1000:1000 "Admin user" /var/home/%s /bin/bash\n' "$ADMIN_USER" "$ADMIN_USER"
        if [[ -n "$ADMIN_GROUPS" ]]; then
            IFS=',' read -ra _admin_groups <<< "$ADMIN_GROUPS"
            for grp in "${_admin_groups[@]}"; do
                grp="${grp// /}"
                if [[ -n "$grp" ]] && [[ "$grp" != "$ADMIN_USER" ]]; then
                    printf 'm %s %s\n' "$ADMIN_USER" "$grp"
                fi
            done
        fi
    } > "$SYSUSERS_FILE"
    chmod 0644 "$SYSUSERS_FILE"

    # Materialize the user directly into the deployed /etc/{passwd,group,shadow,gshadow}
    # so first boot does not depend on systemd-sysusers.service ConditionNeedsUpdate=/etc.
    podman run \
        --rm \
        --privileged \
        --security-opt label=disable \
        -v "${DEPLOY_ROOT}:/deploy" \
        --entrypoint "" \
        "$IMAGE_REF" \
        systemd-sysusers --root=/deploy /deploy/etc/sysusers.d/99-bootc-admin-user.conf

    # Ensure rootless podman subuid/subgid ranges exist for the admin user.
    for subfile in subuid subgid; do
        touch "${DEPLOY_ETC}/${subfile}"
        if ! grep -q "^${ADMIN_USER}:" "${DEPLOY_ETC}/${subfile}"; then
            printf '%s:100000:65536\n' "$ADMIN_USER" >> "${DEPLOY_ETC}/${subfile}"
        fi
    done

    # Create home directory and authorized_keys at boot via systemd-tmpfiles
    # (after /var LV is mounted) so SELinux labels (user_home_dir_t, ssh_home_t)
    # are applied natively under enforcing policy.
    TMPFILES_SSH="${DEPLOY_ETC}/tmpfiles.d/99-bootc-admin-ssh.conf"
    {
        printf 'd /var/home/%s 0700 %s %s -\n' "$ADMIN_USER" "$ADMIN_USER" "$ADMIN_USER"
        if [[ -n "${SSH_KEY_FILE:-}" ]] && [[ -f "$SSH_KEY_FILE" ]]; then
            SSH_KEY_B64="$(base64 -w0 "$SSH_KEY_FILE")"
            printf 'd /var/home/%s/.ssh 0700 %s %s -\n' "$ADMIN_USER" "$ADMIN_USER" "$ADMIN_USER"
            printf 'f~ /var/home/%s/.ssh/authorized_keys 0600 %s %s - %s\n' \
                "$ADMIN_USER" "$ADMIN_USER" "$ADMIN_USER" "$SSH_KEY_B64"
        fi
    } > "$TMPFILES_SSH"
    chmod 0644 "$TMPFILES_SSH"

    # Build-time sanity checks for admin user and SSH key provisioning
    if ! grep -q "^${ADMIN_USER}:" "${DEPLOY_ETC}/passwd"; then
        echo "Error: Admin user '${ADMIN_USER}' missing from ${DEPLOY_ETC}/passwd" >&2
        exit 1
    fi
    if [[ ",${ADMIN_GROUPS}," == *",wheel,"* ]] && ! grep -qE "^wheel:.*\b${ADMIN_USER}\b" "${DEPLOY_ETC}/group"; then
        echo "Error: Admin user '${ADMIN_USER}' missing from wheel group in ${DEPLOY_ETC}/group" >&2
        exit 1
    fi
    if [[ -n "${SSH_KEY_FILE:-}" ]] && [[ -f "$SSH_KEY_FILE" ]] && ! grep -q "authorized_keys" "$TMPFILES_SSH"; then
        echo "Error: SSH authorized_keys tmpfiles entry missing from ${TMPFILES_SSH}" >&2
        exit 1
    fi
    echo "Provisioned user: $(grep "^${ADMIN_USER}:" "${DEPLOY_ETC}/passwd")"
    echo "Wheel group:      $(grep "^wheel:" "${DEPLOY_ETC}/group")"
fi

echo "--- Installing grow-lvm-var.service oneshot unit ---"
cat > "${DEPLOY_ETC}/grow-lvm-var.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Idempotently expand the LVM2 PV partition to fill its backing disk,
# resize the PV, extend the /var LV to 100%FREE, and grow the /var filesystem.

VAR_SRC="$(findmnt -n -o SOURCE /var | sed 's/\[.*\]$//')"
if [[ -z "$VAR_SRC" ]]; then
    echo "grow-lvm-var: /var source device not found; skipping."
    exit 0
fi

VG_NAME="$(lvs --noheadings -o vg_name "$VAR_SRC" 2>/dev/null | awk '{print $1}')"
if [[ -z "$VG_NAME" ]]; then
    echo "grow-lvm-var: ${VAR_SRC} is not an LVM logical volume; skipping."
    exit 0
fi

mapfile -t PVS < <(pvs --noheadings -o pv_name --select "vg_name=${VG_NAME}" 2>/dev/null | awk '{print $1}')
if [[ ${#PVS[@]} -eq 0 ]]; then
    echo "grow-lvm-var: no PVs found for VG ${VG_NAME}; skipping."
    exit 0
fi

for pv in "${PVS[@]}"; do
    pv_real="$(readlink -f "$pv")"
    pv_type="$(lsblk -no TYPE "$pv_real" 2>/dev/null | head -n 1)"
    if [[ "$pv_type" == "part" ]]; then
        pkname="$(lsblk -no PKNAME "$pv_real" 2>/dev/null | head -n 1)"
        partnum="$(cat "/sys/class/block/$(basename "$pv_real")/partition" 2>/dev/null || true)"
        if [[ -n "$pkname" ]] && [[ -n "$partnum" ]]; then
            disk="/dev/${pkname}"
            if command -v growpart >/dev/null 2>&1; then
                set +e
                growpart "$disk" "$partnum"
                rc=$?
                set -e
                if [[ "$rc" -ne 0 ]] && [[ "$rc" -ne 1 ]]; then
                    echo "grow-lvm-var: growpart ${disk} ${partnum} failed with rc=${rc}" >&2
                    exit "$rc"
                fi
            elif command -v sfdisk >/dev/null 2>&1; then
                if command -v sgdisk >/dev/null 2>&1; then
                    sgdisk -e "$disk" || true
                fi
                echo ", +" | sfdisk --no-reread -N "$partnum" "$disk" || true
                partx -u "$disk" || partprobe "$disk" || true
            fi
            if command -v udevadm >/dev/null 2>&1; then
                udevadm settle || true
            fi
        fi
    fi
    pvresize "$pv_real"
done

FREE_PE="$(vgs --noheadings -o vg_free_count "$VG_NAME" 2>/dev/null | awk '{print $1}')"
if [[ -n "$FREE_PE" ]] && [[ "$FREE_PE" -gt 0 ]]; then
    lvextend -l +100%FREE "$VAR_SRC"
fi

VAR_FSTYPE="$(findmnt -n -o FSTYPE /var)"
case "$VAR_FSTYPE" in
    btrfs)
        btrfs filesystem resize max /var
        ;;
    xfs)
        xfs_growfs /var
        ;;
    ext4|ext3|ext2)
        resize2fs "$VAR_SRC"
        ;;
    *)
        echo "grow-lvm-var: unsupported /var filesystem '${VAR_FSTYPE}'; skipping fs resize."
        ;;
esac
EOF
chmod 0755 "${DEPLOY_ETC}/grow-lvm-var.sh"

mkdir -p "${DEPLOY_ETC}/systemd/system/multi-user.target.wants"
cat > "${DEPLOY_ETC}/systemd/system/grow-lvm-var.service" <<'EOF'
[Unit]
Description=Expand LVM2 partition and /var volume to fit disk
ConditionVirtualization=!container
After=local-fs.target
RequiresMountsFor=/var

[Service]
Type=oneshot
ExecStart=/usr/bin/bash /etc/grow-lvm-var.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "${DEPLOY_ETC}/systemd/system/grow-lvm-var.service"
ln -sf /etc/systemd/system/grow-lvm-var.service \
    "${DEPLOY_ETC}/systemd/system/multi-user.target.wants/grow-lvm-var.service"

echo "--- Restoring SELinux labels on modified /etc files ---"
# Ensure files created or rewritten by this script / systemd-sysusers carry
# exact targeted policy labels (shadow_t, passwd_file_t, etc_t) even when built
# on a non-SELinux host such as Ubuntu.
podman run \
    --rm \
    --privileged \
    --security-opt label=disable \
    -v "${DEPLOY_ROOT}:/deploy" \
    --entrypoint "" \
    "$IMAGE_REF" \
    bash -euo pipefail -c '
        fc="/etc/selinux/targeted/contexts/files/file_contexts"
        if command -v setfiles >/dev/null 2>&1 && [[ -f "$fc" ]]; then
            paths=()
            for p in \
                /deploy/etc/fstab \
                /deploy/etc/passwd \
                /deploy/etc/group \
                /deploy/etc/shadow \
                /deploy/etc/gshadow \
                /deploy/etc/subuid \
                /deploy/etc/subgid \
                /deploy/etc/sysusers.d \
                /deploy/etc/tmpfiles.d \
                /deploy/etc/grow-lvm-var.sh \
                /deploy/etc/systemd/system; do
                [[ -e "$p" ]] && paths+=("$p")
            done
            if [[ ${#paths[@]} -gt 0 ]]; then
                setfiles -F -r /deploy "$fc" "${paths[@]}"
            fi
        fi
    '

echo "--- Seeding and labeling separate /var LV for SELinux ---"
# Mount lv_var separately after bootc install, copy any files bootc seeded into
# the stateroot var directory, provision the admin user's Btrfs home subvolumes,
# and set SELinux labels so enforcing mode boots cleanly even when built on a
# non-SELinux host (Ubuntu).
mkdir -p "$TARGET_VAR"
mount -o "$VAR_MOUNT_OPTS" "$LV_VAR_DEV" "$TARGET_VAR"
podman run \
    --rm \
    --privileged \
    --security-opt label=disable \
    -v "${TARGET_ROOT}:/target:ro" \
    -v "${TARGET_VAR}:/target-var" \
    --entrypoint "" \
    "$IMAGE_REF" \
    bash -euo pipefail -c '
        stateroot_var="$(find /target/ostree/deploy -maxdepth 2 -type d -name var | head -n 1)"
        if [[ -n "$stateroot_var" ]] && [[ -d "$stateroot_var" ]] && [[ -n "$(ls -A "$stateroot_var")" ]]; then
            cp -aT "$stateroot_var" /target-var
        fi
    '

if [[ -n "$ADMIN_USER" ]] && [[ "$ADMIN_USER" != "root" ]]; then
    echo "--- Provisioning Btrfs home subvolumes for '${ADMIN_USER}' ---"
    ADMIN_UID="$(awk -F: -v u="$ADMIN_USER" '$1 == u { print $3; exit }' "${DEPLOY_ETC}/passwd")"
    ADMIN_GID="$(awk -F: -v u="$ADMIN_USER" '$1 == u { print $4; exit }' "${DEPLOY_ETC}/passwd")"
    ADMIN_HOME="${TARGET_VAR}/home/${ADMIN_USER}"
    ADMIN_CONTAINERS="${ADMIN_HOME}/.local/share/containers"

    mkdir -p "${TARGET_VAR}/home"
    if [[ ! -e "$ADMIN_HOME" ]]; then
        btrfs subvolume create "$ADMIN_HOME"
    fi
    mkdir -p "${ADMIN_HOME}/.config" "${ADMIN_HOME}/.local/share"
    if [[ ! -e "$ADMIN_CONTAINERS" ]]; then
        btrfs subvolume create "$ADMIN_CONTAINERS"
    fi

    chmod 0700 "$ADMIN_HOME"
    chmod 0755 "${ADMIN_HOME}/.config" "${ADMIN_HOME}/.local" "${ADMIN_HOME}/.local/share" "$ADMIN_CONTAINERS"
    chown -R "${ADMIN_UID}:${ADMIN_GID}" "$ADMIN_HOME"

    # Verify both home and nested containers subvolumes were created
    btrfs subvolume show "$ADMIN_HOME" >/dev/null
    btrfs subvolume show "$ADMIN_CONTAINERS" >/dev/null
fi

podman run \
    --rm \
    --privileged \
    --security-opt label=disable \
    -v "${TARGET_VAR}:/target-var" \
    --entrypoint "" \
    "$IMAGE_REF" \
    bash -euo pipefail -c '
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v system_u:object_r:var_t:s0 /target-var
        elif command -v chcon >/dev/null 2>&1; then
            chcon system_u:object_r:var_t:s0 /target-var || true
        fi
        fc="/etc/selinux/targeted/contexts/files/file_contexts"
        if command -v setfiles >/dev/null 2>&1 && [[ -f "$fc" ]] && [[ -d /target-var/home ]]; then
            mkdir -p /tmp/selinux-root/var
            mount --bind /target-var /tmp/selinux-root/var
            trap "umount /tmp/selinux-root/var" EXIT
            setfiles -F -r /tmp/selinux-root "$fc" /tmp/selinux-root/var/home
        fi
    '

if command -v fstrim >/dev/null 2>&1; then
    fstrim "$TARGET_ROOT" 2>/dev/null || true
    fstrim "${TARGET_ROOT}/boot" 2>/dev/null || true
    fstrim "$TARGET_VAR" 2>/dev/null || true
fi

echo "--- Unmounting and deactivating LVM before conversion ---"
teardown_storage

echo "--- Converting raw disk image to qcow2 ---"
QEMU_IMG_ARGS=(-f raw -O qcow2)
if [[ "$COMPRESS_QCOW2" -eq 1 ]]; then
    QEMU_IMG_ARGS+=(-c)
fi
qemu-img convert "${QEMU_IMG_ARGS[@]}" "$RAW_IMG" "$OUTPUT_PATH"

if [[ -n "${SUDO_UID:-}" ]] && [[ -n "${SUDO_GID:-}" ]]; then
    chown "${SUDO_UID}:${SUDO_GID}" "$OUTPUT_PATH"
fi

echo "=== Build complete: ${OUTPUT_PATH} ==="
ls -lh "$OUTPUT_PATH"
