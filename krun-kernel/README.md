# krun-kernel

Custom `libkrunfw` guest kernel for `krun` (crun in libkrun mode), pinned to
**libkrunfw v5.6.4** - ABI 5, guest kernel **6.12.115** from the
`libkrun/linux` fork tag `v5.6.4-6.12.115`.

## Why

The stock guest kernel enables `nf_tables` but not the legacy `x_tables`
layer, so Docker's `iptables-nft` path fails inside a krun VM:

- dockerd: `failed to add jump rules to ipv4 NAT table ... addrtype ...
  missing kernel module`
- `iptables -m addrtype`, `-m conntrack`, `-m comment`, `-j MASQUERADE`
  all fail with `Extension ... not supported`
- `iptables-legacy` is not usable either (`CONFIG_IP_NF_IPTABLES` is unset
  and there is no nat table)

This breaks the privileged DinD sandbox runner, which cannot enforce its
isolation/egress rules inside the krun VM.

## Layout

```
krun.env               # pinned ABI / libkrunfw version / guest kernel version
config-krun.fragment   # appended to libkrunfw's defconfig before olddefconfig
build.sh               # clone (pinned tag), apply fragment, build, verify
sync-upstream.sh       # resolve the newest libkrunfw for the pinned ABI
out/                   # build output (git-ignored)
libkrunfw/             # upstream checkout (git-ignored)
.github/workflows/     # CI for this directory when used as its own repo
```

## Build

```sh
./build.sh
# -> out/libkrunfw.so.5.6.4 and out/libkrunfw.so.5.6.4.sha256
```

Requirements: `gcc make flex bison bc perl python3` (with `pyelftools`),
`libelf` headers, `wget`/`curl`.

`build.sh` asserts, before declaring success:

- `SONAME` is `libkrunfw.so.5`
- the embedded kernel reports `6.12.115` (`Linux version ...`)
- the final kernel `.config` contains the required xtables symbols
  (`CONFIG_NETFILTER_XTABLES`, `CONFIG_NFT_COMPAT`, the addrtype/conntrack/
  comment/multiport matches and the MASQUERADE target)

Pins are read from `krun.env`; environment variables
(`LIBKRUNFW_VERSION`, `KERNEL_VERSION`, `ARCH`, `SRC`, `OUT`, `JOBS`) win.

## Notes on the fragment

- `CONFIG_NFT_COMPAT` only *depends on* `CONFIG_NETFILTER_XTABLES`; it does
  not select it. With `CONFIG_NETFILTER_ADVANCED=y` the default for
  `NETFILTER_XTABLES` is `n`, so the fragment sets it explicitly.
- The guest kernel is shared by every krun container on the host, so the
  delta is deliberately small and every symbol is commented in
  `config-krun.fragment`.
- Keep the x_tables backend (nft), do not add the legacy
  `IP_NF_IPTABLES`/`IP6_NF_IPTABLES` stacks, SCTP/DCCP, IPVS or conntrack
  helpers.
- `ip6tables` NAT remains unavailable (the ipv6 nat table is not in the base
  config); dockerd logs a warning but starts. That is intentional - see
  `Skip ... extra IPv6 pieces` in the design notes.

## Integration

The **base** Alma image ([Containerfile](../Containerfile)) builds this in a
dedicated `krunfw-builder` stage and copies only the shared library into the
final stage:

- builder stage: installs the kernel toolchain, `COPY`s `build.sh`,
  `config-krun.fragment` and `krun.env`, runs `build.sh`, writes
  `/krunfw/libkrunfw.so.<version>` plus a `/krunfw/abi` marker.
- final stage: `COPY --from=krunfw-builder /krunfw/ /usr/lib64/`, recreates
  the `libkrunfw.so.<abi>` / `libkrunfw.so` symlinks, and asserts that the ABI
  expected by `libkrun.so.1` (a dlopen string) matches the installed SONAME.

Because the toolchain lives in the builder stage, none of it is present in
the final image.

Note: `libkrun.so.1` **dlopens** `libkrunfw.so.5` at runtime; it has no
`DT_NEEDED` entry for it. The runtime contract is therefore the SONAME
symlink chain, not a link-time dependency of `libkrun.so.1`.

## Keeping in sync

- [`.github/workflows/update-krun-kernel.yml`](../.github/workflows/update-krun-kernel.yml)
  runs weekly (and on demand): `sync-upstream.sh` resolves the newest
  libkrunfw release in the pinned ABI line and its guest kernel version,
  both architectures are rebuilt as a gate, and a PR updating `krun.env`
  is opened.
- `Containerfile` (and `krun-kernel/**`) is in the push paths of
  [`.github/workflows/container.yml`](../.github/workflows/container.yml), so
  merging the pin bump rebuilds the base image, which rebuilds the kernel.
- A libkrun ABI bump is a deliberate change: the base image build fails with
  `libkrun expects libkrunfw.so.X, installed ...` until `krun.env` (and the
  fragment) are updated and re-tested.

## Maintenance

- Rebuild when libkrunfw bumps. When libkrun moves to ABI 6, update
  `LIBKRUNFW_ABI`, `LIBKRUNFW_VERSION` and rebase `config-krun.fragment`.
- Kernel CVEs: stay on the newest v5.6.x patch release of libkrunfw.
- Image growth: the kernel fits the same 64 KiB bundle page bucket as the
  stock one, so the `.so` is effectively the same size.
