#!/bin/sh
# 在容器内启动 llm-d router 的各个进程。容器用 `sleep inf` 启动，进入终端后执行本脚本。
# 怎么把脚本放进容器、整体顺序见 env.sh 开头的注释。
#
# 用法（在对应容器里执行）：
#   ./start.sh redis | epp | envoy     写配置并在后台启动该进程（已在运行会先停掉再启动）
#   ./start.sh stop  redis|epp|envoy   停止进程
#   ./start.sh logs  redis|epp|envoy   持续查看日志，Ctrl+C 退出（进程不受影响）
#   ./start.sh status                  本容器里由本脚本启动的进程是否在运行
#   ./start.sh check                   检查本容器的进程、端口和它依赖的地址
#   ./start.sh test                    在 Envoy 容器里经 8081 发一个补全请求
#   ./start.sh render epp|envoy        只写配置不启动，用于查看生成结果
#   ./start.sh ip                      打印本容器 IP
# 设置 FOREGROUND=1 时进程在前台运行，日志直接打到终端，关闭终端进程就会退出，只用于排查。
#
# ===================== 查看容器内的信息 =====================
# 文件都在 RUN_DIR（默认 /tmp/llmd）下：
#   epp/config.yaml、epp/endpoints.yaml   EPP 实际使用的配置
#   envoy/envoy.yaml                      Envoy 实际使用的配置
#   <组件>.log、<组件>.pid                进程日志和 PID
# 常用命令：
#   ps aux 或 ps -ef                      看进程是否还在（busybox 里用 ps）
#   tail -n 100 /tmp/llmd/epp.log         看最后 100 行日志
#   cat /tmp/llmd/epp/config.yaml         看生成的配置
#
# 日志里的关键内容：
#   Redis："Ready to accept connections" 表示正常。
#   EPP：
#     "EPP starting (file discovery mode)"      已进入不依赖 Kubernetes 的模式
#     "failed to parse" / "unknown field"       配置写错（插件参数是严格解析）
#     "failed to connect to redis"              REDIS_IP 不对或 Redis 没起来（只在使用 Redis 时出现）
#     "Failed to ensure KV-events subscriber"   连不上某个 vLLM 的 5557 端口
#   Envoy：每个请求打印一行访问日志，upstream= 后面是 EPP 选中的 vLLM 地址；
#     status=500 且 upstream=- 通常是连不上 EPP。
#
# check 依次用 curl、wget、bash 发 HTTP，用 nc 或 bash 测端口；容器里都没有时会提示跳过。
# 也可以手动查（把 127.0.0.1 换成别的容器 IP 就是跨容器访问）：
#   Redis 容器：redis-cli ping；redis-cli dbsize（使用 Redis 时，vLLM 处理请求后 key 数会增长）
#   EPP 容器：  curl -s 127.0.0.1:9090/metrics | grep llm_d_epp_ready_endpoints   应等于 vLLM 数量
#               curl -s 127.0.0.1:9090/debug/plugins/state                       各插件状态，含已加载的端点
#   Envoy 容器：curl -s 127.0.0.1:19000/clusters | grep ext_proc   EPP 地址和健康状态（health_flags::healthy）
#               curl -s 127.0.0.1:19000/config_dump                 Envoy 实际加载的配置
#   vLLM 容器： curl -s 127.0.0.1:<端口>/v1/models                  确认模型名，填到 MODEL_NAME
#
# 排查顺序：（使用 Redis 时）Redis ping 通 -> EPP 容器里 check 显示 vLLM 的 HTTP/5557 端口通、
#   ready_endpoints 正确 -> Envoy 容器里 check 显示 ext_proc 健康 -> test 返回补全结果。
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=env.sh
. "$SCRIPT_DIR/env.sh"

log() { echo "$*" >&2; }
die() { echo "错误：$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

is_ipv4() {
  echo "$1" | awk -F. 'NF == 4 { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1; ok = 1 } END { exit ok ? 0 : 1 }'
}

case "$EPP_REPLICAS" in
  '' | *[!0-9]* | 0*) die "EPP_REPLICAS 必须是正整数，当前是 $EPP_REPLICAS" ;;
