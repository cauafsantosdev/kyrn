{{- define "http-service.selector" -}}
app.kubernetes.io/name: {{ .Release.Name }}
app.kubernetes.io/component: http
{{- end }}

{{- define "http-service.labels" -}}
{{ include "http-service.selector" . }}
app.kubernetes.io/part-of: kyrn
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "http-service.image" -}}
{{- with .Values.image -}}
{{- if .digest }}{{ .repository }}@{{ .digest }}{{ else }}{{ .repository }}:{{ .sourceTag }}{{ end -}}
{{- end -}}
{{- end }}

{{/* CPU in millicores and memory in MiB, for comparisons only. */}}
{{- define "http-service.cpu" -}}
{{- if hasSuffix "m" . }}{{ trimSuffix "m" . }}{{ else }}{{ mul (int64 .) 1000 }}{{ end -}}
{{- end }}
{{- define "http-service.memory" -}}
{{- if hasSuffix "Gi" . }}{{ mul (int64 (trimSuffix "Gi" .)) 1024 }}{{ else }}{{ trimSuffix "Mi" . }}{{ end -}}
{{- end }}

{{/* Rules that need more than one value and therefore exceed the schema. The
     rules for routes, resources and the scrape interval are repeated here,
     because breaking them silently widens exposure or removes a limit, and the
     schema can be skipped on the command line. */}}
{{- define "http-service.validate" -}}
{{- $v := .Values -}}
{{- if and $v.autoscaling.enabled (not (kindIs "invalid" $v.replicas)) }}{{ fail "replicas and autoscaling.enabled are mutually exclusive" }}{{ end -}}
{{- if gt (int $v.autoscaling.minReplicas) (int $v.autoscaling.maxReplicas) }}{{ fail "autoscaling.minReplicas exceeds maxReplicas" }}{{ end -}}
{{- if le (int $v.terminationGracePeriodSeconds) (int $v.preStopSleepSeconds) }}{{ fail "terminationGracePeriodSeconds must exceed preStopSleepSeconds" }}{{ end -}}
{{- if and $v.workload.canarySteps (ne $v.workload.kind "Rollout") }}{{ fail "workload.canarySteps requires kind Rollout" }}{{ end -}}
{{- if and (eq $v.workload.kind "Rollout") (not (.Capabilities.APIVersions.Has "argoproj.io/v1alpha1/Rollout")) }}{{ fail "workload.kind Rollout requires the Argo Rollouts CRD" }}{{ end -}}
{{- $route := $v.route | default dict -}}
{{- if $route.enabled -}}
  {{- if not (.Capabilities.APIVersions.Has "gateway.networking.k8s.io/v1/HTTPRoute") }}{{ fail "route.enabled requires the Gateway API CRDs" }}{{ end -}}
  {{- $gateway := $route.gateway | default dict -}}
  {{- if not (and $gateway.name $gateway.namespace) }}{{ fail "route.enabled requires route.gateway.name and route.gateway.namespace" }}{{ end -}}
  {{- range $field := list "hostnames" "paths" -}}
    {{- $entries := get $route $field -}}
    {{- if not (and (kindIs "slice" $entries) $entries) }}{{ fail (printf "route.enabled requires at least one entry in route.%s" $field) }}{{ end -}}
    {{- range $entries }}{{ if not (and (kindIs "string" .) .) }}{{ fail (printf "route.%s contains an empty entry" $field) }}{{ end }}{{ end -}}
  {{- end -}}
  {{- range $route.paths }}{{ if not (hasPrefix "/" .) }}{{ fail "route.paths entries must begin with /" }}{{ end }}{{ end -}}
{{- end -}}
{{- $requests := ($v.resources | default dict).requests | default dict -}}
{{- $limits := ($v.resources | default dict).limits | default dict -}}
{{- range $name, $value := dict "requests.cpu" $requests.cpu "requests.memory" $requests.memory "limits.memory" $limits.memory "limits.cpu" ($limits.cpu | default "1") -}}
  {{- $unit := ternary "m?" "(Mi|Gi)" (hasSuffix "cpu" $name) -}}
  {{- if not (regexMatch (printf "^[1-9][0-9]{0,5}%s$" $unit) (toString $value)) }}{{ fail (printf "resources.%s must be a positive quantity" $name) }}{{ end -}}
{{- end -}}
{{- if gt (int64 (include "http-service.memory" $requests.memory)) (int64 (include "http-service.memory" $limits.memory)) }}{{ fail "resources.requests.memory exceeds resources.limits.memory" }}{{ end -}}
{{- if $limits.cpu }}{{ if gt (int64 (include "http-service.cpu" (toString $requests.cpu))) (int64 (include "http-service.cpu" (toString $limits.cpu))) }}{{ fail "resources.requests.cpu exceeds resources.limits.cpu" }}{{ end }}{{ end -}}
{{- if ($v.metrics | default dict).enabled }}{{ if not (regexMatch "^[1-9][0-9]{0,3}s$" (toString $v.metrics.interval)) }}{{ fail "metrics.interval must be a positive number of seconds" }}{{ end }}{{ end -}}
{{- end }}
