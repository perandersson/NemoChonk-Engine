#!/usr/bin/env bash
# Shared configuration and helpers for start-flash-tp4.sh / stop-flash-tp4.sh.
#
# Target: mistralai/NemoChonk-Flash-422B-A24B-Preview (TP=4 on spark5..spark8)
# Weights: stored on spark5 (~/models/hf/NemoChonk-Flash-422B-A24B-Preview) and
#          exported read-only over ConnectX-7 via userspace NFSv4.2 (NFS-Ganesha)
#          to spark6..spark8, mounted as rootless Docker NFS local volumes.
#
# Precedence (highest wins):
#   1. Exported environment variables
#   2. scripts/local.sh (trusted Bash, gitignored)
#   3. .env (literal KEY=value lines, never executed, gitignored)
#   4. Defaults below
#
# Safe to source: runs no GPU, Docker, SSH, or mutating commands.
[[ "${_NC_TP4_CONFIG_LOADED:-0}" == "1" ]] && return 0
_NC_TP4_CONFIG_LOADED=1

ROOT="${ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}"

# 1. Load scripts/local.sh without clobbering already-exported environment vars.
if [[ "${NC_NO_LOCAL:-0}" != "1" && -f "${ROOT}/scripts/local.sh" ]]; then
  declare -A _nc_saved_env=()
  while IFS= read -r _nc_k; do
    _nc_saved_env["${_nc_k}"]="${!_nc_k}"
  done < <(compgen -e)
  # shellcheck source=/dev/null
  source "${ROOT}/scripts/local.sh"
  for _nc_k in "${!_nc_saved_env[@]}"; do
    export "${_nc_k}=${_nc_saved_env[${_nc_k}]}"
  done
  unset _nc_saved_env _nc_k
fi