esac
case "$KV_INDEX_BACKEND" in
  redis | in-memory) ;;
  *) die "KV_INDEX_BACKEND 只能是 redis 或 in-memory，当前是 $KV_INDEX_BACKEND" ;;
esac
# 单个 EPP 没有可共享的对象，Redis 只会增加一个依赖，所以强制使用 in-memory。
USE_REDIS=0
if [ "$KV_INDEX_BACKEND" = redis ] && [ "$EPP_REPLICAS" -gt 1 ]; then
  USE_REDIS=1
fi

note_backend() {
  if [ "$KV_INDEX_BACKEND" = redis ] && [ "$USE_REDIS" = 0 ]; then
    log "提示：EPP_REPLICAS=1，KV_INDEX_BACKEND=redis 不生效，按 in-memory 生成，不需要 Redis"
  fi
}

usable_ip() {
  is_ipv4 "$1" || return 1
  case "$1" in
    127.* | 0.* | 255.*) return 1 ;;
  esac
}

# 优先用 hostname -i：平台分配的地址在那里，默认路由的出口可能是另一张网卡（如 172.17.x）。
local_ip() {
  ip="$(hostname -i 2>/dev/null | awk '{ print $1 }' || true)"
  if ! usable_ip "$ip" && have ip; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
  fi
  if ! usable_ip "$ip"; then
    ip="$(awk '$1 ~ /^[0-9]+\./ && $1 !~ /^(127|0|255)\./ { last = $1 } END { print last }' /etc/hosts 2>/dev/null || true)"
  fi
  if usable_ip "$ip"; then
    echo "$ip"
  else
    echo "未知（在平台控制台查看容器 IP）"
  fi
}

require_ips() {
  name="$1"
  value="$2"
  [ -n "$value" ] || die "env.sh 中 $name 不能为空"
  for ip in $value; do
    is_ipv4 "$ip" || die "$name 中的 $ip 不是 IPv4"
  done
}

require_bin() {
  if [ -x "$1" ] || have "$1"; then
    return 0
  fi
  die "找不到 $1，请在 env.sh 中改成容器里的实际路径（可用 which 或 ls 查找）"
}

check_vllm_endpoints() {
  [ -n "$VLLM_ENDPOINTS" ] || die "env.sh 中 VLLM_ENDPOINTS 不能为空（IPv4:端口，空格分隔）"
  for ep in $VLLM_ENDPOINTS; do
    case "$ep" in
      *:*) is_ipv4 "${ep%:*}" || die "vLLM 端点 $ep 必须是 IPv4:端口" ;;
      *) die "vLLM 端点 $ep 必须是 IPv4:端口" ;;
    esac
  done
}

# ---------- 配置生成 ----------

render_endpoints() {
  echo "endpoints:"
  i=0
  for ep in $VLLM_ENDPOINTS; do
    cat <<EOF
- name: vllm-$i
  namespace: ${POOL_NAMESPACE}
  address: "${ep%:*}"
  port: "${ep##*:}"
EOF
    i=$((i + 1))
  done
}

# in-memory 不写 inMemoryConfig，沿用源码默认的容量；写成 {} 会把 size 置 0 导致启动失败。
render_kv_index() {
  if [ "$USE_REDIS" = 1 ]; then
    cat <<EOF
        inMemoryConfig: null
        redisConfig:
          address: redis://${REDIS_IP}:6379
EOF
  fi
  echo "        enableMetrics: true"
}

