# n8n DinD sandbox on krun: setup and operation

Handoff instructions for setting up the n8n Docker-in-Docker sandbox on `krun`
with the custom guest kernel and the xfs sparse loop device.

## 1. Architecture

```
n8n sandbox runner container  (ghcr.io/braccae/n8n-runner-dind-sandbox)
└─ krun microVM               (libkrun + custom libkrunfw, Linux 6.12.115)
   └─ inner dockerd          (overlay2)
      └─ xfs filesystem      (sparse loop image docker.img)
         └─ sandbox containers
```

- `krun` is `crun` in libkrun mode; the guest kernel is bundled inside
  `libkrunfw.so.<abi>`.
- The custom guest kernel adds the netfilter `x_tables` compatibility layer,
  so `iptables-nft` works inside the VM (Docker bridge and egress rules).
- Kernel overlayfs refuses a remote (virtio-fs) upper layer, so the sandbox
  entrypoint keeps `/var/lib/docker` on xfs inside a sparse loop image and
  trims it periodically. No RAM and no preallocation: the image grows as used
  and shrinks again after `fstrim`.

Two artifacts:

| artifact | source |
| --- | --- |
| custom guest kernel `libkrunfw.so.5.6.4` (ABI 5) | `braccae/alma-bootc`, `krun-kernel/` |
| sandbox image `ghcr.io/braccae/n8n-runner-dind-sandbox` | `braccae/n8n-runner`, `dind-sandbox.Containerfile` |

## 2. Host prerequisites

- Linux host with KVM (`/dev/kvm`)
- `/dev/vhost-vsock` and `/dev/vhost-net`
- `podman`
- `crun` built with libkrun - `crun --version` must include `+LIBKRUN`
- `krun` in `PATH` as a symlink to `crun` (the Alma `crun-krun` package
  provides `/usr/bin/krun -> crun`)
- `libkrun` ABI 5 (`/usr/lib64/libkrun.so.1`)

Check:

```sh
crun --version | grep -o '+LIBKRUN'    # must print +LIBKRUN
ls -l /usr/bin/krun /usr/lib64/libkrun.so.1 /dev/kvm /dev/vhost-vsock /dev/vhost-net
podman --version
```

## 3. Build and install the custom guest kernel

The `krun-kernel/` directory lives in the `alma-bootc` repo (branch
`feature/krun-fw-xtables` until merged; local worktree:
`/home/developer/orca/workspaces/coreos/additions/.worktrees/feature-krun-fw-xtables`).

```sh
git clone https://github.com/braccae/alma-bootc.git
cd alma-bootc/krun-kernel

# build dependencies (Alma/RHEL):
sudo dnf install -y gcc make flex bison bc perl python3 python3-pip \
    elfutils-libelf-devel git curl tar gzip
# pyelftools is not packaged in Alma/EPEL 10:
python3 -m pip install --target /tmp/krun-python pyelftools
export PYTHONPATH=/tmp/krun-python

./build.sh
# -> out/libkrunfw.so.5.6.4
# asserts SONAME libkrunfw.so.5, embedded Linux 6.12.115 and the xtables symbols
```

Install (root):

```sh
sudo cp -a /usr/lib64/libkrunfw.so.5.6.4 /usr/lib64/libkrunfw.so.5.6.4.stock
sudo install -m 0755 out/libkrunfw.so.5.6.4 /usr/lib64/libkrunfw.so.5.6.4
sudo ln -sf libkrunfw.so.5.6.4 /usr/lib64/libkrunfw.so.5
sudo ln -sf libkrunfw.so.5 /usr/lib64/libkrunfw.so
sudo ldconfig
```

Verify:

```sh
readelf -d /usr/lib64/libkrunfw.so.5.6.4 | grep SONAME          # -> libkrunfw.so.5
grep -ao 'libkrunfw\.so\.[0-9]*' /usr/lib64/libkrun.so.1 | head -1
ldconfig -p | grep libkrunfw
```

`libkrun.so.1` **dlopens** `libkrunfw.so.<abi>`; it has no `DT_NEEDED` entry
for it, so the SONAME symlink chain is the runtime contract. The ABI printed
by the `grep` above must match the SONAME.

## 4. Verify krun and the netfilter extensions

Basic boot:

```sh
podman --runtime krun run --rm --entrypoint "" ghcr.io/braccae/alma:latest uname -r
# expect: 6.12.115
```

xtables (keep it on one line with `;` separators - multi-line `sh -c`
scripts are mangled by the krun exec path):

```sh
podman --runtime krun run --rm --privileged --entrypoint "" ghcr.io/braccae/alma:latest sh -c 'iptables -t nat -A PREROUTING -m addrtype --dst-type LOCAL -j ACCEPT; iptables -A INPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT; iptables -A INPUT -m comment --comment t -j ACCEPT; iptables -t nat -A POSTROUTING -s 172.17.0.0/16 -j MASQUERADE; echo XTABLES-OK'
```

All commands must exit 0 and print `XTABLES-OK`.

## 5. Run the sandbox image

Pull:

