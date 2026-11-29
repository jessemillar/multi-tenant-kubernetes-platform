#!/usr/bin/env bash
#
# Generates the TLS material Keycloak serves and the API server trusts.
#
# The certificate covers $KEYCLOAK_HOSTNAME, localhost, and 127.0.0.1,
# because the browser and the API server reach Keycloak by different routes
# and both have to trust what they are served.
#
# An earlier version used localhost alone, on the reasoning that the API
# server is a static pod on the node's host network and so localhost means
# the same place in both contexts. It does not: NodePorts are unreachable
# over 127.0.0.1 from the node itself, hardening added for CVE-2020-8558.
# The node reaches Keycloak through the Service's pinned ClusterIP instead,
# under the same hostname, which is why that name is in the SANs.
#
# Everything lands in .local/, which is gitignored. These are generated
# development secrets and must never be committed.
#
# Safe to re-run. Existing certificates are left alone so a running cluster
# doesn't have the ground moved out from under it. Pass --force to regenerate.

set -euo pipefail

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# First thing `make up` runs, so this is where a missing /etc/hosts entry
# gets caught. Failing here costs seconds; without it the same mistake
# surfaces minutes later as an issuer mismatch with an empty value.
require_host_entry

FORCE=false
if [ "${1:-}" = "--force" ]; then
	FORCE=true
fi

if [ -f "$CERT_DIR/tls.crt" ] && [ "$FORCE" = false ]; then
	echo "Certificates already exist in $CERT_DIR (pass --force to regenerate)"
	exit 0
fi

mkdir -p "$CERT_DIR"

echo "==> Generating CA"
openssl req -x509 -newkey rsa:4096 -nodes \
	-keyout "$CERT_DIR/ca.key" \
	-out "$CERT_DIR/ca.crt" \
	-days 365 \
	-subj "/CN=platform-local-ca" \
	-addext "basicConstraints=critical,CA:TRUE" \
	-addext "keyUsage=critical,keyCertSign,cRLSign" \
	2>/dev/null

echo "==> Generating Keycloak server certificate for $KEYCLOAK_HOSTNAME"
openssl req -newkey rsa:2048 -nodes \
	-keyout "$CERT_DIR/tls.key" \
	-out "$CERT_DIR/tls.csr" \
	-subj "/CN=$KEYCLOAK_HOSTNAME" \
	2>/dev/null

# Go's TLS stack, which both the API server and kubelogin use, ignores the CN
# entirely and matches on SANs only.
#
# keycloak.platform.local is the name in the issuer URL, so it is the only one
# that strictly has to be here. The rest are for debugging by hand: the pinned
# ClusterIP is how the node reaches the Service, and localhost is how the host
# reaches it through the kind port mapping.
openssl x509 -req \
	-in "$CERT_DIR/tls.csr" \
	-CA "$CERT_DIR/ca.crt" \
	-CAkey "$CERT_DIR/ca.key" \
	-CAcreateserial \
	-out "$CERT_DIR/tls.crt" \
	-days 365 \
	-extfile <(printf 'subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1,IP:%s\nextendedKeyUsage=serverAuth\n' \
		"$KEYCLOAK_HOSTNAME" "$KEYCLOAK_CLUSTER_IP") \
	2>/dev/null

rm -f "$CERT_DIR/tls.csr" "$CERT_DIR/ca.srl"

echo "==> Done"
echo "    CA:          $CERT_DIR/ca.crt"
echo "    Server cert: $CERT_DIR/tls.crt"
