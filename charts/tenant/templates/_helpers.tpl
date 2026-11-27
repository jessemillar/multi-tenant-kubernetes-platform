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
The identity-provider group for an access tier, with the API server's prefix.
Defaults to tenant-<name> when the tier does not name one explicitly.

The prefix is not decoration. --oidc-groups-prefix keeps groups asserted by
Keycloak in their own namespace so they can never collide with a built-in
group such as system:masters.
*/}}
{{- define "tenant.group" -}}
{{- $tier := index . 0 -}}
{{- $root := index . 1 -}}
{{- $group := $tier.group | default (printf "tenant-%s" $root.Values.name) -}}
{{- printf "%s%s" $root.Values.groupPrefix $group -}}
{{- end -}}
