#!/usr/bin/env bash
#
# Generates the TLS material Keycloak serves and the API server trusts.
#
# Both the browser and the API server reach Keycloak at https://localhost:8443,
# so the certificate only ever needs to be valid for localhost. The API server
# runs as a static pod on the node's host network, which is why localhost means
# the same place in both contexts.
#
# Everything lands in .local/, which is gitignored. These are generated
# development secrets and must never be committed.
#
# Safe to re-run. Existing certificates are left alone so a running cluster
# doesn't have the ground moved out from under it. Pass --force to regenerate.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERT_DIR="$REPO_ROOT/.local/certs"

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

echo "==> Generating Keycloak server certificate for localhost"
openssl req -newkey rsa:2048 -nodes \
	-keyout "$CERT_DIR/tls.key" \
	-out "$CERT_DIR/tls.csr" \
	-subj "/CN=localhost" \
	2>/dev/null

# The SAN has to carry both the name and the literal address. Go's TLS stack,
# which both the API server and kubelogin use, ignores the CN entirely and
# matches on SANs only.
openssl x509 -req \
	-in "$CERT_DIR/tls.csr" \
	-CA "$CERT_DIR/ca.crt" \
	-CAkey "$CERT_DIR/ca.key" \
	-CAcreateserial \
	-out "$CERT_DIR/tls.crt" \
	-days 365 \
	-extfile <(printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n') \
	2>/dev/null

rm -f "$CERT_DIR/tls.csr" "$CERT_DIR/ca.srl"

echo "==> Done"
echo "    CA:          $CERT_DIR/ca.crt"
echo "    Server cert: $CERT_DIR/tls.crt"