render_epp_config() {
  render_url="$1"
  active="$(awk -v w="$ACTIVE_REQUESTS_WEIGHT" 'BEGIN { print (w + 0 > 0) ? 1 : 0 }')"
  sync=false
  [ "$USE_REDIS" = 1 ] && sync=true
  cat <<EOF
apiVersion: llm-d.ai/v1
kind: EndpointPickerConfig
plugins:
- name: file-discovery
  type: file-discovery
  parameters:
    path: ${RUN_DIR}/epp/endpoints.yaml
- type: token-producer
  parameters:
    modelName: ${MODEL_NAME}
    vllm:
      url: ${render_url}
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
$(render_kv_index)
    kvEventsConfig:
      zmqEndpoint: ""
      topicFilter: kv@
      discoverPods: true
      engineType: vllm
      podDiscoveryConfig:
        socketPort: 5557
        replaySocketPort: 5558
- type: prefix-cache-scorer
  parameters:
    prefixMatchInfoProducerName: precise-prefix-cache-producer
- type: inflight-load-producer
  parameters:
    prefixMatchInfoProducerName: precise-prefix-cache-producer
    syncCrossReplicaState: ${sync}
EOF
  if [ "$active" = 1 ]; then
    cat <<EOF
- type: active-request-scorer
  parameters:
    idleThreshold: 0
    maxBusyScore: 1.0
EOF
  fi
  cat <<EOF
- type: utilization-filter
  name: overload-filter
  parameters:
    conditions:
    - metric: active-requests
      maxValue: ${MAX_ACTIVE_REQUESTS}
    - metric: waiting-queue
      maxValue: ${MAX_WAITING_QUEUE}
    fallbackOnEmpty: ${FALLBACK_ON_EMPTY}
- name: metrics-source
  type: metrics-data-source
- name: metrics-extractor
  type: core-metrics-extractor
- type: endpoint-notification-source
EOF
  if [ "$USE_REDIS" = 1 ]; then
    cat <<EOF
- type: redis-syncer
  parameters:
    address: ${REDIS_IP}:6379
    stateTTL: 5s
    coordinationTTL: 180s
EOF
  fi
  cat <<EOF
schedulingProfiles:
- name: default
  plugins:
  - pluginRef: overload-filter
  - pluginRef: prefix-cache-scorer
    weight: ${PREFIX_CACHE_WEIGHT}
EOF
  if [ "$active" = 1 ]; then
    cat <<EOF
  - pluginRef: active-request-scorer
    weight: ${ACTIVE_REQUESTS_WEIGHT}
EOF
  fi
  cat <<EOF
dataLayer:
  injectDefaults: false
  discovery:
    endpoints:
      pluginRef: file-discovery
  sources:
  - pluginRef: metrics-source
    extractors:
    - pluginRef: metrics-extractor
  - pluginRef: endpoint-notification-source
    extractors:
    - pluginRef: precise-prefix-cache-producer
    - pluginRef: inflight-load-producer
EOF
  if [ "$USE_REDIS" = 1 ]; then
    cat <<EOF
  crossReplica:
    syncerPluginRef: redis-syncer
    syncInterval: 200ms
    publishTimeout: 1s
EOF
  fi
}

render_envoy_lb_endpoints() {
  for ip in $EPP_IPS; do
    cat <<EOF
        - endpoint:
            address:
              socket_address:
                address: ${ip}
                port_value: 9002
EOF
  done
}

render_envoy_config() {
  cat <<EOF
admin:
  address:
    socket_address:
      address: 127.0.0.1
      port_value: 19000
static_resources:
  listeners:
  - name: inference_listener
    address:
      socket_address:
        address: 0.0.0.0
        port_value: 8081
    per_connection_buffer_limit_bytes: 32768
    filter_chains:
    - filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: inference_http
          codec_type: AUTO
          use_remote_address: true
          normalize_path: true
          route_config:
            name: inference_route
            virtual_hosts:
            - name: inference_backend
              domains:
              - "*"
              routes:
              - match:
                  prefix: /
                route:
                  cluster: original_destination_cluster
                  timeout: 0s
                  idle_timeout: 3600s
          stream_idle_timeout: 3600s
          access_log:
          - name: envoy.access_loggers.stdout
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.access_loggers.stream.v3.StdoutAccessLog
              log_format:
                text_format: |
                  [%START_TIME%] status=%RESPONSE_CODE% duration_ms=%DURATION% upstream=%UPSTREAM_HOST% request_id=%REQ(X-REQUEST-ID)%
          http_filters:
          - name: envoy.filters.http.lua
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
              inline_code: |
                function envoy_on_request(handle)
                  handle:headers():remove("x-gateway-destination-endpoint")
                end
          - name: envoy.filters.http.ext_proc
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.ext_proc.v3.ExternalProcessor
              grpc_service:
                envoy_grpc:
                  cluster_name: ext_proc
                  authority: ${POOL_NAME}-epp:9002
                timeout: 10s
              failure_mode_allow: false
              processing_mode:
                request_header_mode: SEND
                response_header_mode: SEND
                request_body_mode: FULL_DUPLEX_STREAMED
                response_body_mode: FULL_DUPLEX_STREAMED
                request_trailer_mode: SEND
                response_trailer_mode: SEND
              message_timeout: 1000s
          - name: envoy.filters.http.router
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
              suppress_envoy_headers: true
  clusters:
  - name: original_destination_cluster
    type: ORIGINAL_DST
    connect_timeout: 10s
    lb_policy: CLUSTER_PROVIDED
    circuit_breakers:
      thresholds:
      - max_connections: 10000
        max_pending_requests: 10000
        max_requests: 10000
    original_dst_lb_config:
      use_http_header: true
      http_header_name: x-gateway-destination-endpoint
  - name: ext_proc
    type: STATIC
    connect_timeout: 10s
    lb_policy: ROUND_ROBIN
    health_checks:
    - timeout: 2s
      interval: 5s
      unhealthy_threshold: 3
      healthy_threshold: 1
      grpc_health_check:
        service_name: envoy.service.ext_proc.v3.ExternalProcessor
      no_traffic_interval: 5s
    typed_extension_protocol_options:
      envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
        "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
        explicit_http_config:
          http2_protocol_options: {}
    load_assignment:
      cluster_name: ext_proc
      endpoints:
      - lb_endpoints:
$(render_envoy_lb_endpoints)
EOF
}

