{{- define "policies.identity" -}}
{{- $id := dict }}
{{- range splitList "\n" (required "identity.env is missing" (.Files.Get "supply-chain/identity.env")) }}
{{- if regexMatch "^[A-Z]+=" . }}
{{- $pair := splitn "=" 2 . }}
{{- $_ := set $id $pair._0 $pair._1 }}
{{- end }}
{{- end }}
{{- range $key, $form := dict "ISSUER" "^https://[a-z0-9./-]+$" "REPOSITORY" "^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$"
      "WORKFLOW" "^\\.github/workflows/[a-z-]+\\.yaml$" "REF" "^refs/heads/[A-Za-z0-9._/-]+$" }}
{{- if not (regexMatch $form (default "" (get $id $key))) }}{{ fail (printf "identity.env: %s is missing or malformed" $key) }}{{ end }}
{{- end }}
{{- toJson $id }}
{{- end }}

{{- /* CEL list of pinned references and of the exceptions that are still valid. */}}
{{- define "policies.approved" -}}
{{- $refs := list }}
{{- $form := "^[a-z0-9.-]+(/[a-z0-9._-]+)+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$" }}
{{- $versions := .root.Files.Get "versions.env" }}
{{- range .names }}
{{- $line := regexFind (printf "(?m)^%s=.*$" .) $versions }}
{{- $refs = append $refs (trimPrefix (printf "%s=" .) $line) }}
{{- end }}
{{- range (.root.Files.Get "image-exceptions.yaml" | fromYaml).exceptions }}
{{- if not (and .reason .expires (regexMatch "^20[0-9]{2}-[0-9]{2}-[0-9]{2}$" (toString .expires))) }}
{{- fail (printf "the exception for %v needs a reason and an expiry date" .image) }}
{{- end }}
{{- if le (now | date "2006-01-02") (toString .expires) }}{{ $refs = append $refs .image }}{{ end }}
{{- end }}
{{- range $refs }}
{{- if not (regexMatch $form (toString .)) }}{{ fail (printf "not an image reference by digest: %v" .) }}{{ end }}
{{- end }}
{{- printf "['%s']" (join "', '" $refs) }}
{{- end }}
