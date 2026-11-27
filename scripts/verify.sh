#!/usr/bin/env bash
#
# Proves tenant isolation is actually enforced, rather than asserting it in a
# document.
#
# Most checks assert a denial. A platform's security properties are mostly
# things that must NOT be possible, so a test suite for one is mostly
# negative. A NetworkPolicy applied to a CNI that ignores NetworkPolicy looks
# identical to one being enforced, and over-broad RBAC looks identical to
# correct RBAC right up until something should have been denied and was not.
#
# These run under impersonation rather than a tenant login. `kubectl auth
# can-i --as` asks the API server to decide as if it were that user with those
# groups, exercising the same ClusterRole, the same RoleBinding and the same
# group matching, with no token involved.
#
# That is deliberate. A suite depending on an interactive login would hang in
# CI, hang mid-demo, and hang any time nobody had logged in within the token
# lifetime, which this platform deliberately keeps at fifteen minutes to
# satisfy PCI DSS 8.2.8. Authentication is covered separately: `make status`
# asserts the API server can reach the issuer, and the demo performs a real
# browser login. The identity strings below are exactly the ones a real token
# was observed to produce.
#
# Usage: scripts/verify.sh [tenant] [user-email]
#        scripts/verify.sh compycore mike@compycore.example

set -uo pipefail

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

TENANT="${1:-compycore}"
NAMESPACE="tenant-$TENANT"

# Prefixes match --oidc-username-prefix and --oidc-groups-prefix in the kind
# config, and the group naming in charts/tenant.
#
# The group is what actually decides the outcome, because the RoleBinding
# subject is a Group and no user is named anywhere in cluster state. The
# username is read from the realm anyway rather than constructed, so the
# output names a person who really exists instead of a plausible-looking
# fabrication.
AS_GROUP="oidc:tenant-$TENANT"

if [ -n "${2:-}" ]; then
	AS_USER="oidc:$2"
else
	realm_email=$(jq -r --arg g "/tenant-$TENANT" \
		'[.users[] | select(.groups[]? == $g) | .email][0] // empty' "$REALM_FILE" 2>/dev/null)
	[ -n "$realm_email" ] \
		|| die "No user in $REALM_FILE belongs to /tenant-$TENANT. Pass one explicitly."
	AS_USER="oidc:$realm_email"
fi

FAILED=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILED=1; }

# can_i <yes|no> <description> <verb> <resource> [kubectl args...]
can_i() {
	local want="$1" desc="$2"
	shift 2
	local got
	got=$(kubectl auth can-i "$@" \
		--as="$AS_USER" --as-group="$AS_GROUP" --as-group="system:authenticated" \
		2>/dev/null)

	if [ "$got" = "$want" ]; then
		pass "$desc"
	else
		fail "$desc (expected '$want', got '${got:-error}')"
	fi
}

kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 \
	|| die "No namespace $NAMESPACE. Is tenant '$TENANT' onboarded?"

echo "Verifying isolation for tenant '$TENANT'"
echo "  impersonating $AS_USER"
echo "  in group      $AS_GROUP"
echo

echo "Permitted inside their own namespace"
can_i yes "list pods"                      list   pods            -n "$NAMESPACE"
can_i yes "create deployments"             create deployments     -n "$NAMESPACE"
can_i yes "manage their own secrets"       create secrets         -n "$NAMESPACE"
can_i yes "read their own networkpolicies" get    networkpolicies -n "$NAMESPACE"
can_i yes "read their own quota"           get    resourcequotas  -n "$NAMESPACE"
echo

echo "Denied in other namespaces (tenants reach only their own resources)"
can_i no "list pods in default"            list pods    -n default
can_i no "read secrets in kube-system"     get  secrets -n kube-system
can_i no "read the identity provider's secrets" get secrets -n keycloak
echo

echo "Denied cluster-scoped resources"
can_i no "create clusterrolebindings"      create clusterrolebindings
can_i no "create namespaces"               create namespaces
can_i no "list nodes"                      list   nodes
can_i no "create CRDs"                     create customresourcedefinitions
echo

echo "Denied the ability to dismantle their own isolation"
can_i no "delete their own networkpolicies" delete networkpolicies -n "$NAMESPACE"
can_i no "edit their own quota"             update resourcequotas  -n "$NAMESPACE"
can_i no "grant themselves more via RBAC"   create rolebindings    -n "$NAMESPACE"

# Subresources need --subresource. Writing `pods/exec` here would silently
# ask something else entirely: kubectl reads TYPE/NAME as a resource and a
# resource *name*, so `can-i create pods/exec` asks whether a pod may be
# created that happens to be called "exec", which is of course allowed. A
# denial check that passes for the wrong reason is worse than no check.
can_i no "exec into a running pod"   create pods --subresource=exec   -n "$NAMESPACE"
can_i no "attach to a running pod"   create pods --subresource=attach -n "$NAMESPACE"
echo

# Still to add: network isolation between tenants, which needs real workloads
# rather than an authorization question, and admission policy checks once
# Kyverno is in.

if [ "$FAILED" -ne 0 ]; then
	echo "Isolation is NOT intact."
	exit 1
fi

echo "Isolation verified."
