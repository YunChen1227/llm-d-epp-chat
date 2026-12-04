# 由 start.sh 加载。每一项都可以用同名环境变量覆盖，例如：
#   REDIS_IP=10.1.2.5 ./start.sh epp
#
# ===================== 一、整体流程 =====================
# 三个容器都用 `sleep inf` 启动，进入容器终端后用 start.sh 在容器里起进程。
# 每个容器里都放一份 env.sh 和 start.sh（放到同一个目录），只需要 sh，不需要 bash。
# 放进容器的方法：在容器终端里执行
#   mkdir -p /tmp/llmd && cd /tmp/llmd
#   cat > env.sh <<'EOF'
#   （粘贴本文件全部内容）
#   EOF
#   cat > start.sh <<'EOF'
#   （粘贴 start.sh 全部内容）
#   EOF
#   chmod +x start.sh
#
#   0. 先定 EPP_REPLICAS 和 KV_INDEX_BACKEND（见下方变量说明），它们决定要不要 Redis 容器。
#   1. 需要 Redis 时，在 Redis 容器里：./start.sh redis，最后打印的 IP 填到 REDIS_IP。
#   2. 在 EPP 容器里填好 VLLM_ENDPOINTS、MODEL_NAME（用 Redis 时还有 REDIS_IP），
#      执行 ./start.sh epp，最后打印的 IP 填到 EPP_IPS。多个 EPP 容器每个都执行一次。
#   3. 在 Envoy 容器里填好 EPP_IPS，执行 ./start.sh envoy。对外入口是 http://<Envoy IP>:8081。
#   每一步之后都可以执行 ./start.sh check 检查本容器的进程和它依赖的地址。
#
# 依赖关系：EPP 写死了 vLLM 地址（用 Redis 时还有 Redis IP），Envoy 写死了 EPP IP。
#   Redis 或任意 vLLM 的 IP 变了 -> 在 EPP 容器里改这里，重新执行 ./start.sh epp；
#   EPP 的 IP 变了              -> 在 Envoy 容器里改 EPP_IPS，重新执行 ./start.sh envoy。
#   容器本身不重建时 IP 不变，只是进程挂了的话直接重新执行同一条命令即可。
#
# ===================== 二、需要改脚本时改哪里 =====================
# - 地址、模型名、调度阈值、可执行文件路径：只改本文件。
# - 配置结构（加减插件、Envoy 超时等）：改 start.sh 里的 render_epp_config / render_envoy_config，
#   它们和 helm/templates/_config-epp.tpl、_config-envoy.tpl 一一对应。
#   EPP 对插件参数是严格解析，多一个未知字段就会启动失败，改完看 ./start.sh logs epp。
# - 进程启动参数：改 start.sh 里的 start_redis / start_epp / start_envoy。

# EPP 副本数，也就是你准备启动几个 EPP 容器。
EPP_REPLICAS="${EPP_REPLICAS:-1}"
# 前缀缓存索引存放位置：redis 或 in-memory。
#   in-memory：索引在每个 EPP 进程内存里，不需要 Redis 容器；多副本时各 EPP 只知道自己路由过的请求。
#   redis：索引和在途负载放进 Redis，多个 EPP 共享，需要单独的 Redis 容器（7.4 及以上）。
# EPP_REPLICAS 为 1 时没有可共享的对象，无论这里选什么都按 in-memory 生成，也不需要 Redis。
KV_INDEX_BACKEND="${KV_INDEX_BACKEND:-in-memory}"

# Redis 容器 IP，只在实际使用 Redis（KV_INDEX_BACKEND=redis 且 EPP_REPLICAS 大于 1）时必填。
REDIS_IP="${REDIS_IP:-}"
# EPP 容器 IP，启动 Envoy 时必填；多个 EPP 用空格分隔，Envoy 会轮询它们。个数应等于 EPP_REPLICAS。
EPP_IPS="${EPP_IPS:-}"

# 上游 vLLM，空格分隔的 IPv4:端口。端口是 vLLM 的 HTTP 端口（Helm 里的 upstream.podPort）。
# vLLM 还需要开启 KV 事件，EPP 会主动连接每个 vLLM 的 5557（事件）和 5558（重放）端口。
VLLM_ENDPOINTS="${VLLM_ENDPOINTS:-}"
# 只用于 EPP 指标和日志里的标签，不影响路由。
POOL_NAMESPACE="${POOL_NAMESPACE:-standard-namespace}"
POOL_NAME="${POOL_NAME:-llmd-router}"

# token-producer 调用 vLLM /render 做分词。MODEL_NAME 要和 vLLM 的 served-model-name 一致，
# 在 vLLM 容器里执行 curl http://127.0.0.1:<端口>/v1/models 可以看到。
# RENDER_URL 为空时使用第一个 vLLM 端点。
MODEL_NAME="${MODEL_NAME:-mock-model}"
RENDER_URL="${RENDER_URL:-}"

# 调度参数，含义同 helm/values.yaml 的 scheduling。
PREFIX_CACHE_WEIGHT="${PREFIX_CACHE_WEIGHT:-1}"
# 大于 0 时加入 active-request-scorer。
ACTIVE_REQUESTS_WEIGHT="${ACTIVE_REQUESTS_WEIGHT:-0}"
MAX_ACTIVE_REQUESTS="${MAX_ACTIVE_REQUESTS:-48}"
MAX_WAITING_QUEUE="${MAX_WAITING_QUEUE:-0}"
FALLBACK_ON_EMPTY="${FALLBACK_ON_EMPTY:-true}"

# Envoy 日志级别：warn 只有告警和访问日志，排查时可以改成 info 或 debug。
ENVOY_LOG_LEVEL="${ENVOY_LOG_LEVEL:-warn}"
# EPP 日志详细程度，和 Helm 一致用 6；日志太多可以降到 2。
EPP_LOG_V="${EPP_LOG_V:-6}"

# 容器里各程序的路径，是镜像原本的入口程序。找不到时在容器里用 `which` 或 `ls` 确认后改这里。
EPP_BIN="${EPP_BIN:-/app/epp}"
ENVOY_BIN="${ENVOY_BIN:-/usr/local/bin/envoy}"
REDIS_BIN="${REDIS_BIN:-redis-server}"

# 配置文件、日志和 PID 文件的存放目录，需要可写。
RUN_DIR="${RUN_DIR:-/tmp/llmd}"
