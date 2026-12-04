{{- define "llmd-router.config.epp" -}}
{{- $activeRequestsWeight := .Values.scheduling.weights.activeRequests | default 0 -}}
apiVersion: llm-d.ai/v1
kind: EndpointPickerConfig
plugins:
- type: token-producer
  parameters:
    modelName: mock-model
    vllm:
      url: {{ include "llmd-router.upstreamRenderURL" . }}
      timeout: 5s
      mmTimeout: 5s
      messagesRenderMode: native
      responsesRenderMode: native
- type: precise-prefix-cache-producer
  parameters:
    speculativeIndexing: false
    tokenProcessorConfig:
      blockSizeTokens: 16
    indexerConfig:
      kvBlockIndexConfig:
        inMemoryConfig: null
        redisConfig:
          address: redis://{{ .Release.Name }}-redis.{{ .Release.Namespace }}.svc.cluster.local:6379
        enableMetrics: true
    kvEventsConfig:
      zmqEndpoint: ""
      topicFilter: kv@
      discoverPods: true
      engineType: vllm
      podDiscoveryConfig:
        podLabelSelector: {{ include "llmd-router.upstreamSelector" . | quote }}
        podNamespace: {{ include "llmd-router.upstreamNamespace" . }}
        socketPort: 5557
        replaySocketPort: 5558
- type: prefix-cache-scorer
  parameters:
    prefixMatchInfoProducerName: precise-prefix-cache-producer
- type: inflight-load-producer
  parameters:
    prefixMatchInfoProducerName: precise-prefix-cache-producer
    syncCrossReplicaState: true
{{- if gt (float64 $activeRequestsWeight) 0.0 }}
- type: active-request-scorer
  parameters:
    idleThreshold: 0
    maxBusyScore: 1.0
{{- end }}
- type: utilization-filter
  name: overload-filter
  parameters:
    conditions:
    - metric: active-requests
      maxValue: {{ .Values.scheduling.overload.maxActiveRequests }}
    - metric: waiting-queue
      maxValue: {{ .Values.scheduling.overload.maxWaitingQueue }}
    fallbackOnEmpty: {{ .Values.scheduling.overload.fallbackOnEmpty }}
- name: metrics-source
  type: metrics-data-source
- name: metrics-extractor
  type: core-metrics-extractor
- type: endpoint-notification-source
- type: redis-syncer
  parameters:
    address: {{ .Release.Name }}-redis.{{ .Release.Namespace }}.svc.cluster.local:6379
    stateTTL: 5s
    coordinationTTL: 180s
schedulingProfiles:
- name: default
  plugins:
  - pluginRef: overload-filter
  - pluginRef: prefix-cache-scorer
    weight: {{ .Values.scheduling.weights.prefixCache }}
  {{- if gt (float64 $activeRequestsWeight) 0.0 }}
  - pluginRef: active-request-scorer
    weight: {{ $activeRequestsWeight }}
  {{- end }}
dataLayer:
  injectDefaults: false
  sources:
  - pluginRef: metrics-source
    extractors:
    - pluginRef: metrics-extractor
  - pluginRef: endpoint-notification-source
    extractors:
    - pluginRef: precise-prefix-cache-producer
    - pluginRef: inflight-load-producer
  crossReplica:
    syncerPluginRef: redis-syncer
    syncInterval: 200ms
    publishTimeout: 1s
{{- end -}}
