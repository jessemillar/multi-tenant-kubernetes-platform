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
# Switching identity on one machine takes two separate fixes below, because
# two different things cache a login and either one alone hands the next user
# the previous user's identity. Both were found the same way, by a Forbidden
# error naming a user nobody had logged in as.
#
# The first is kubectl's token cache, which is per user here and is not by
# default. `oidc-login` keys it on the issuer URL and client ID, so every
# tenant kubeconfig would otherwise share one entry and the second person to
# use the cluster would silently inherit the first person's token, with no
# browser and no prompt.
#
# The second is Keycloak's own SSO session. With the cache split, a browser
# does open, but the session cookie from the previous login is still in it, so
# Keycloak skips the login form and issues a fresh token for whoever is
# already signed in. That is worse than the cache problem rather than better,
# because the token is new and valid and looks like a successful login.
# `prompt=login` is the OIDC parameter that forbids answering from an existing
# session, so the form is always shown. It costs nothing on a token refresh,
# which uses the refresh token and never opens a browser.
#
# Usage: scripts/gen-kubeconfig.sh <username>

set -euo pipefail

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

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

OUT="$REPO_ROOT/.local/kubeconfig-$USER_NAME"
CONTEXT="kind-$CLUSTER"

require_certs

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
          # Without this every tenant kubeconfig shares one cache entry, keyed
          # on issuer and client ID rather than on the user, and whoever logs
          # in first lends their token to everyone after them. See the note at
          # the top of this script.
          - --token-cache-dir=$REPO_ROOT/.local/oidc-cache-$USER_NAME
          # And without this the browser answers from Keycloak's existing SSO
          # session instead of asking, so the new token names the previous
          # user. Also at the top of this script.
          - --oidc-auth-request-extra-params=prompt=login
        interactiveMode: IfAvailable
EOF

chmod 600 "$OUT"

echo "Wrote $OUT"
echo
echo "Try it:"
echo "    KUBECONFIG=$OUT kubectl get pods"
echo
# Read from the realm rather than restated here, so a password change in one
# place cannot leave this line confidently telling people the wrong thing.
PASSWORD=$(jq -r --arg u "$USER_NAME" \
	'.users[] | select(.username == $u) | .credentials[0].value' "$REALM_FILE")
echo "A browser opens. Log in as $USER_NAME, password '$PASSWORD'."
echo
echo "That command runs in the default namespace, where no tenant is bound, so"
echo "expect Forbidden rather than Unauthorized. The difference is the whole"
echo "point: the token was verified and the identity extracted, then RBAC"
echo "refused, which is why the error names the user and their groups."
echo "Add -n tenant-<name> to reach the namespace they do have."
