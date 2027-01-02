#!/usr/bin/env bash
# Self-contained test for the OpenBao certificate installer and unenroll helper.
# Run as root: sudo build/scripts/test-openbao-cert-install.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL="${REPO_ROOT}/rootfs/common/usr/libexec/openbao/install-cert"
UNENROLL="${REPO_ROOT}/rootfs/common/usr/sbin/openbao-unenroll-host"

if [ "$(id -u)" -ne 0 ]; then
    echo "Run this test as root (sudo)." >&2
    exit 1
fi

TEST_ROOT="$(mktemp -d /tmp/openbao-cert-test.XXXXXX)"
trap 'rm -rf "$TEST_ROOT"' EXIT

export OPENBAO_STATE_ROOT="${TEST_ROOT}/state"
export OPENBAO_CONFIG_ROOT="${TEST_ROOT}/etc"
export OPENBAO_TRUST_ANCHOR="${TEST_ROOT}/trust/openbao-root-ca.pem"
export OPENBAO_HOST_CERT="${TEST_ROOT}/tls/certs/host.crt"
export OPENBAO_HOST_KEY="${TEST_ROOT}/tls/private/host.key"
export OPENBAO_IDENTITY_FILE="${TEST_ROOT}/identity.json"
export OPENBAO_CA_BUNDLE="${TEST_ROOT}/ca-trust/extracted/pem/tls-ca-bundle.pem"
export OPENBAO_UPDATE_CA_TRUST_BIN="${TEST_ROOT}/fake-update-ca-trust"
export OPENBAO_TEST_UPDATE_LOG="${TEST_ROOT}/update-ca-trust.log"
export OPENBAO_SKIP_CONTAINER_SYNC=1

mkdir -p "${TEST_ROOT}/bin"
cat > "${TEST_ROOT}/bin/systemctl" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "${TEST_ROOT}/bin/systemctl"

cat > "${OPENBAO_UPDATE_CA_TRUST_BIN}" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "${OPENBAO_TEST_UPDATE_LOG}"
mkdir -p "$(dirname "${OPENBAO_CA_BUNDLE}")"
if [ -f "${OPENBAO_TRUST_ANCHOR}" ]; then
    cat "${OPENBAO_TRUST_ANCHOR}" > "${OPENBAO_CA_BUNDLE}"
else
    : > "${OPENBAO_CA_BUNDLE}"
fi
EOF
chmod +x "${OPENBAO_UPDATE_CA_TRUST_BIN}"

# --- generate an offline root -> intermediate -> leaf hierarchy -------------
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 2 \
    -keyout "${TEST_ROOT}/root.key" -out "${TEST_ROOT}/root.pem" \
    -subj "/CN=Homelab Test Root CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1

openssl req -newkey rsa:2048 -nodes -sha256 \
    -keyout "${TEST_ROOT}/inter.key" -out "${TEST_ROOT}/inter.csr" \
    -subj "/CN=Homelab Test Host Intermediate" >/dev/null 2>&1
cat > "${TEST_ROOT}/inter.ext" <<'EOF'
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EOF
openssl x509 -req -sha256 -days 2 -in "${TEST_ROOT}/inter.csr" \
    -CA "${TEST_ROOT}/root.pem" -CAkey "${TEST_ROOT}/root.key" -CAcreateserial \
    -out "${TEST_ROOT}/inter.pem" -extfile "${TEST_ROOT}/inter.ext" >/dev/null 2>&1

make_leaf() {
    local name="$1" serial="$2"
    openssl req -newkey rsa:2048 -nodes -sha256 \
        -keyout "${TEST_ROOT}/${name}.key" -out "${TEST_ROOT}/${name}.csr" \
        -subj "/CN=testhost.example.internal" >/dev/null 2>&1
    cat > "${TEST_ROOT}/${name}.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=DNS:testhost.example.internal,DNS:testhost,IP:192.0.2.10
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EOF
    openssl x509 -req -sha256 -days 2 -in "${TEST_ROOT}/${name}.csr" \
        -CA "${TEST_ROOT}/inter.pem" -CAkey "${TEST_ROOT}/inter.key" \
        -set_serial "${serial}" -out "${TEST_ROOT}/${name}.pem" \
        -extfile "${TEST_ROOT}/${name}.ext" >/dev/null 2>&1
}
make_leaf leaf 1001

cat > "${OPENBAO_IDENTITY_FILE}" <<'EOF'
{
  "fqdn": "testhost.example.internal",
  "short_name": "testhost",
  "dns_names": ["testhost.example.internal", "testhost"],
  "ips": ["192.0.2.10"]
}
EOF