write_epp_config() {
  note_backend
  check_vllm_endpoints
  [ "$USE_REDIS" = 1 ] && require_ips REDIS_IP "$REDIS_IP"
  first="${VLLM_ENDPOINTS%% *}"
  render_url="${RENDER_URL:-http://${first}}"
  mkdir -p "$RUN_DIR/epp"
  render_endpoints >"$RUN_DIR/epp/endpoints.yaml"
  render_epp_config "$render_url" >"$RUN_DIR/epp/config.yaml"
  if [ "$USE_REDIS" = 1 ]; then
    log "EPP 配置：$EPP_REPLICAS 个副本，索引和在途负载存 Redis $REDIS_IP，render $render_url"
  else
    log "EPP 配置：$EPP_REPLICAS 个副本，索引存 in-memory，render $render_url"
  fi
  log "  vLLM：$VLLM_ENDPOINTS"
  log "  文件：$RUN_DIR/epp/config.yaml、$RUN_DIR/epp/endpoints.yaml"
}

write_envoy_config() {
  require_ips EPP_IPS "$EPP_IPS"
  count="$(echo $EPP_IPS | wc -w | tr -d ' ')"
  if [ "$count" != "$EPP_REPLICAS" ]; then
    log "提示：EPP_IPS 有 $count 个 IP，但 EPP_REPLICAS=$EPP_REPLICAS，请确认两者一致"
  fi
  mkdir -p "$RUN_DIR/envoy"
  render_envoy_config >"$RUN_DIR/envoy/envoy.yaml"
  log "Envoy 配置：EPP $EPP_IPS"
  log "  文件：$RUN_DIR/envoy/envoy.yaml"
}

# ---------- 进程管理 ----------

pid_of() {
  [ -f "$RUN_DIR/$1.pid" ] && cat "$RUN_DIR/$1.pid"
}

is_running() {
  pid="$(pid_of "$1" || true)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

stop_proc() {
  name="$1"
  if ! is_running "$name"; then
    rm -f "$RUN_DIR/$name.pid"
    return 0
  fi
  pid="$(pid_of "$name")"
  log "停止 $name（PID $pid）"
  kill "$pid" 2>/dev/null || true
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 30 ]; do
    sleep 1
    i=$((i + 1))
  done
  kill -9 "$pid" 2>/dev/null || true
  rm -f "$RUN_DIR/$name.pid"
}

# 用 setsid、nohup 脱离终端，退出容器终端后进程继续运行。
start_proc() {
  name="$1"
  shift
  mkdir -p "$RUN_DIR"
  stop_proc "$name"
  logf="$RUN_DIR/$name.log"
  if [ "${FOREGROUND:-0}" = 1 ]; then
    log "前台启动 $name：$*"
    exec "$@"
  fi
  launcher=""
  have setsid && launcher="setsid"
  have nohup && launcher="$launcher nohup"
  # shellcheck disable=SC2086
  $launcher "$@" >"$logf" 2>&1 </dev/null &
  echo $! >"$RUN_DIR/$name.pid"
  sleep 3
  if ! is_running "$name"; then
    log "$name 启动失败，最后 30 行日志："
    tail -n 30 "$logf" >&2
    exit 1
  fi
  log "$name 已启动，PID $(pid_of "$name")，日志 $logf"
  log "本容器 IP：$(local_ip)"
}