# 2. Load .env literally (KEY=value, no command substitution or code execution).
if [[ "${NC_NO_LOCAL:-0}" != "1" && -f "${ROOT}/.env" ]]; then
  while IFS= read -r _nc_line || [[ -n "${_nc_line}" ]]; do
    [[ "${_nc_line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    _nc_key="${BASH_REMATCH[2]}"
    _nc_val="${BASH_REMATCH[3]}"
    if [[ "${_nc_val}" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ || "${_nc_val}" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
      _nc_val="${BASH_REMATCH[1]}"
    else
      _nc_val="${_nc_val%%#*}"
      _nc_val="${_nc_val%"${_nc_val##*[![:space:]]}"}"
    fi
    [[ -n "${!_nc_key+set}" ]] || export "${_nc_key}=${_nc_val}"
  done < "${ROOT}/.env"
  unset _nc_line _nc_key _nc_val
fi

# 2b. Nano TP=2 family selector (NANO_TP2=1, normally set by start-nano-tp2.sh)
if [[ "${NANO_TP2:-0}" == "1" ]]; then
  FITQ=0
  DERISKED=0
  QUANT=""
  _nc_default_repo="mistralai/NemoChonk-Nano-95B-A7B-Preview"
  _nc_default_dir="${HOME}/models/hf/NemoChonk-Nano-95B-A7B-Preview"
  _nc_default_name="NemoChonk-Nano"
  TP=2
  MEM_NEED_GIB="${MEM_NEED_GIB:-96}"
  MODEL_DISK_GIB="${MODEL_DISK_GIB:-75}"
  MODEL_SIZE_LABEL="${MODEL_SIZE_LABEL:-~59 GiB}"
  MODEL_SHARD_COUNT="${MODEL_SHARD_COUNT:-4}"
  MAX_SEQ_LEN="${MAX_SEQ_LEN:-1048576}"
  MAX_SLOTS="${MAX_SLOTS:-16}"
  HTTP_WORKERS="${HTTP_WORKERS:-2}"
  MAX_BATCH="${MAX_BATCH:-16384}"
  export NC_KV_POOL_PAGES="${NC_KV_POOL_PAGES:-40960}"
  export NC_SPARK_MEM_RESERVE_GIB="${NC_SPARK_MEM_RESERVE_GIB:-6}"
  export NC_FITQ2_TP2_VISION_RANK1="${NC_FITQ2_TP2_VISION_RANK1:-1}"
  NC_TAG="${NC_TAG:-nano-tp2}"
  HTTP_UNIT_NAME="${HTTP_UNIT_NAME:-nemochonk-nano-tp2-http}"
  CONTAINER_NAME="${CONTAINER_NAME:-nemochonk-nano-tp2}"
  WORKER_BIN_SUBDIR="${WORKER_BIN_SUBDIR:-.cache/nemochonk-nano-tp2/bin}"
  STATE_DIR="${STATE_DIR:-${HOME}/.local/state/nemochonk-nano-tp2}"
  RUN_DIR="${RUN_DIR:-${ROOT}/run-nano-tp2}"
  LOG_ARCHIVE_DIR="${LOG_ARCHIVE_DIR:-${ROOT}/logs-nano-tp2}"
  SOCK_NAME="${SOCK_NAME:-nemochonk_nano_tp2.sock}"
  NFS_DOCKER_CONTAINER="${NFS_DOCKER_CONTAINER:-nemochonk-nano-tp2-nfs}"
  NFS_PORT="${NFS_PORT:-2054}"
  NFS_EXPORT_ID="${NFS_EXPORT_ID:-154}"
fi
NC_TAG="${NC_TAG:-flash-tp4}"
HTTP_UNIT_NAME="${HTTP_UNIT_NAME:-nemochonk-flash-tp4-http}"

# 3. Model defaults
#    QUANT=lossless|fitq|derisked (convenience alias for FITQ / DERISKED)
#      - lossless (default): mistralai/NemoChonk-Flash-422B-A24B-Preview (TP=4)
#      - fitq / fitq2 / 3.5bpw: Mia-AiLab/NemoChonk-Flash-422B-A24B-Preview-FITQ2-3.5bpw
#      - derisked: Blackfrost-Research/NemoChonk-Flash-422B-A24B-Derisked
if [[ "${NANO_TP2:-0}" != "1" ]]; then
if [[ -n "${QUANT:-}" ]]; then
  case "${QUANT,,}" in
    lossless|mxfp4|fp4|default)
      FITQ=0
      DERISKED=0
      ;;
    fitq|fitq2|3.5bpw|fitq2-3.5bpw)
      FITQ=1
      DERISKED=0
      ;;
    derisked)
      FITQ=0
      DERISKED=1
      ;;
    *)
      printf '[flash-tp4] ERROR: Invalid QUANT=%q (expected lossless, fitq, or derisked)\n' "${QUANT}" >&2
      exit 1
      ;;
  esac
fi
FITQ="${FITQ:-0}"
DERISKED="${DERISKED:-0}"
if [[ "${FITQ}" == "1" ]]; then
  _nc_default_repo="Mia-AiLab/NemoChonk-Flash-422B-A24B-Preview-FITQ2-3.5bpw"
  _nc_default_dir="${HOME}/models/hf/NemoChonk-Flash-422B-A24B-Preview-FITQ2-3.5bpw"
  _nc_default_name="NemoChonk-Flash-422B-FITQ2-3.5bpw"
  TP="${TP:-2}"
  NFS_DOCKER_CONTAINER="${NFS_DOCKER_CONTAINER:-nemochonk-flash-fitq-nfs}"
  NFS_PORT="${NFS_PORT:-2053}"
  NFS_EXPORT_ID="${NFS_EXPORT_ID:-153}"
  MEM_NEED_GIB="${MEM_NEED_GIB:-92}"
  SKIP_PCA="${SKIP_PCA:-0}"
  MODEL_DISK_GIB="${MODEL_DISK_GIB:-185}"
  MODEL_SIZE_LABEL="${MODEL_SIZE_LABEL:-~170 GiB}"
  if [[ "${TP}" == "4" ]]; then
    MAX_SEQ_LEN="${MAX_SEQ_LEN:-1048576}"
    MAX_SLOTS="${MAX_SLOTS:-16}"
    HTTP_WORKERS="${HTTP_WORKERS:-2}"
    MAX_BATCH="${MAX_BATCH:-10240}"
    export NC_KV_POOL_PAGES="${NC_KV_POOL_PAGES:-23296}"
    export NC_SPARK_MEM_RESERVE_GIB="${NC_SPARK_MEM_RESERVE_GIB:-7}"
    export NC_FITQ2_TP2_VISION_RANK1="${NC_FITQ2_TP2_VISION_RANK1:-1}"
  else
    MAX_SEQ_LEN="${MAX_SEQ_LEN:-1048576}"
    MAX_SLOTS="${MAX_SLOTS:-4}"
    HTTP_WORKERS="${HTTP_WORKERS:-2}"
    MAX_BATCH="${MAX_BATCH:-16384}"
    export NC_KV_POOL_PAGES="${NC_KV_POOL_PAGES:-6400}"
    export NC_SPARK_MEM_RESERVE_GIB="${NC_SPARK_MEM_RESERVE_GIB:-5}"
    export NC_FITQ2_TP2_VISION_RANK1="${NC_FITQ2_TP2_VISION_RANK1:-1}"
  fi
else
case "${DERISKED}" in
  0)
    _nc_default_repo="mistralai/NemoChonk-Flash-422B-A24B-Preview"
    _nc_default_dir="${HOME}/models/hf/NemoChonk-Flash-422B-A24B-Preview"
    _nc_default_name="NemoChonk-Flash-422B"
    ;;
  1)
    _nc_default_repo="Blackfrost-Research/NemoChonk-Flash-422B-A24B-Derisked"
    _nc_default_dir="${HOME}/models/hf/NemoChonk-Flash-422B-A24B-Derisked"
    _nc_default_name="NemoChonk-Flash-422B-Derisked"
    ;;
  *)
    printf '[flash-tp4] ERROR: Invalid DERISKED=%q (expected 0 or 1)\n' "${DERISKED}" >&2
    exit 1
    ;;