stage_host() {
    local leaf="$1"
    mkdir -p "${OPENBAO_STATE_ROOT}/host/staging"
    cp "${TEST_ROOT}/root.pem" "${OPENBAO_STATE_ROOT}/host/staging/root-ca.pem"
    cp "${TEST_ROOT}/inter.pem" "${OPENBAO_STATE_ROOT}/host/staging/ca-chain.pem"
    cp "${TEST_ROOT}/${leaf}.pem" "${OPENBAO_STATE_ROOT}/host/staging/cert.pem"
    cp "${TEST_ROOT}/${leaf}.key" "${OPENBAO_STATE_ROOT}/host/staging/key.pem"
    # staging files are normally agent-owned, not root-owned
    chown -R 65534:65534 "${OPENBAO_STATE_ROOT}/host/staging"
}

# --- host install, idempotency, and failed-update preservation --------------
stage_host leaf
mkdir -p "$(dirname "${OPENBAO_CONFIG_ROOT}/host/agent.hcl")"
echo '# test config' > "${OPENBAO_CONFIG_ROOT}/host/agent.hcl"
echo '# test config' > "${TEST_ROOT}/dummy"

"${INSTALL}" host
cmp "${OPENBAO_TRUST_ANCHOR}" "${TEST_ROOT}/root.pem"
cmp "${OPENBAO_HOST_CERT}" "${TEST_ROOT}/leaf.pem"
cmp "${OPENBAO_HOST_KEY}" "${TEST_ROOT}/leaf.key"
[ "$(stat -c '%a' "${OPENBAO_HOST_KEY}")" = "600" ]
[ -f "${OPENBAO_CA_BUNDLE}" ]
grep -q '^extract$' "${OPENBAO_TEST_UPDATE_LOG}"

# Reinstall with matching files must not trigger a trust refresh.
before_lines="$(wc -l < "${OPENBAO_TEST_UPDATE_LOG}")"
"${INSTALL}" host
after_lines="$(wc -l < "${OPENBAO_TEST_UPDATE_LOG}")"
[ "$before_lines" = "$after_lines" ]

# A mismatched key must fail without disturbing the installed pair.
make_leaf badleaf 2002
cp "${TEST_ROOT}/badleaf.key" "${OPENBAO_STATE_ROOT}/host/staging/key.pem"
if "${INSTALL}" host >/dev/null 2>&1; then
    echo "expected mismatched key install to fail" >&2
    exit 1
fi
cmp "${OPENBAO_HOST_CERT}" "${TEST_ROOT}/leaf.pem"
cmp "${OPENBAO_HOST_KEY}" "${TEST_ROOT}/leaf.key"

# --- per-service install, SAN validation, reload, and rollback --------------
mkdir -p "${OPENBAO_CONFIG_ROOT}/nginx" "${OPENBAO_STATE_ROOT}/nginx/staging"
cp "${TEST_ROOT}/inter.pem" "${OPENBAO_STATE_ROOT}/nginx/staging/ca-chain.pem"
cp "${TEST_ROOT}/leaf.pem" "${OPENBAO_STATE_ROOT}/nginx/staging/cert.pem"
cp "${TEST_ROOT}/leaf.key" "${OPENBAO_STATE_ROOT}/nginx/staging/key.pem"
chown -R 65534:65534 "${OPENBAO_STATE_ROOT}/nginx/staging"
echo '# test config' > "${OPENBAO_CONFIG_ROOT}/nginx/agent.hcl"
cat > "${OPENBAO_CONFIG_ROOT}/nginx/install.conf" <<EOF
cert_dest=${TEST_ROOT}/service/nginx.crt
key_dest=${TEST_ROOT}/service/nginx.key
owner=root
group=root
cert_mode=0644
key_mode=0600
expected_dns=testhost.example.internal,testhost
expected_ips=192.0.2.10
reload_command=touch ${TEST_ROOT}/reloaded
EOF
chmod 0600 "${OPENBAO_CONFIG_ROOT}/nginx/install.conf"

"${INSTALL}" nginx
cmp "${TEST_ROOT}/service/nginx.crt" "${TEST_ROOT}/leaf.pem"
cmp "${TEST_ROOT}/service/nginx.key" "${TEST_ROOT}/leaf.key"
[ -f "${TEST_ROOT}/reloaded" ]

