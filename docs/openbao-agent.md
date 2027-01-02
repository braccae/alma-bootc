# OpenBao Agent and Homelab PKI

The AlmaLinux bootc base image ships the OpenBao agent (`openbao` rpm from EPEL)
as an opt-in PKI client. It is not an OpenBao server: the packaged
`openbao.service` is masked, and the host agent exits cleanly unless the host
has been enrolled.

## Architecture

The homelab PKI uses an offline root CA that never enters an image or OpenBao.
OpenBao holds purpose-specific intermediates and issues short-lived leaves:

- `pki-host` issues per-host certificates from roles named
  `host-<inventory_hostname>`.
- Every enrolled host retrieves the offline root certificate over its
  authenticated OpenBao connection and installs it as a system trust anchor.
- Per-service instances get their own AppRole, PKI role, Unix user, staging
  directory, install specification, certificate, and key. They do not reuse the
  host certificate.
- A one-time bootstrap trust is still required for OpenBao's own HTTPS endpoint
  if it is not signed by a publicly trusted CA. Enrollment supplies an optional
  bootstrap CA separately from the homelab issuing root.

## Host agent contract

Instance name: `host`.

| Path | Purpose |
| :--- | :--- |
| `/etc/openbao-agent/host/agent.hcl` | Root-owned agent config (`0640 root:openbao-agent-host`; normalized at agent start) |
| `/etc/openbao-agent/host/bootstrap-ca.pem` | Optional CA used only to verify OpenBao's HTTPS endpoint |
| `/etc/openbao-agent/host/identity.override.json` | Optional hostname/SAN override |
| `/etc/openbao-agent/host/install.conf` | Optional `reload_command=` for the host certificate consumer |
| `/var/lib/openbao/host/role-id` | AppRole role ID (`approle` mode), normalized to `0640 root:openbao-agent-host` |
| `/var/lib/openbao/host/secret-id` | AppRole secret ID (`approle` mode), normalized to `0640 root:openbao-agent-host` |
| `/var/lib/openbao/host/client.crt` | Dedicated mTLS client certificate (`cert` mode), `0600 openbao-agent-host:openbao-agent-host` |
| `/var/lib/openbao/host/client.key` | Dedicated mTLS client private key (`cert` mode), `0600 openbao-agent-host:openbao-agent-host` |
| `/var/lib/openbao/host/staging/` | Agent-owned (`0700`) staging directory |
| `/run/openbao-agent/host/identity.json` | Generated host identity (`fqdn`, `short_name`, `dns_names`, `ips`) |
| `/etc/pki/ca-trust/source/anchors/openbao-root-ca.pem` | Installed offline root trust anchor |
| `/var/lib/openbao/container-trust` | Container-labelled copy of `/etc/pki/ca-trust/extracted` used by the default Podman mount |
| `/etc/pki/tls/certs/host.crt` | Installed host certificate |
| `/etc/pki/tls/private/host.key` | Installed host private key, `0600 root:root` |

Units:

- `openbao-agent@host.service` runs `/usr/bin/bao agent` as
  `openbao-agent-host`. `ExecCondition` skips it when config or credentials are
  missing, so an unenrolled host does not create a failed unit.
- `openbao-cert-install@host.service` validates staged material and installs the
  CA anchor, runs `update-ca-trust extract`, installs the host leaf, and reloads
  an optional configured consumer.
- `openbao-cert-install@host.path` triggers the installer when the agent writes
  `bundle.pem` or `root-ca.pem`.
- `openbao-host-identity.service` generates the host identity JSON before the
  agent starts. It runs at boot, and the NetworkManager dispatcher script
  `/etc/NetworkManager/dispatcher.d/90-openbao-host-identity` refreshes it when
  interface addresses change. Existing certificates keep their current SANs
  until the next renewal.
- `openbao-container-trust.service` and `.path` keep the container trust copy
  synchronized with `update-ca-trust` output.

Staged leaf material is `cert.pem`, `key.pem`, and `ca-chain.pem`. The agent
also writes `bundle.pem` as its `pkiCert` cache; the path unit watches that file
because OpenBao Agent writes the template destination after the side files.

## OpenBao server prerequisites

The Ansible side owns the OpenBao server and policies. The image-side defaults
are:

- Host intermediate mount: `pki-host`
- Host PKI role: `host-<inventory_hostname>`, issued at
  `pki-host/issue/host-<inventory_hostname>`
- Host AppRole: existing per-host AppRole with a policy allowing only its own
  PKI role plus read access to the offline root certificate