esac
  MODEL_DISK_GIB="${MODEL_DISK_GIB:-260}"
  MODEL_SIZE_LABEL="${MODEL_SIZE_LABEL:-~241 GiB}"
  MAX_SEQ_LEN="${MAX_SEQ_LEN:-1048576}"
  MAX_SLOTS="${MAX_SLOTS:-16}"
  HTTP_WORKERS="${HTTP_WORKERS:-2}"
  export NC_KV_POOL_PAGES="${NC_KV_POOL_PAGES:-14080}"
  export NC_SPARK_MEM_RESERVE_GIB="${NC_SPARK_MEM_RESERVE_GIB:-7}"
  export NC_FITQ2_TP2_VISION_RANK1="${NC_FITQ2_TP2_VISION_RANK1:-1}"
fi
fi
HF_REPO_ID="${HF_REPO_ID:-${_nc_default_repo}}"
HF_CACHE_DIR="${HF_HUB_CACHE:-${HF_HOME:-${HOME}/.cache/huggingface}/hub}"
MODEL_DIR="${MODEL_DIR:-${_nc_default_dir}}"
MODEL_NAME="${MODEL_NAME:-${_nc_default_name}}"
MODEL_SHARD_COUNT="${MODEL_SHARD_COUNT:-13}"
MODEL_MOUNT="${MODEL_MOUNT:-/model}"
unset _nc_default_repo _nc_default_dir _nc_default_name

# 4. Cluster topology: spark5 (rank 0, API + NFS server) + spark6..spark8 (ranks 1..3)
TP="${TP:-4}"
HEAD_HOST="${HEAD_HOST:-spark5}"
WORKER1="${WORKER1:-spark6}"
WORKER2="${WORKER2:-spark7}"
WORKER3="${WORKER3:-spark8}"
MAX_WORKERS=3

active_worker_ids() { seq 1 $(( TP - 1 )); }
all_worker_ids() { seq 1 "${MAX_WORKERS}"; }
active_workers() {
  local sep="${1:-,}" i v out=""
  for i in $(active_worker_ids); do
    v="WORKER${i}"
    out+="${out:+${sep}}${!v#*@}"
  done
  printf '%s' "${out}"
}

SSH_OPTS="${SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new}"
REMOTE_TIMEOUT="${REMOTE_TIMEOUT:-120}"
SHIP_TIMEOUT="${SHIP_TIMEOUT:-3600}"