# A reload failure must restore the previous certificate and key.
make_leaf leaf2 3003
cp "${TEST_ROOT}/leaf2.pem" "${OPENBAO_STATE_ROOT}/nginx/staging/cert.pem"
cp "${TEST_ROOT}/leaf2.key" "${OPENBAO_STATE_ROOT}/nginx/staging/key.pem"
sed -i 's|^reload_command=.*|reload_command=exit 7|' "${OPENBAO_CONFIG_ROOT}/nginx/install.conf"
if "${INSTALL}" nginx >/dev/null 2>&1; then
    echo "expected reload failure to fail install" >&2
    exit 1
fi
cmp "${TEST_ROOT}/service/nginx.crt" "${TEST_ROOT}/leaf.pem"
cmp "${TEST_ROOT}/service/nginx.key" "${TEST_ROOT}/leaf.key"

# A non-root-owned or group-writable install spec must be rejected.
sed -i 's|^reload_command=.*|reload_command=true|' "${OPENBAO_CONFIG_ROOT}/nginx/install.conf"
chmod 0664 "${OPENBAO_CONFIG_ROOT}/nginx/install.conf"
if "${INSTALL}" nginx >/dev/null 2>&1; then
    echo "expected group-writable install spec to fail" >&2
    exit 1
fi
chmod 0600 "${OPENBAO_CONFIG_ROOT}/nginx/install.conf"

# --- unenroll removes host state, certs, anchor, and refreshes trust --------
PATH="${TEST_ROOT}/bin:${PATH}" "${UNENROLL}" >/dev/null
[ ! -e "${OPENBAO_TRUST_ANCHOR}" ]
[ ! -e "${OPENBAO_HOST_CERT}" ]
[ ! -e "${OPENBAO_STATE_ROOT}/host" ]
[ ! -e "${OPENBAO_CONFIG_ROOT}/host" ]
[ -e "${TEST_ROOT}/service/nginx.crt" ]

# The watch units must not use PathExists on persistent files: they remain
# after the oneshot service runs and would retrigger it until start-limit-hit.
PATH_UNIT="${REPO_ROOT}/rootfs/common/usr/lib/systemd/system/openbao-cert-install@.path"
if grep -q '^PathExists=' "${PATH_UNIT}"; then
    echo "PathExists= in ${PATH_UNIT} causes a post-install retrigger loop" >&2
    exit 1
fi
grep -q '^PathChanged=.*/staging/bundle\.pem$' "${PATH_UNIT}"

TRUST_PATH_UNIT="${REPO_ROOT}/rootfs/common/usr/lib/systemd/system/openbao-container-trust.path"
if grep -q '^PathExists=' "${TRUST_PATH_UNIT}"; then
    echo "PathExists= in ${TRUST_PATH_UNIT} causes a post-sync retrigger loop" >&2
    exit 1
fi
grep -q '^PathChanged=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle\.pem$' "${TRUST_PATH_UNIT}"
grep -q 'openbao-container-trust\.service' "${REPO_ROOT}/Containerfile"

# openbao-host-identity.service must disable start-rate limiting in [Unit] so
# legitimate multi-interface boot bursts do not trip start-limit-hit.
IDENTITY_SERVICE="${REPO_ROOT}/rootfs/common/usr/lib/systemd/system/openbao-host-identity.service"
python3 - "${IDENTITY_SERVICE}" <<'EOF'
import configparser, sys

parser = configparser.ConfigParser(interpolation=None, strict=False)
parser.optionxform = str
parser.read(sys.argv[1], encoding="utf-8")
val = parser.get("Unit", "StartLimitIntervalSec", fallback=None)
if val != "0":
    raise SystemExit(
        f"Expected [Unit] StartLimitIntervalSec=0 in {sys.argv[1]}, got {val!r}"
    )
EOF

# NetworkManager dispatcher must filter actions and skip virtual interfaces
# excluded by host-identity's EXCLUDED_IFACE_PREFIXES.
NM_DISPATCHER="${REPO_ROOT}/rootfs/common/etc/NetworkManager/dispatcher.d/90-openbao-host-identity"
HOST_IDENTITY="${REPO_ROOT}/rootfs/common/usr/libexec/openbao/host-identity"
sh -n "${NM_DISPATCHER}"

NM_BIN="${TEST_ROOT}/nm-bin"
NM_LOG="${TEST_ROOT}/nm-systemctl.log"
mkdir -p "${NM_BIN}"
cat > "${NM_BIN}/systemctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "${NM_LOG}"
EOF
chmod +x "${NM_BIN}/systemctl"

assert_nm_triggers() {
    local iface="$1" action="$2"
    : > "${NM_LOG}"
    PATH="${NM_BIN}:${PATH}" "${NM_DISPATCHER}" "${iface}" "${action}"
    if [ "$(cat "${NM_LOG}")" != "--no-block try-restart openbao-host-identity.service" ]; then
        echo "expected NM dispatcher (${iface}, ${action}) to trigger try-restart, got: $(cat "${NM_LOG}")" >&2
        exit 1
    fi
}

