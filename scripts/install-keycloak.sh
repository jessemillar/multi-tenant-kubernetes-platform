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

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

MANIFEST="$REPO_ROOT/platform/keycloak/keycloak.yaml"
REALM="$REALM_FILE"

require_certs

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
# The checksum is why editing the realm actually takes effect. See the comment
# on the annotation in the manifest: the ConfigMap name is fixed, so without
# this the Deployment never changes and the running pod keeps serving the
# realm it imported at startup.
# Field 1 only. sha256sum prints "<hash>  <filename>", and that filename is
# an absolute path, so keeping it would make the annotation differ between
# checkouts and roll the Deployment for no reason.
REALM_CHECKSUM=$(sha256sum "$REALM" | cut -d' ' -f1)
sed -e "s|KEYCLOAK_VERSION_PLACEHOLDER|$KEYCLOAK_VERSION|" \
	-e "s|REALM_CHECKSUM_PLACEHOLDER|$REALM_CHECKSUM|" \
	"$MANIFEST" | kubectl apply -f -

echo "==> Waiting for rollout"
kubectl -n keycloak rollout status deployment/keycloak --timeout=5m

echo "==> Checking the discovery document"
# This is the exact request the API server makes to find Keycloak's signing
# keys. If the issuer it reports back does not match the API server's
# --oidc-issuer-url character for character, every login will fail.
REPORTED=$(curl -sS --cacert "$CERT_DIR/ca.crt" --retry 10 --retry-delay 2 --retry-all-errors \
	"$ISSUER/.well-known/openid-configuration" | jq -r '.issuer')

if [ "$REPORTED" != "$ISSUER" ]; then
	echo >&2
	echo "Issuer mismatch." >&2
	echo "  expected: $ISSUER" >&2
	echo "  reported: $REPORTED" >&2
	exit 1
fi

echo "    issuer: $REPORTED"

echo "==> Waiting for the API server to reach the issuer"
# The check above proves the *host* can reach Keycloak, through kind's port
# mapping to 127.0.0.1. The API server cannot use that path. It goes to the
# pinned ClusterIP instead, which only works once the Service endpoint is
# programmed into the datapath, and that lags the pod reporting Ready. Until
# then the API server logs an OIDC error on every retry.
#
# So a passing discovery check does not mean logins work yet. Waiting here is
# deliberate: bring-up is already slow and is allowed to block, whereas
# `make status` should report state rather than wait for it to settle.
#
# The window has to be wider than the retry interval or a quiet sample could
# just be the gap between two attempts. Forty seconds clears the slowest
# observed, a hung request bounded by its own 30s client timeout.
deadline=$((SECONDS + 180))
while :; do
	# Split from the count on purpose. This script runs under `set -e`, and
	# `grep -c` exits non-zero when it matches nothing, which is the success
	# case here. Counting inside the same assignment would abort the script
	# the moment the platform became healthy.
	logs=$(kubectl -n kube-system logs "kube-apiserver-$CONTROL_PLANE" \
		--since=40s 2>/dev/null) || die "cannot read API server logs"
	errors=$(printf '%s' "$logs" | grep -ci 'oidc authenticator' || true)
	[ "$errors" -eq 0 ] && break
	((SECONDS < deadline)) || die "API server still cannot reach $ISSUER after 180s"
	sleep 5
done

echo
echo "==> Keycloak is up"
echo "    Admin console: https://$KEYCLOAK_HOSTNAME:$KEYCLOAK_PORT/admin  (admin / admin)"
echo
echo "    Users, read from the realm rather than restated here so this cannot"
echo "    drift from what was actually imported:"
jq -r '.users[] | "      \(.username)  \(.email)  \(.groups | join(" "))"' "$REALM"