# 5. NFS export from spark5 (ConnectX-7 fabric, read-only NFSv4.2 via userspace NFS-Ganesha)
# Port 2052 avoids collisions with existing sidecars on spark5 (2049=glm53-tp2-nfs, 2051=nemochonk-flash-nfs).
WORKER_WEIGHTS="${WORKER_WEIGHTS:-nfs}"          # nfs | check (local copy on each worker)
WORKER_MODEL_DIR="${WORKER_MODEL_DIR:-${MODEL_DIR}}"
NFS_DOCKER="${NFS_DOCKER:-auto}"                 # auto | 1 | 0
NFS_DOCKER_IMAGE="${NFS_DOCKER_IMAGE:-nemochonk-nfsd:local}"
NFS_DOCKER_CONTAINER="${NFS_DOCKER_CONTAINER:-nemochonk-flash-tp4-nfs}"
NFS_SERVER="${NFS_SERVER:-}"                     # empty -> auto-detected CX7 IP (mesh) or ring CX7 path
NFS_CLIENT_IPS="${NFS_CLIENT_IPS:-}"             # optional comma/space-separated override for NFS-Ganesha client allowlist
NFS_FABRIC="${NFS_FABRIC:-auto}"                 # auto | cx7 | mgmt  (ring auto uses CX7; mgmt keeps 1G LAN NFS)
NFS_BIND_ADDR="${NFS_BIND_ADDR:-}"               # empty -> NFS_SERVER / detected head IP; ring CX7 binds 0.0.0.0
NFS_PORT="${NFS_PORT:-2052}"
NFS_EXPORT_ID="${NFS_EXPORT_ID:-152}"
NFS_MODEL_PATH="${NFS_MODEL_PATH:-${MODEL_DIR}}"
_nc_vol="$(basename "${MODEL_DIR}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g')"
NFS_MODEL_VOLUME="${NFS_MODEL_VOLUME:-${_nc_vol}}"
unset _nc_vol
NFS_OPTS="${NFS_OPTS:-ro,nfsvers=4.2,port=${NFS_PORT},rsize=1048576,wsize=1048576,hard,proto=tcp,nconnect=8,timeo=600,retrans=2}"
TP4_PIN_WEIGHTS="${TP4_PIN_WEIGHTS:-1}"          # Keep a tiny sleep container holding the NFS volume (stable st_dev)
TP4_PIN_IMAGE="${TP4_PIN_IMAGE:-alpine:latest}"

# 6. ConnectX-7 RoCE v2 / NCCL fabric
if [[ -z "${MASTER_ADDR:-}" ]]; then
  MASTER_ADDR="10.80.0.5"
  MASTER_ADDR_DEFAULT=1
else
  MASTER_ADDR_DEFAULT=0
fi
MASTER_PORT="${MASTER_PORT:-29591}"
NCCL_PORT="${NCCL_PORT:-29592}"
NCCL_CHANNELS="${NCCL_CHANNELS:-4}"
NCCL_PROTO="${NCCL_PROTO:-}"
SOCKET_IFNAME="${SOCKET_IFNAME:-}"

# 7. Thin CUDA runtime container + synced engine binary
CUDA_BASE_IMAGE="${CUDA_BASE_IMAGE:-nvidia/cuda:13.0.1-runtime-ubuntu24.04}"
TP4_IMAGE="${TP4_IMAGE:-nemochonk-tp4-runtime:local}"
CONTAINER_NAME="${CONTAINER_NAME:-nemochonk-flash-tp4}"
ENGINE_BIN="${ENGINE_BIN:-${ROOT}/build/nemochonk_engine}"
SHM_SO="${SHM_SO:-${ROOT}/build/libnc_shm.so}"
WORKER_BIN_SUBDIR="${WORKER_BIN_SUBDIR:-.cache/nemochonk-flash-tp4/bin}"

# 8. Engine & HTTP runtime knobs (matching nemochonk_engine conventions)
GDP_QUANT="${GDP_QUANT:-mxfp8}"                  # bf16 | mxfp8 | mxfp4
TRUNK_QUANT="${TRUNK_QUANT:-mxfp8}"              # bf16 | mxfp8 | mxfp4
LM_HEAD_QUANT="${LM_HEAD_QUANT:-mxfp8}"          # bf16 | mxfp8
MAX_SEQ_LEN="${MAX_SEQ_LEN:-524288}"
MAX_SLOTS="${MAX_SLOTS:-8}"
MTP_STEPS="${MTP_STEPS:-3}"
SKIP_PCA="${SKIP_PCA:-0}"
if [[ -z "${PCA_SIDECAR:-}" && "${FITQ:-0}" == "1" && "${TP:-4}" == "2" && "${NANO_TP2:-0}" != "1" && -f "${MODEL_DIR}/nc_pca256_cov.bin" ]]; then
  PCA_SIDECAR="${MODEL_DIR}/nc_pca256_cov.bin"
else
  PCA_SIDECAR="${PCA_SIDECAR:-${MODEL_DIR}/nc_pca256.bin}"
fi

