{{- define "flowboard.appLabels" -}}
app.kubernetes.io/name: flowboard
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "flowboard.postgresLabels" -}}
app.kubernetes.io/name: postgres-st
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}