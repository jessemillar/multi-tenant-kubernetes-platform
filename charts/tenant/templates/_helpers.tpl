{{/*
Namespace for this tenant. Prefixed so tenant namespaces are distinguishable
from platform ones at a glance, and so a tenant cannot be named "kube-system".
*/}}
{{- define "tenant.namespace" -}}
tenant-{{ required "tenant name is required" .Values.name }}
{{- end -}}

{{/*
Labels applied to everything this chart creates, so the platform can find and
account for a tenant's resources without guessing from the name.
*/}}
{{- define "tenant.labels" -}}
platform.local/tenant: {{ .Values.name | quote }}
platform.local/managed-by: platform
platform.local/cde: {{ .Values.cde | quote }}
{{- end -}}

{{/*
ClusterRoles a tenant file is allowed to bind.

Hardcoded here rather than exposed in values.yaml, and that is the whole
point. A tenant file *is* Helm values, so an allowlist expressed as a value
is not an allowlist at all: the file being checked could raise its own
ceiling and then step through it.

    name: evil
    allowedClusterRoles: ["cluster-admin"]   # if this were a value
    accessTiers:
      - clusterRole: cluster-admin

Space separated because a Helm define returns a string. Adding a read-only
tier later means adding its ClusterRole name here as well as to the tenant
file, which is the intended friction.
*/}}
{{- define "tenant.allowedClusterRoles" -}}
platform:tenant
{{- end -}}

{{/*
The prefix the API server adds to every group asserted by the identity
provider, set by --oidc-groups-prefix in platform/kind/cluster.yaml, which
carries the matching comment.

Hardcoded for the same reason as the allowlist. As a value, a tenant file
could set it to "" and name the group "system:authenticated", binding its
access tier to every authenticated principal in the cluster.
*/}}
{{- define "tenant.groupPrefix" -}}oidc:{{- end -}}

{{/*
The identity-provider group for an access tier, with that prefix applied.
Defaults to tenant-<name> when the tier does not name one explicitly.
*/}}
{{- define "tenant.group" -}}
{{- $tier := index . 0 -}}
{{- $root := index . 1 -}}
{{- $group := $tier.group | default (printf "tenant-%s" $root.Values.name) -}}
{{- printf "%s%s" (include "tenant.groupPrefix" $root) $group -}}
{{- end -}}
