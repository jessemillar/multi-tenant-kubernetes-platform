# Shared setup for the scripts in this directory.
#
# Sourced, never executed, which is why this file is not marked executable.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
#
# Provides REPO_ROOT, CERT_DIR, CLUSTER, CONTROL_PLANE, ISSUER, and everything
# defined in platform/config.env.

# BASH_SOURCE[0] is this file, so the repo root is one level up from the
# directory holding it. Resolving it this way means the scripts work from any
# working directory.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../platform/config.env
source "$REPO_ROOT/platform/config.env"

CERT_DIR="$REPO_ROOT/.local/certs"

# Overridable so a second cluster can be stood up alongside the first.
CLUSTER="${CLUSTER:-platform}"
CONTROL_PLANE="${CLUSTER}-control-plane"

# The one string that has to match everywhere: the API server's
# --oidc-issuer-url, Keycloak's KC_HOSTNAME, and the `iss` claim in every
# token. Built from config.env so it cannot drift between scripts.
ISSUER="https://$KEYCLOAK_HOSTNAME:$KEYCLOAK_PORT/realms/platform"

REALM_FILE="$REPO_ROOT/platform/keycloak/realm-platform.json"

die() {
	echo "$*" >&2
	exit 1
}

require_certs() {
	[ -f "$CERT_DIR/ca.crt" ] || die "Missing $CERT_DIR/ca.crt. Run 'make certs' first."
}

# Observations shared between the install scripts and health-check.sh.
#
# The two use them differently on purpose: an install script polls until a
# condition settles, because `make up` should not return while the platform
# is still converging, while health-check.sh reads once and reports, because
# a health check that waits is a health check nobody trusts the timing of.
#
# The behaviour differs; the question being asked must not. Defined once so a
# changed label, glob or log pattern cannot be updated in one place and
# missed in the other.

# Errors the API server logged while trying to reach the OIDC issuer, within
# the given window. The window has to be wider than the retry interval or a
# quiet sample is just the gap between two attempts: refused connections
# retry every 10s, but a request that hangs is bounded by its own 30s client
# timeout.
OIDC_ERROR_WINDOW=40s

oidc_error_count() {
	local logs
	logs=$(kubectl -n kube-system logs "kube-apiserver-$CONTROL_PLANE" \
		--since="${1:-$OIDC_ERROR_WINDOW}" 2>/dev/null) || return 1
	printf '%s' "$logs" | grep -ci 'oidc authenticator' || true
}

# How many tenants should exist, and how many Argo CD actually generated.
# Comparing them is how an unreachable repository gets noticed: every other
# signal stays green and the cluster simply has no tenants in it.
tenant_file_count() {
	find "$REPO_ROOT/tenants" -maxdepth 1 -name '*.yaml' 2>/dev/null | wc -l
}

tenant_app_count() {
	kubectl -n argocd get applications.argoproj.io \
		-l platform.local/managed-by=platform --no-headers 2>/dev/null | wc -l
}