assert_nm_skips() {
    local iface="$1" action="$2"
    : > "${NM_LOG}"
    PATH="${NM_BIN}:${PATH}" "${NM_DISPATCHER}" "${iface}" "${action}"
    if [ -s "${NM_LOG}" ]; then
        echo "expected NM dispatcher (${iface}, ${action}) to skip, got: $(cat "${NM_LOG}")" >&2
        exit 1
    fi
}

assert_nm_triggers "eth0" "up"
assert_nm_triggers "enp0s3" "dhcp4-change"
assert_nm_triggers "wlp2s0" "dhcp6-change"
assert_nm_triggers "none" "hostname"
assert_nm_triggers "" "hostname"

for action in pre-up down pre-down connectivity-change reapply dns-change vpn-up ""; do
    assert_nm_skips "eth0" "${action}"
done
: > "${NM_LOG}"
PATH="${NM_BIN}:${PATH}" "${NM_DISPATCHER}"
if [ -s "${NM_LOG}" ]; then
    echo "expected NM dispatcher with no args to skip, got: $(cat "${NM_LOG}")" >&2
    exit 1
fi

for iface in lo veth1234 docker0 podman0 cni-podman0 flannel.1 cali0123 virbr0 vnet0 br-123456 kube-ipvs0; do
    for action in up dhcp4-change dhcp6-change; do
        assert_nm_skips "${iface}" "${action}"
    done
done

# Ensure every EXCLUDED_IFACE_PREFIXES entry in host-identity is also skipped by
# the NetworkManager dispatcher script.
while IFS= read -r prefix; do
    sample="${prefix}"
    [ "${prefix}" = "lo" ] || sample="${prefix}0"
    assert_nm_skips "${sample}" "up"
done < <(python3 - "${HOST_IDENTITY}" <<'EOF'
import ast, sys

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read(), filename=sys.argv[1])
for node in tree.body:
    if isinstance(node, ast.Assign):
        for target in node.targets:
            if isinstance(target, ast.Name) and target.id == "EXCLUDED_IFACE_PREFIXES":
                for item in ast.literal_eval(node.value):
                    print(item)
                raise SystemExit(0)
raise SystemExit("EXCLUDED_IFACE_PREFIXES not found")
EOF
)

# --- dual-mode mTLS client certificate rotation & unit checks ---------------
ROTATE_CLIENT="${REPO_ROOT}/rootfs/common/usr/libexec/openbao/rotate-client-cert"
AGENT_SERVICE="${REPO_ROOT}/rootfs/common/usr/lib/systemd/system/openbao-agent@.service"
grep -q 'ReadWritePaths=.*/var/lib/openbao/%i' "${AGENT_SERVICE}"

mkdir -p "${OPENBAO_STATE_ROOT}/host/staging"
cp "${TEST_ROOT}/leaf.pem" "${OPENBAO_STATE_ROOT}/host/staging/client.crt"
cp "${TEST_ROOT}/leaf.key" "${OPENBAO_STATE_ROOT}/host/staging/client.key"
cp "${TEST_ROOT}/inter.pem" "${OPENBAO_STATE_ROOT}/host/staging/client-ca-chain.pem"
"${ROTATE_CLIENT}" host
[ -f "${OPENBAO_STATE_ROOT}/host/client.crt" ]
[ -f "${OPENBAO_STATE_ROOT}/host/client.key" ]
[ "$(stat -c '%a' "${OPENBAO_STATE_ROOT}/host/client.crt")" = "600" ]
[ "$(stat -c '%a' "${OPENBAO_STATE_ROOT}/host/client.key")" = "600" ]
cmp "${OPENBAO_STATE_ROOT}/host/client.key" "${TEST_ROOT}/leaf.key"
# Combined bundle includes both leaf and chain.
[ "$(grep -c 'BEGIN CERTIFICATE' "${OPENBAO_STATE_ROOT}/host/client.crt")" -eq 2 ]

# A mismatched staged client key must fail without replacing the existing pair.
cp "${TEST_ROOT}/badleaf.key" "${OPENBAO_STATE_ROOT}/host/staging/client.key"
if "${ROTATE_CLIENT}" host >/dev/null 2>&1; then
    echo "expected mismatched client cert/key rotation to fail" >&2
    exit 1
fi
cmp "${OPENBAO_STATE_ROOT}/host/client.key" "${TEST_ROOT}/leaf.key"

echo "PASS: openbao certificate installer and unenroll tests"