start_redis() {
  if [ "$USE_REDIS" = 0 ]; then
    note_backend
    log "当前使用 in-memory（EPP_REPLICAS=$EPP_REPLICAS，KV_INDEX_BACKEND=$KV_INDEX_BACKEND），不需要启动 Redis"
    return 0
  fi
  require_bin "$REDIS_BIN"
  start_proc redis "$REDIS_BIN" --bind 0.0.0.0 --protected-mode no --save '' --appendonly no
  log "把上面的 IP 填到 EPP 容器 env.sh 的 REDIS_IP"
}

start_epp() {
  require_bin "$EPP_BIN"
  write_epp_config
  start_proc epp "$EPP_BIN" \
    "--config-file=$RUN_DIR/epp/config.yaml" \
    "--pool-name=$POOL_NAME" \
    "--pool-namespace=$POOL_NAMESPACE" \
    --grpc-port=9002 \
    --grpc-health-port=9003 \
    --metrics-port=9090 \
    --secure-serving=false \
    --health-checking=true \
    --metrics-endpoint-auth=false \
    --tracing=false \
    "--v=$EPP_LOG_V" \
    --ha-enable-leader-election=false \
    --allow-experimental-plugins=true \
    --emit-endpoint-scores=true \
    --refresh-metrics-interval=100ms
  log "把上面的 IP 填到 Envoy 容器 env.sh 的 EPP_IPS"
}

start_envoy() {
  require_bin "$ENVOY_BIN"
  write_envoy_config
  # 开启热重启时 Envoy 会设 PR_SET_PDEATHSIG，本脚本一退出它就收到 SIGTERM，所以必须关掉。
  start_proc envoy "$ENVOY_BIN" --service-node llmd-router --log-level "$ENVOY_LOG_LEVEL" \
    --concurrency 2 --disable-hot-restart -c "$RUN_DIR/envoy/envoy.yaml"
  log "入口：http://$(local_ip):8081"
}

# ---------- 检查 ----------

# 输出 HTTP 响应体；没有任何可用工具时返回 2。
http_get() {
  if have curl; then
    curl -s -m 5 "http://$1:$2$3"
  elif have wget; then
    wget -q -T 5 -O - "http://$1:$2$3"
  elif have bash; then
    bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1
      printf "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n" "$3" "$1" >&3
      cat <&3' _ "$1" "$2" "$3"
  else
    return 2
  fi
}

# 端口能连上返回 0，连不上返回 1，没有可用工具返回 2。
port_open() {
  if have nc; then
    nc -z -w 2 "$1" "$2" >/dev/null 2>&1
  elif have bash; then
    if have timeout; then
      timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null
    else
      bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null
    fi
  else
    return 2
  fi
}

show_port() {
  if port_open "$1" "$2"; then
    echo "  [通]   $1:$2  $3"
  else
    case $? in
      2) echo "  [跳过] $1:$2  $3（容器里没有 nc 或 bash）" ;;
      *) echo "  [不通] $1:$2  $3" ;;
    esac
  fi
}

show_proc() {
  if is_running "$1"; then
    echo "  [运行] $1，PID $(pid_of "$1")"
  else
    echo "  [停止] $1（看 $RUN_DIR/$1.log）"
  fi
}

check_redis() {
  echo "Redis："
  show_proc redis
  if have redis-cli; then
    echo "  ping：$(redis-cli ping 2>&1)"
    echo "  dbsize：$(redis-cli dbsize 2>&1)"
  fi
}

