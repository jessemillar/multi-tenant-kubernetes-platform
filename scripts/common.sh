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