- KV v2 mount `kv`, path `kv/data/homelab/pki/root-ca`, field `certificate`

The host PKI role must allow the FQDN, short name, and IP SANs supplied by the
identity helper (`allow_ip_sans`/`allow_bare_domains` as appropriate). Because
the agent keeps the AppRole files in place across restarts, the host AppRole
should issue a non-expiring/reusable secret ID (`secret_id_num_uses=0`) or
Ansible must rotate the secret ID before reauthentication is needed.

The generated host template reads:

```gotemplate
{{ with secret "kv/data/homelab/pki/root-ca" }}{{ .Data.data.certificate }}{{ end }}
```

and requests the leaf from `pki-host/issue/host-<hostname>` using the names in
`/run/openbao-agent/host/identity.json`.

## Dual-mode authentication (AppRole and dedicated mTLS)

`openbao-agent@host.service` supports both authentication methods:

- **`approle` (default)**: existing hosts with `/var/lib/openbao/host/role-id`
  and `secret-id` continue working unchanged. The state directory remains
  `0750 root:openbao-agent-host` and the credential files remain
  `0640 root:openbao-agent-host`.
- **`cert` (`auth/cert` mTLS)**: hosts enrolled with a dedicated
  client-auth-only certificate at `/var/lib/openbao/host/client.crt` and
  `/var/lib/openbao/host/client.key` (`0600 openbao-agent-host:openbao-agent-host`).
  The state directory is owned by `openbao-agent-host:openbao-agent-host`
  (`0700`) so the agent can atomically rotate its own client certificate and
  key via `/usr/libexec/openbao/rotate-client-cert`.

The agent's mTLS client certificate is strictly separate from both:
- the host TLS certificate (`/etc/pki/tls/private/host.key`, kept `0600 root:root`), and
- the `firewalld-rest` `pki-service` server certificate.

In `cert` mode, `agent.hcl` configures:
- `auto_auth { method "cert" { mount_path = "auth/cert" config = { name = ..., client_cert = ..., client_key = ..., reload = true } } }`
- a `template {}` block using `pkiCert` with a default `504h` (21d) TTL
  (`pkiCert` renews at ~2/3 elapsed TTL, giving a >=7d renewal buffer) that
  writes to `/var/lib/openbao/host/staging/client.{crt,key}` and invokes
  `/usr/libexec/openbao/rotate-client-cert host` to validate the keypair and
  atomically replace `/var/lib/openbao/host/client.{crt,key}`.
- `client-bundle.pem` is staged separately from `bundle.pem`, so client-cert
  renewal does not trigger `openbao-cert-install@host.path`.

`check-enrolled` succeeds if either `(role-id + secret-id)` or
`(client.crt + client.key)` exist alongside `agent.hcl`.

## Host enrollment

Ansible may write `agent.hcl` and credentials directly at the paths above, or
an operator can use the in-image enrollment command.

AppRole mode (default):

```bash
sudo openbao-enroll-host \
  --address https://openbao.example.internal:8200 \
  --auth-method approle \
  --role-id-file /path/to/role-id \
  --secret-id-file /path/to/secret-id \
  --bootstrap-ca /path/to/openbao-endpoint-ca.pem
```

Dedicated mTLS (`auth/cert`) mode:

```bash
sudo openbao-enroll-host \
  --address https://openbao.example.internal:8200 \
  --auth-method cert \
  --client-cert-file /path/to/client.crt \
  --client-key-file /path/to/client.key \
  --auth-mount auth/cert \
  --cert-role openbao-agent-the-freezer \
  --client-pki-mount pki-client \
  --client-pki-role openbao-agent-the-freezer \
  --client-cert-ttl 504h \
  --bootstrap-ca /path/to/openbao-endpoint-ca.pem
```

`openbao-enroll-host` generates the host config from
`/usr/share/openbao-agent/host-agent.hcl.in`, writes credentials with the
expected ownership, enables the host units, and restarts them. Use `--no-start`
to write files without touching systemd. Use `--pki-mount`, `--pki-role`,
`--kv-mount`, `--root-ca-path`, or `--root-ca-field` when the server names differ
from the defaults. `--bootstrap-ca` is only for verifying OpenBao's own HTTPS
listener; it is removed from the config if omitted on re-enrollment.

The host identity helper writes:

```json
{
  "fqdn": "the-freezer.example.internal",
  "short_name": "the-freezer",
  "dns_names": ["the-freezer.example.internal", "the-freezer"],
  "ips": ["192.0.2.10"]
}
```

