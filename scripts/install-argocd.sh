#!/usr/bin/env bash
#
# Installs Argo CD and the objects that turn tenants/ into running tenants.
#
# Two steps, deliberately separate. Argo CD itself comes from the upstream
# chart, pinned. The AppProject and ApplicationSet come from charts/gitops,
# which exists only so the repository URL and revision can come from
# platform/config.env rather than being hardcoded in a manifest.
#
# Argo CD is bootstrap tier: installed imperatively here, not reconciled by
# itself. Everything above it is reconciled. See docs/design.md.

set -euo pipefail

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

ARGOCD_VALUES="$REPO_ROOT/platform/argocd/values.yaml"
GITOPS_CHART="$REPO_ROOT/charts/gitops"

# No check on TENANT_REPO_URL here on purpose. charts/gitops validates it and
# calls fail, which is the right place: the chart is what consumes the value.
# Repeating the condition here would be a second copy to keep in step.

echo "==> Argo CD"
helm upgrade --install argocd argo-cd \
	--repo https://argoproj.github.io/argo-helm \
	--version "$ARGOCD_CHART_VERSION" \
	--namespace argocd \
	--create-namespace \
	--values "$ARGOCD_VALUES" \
	--wait --timeout 10m

echo "==> Tenant AppProject and ApplicationSet"
echo "    repo: $TENANT_REPO_URL @ $TENANT_REPO_REVISION"
helm upgrade --install gitops "$GITOPS_CHART" \
	--namespace argocd \
	--set repoURL="$TENANT_REPO_URL" \
	--set revision="$TENANT_REPO_REVISION"

# Wait for the generator to produce something, rather than returning and
# letting `make status` fail against a controller that has simply not run
# yet.
#
# This is also the step that catches an unreachable repository, which is the
# failure worth catching: everything else succeeds, the cluster looks
# healthy, and there are silently no tenants.
echo "==> Waiting for tenant Applications"
EXPECTED=$(tenant_file_count)
DEADLINE=$((SECONDS + 180))
while :; do
	ACTUAL=$(tenant_app_count)
	[ "$ACTUAL" -ge "$EXPECTED" ] && break

	if ((SECONDS >= DEADLINE)); then
		echo >&2
		echo "Argo CD generated $ACTUAL Applications, expected $EXPECTED." >&2
		echo "The repository is probably unreachable from inside the cluster:" >&2
		echo "    $TENANT_REPO_URL @ $TENANT_REPO_REVISION" >&2
		echo >&2
		echo "Note it must be reachable from the cluster, not just from here," >&2
		echo "and the tenant files must actually be pushed to it." >&2
		kubectl -n argocd get applicationset tenants \
			-o jsonpath='{.status.conditions[*].message}' >&2 2>/dev/null || true
		echo >&2
		exit 1
	fi
	sleep 5
done

echo "    $EXPECTED tenant Applications generated"
echo
echo "==> Argo CD is up"
echo "    UI:       kubectl -n argocd port-forward svc/argocd-server 8080:80"
echo "    Password: kubectl -n argocd get secret argocd-initial-admin-secret \\"
echo "                -o jsonpath='{.data.password}' | base64 -d"
