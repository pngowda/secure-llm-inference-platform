{{/* Image reference by digest; fails rendering if the digest is missing. */}}
{{- define "inference.image" -}}
{{- $digest := required (printf "image digest required for %s" .image.repository) .image.digest -}}
{{- if not (hasPrefix "sha256:" $digest) -}}
{{- fail (printf "digest for %s must start with sha256:" .image.repository) -}}
{{- end -}}
{{ .registry }}/{{ .image.repository }}@{{ $digest }}
{{- end -}}

{{- define "inference.labels" -}}
app.kubernetes.io/part-of: inference-service
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
release-id: {{ .Values.release.id | quote }}
{{- end -}}
