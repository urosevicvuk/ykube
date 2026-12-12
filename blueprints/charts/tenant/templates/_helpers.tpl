{{/*
The tenant's namespaces as a JSON list of {name, quota, dir}:
  single mode (namespaces: []):  [{name: <tenant>, quota: .Values.quota}]
  list mode:                     [{name: <tenant>-<entry>, quota: <entry>.quota, dir: <entry>}]
Use: {{ range (include "tenant.namespaces" . | fromJsonArray) }}
*/}}
{{- define "tenant.namespaces" -}}
{{- $out := list -}}
{{- if .Values.namespaces -}}
{{- range .Values.namespaces -}}
{{- $out = append $out (dict "name" (printf "%s-%s" $.Values.name .name) "quota" (.quota | default dict) "dir" .name) -}}
{{- end -}}
{{- else -}}
{{- $out = append $out (dict "name" .Values.name "quota" .Values.quota "dir" "") -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}

{{/* Labels on everything the envelope renders. */}}
{{- define "tenant.labels" -}}
ykube.urosevicvuk.dev/tenant: {{ .Values.name }}
app.kubernetes.io/part-of: tenants
app.kubernetes.io/instance: tenant-{{ .Values.name }}
app.kubernetes.io/managed-by: argocd
{{- end -}}

{{/* morel.rs -> morel-rs (for object and listener names). */}}
{{- define "tenant.slug" -}}
{{- . | replace "." "-" -}}
{{- end -}}

{{/* Argo CD sync wave annotation. */}}
{{- define "tenant.wave" -}}
argocd.argoproj.io/sync-wave: {{ . | quote }}
{{- end -}}