```sh
podman pull ghcr.io/braccae/n8n-runner-dind-sandbox:latest
```

If the image is not published yet, build it:

```sh
git clone https://github.com/braccae/n8n-runner.git
cd n8n-runner
podman build -f dind-sandbox.Containerfile \
    -t ghcr.io/braccae/n8n-runner-dind-sandbox:latest .
```

Run (the sandbox needs `--privileged` for loop devices and mounts):

```sh
podman --runtime krun run -d \
  --name n8n-sandbox \
  --privileged \
  -v n8n-sandbox-docker:/var/lib/docker \
  -e DIND_DISK_SIZE=20G \
  -e DIND_TRIM_INTERVAL=900 \
  -e N8N_RUNNERS_AUTH_TOKEN=... \
  `# ... the runner's normal N8N_RUNNERS_* environment ...` \
  ghcr.io/braccae/n8n-runner-dind-sandbox:latest
```

What the entrypoint does:

1. If `/var/lib/docker/docker.img` does not exist: create a sparse image
   (`DIND_DISK_SIZE`) and format it xfs.
2. Mount it at `/var/lib/docker` - `prjquota` first, plain xfs if the guest
   kernel lacks `XFS_QUOTA`.
3. Start a trim timer every `DIND_TRIM_INTERVAL` seconds.
4. Exec the original `/sbin/tini -- /usr/local/bin/start-runner.sh`.

Upstream disk quotas: with `SANDBOX_RUNNER_DEFAULT_DISK_QUOTA_MB > 0`,
`start-runner.sh` detects the existing xfs+prjquota mount and uses it for
per-sandbox size limits. Do **not** point
`SANDBOX_RUNNER_DISK_QUOTA_POOL_PATH` at `docker.img` - it is hidden under
the mount and not needed.

Quadlet equivalent:

```ini
[Unit]
Description=n8n sandbox runner (krun)

[Container]
ContainerName=n8n-sandbox
Image=ghcr.io/braccae/n8n-runner-dind-sandbox:latest
PodmanArgs=--runtime=krun --privileged
Volume=n8n-sandbox-docker:/var/lib/docker
Environment=DIND_DISK_SIZE=20G
Environment=DIND_TRIM_INTERVAL=900
Annotation=krun.ram_mib=4096
Annotation=krun.cpus=4

[Install]
WantedBy=default.target
```

## 6. Verify the deployment

```sh
podman logs n8n-sandbox | grep dind-xfs
# first run:
#   [dind-xfs] creating sparse 20G image at /var/lib/docker/docker.img
#   [dind-xfs] formatting /var/lib/docker/docker.img
#   [dind-xfs] storage pool mounted: /var/lib/docker/docker.img on /var/lib/docker
# later runs:
#   [dind-xfs] storage pool mounted: ...
```

Host-side disk:

```sh
vol=$(podman volume inspect n8n-sandbox-docker --format '{{.Mountpoint}}')
ls -lh "$vol/docker.img"    # apparent size (20G)
du -h "$vol/docker.img"     # real allocation (starts ~65M)
```

Note: `podman exec` does not work with the krun handler
(`the handler does not support exec`). Use logs and host-side inspection.

## 7. Disk lifecycle

- The image is sparse: only written blocks consume host space.
- `fstrim` runs every `DIND_TRIM_INTERVAL` and returns freed blocks to the
  host. Verified: 512 MiB write -> 577 MiB allocated; delete + `fstrim` ->
  65 MiB.
- If a session bloats the image: prune inside Docker (`docker system prune`
  via the sandbox runner or its API), then wait for the timer (or lower the
  interval). Space is only reclaimed after Docker frees the layers.
- `DIND_DISK_SIZE` is the hard ceiling; the image never exceeds it.
- No preallocation: `truncate` creates a sparse file.
- xfs cannot shrink. If a smaller floor is required, stop the container and
  recreate `docker.img` (data loss).

## 8. Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `overlayfs: upper fs missing required features` | xfs pool not mounted; check the `dind-xfs` log lines |
| `[dind-xfs] error: ... contains <type>; refusing to format` | existing `docker.img` is not xfs; back it up and remove it deliberately |
| `[dind-xfs] error: could not mount existing ...` | loop device/mount unavailable; ensure `--privileged` and `/dev/loop-control` |
| `prjquota mount failed; retrying without quotas` | guest kernel lacks `XFS_QUOTA`; storage works, per-sandbox quotas do not |
| `podman exec` fails | expected under krun |
| iptables extension errors | guest kernel is not the custom one; `uname -r` inside krun must be `6.12.115` |
| krun fails to start | `libkrunfw.so.<abi>` missing or wrong ABI; check the SONAME chain |

## 9. Rollback

```sh
sudo mv -f /usr/lib64/libkrunfw.so.5.6.4.stock /usr/lib64/libkrunfw.so.5.6.4
sudo ln -sf libkrunfw.so.5.6.4 /usr/lib64/libkrunfw.so.5
sudo ln -sf libkrunfw.so.5 /usr/lib64/libkrunfw.so
sudo ldconfig
```
