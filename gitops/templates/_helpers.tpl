{{- /* versions.env as a map. The file is a link to the one at the project root. */}}
{{- define "gitops.pins" -}}
{{- $pins := dict }}
{{- range splitList "\n" (required "versions.env is missing" (.Files.Get "versions.env")) }}
{{- if regexMatch "^[A-Z_]+=" . }}
{{- $pair := splitn "=" 2 . }}
{{- $_ := set $pins $pair._0 $pair._1 }}
{{- end }}
{{- end }}
{{- toJson $pins }}
{{- end }}

{{- /* The values of a component. @@NAME@@ is replaced as render() in scripts/lib.sh does. */}}
{{- define "gitops.component" -}}
{{- $text := .root.Files.Get (printf "components/%s.yaml" .name) }}
{{- range $key, $ref := include "gitops.pins" .root | fromJson }}
{{- if hasPrefix "IMAGE_" $key }}
{{- $registry := regexFind "^[^/]+" $ref }}
{{- $repository := regexReplaceAll "^[^/]+/([^:@]+).*$" $ref "${1}" }}
{{- $tag := trimPrefix ":" (trimPrefix (printf "%s/%s" $registry $repository) $ref) }}
{{- $text = $text | replace (printf "@@%s@@" $key) $ref | replace (printf "@@%s_REGISTRY@@" $key) $registry
      | replace (printf "@@%s_REPOSITORY@@" $key) $repository | replace (printf "@@%s_TAG@@" $key) $tag }}
{{- end }}
{{- end }}
{{- if contains "@@" $text }}{{ fail (printf "unresolved placeholder in component %s" .name) }}{{ end }}
{{- $text }}
{{- end }}

{{- /* A chart pinned by manifest digest, which Argo CD takes as the revision. */}}
{{- define "gitops.chart" -}}
{{- $ref := get (include "gitops.pins" .root | fromJson) .name | required (printf "%s is not pinned" .name) -}}
repoURL: oci://{{ regexReplaceAll "@.*$" $ref "" }}
targetRevision: {{ regexFind "sha256:[0-9a-f]{64}$" $ref | required (printf "%s has no digest" .name) }}
path: .
{{- end }}

{{- define "gitops.git" -}}
repoURL: {{ .Values.repository }}
targetRevision: {{ .Values.revision | quote }}
{{- end }}

{{- define "gitops.metadata" -}}
name: {{ .name }}
namespace: argocd
labels: {app.kubernetes.io/part-of: kyrn}
annotations: {argocd.argoproj.io/sync-wave: {{ .wave | quote }}}
{{- end }}

{{- define "gitops.sync" -}}
syncPolicy:
  automated: {prune: {{ .prune }}, selfHeal: true}
  syncOptions: [ServerSideApply=true, ApplyOutOfSyncOnly=true]
  retry: {limit: 10, backoff: {duration: 10s, factor: 2, maxDuration: 1m}}
revisionHistoryLimit: 3
{{- end }}
