# Workstation Alma ThinkPad E14 Gen 6 Touchscreen SSDT

The `workstation-alma` image includes an x86_64-only ACPI SSDT override for the
G2Touch touchscreen (`0x2A94:0xA846`) on the ThinkPad E14 Gen 6 AMD (`21M4`).

## Why

The BIOS DSDT `\_SB.I2CA.TPNL._INI` allowlist omits `2A94:A846`, leaving
`_HID="XXXX0000"` and no `i2c_client`. The override adds `\_SB.I2CA.TPN2` with
the correct I2C HID descriptor, guarded by `\PNVD`/`\PNPD` and
`\_SB.I2CA.TPNL.EBTX` so it activates only on the matching panel/hardware and
steps aside if a fixed BIOS is present. Its GPIO interrupt uses `Exclusive`
rather than `ExclusiveAndWake` to avoid spurious `s2idle` wakeups from the
touchscreen GPIO.

## Build integration

- Source: `build/acpi/SSDT-TOUCH.dsl` (compiled with `iasl` from
  `acpica-tools`, which is removed from the final image).
- Installed table: `/usr/lib/dracut/acpi-tables/SSDT-TOUCH.aml`
- Dracut drop-in: `/usr/lib/dracut/dracut.conf.d/50-acpi-touchscreen.conf`
- Build recipe: `just install-workstation-acpi-touchscreen`
- Scope: `workstation-alma` on `x86_64`/`amd64` only. Other architectures skip
  the recipe before installing any table, drop-in, or package.

The recipe rebuilds `/usr/lib/modules/<kver>/initramfs.img` after installing the
table and drop-in, verifies `CONFIG_ACPI_TABLE_UPGRADE=y`, and fails the build
unless `cpio -it < /usr/lib/modules/*/initramfs.img` lists
`kernel/firmware/acpi/SSDT-TOUCH.aml` exactly.

## Secure Boot caveat

The AlmaLinux 10 kernel currently has:

```text
CONFIG_ACPI_TABLE_UPGRADE=y
CONFIG_LOCK_DOWN_IN_EFI_SECURE_BOOT=y
CONFIG_LOCK_DOWN_KERNEL_FORCE_NONE=y
```

`CONFIG_LOCK_DOWN_IN_EFI_SECURE_BOOT=y` activates integrity lockdown when EFI
Secure Boot is enabled. Linux ignores initrd ACPI table overrides when the
kernel is locked down, so on a Secure Boot-enabled boot this SSDT may be
ignored even though it is present in the early initramfs cpio archive. Booting
with Secure Boot disabled (or using a kernel that does not enable EFI Secure
Boot lockdown) allows the override to load.
