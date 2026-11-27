#!/usr/bin/env bash
#
# Deploys Keycloak as the platform's identity provider.
#
# The TLS material and the realm are passed in as a Secret and a ConfigMap
# built here rather than committed as manifests. The certificate is generated
# locally and must never reach the repository, and keeping the realm as real
# JSON on disk means it stays valid and editable instead of being embedded in
# YAML.
#
# Safe to re-run.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../platform/config.env
source "$REPO_ROOT/platform/config.env"

CERT_DIR="$REPO_ROOT/.local/certs"
MANIFEST="$REPO_ROOT/platform/keycloak/keycloak.yaml"
REALM="$REPO_ROOT/platform/keycloak/realm-platform.json"

if [ ! -f "$CERT_DIR/tls.crt" ]; then
	echo "Missing $CERT_DIR/tls.crt. Run 'make certs' first." >&2
	exit 1
fi

echo "==> Namespace"
kubectl create namespace keycloak --dry-run=client -o yaml | kubectl apply -f -

echo "==> TLS secret"
kubectl -n keycloak create secret tls keycloak-tls \
	--cert="$CERT_DIR/tls.crt" \
	--key="$CERT_DIR/tls.key" \
	--dry-run=client -o yaml | kubectl apply -f -

echo "==> Realm"
kubectl -n keycloak create configmap keycloak-realm \
	--from-file="realm-platform.json=$REALM" \
	--dry-run=client -o yaml | kubectl apply -f -

echo "==> Deployment"
sed "s|KEYCLOAK_VERSION_PLACEHOLDER|$KEYCLOAK_VERSION|" "$MANIFEST" | kubectl apply -f -

echo "==> Waiting for rollout"
kubectl -n keycloak rollout status deployment/keycloak --timeout=5m

ISSUER_URL="https://$KEYCLOAK_HOSTNAME:$KEYCLOAK_PORT/realms/platform"

echo "==> Checking the discovery document"
# This is the exact request the API server makes to find Keycloak's signing
# keys. If the issuer it reports back does not match the API server's
# --oidc-issuer-url character for character, every login will fail.
REPORTED=$(curl -sS --cacert "$CERT_DIR/ca.crt" --retry 10 --retry-delay 2 --retry-all-errors \
	"$ISSUER_URL/.well-known/openid-configuration" | jq -r '.issuer')

if [ "$REPORTED" != "$ISSUER_URL" ]; then
	echo >&2
	echo "Issuer mismatch." >&2
	echo "  expected: $ISSUER_URL" >&2
	echo "  reported: $REPORTED" >&2
	exit 1
fi

echo "    issuer: $REPORTED"
echo
echo "==> Keycloak is up"
echo "    Admin console: https://$KEYCLOAK_HOSTNAME:$KEYCLOAK_PORT/admin  (admin / admin)"
echo
echo "    Users, read from the realm rather than restated here so this cannot"
echo "    drift from what was actually imported:"
jq -r '.users[] | "      \(.username)  \(.email)  \(.groups | join(" "))"' "$REALM"
