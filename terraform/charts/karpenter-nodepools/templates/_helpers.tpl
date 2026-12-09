{{/*
Common labels for every object in this chart.
*/}}
{{- define "karpenter-nodepools.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end }}

{{/*
Name of the shared EC2NodeClass that every NodePool references.
*/}}
{{- define "karpenter-nodepools.nodeClassName" -}}
default
{{- end }}

{{/*
Render a list as a JSON array of strings. Requirement values must be strings,
and Terraform may pass numbers (e.g. instance CPU counts).
*/}}
{{- define "karpenter-nodepools.stringList" -}}
{{- . | toStrings | toJson }}
{{- end }}