# Optional opt-in K=5 MoE healing adapter (OFF by default -> exact lossless K=10):
#   Credit: Aldo Zampatti (@azampatti) — https://huggingface.co/azampatti/NemoChonk-Flash-422B-K5-Adapter
#   Enable with: K5_ADAPTER=1 ./start-flash-fitq-tp2.sh
#   Auto-downloads adapter.safetensors on first enable if not present locally.
K5_ADAPTER="${K5_ADAPTER:-0}"
K5_ADAPTER_REPO="${K5_ADAPTER_REPO:-azampatti/NemoChonk-Flash-422B-K5-Adapter}"
K5_ADAPTER_URL="${K5_ADAPTER_URL:-https://huggingface.co/${K5_ADAPTER_REPO}/resolve/main/adapter.safetensors}"
K5_ADAPTER_SHA256="${K5_ADAPTER_SHA256:-bf08669eef9afe2fa24c699b7cf8ff852e1f7eb686dceb6bd8b5958d78d6fad1}"
K5_ADAPTER_FILE="${K5_ADAPTER_FILE:-${ROOT}/k5_adapter/adapter.safetensors}"
if [[ "${K5_ADAPTER}" == "1" ]]; then
  export NC_TRUNK_TOP_K="${NC_TRUNK_TOP_K:-5}"
  export NC_ADAPTER_PATH="${NC_ADAPTER_PATH:-/opt/nemochonk/bin/adapter.safetensors}"
fi

HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8888}"
HTTP_WORKERS="${HTTP_WORKERS:-4}"
ENGINE_TIMEOUT="${ENGINE_TIMEOUT:-3600}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-30}"
SMOKE_TEST="${SMOKE_TEST:-1}"
SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-90}"
MEM_CHECK="${MEM_CHECK:-1}"
# 241 GiB MXFP4 weights / 4 ranks ~= 61-65 GiB/rank + KV pool + OS headroom
MEM_NEED_GIB="${MEM_NEED_GIB:-76}"
DRY_RUN="${DRY_RUN:-0}"
SKIP_TP_FLAG_CHECK="${SKIP_TP_FLAG_CHECK:-0}"

# 9. State, logs, socket, and Python interpreter
STATE_DIR="${STATE_DIR:-${HOME}/.local/state/nemochonk-flash-tp4}"
RUN_DIR="${RUN_DIR:-${ROOT}/run-tp4}"
LOG_ARCHIVE_DIR="${LOG_ARCHIVE_DIR:-${ROOT}/logs-tp4}"
LOCK_FILE="${LOCK_FILE:-${RUN_DIR}/lifecycle.lock}"
SOCK_NAME="${SOCK_NAME:-nemochonk_flash_tp4.sock}"
SOCK_PATH="${SOCK_PATH:-${RUN_DIR}/${SOCK_NAME}}"
CONTAINER_SOCK_PATH="/run/nemochonk/${SOCK_NAME}"

PY_BIN="${PY_BIN:-${ROOT}/.venv/bin/python}"
if [[ ! -x "${PY_BIN}" ]]; then
  PY_BIN="python3"
fi
[[ -d "${ROOT}/.venv/bin" ]] && export PATH="${ROOT}/.venv/bin:${PATH}"
[[ -d /usr/local/cuda/bin ]] && export PATH="/usr/local/cuda/bin:${PATH}"
[[ -d /usr/local/cuda/lib64 ]] && export LD_LIBRARY_PATH="/usr/local/cuda/lib64${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

# 10. Logging & validation helpers
_nc_c() { [[ -t "$1" ]] && printf '\033[%sm' "$2" || true; }
log()  { printf '%s[%s]%s %s\n' "$(_nc_c 1 '1;36')" "${NC_TAG}" "$(_nc_c 1 0)" "$*"; }
warn() { printf '%s[%s] WARN:%s %s\n' "$(_nc_c 2 '1;33')" "${NC_TAG}" "$(_nc_c 2 0)" "$*" >&2; }
die()  { printf '%s[%s] ERROR:%s %s\n' "$(_nc_c 2 '1;31')" "${NC_TAG}" "$(_nc_c 2 0)" "$*" >&2; exit 1; }

_flash_index_file() {
  local dir="$1"
  if [[ -f "${dir}/consolidated.safetensors.index.json" ]]; then
    printf '%s\n' "${dir}/consolidated.safetensors.index.json"
  elif [[ -f "${dir}/model.safetensors.index.json" ]]; then
    printf '%s\n' "${dir}/model.safetensors.index.json"
  fi
}