check_epp() {
  echo "EPP："
  show_proc epp
  show_port 127.0.0.1 9002 "gRPC（Envoy 连接）"
  show_port 127.0.0.1 9003 "健康检查"
  body="$(http_get 127.0.0.1 9090 /metrics 2>/dev/null)" && rc=0 || rc=$?
  case $rc in
    0) echo "  就绪端点：$(echo "$body" | grep '^llm_d_epp_ready_endpoints' || echo '指标里没有 llm_d_epp_ready_endpoints')" ;;
    2) echo "  [跳过] 指标（容器里没有 curl、wget 或 bash）" ;;
    *) echo "  [不通] 127.0.0.1:9090 指标" ;;
  esac
  if [ -n "$VLLM_ENDPOINTS" ]; then
    echo "依赖的 vLLM："
    for ep in $VLLM_ENDPOINTS; do
      show_port "${ep%:*}" "${ep##*:}" "HTTP"
      show_port "${ep%:*}" 5557 "KV 事件"
      show_port "${ep%:*}" 5558 "KV 重放"
    done
  fi
  if [ "$USE_REDIS" = 1 ] && [ -n "$REDIS_IP" ]; then
    echo "依赖的 Redis："
    show_port "$REDIS_IP" 6379 "Redis"
  fi
}

check_envoy() {
  echo "Envoy："
  show_proc envoy
  show_port 127.0.0.1 8081 "入口"
  body="$(http_get 127.0.0.1 19000 /clusters 2>/dev/null)" && rc=0 || rc=$?
  case $rc in
    0) echo "  ext_proc 健康状态："
       flags="$(echo "$body" | grep '^ext_proc::.*health_flags' || true)"
       echo "${flags:-没有找到 ext_proc 健康信息}" | sed 's/^/    /' ;;
    2) echo "  [跳过] 管理接口（容器里没有 curl、wget 或 bash）" ;;
    *) echo "  [不通] 127.0.0.1:19000 管理接口" ;;
  esac
  if [ -n "$EPP_IPS" ]; then
    echo "依赖的 EPP："
    for ip in $EPP_IPS; do
      show_port "$ip" 9002 "gRPC"
    done
  fi
}

check() {
  found=0
  for name in redis epp envoy; do
    if [ -f "$RUN_DIR/$name.pid" ]; then
      found=1
      "check_$name"
    fi
  done
  [ "$found" = 1 ] || log "本容器里还没有用本脚本启动过进程，先执行 ./start.sh redis|epp|envoy"
  echo "本容器 IP：$(local_ip)"
}

test_request() {
  body="{\"model\":\"${MODEL_NAME}\",\"prompt\":\"hello\",\"max_tokens\":8}"
  url="http://127.0.0.1:8081/v1/completions"
  if have curl; then
    curl -s -m 60 -i -H 'Content-Type: application/json' -d "$body" "$url"
  elif have wget; then
    wget -q -S -O - -T 60 --header='Content-Type: application/json' --post-data="$body" "$url"
  else
    die "容器里没有 curl 或 wget，换到有 curl 的容器（例如 vLLM 容器）执行：curl -s -H 'Content-Type: application/json' -d '$body' http://<Envoy IP>:8081/v1/completions"
  fi
  echo
}

status() {
  found=0
  for name in redis epp envoy; do
    if [ -f "$RUN_DIR/$name.pid" ]; then
      found=1
      show_proc "$name"
    fi
  done
  [ "$found" = 1 ] || echo "  本容器里没有由本脚本启动的进程"
  echo "本容器 IP：$(local_ip)"
}

need_component() {
  case "${1:-}" in
    redis | epp | envoy) ;;
    *) die "需要指定组件：redis、epp 或 envoy" ;;
  esac
}

cmd="${1:-}"
case "$cmd" in
  redis) start_redis ;;
  epp) start_epp ;;
  envoy) start_envoy ;;
  stop) need_component "${2:-}"; stop_proc "$2" ;;
  logs) need_component "${2:-}"; tail -n 100 -f "$RUN_DIR/$2.log" ;;
  status) status ;;
  check) check ;;
  test) test_request ;;
  render)
    case "${2:-}" in
      epp) write_epp_config ;;
      envoy) write_envoy_config ;;
      *) die "render 只支持 epp 或 envoy" ;;
    esac
    ;;
  ip) local_ip ;;
  *) die "用法：./start.sh redis|epp|envoy|stop <组件>|logs <组件>|status|check|test|render <组件>|ip" ;;
esac