`ips` contains non-loopback global addresses from interfaces other than common
container and VM bridge interfaces. An optional
`/etc/openbao-agent/host/identity.override.json` can override `fqdn`,
`short_name`, `dns_names`, or `ips`; malformed overrides fail the identity unit
rather than rendering an incomplete certificate request.

## Automatic issuance, validation, and renewal

OpenBao Agent's `pkiCert` template function handles issuance and renewal. The
installer validates before replacing anything:

- the root certificate is a self-signed CA;
- the leaf and private key parse and their public keys match;
- the leaf verifies against the installed/root trust anchor using the staged
  intermediate chain and is currently valid;
- expected DNS and IP SANs match when expected SANs are configured (host SANs
  come from the identity JSON; per-service SANs can be set in `install.conf`);
- the install specification is root-owned and not group/world writable.

Installation uses same-directory temporary files and atomic renames. Existing
valid files stay in place if the agent cannot authenticate, OpenBao is
unreachable, issuance is denied, or validation fails. A failed consumer reload
restores the previous certificate and key.

The agent never writes `/etc`; only the privileged installer updates system
trust, service certificate paths, ownership, modes, and SELinux labels.

## Per-service instances

For an instance named `nginx`:

```bash
sudo useradd --system --user-group --no-create-home --home-dir /var/lib/openbao/nginx \
  --shell /sbin/nologin openbao-agent-nginx
sudo install -d -m 0750 -o root -g openbao-agent-nginx /etc/openbao-agent/nginx
sudo install -d -m 0750 -o root -g openbao-agent-nginx /var/lib/openbao/nginx
```

Provision the AppRole files and configuration at:

- `/etc/openbao-agent/nginx/agent.hcl`
- `/etc/openbao-agent/nginx/install.conf`
- `/var/lib/openbao/nginx/role-id`
- `/var/lib/openbao/nginx/secret-id`

See `/usr/share/openbao-agent/examples/service-agent.hcl` and
`/usr/share/openbao-agent/examples/service-install.conf`. Credentials follow
the same rule as the host (`0640 root:openbao-agent-<instance>`); the config and
install specification must be readable by root, and the install spec must not be
writable by the agent user.

Enable the instance units:

```bash
sudo systemctl enable --now openbao-agent@nginx.service \
  openbao-cert-install@nginx.service openbao-cert-install@nginx.path
```

The install spec controls destination cert/key paths, owner, group, modes,
optional explicit SELinux types, optional expected SANs, and reload command.
The agent cannot modify the install spec. The installer skips cleanly when the
instance is not enrolled or nothing is staged.

## Built-in `firewalld-rest` instance

The base image ships a built-in per-service OpenBao instance named
`firewalld-rest` for the host-native `firewalld-dbus-rest` mTLS API daemon. The
daemon runs as `fwrest` (UID/GID `2150`) and is enabled at the `multi-user`
target, but `firewalld-dbus-rest.service` has `ConditionPathExists=` gates for
its server certificate, key, and the host root trust anchor so unenrolled
hosts skip the unit cleanly.

Image-side files:

| Path | Purpose |
| :--- | :--- |
| `/usr/local/bin/firewalld-dbus-rest` | Static daemon binary (pinned GitHub release, SHA256-verified at build time) |
| `/usr/lib/systemd/system/firewalld-dbus-rest.service` | Hardened daemon unit; listens on `0.0.0.0:8443` with mTLS only |
| `/usr/share/polkit-1/rules.d/50-fwrest-firewalld.rules` | Grants only `fwrest` the firewalld D-Bus actions the API needs |
| `/usr/lib/sysusers.d/firewalld-rest.conf` | `fwrest` service account |
| `/usr/share/openbao-agent/firewalld-rest-agent.hcl.in` | Agent template requesting a per-host server certificate from the service PKI role |
| `/usr/share/openbao-agent/firewalld-rest-install.conf.in` | Install spec template for `/etc/pki/tls/{certs,private}/firewalld-rest.*` |
| `/usr/sbin/openbao-enroll-firewalld-rest` | In-image enrollment command |

The service certificate is installed at
`/etc/pki/tls/certs/firewalld-rest.crt` and its key at
`/etc/pki/tls/private/firewalld-rest.key` (root:fwrest, `0644`/`0640`). The
daemon verifies client certificates against
`/etc/pki/ca-trust/source/anchors/openbao-root-ca.pem` (the host trust anchor)
and requires the client cert CommonName/DNS SAN/URI SAN to match
`--mtls-allowed-clients` (default `network-tools-mcp.mesh.homelabb.cc`; use a
unit drop-in to change it). Clients must send their intermediate chain to that
root; the OpenBao client role for `network-tools-mcp` must use
`client_flag=true`, `server_flag=false`.