flash_model_complete() {
  local dir="$1"
  [[ ( -f "${dir}/params.json" || -f "${dir}/config.json" ) && -f "${dir}/tekken.json" ]] || return 1
  local idx
  idx="$(_flash_index_file "${dir}")"
  [[ -n "${idx}" ]] || return 1
  local shards
  shards="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(sorted(set(d.get("weight_map",{}).values()))))' "${idx}" 2>/dev/null || true)"
  if [[ -n "${shards}" ]]; then
    local s
    while IFS= read -r s; do
      [[ -n "${s}" ]] || continue
      [[ -s "${dir}/${s}" ]] || return 1
    done <<< "${shards}"
    return 0
  fi
  local i shard
  for i in $(seq -w 1 "${MODEL_SHARD_COUNT}"); do
    shard=$(printf 'consolidated-%05d-of-%05d.safetensors' $((10#${i})) "${MODEL_SHARD_COUNT}")
    [[ -s "${dir}/${shard}" ]] || return 1
  done
  return 0
}

flash_model_progress() {
  local dir="$1" have=0 total=0 idx shards s
  idx="$(_flash_index_file "${dir}")"
  if [[ -n "${idx}" ]]; then
    shards="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(sorted(set(d.get("weight_map",{}).values()))))' "${idx}" 2>/dev/null || true)"
    if [[ -n "${shards}" ]]; then
      while IFS= read -r s; do
        [[ -n "${s}" ]] || continue
        total=$((total + 1))
        [[ -s "${dir}/${s}" ]] && have=$((have + 1))
      done <<< "${shards}"
      printf '%d/%d' "${have}" "${total}"
      return 0
    fi
  fi
  local i shard
  for i in $(seq -w 1 "${MODEL_SHARD_COUNT}"); do
    shard=$(printf 'consolidated-%05d-of-%05d.safetensors' $((10#${i})) "${MODEL_SHARD_COUNT}")
    [[ -s "${dir}/${shard}" ]] && have=$((have + 1))
  done
  printf '%d/%d' "${have}" "${MODEL_SHARD_COUNT}"
}

tp4_image_hash() {
  (
    cd "${ROOT}" || exit 1
    cat docker/Dockerfile.tp4
    echo "base=${CUDA_BASE_IMAGE}"
  ) | sha256sum | cut -c1-12
}

is_private_ipv4() {
  local ip="$1"
  [[ "${ip}" =~ ^10\. ]] && return 0
  [[ "${ip}" =~ ^192\.168\. ]] && return 0
  [[ "${ip}" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && return 0
  return 1
}

primary_lan_addr() {
  local iface ip first=""
  if command -v ip >/dev/null 2>&1; then
    while read -r _ iface _ addr _; do
      case "${iface}" in
        lo|docker*|br-*|veth*|virbr*|cni*|flannel*|tun*|tap*) continue ;;
      esac
      ip="${addr%%/*}"
      [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
      [[ "${ip}" == 127.* || "${ip}" == 169.254.* ]] && continue
      [[ -n "${first}" ]] || first="${ip}"
      if is_private_ipv4 "${ip}"; then
        printf '%s\n' "${ip}"
        return 0
      fi
    done < <(ip -4 -o addr show scope global 2>/dev/null || true)
  fi
  printf '%s\n' "${first:-127.0.0.1}"
}

health_host() {
  local h="${HOST}"
  if [[ "${h}" == "0.0.0.0" ]]; then
    h="127.0.0.1"
  elif [[ "${h}" == "::" ]]; then
    h="[::1]"
  elif [[ "${h}" == *:* && "${h}" != \[*\] ]]; then
    h="[${h}]"
  fi
  printf '%s\n' "${h}"
}

tp4_check_frontend_deps() {
  if ! "${PY_BIN}" -c "from mistral_common.tokens.tokenizers.mistral import MistralTokenizer" >/dev/null 2>&1; then
    warn "Cannot import mistral_common in ${PY_BIN}; tool calls require the official Tekken tokenizer. Run ./scripts/setup_wsl.sh on the head node."
  fi
  if ! "${PY_BIN}" -c "import cv2" >/dev/null 2>&1; then
    warn "Cannot import opencv (cv2) in ${PY_BIN}; multimodal image requests may fail. Run ./scripts/setup_wsl.sh on the head node."
  fi
}
