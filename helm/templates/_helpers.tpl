{{- define "llmd-router.upstreamNamespace" -}}
{{- required "必须设置 upstream.namespace" (.Values.upstream.namespace | trim) -}}
{{- end -}}

{{- define "llmd-router.upstreamSelector" -}}
{{- required "必须设置 upstream.labelSelector" (.Values.upstream.labelSelector | trim) -}}
{{- end -}}

{{- define "llmd-router.upstreamPodPort" -}}
{{- .Values.upstream.podPort | default 8000 -}}
{{- end -}}

{{- define "llmd-router.upstreamRenderURL" -}}
{{- $namespace := include "llmd-router.upstreamNamespace" . -}}
{{- $port := include "llmd-router.upstreamPodPort" . -}}
{{- printf "http://llm-d-inference-sim.%s.svc.cluster.local:%s" $namespace $port -}}
{{- end -}}