OpenBao server prerequisites:

- A per-service AppRole policy allowing only `update` on
  `pki-service/issue/firewalld-rest` (or the configured mount/role).
- A server PKI role `firewalld-rest` on `pki-service` with
  `server_flag=true`, `client_flag=false`, and `allowed_domains`/`allow_ip_sans`
  matching the host identity SANs from `/run/openbao-agent/host/identity.json`
  (`fqdn`, `dns_names`, and non-loopback global IPs).
- A separate client PKI role for the `network-tools-mcp` client certificate;
  do not reuse the server role or key.

Enroll after the host itself has been enrolled (`openbao-enroll-host` installs
the root anchor required by the service installer):

```bash
sudo openbao-enroll-firewalld-rest \
  --address https://openbao.example.internal:8200 \
  --role-id-file /path/to/firewalld-rest-role-id \
  --secret-id-file /path/to/firewalld-rest-secret-id \
  --bootstrap-ca /path/to/openbao-endpoint-ca.pem
```

Defaults are `--pki-mount pki-service` and `--pki-role firewalld-rest`; use
`--pki-mount`, `--pki-role`, `--server-name`, or `--no-start` as needed. The
command derives `expected_dns` from the host identity JSON, writes the agent
config and root-owned install spec, creates the state/staging directories,
normalizes ownership (`openbao-agent-firewalld-rest`), and enables/restarts
the agent, cert-install path, and daemon units. Verify with
`sudo openbao-agent-status firewalld-rest` and
`systemctl status firewalld-dbus-rest.service`.

On issuance/renewal the agent writes staged PEMs under
`/var/lib/openbao/firewalld-rest/staging`; `openbao-cert-install@firewalld-rest`
validates the chain/key and expected DNS SANs, atomically installs the pair,
and runs `systemctl reload-or-restart firewalld-dbus-rest.service` (starting it
on first install, SIGHUP reloading cert/key/client CA afterwards). A reload
failure restores the previous pair. `openbao-unenroll-host` intentionally
leaves per-service certificates in place.

Note that the API listens on all interfaces on port 8443; restrict ingress in
firewalld to the `network-tools-mcp` host (and keep the mesh interface out of
accept-all zones such as `trusted`).

## Container trust

`/etc/containers/containers.conf.d/15-ca-trust.conf` adds a container-labelled
copy of the host's generated trust tree as a default read-only Podman bind
mount:

```toml
[containers]
volumes = ["/var/lib/openbao/container-trust:/etc/pki/ca-trust/extracted:ro"]
```

`openbao-container-trust.service` and `openbao-container-trust.path` keep
`/var/lib/openbao/container-trust` synced from `/etc/pki/ca-trust/extracted`
after `update-ca-trust` runs, and label the copy `container_file_t` so SELinux
does not block container access or require relabeling `/etc/pki` on the host.
The image seeds this copy at build time for unenrolled boots.

Containers launched from this repository see the host `update-ca-trust`
output, including the homelab root, without rebuilding their image. For a
third-party image with a different CA layout, bind-mount
`/var/lib/openbao/container-trust` to the path that image uses, or inject the
root through that image's trust mechanism. Applications with a bundled trust
store (for example a Python `certifi` bundle) still need that store configured
separately.

## Unenroll, rotation, and security notes

- `openbao-unenroll-host` stops the host units, removes host credentials,
  staged state, host certificate/key, and the root CA anchor, then reruns
  `update-ca-trust extract`. It warns that services using certificates from the
  homelab CA will stop verifying and intentionally leaves per-service
  certificate instances untouched.
- `openbao-agent-status [instance]` prints config/credential presence, unit
  state, identity, anchor, host certificate expiry, and staged files.
- Short-lived leaves are renewed automatically; keep per-service PKI roles
  restricted to their own names so one compromised agent cannot issue another
  workload's identity.
- Installing a CA in system trust does not make most TLS clients enforce CRL or
  OCSP. Revocation and root/intermediate rotation are operational procedures:
  distribute a new root anchor before issuing from the new hierarchy, and keep
  the root private key offline.
- Root rotation uses the same staging path (`root-ca.pem`) and installer; the
  agent template re-reads KV every `static_secret_render_interval`. Removing
  trust is the explicit unenroll operation above.
