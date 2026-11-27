#!/usr/bin/env bash
#
# Writes a tenant kubeconfig to .local/kubeconfig-<user>.
#
# This file contains no credential and grants no access on its own.
#
# That distinction matters, because the brief prohibits handing tenants static
# kubeconfig tokens or certificates. Two certificates do appear here, and
# neither is one:
#
#   certificate-authority-data (cluster)   the cluster's CA public cert
#   --certificate-authority-data (plugin)  Keycloak's CA public cert
#
# Both are trust anchors used to verify a server to this client, the opposite
# direction from authentication. A credential would need a matching private
# key, as client-certificate-data plus client-key-data, and there is none here.
# Publishing this file would give an attacker nothing.
#
# What authenticates the user is the exec stanza: kubectl runs
# `kubectl oidc-login`, a browser opens, Keycloak authenticates the human, and
# a short-lived token is cached outside this file. Delete that cache and the
# kubeconfig alone gets you a fresh login prompt, not access.
#
# Usage: scripts/gen-kubeconfig.sh <username>

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../platform/config.env
source "$REPO_ROOT/platform/config.env"

REALM_FILE="$REPO_ROOT/platform/keycloak/realm-platform.json"

# Read the users out of the realm rather than restating them. A hardcoded list
# starts lying the moment someone adds a tenant.
realm_users() {
	jq -r '[.users[].username] | join(", ")' "$REALM_FILE" 2>/dev/null
}

USER_NAME="${1:-}"
if [ -z "$USER_NAME" ]; then
	echo "Usage: $0 <username>" >&2
	echo "Users in the realm: $(realm_users)" >&2
	exit 1
fi

if ! jq -e --arg u "$USER_NAME" '.users[] | select(.username == $u)' "$REALM_FILE" >/dev/null 2>&1; then
	echo "No user '$USER_NAME' in the realm." >&2
	echo "Users in the realm: $(realm_users)" >&2
	exit 1
fi

CERT_DIR="$REPO_ROOT/.local/certs"
OUT="$REPO_ROOT/.local/kubeconfig-$USER_NAME"
ISSUER="https://$KEYCLOAK_HOSTNAME:$KEYCLOAK_PORT/realms/platform"
CONTEXT="kind-${CLUSTER:-platform}"

if [ ! -f "$CERT_DIR/ca.crt" ]; then
	echo "Missing $CERT_DIR/ca.crt. Run 'make certs' first." >&2
	exit 1
fi

# Reuse the cluster's address and CA from the admin kubeconfig, but none of its
# credentials.
API_SERVER=$(kubectl config view -o jsonpath="{.clusters[?(@.name==\"$CONTEXT\")].cluster.server}")
CLUSTER_CA=$(kubectl config view --raw -o jsonpath="{.clusters[?(@.name==\"$CONTEXT\")].cluster.certificate-authority-data}")

if [ -z "$API_SERVER" ]; then
	echo "No context named $CONTEXT. Is the cluster up?" >&2
	exit 1
fi

# Inlined so the kubeconfig does not depend on a file path that exists only on
# this machine.
KEYCLOAK_CA_DATA=$(base64 -w0 < "$CERT_DIR/ca.crt")

mkdir -p "$(dirname "$OUT")"

cat > "$OUT" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: platform
    cluster:
      server: $API_SERVER
      certificate-authority-data: $CLUSTER_CA
contexts:
  # Named for the user, not just the cluster, so a prompt showing the current
  # context says which identity is active. Admin and tenant sessions are
  # otherwise easy to confuse.
  - name: $USER_NAME@platform
    context:
      cluster: platform
      user: $USER_NAME
current-context: $USER_NAME@platform
users:
  - name: $USER_NAME
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: kubectl
        args:
          - oidc-login
          - get-token
          - --oidc-issuer-url=$ISSUER
          - --oidc-client-id=kubernetes
          - --certificate-authority-data=$KEYCLOAK_CA_DATA
        interactiveMode: IfAvailable
EOF

chmod 600 "$OUT"

echo "Wrote $OUT"
echo
echo "Try it:"
echo "    KUBECONFIG=$OUT kubectl get pods"
echo
echo "A browser opens. Log in as $USER_NAME, password 'password'."
echo "Expect authentication to succeed and authorization to fail: there is no"
echo "RBAC yet, so the error should name the user and their groups."
