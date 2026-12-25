#!/usr/bin/env bash
set -euo pipefail

# Mistral 5 Nano (NemoChonk Nano) via Crucible on AMD Strix Halo (gfx1151) —
# one-command deploy.
#
# Order of operations: preflight -> build image (cached) -> download checkpoint
# (resumable, host-side) -> run container -> wait for /health -> print endpoints.
# Idempotent: re-running skips build/download and reports "already running" if
# the container is up.
#
# Precedence (highest first):
#   1. shell env vars already exported when you run ./start.sh
#   2. values in ./.env
#   3. inline defaults below

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  while IFS='=' read -r key value || [[ -n "${key}" ]]; do
    key="${key%$'\r'}"; value="${value%$'\r'}"
    key="${key#"${key%%[![:space:]]*}"}"; key="${key%"${key##*[![:space:]]}"}"
    [[ -z "${key}" || "${key}" == \#* ]] && continue
    if [[ -z "${!key:-}" ]]; then
      export "${key}=${value}"
    fi
  done < "${SCRIPT_DIR}/.env"
fi

IMAGE="${IMAGE:-mistral5-nano-strix:latest}"
CONTAINER_NAME="${CONTAINER_NAME:-mistral5-nano-strix}"
PORT="${PORT:-8080}"                       # host publish port (container listens on 8790)
MODEL_DIR="${MODEL_DIR:-${SCRIPT_DIR}/models}"
CACHE_DIR="${CACHE_DIR:-${SCRIPT_DIR}/.cache}"
LOG_FILE="${LOG_FILE:-${SCRIPT_DIR}/.mistral5.log}"
READY_TIMEOUT="${READY_TIMEOUT:-3600}"     # seconds; 64 GB load takes minutes

# Crucible server options.
CTX="${CTX:-1048576}"                      # tokens; NemoChonk's native window is 1,048,576 (noPE model, no YaRN). Engine default without --ctx: 1,048,576 / streams.
STREAMS="${STREAMS:-4}"                    # concurrent streams, 1..8 (crucible default is 1)
EXACT="${EXACT:-off}"                      # on = CRUCIBLE_EXACT=1: original MXFP8+BF16 weights (bit-exact verification mode; measured 88 tok/s prefill at 8K on gfx1151 — ~25x slower, not a serving mode). off = Crucible's packed Q4/Q5/Q6 path (4.41 bpw), the production default.
VISION="${VISION:-on}"                     # off = --no-vision, saves 3.63 GiB when image input unused
DEFAULT_THINKING="${DEFAULT_THINKING:-on}" # on|off; the host service default is on
LOOKUP="${LOOKUP:-}"                       # empty = engine default; 7 = measured copy-task n-gram lookup
ALLOWED_HOSTS="${ALLOWED_HOSTS:-}"         # CRUCIBLE_ALLOWED_HOSTS (comma list) for proxy/LAN Host names
API_KEY_FILE="${API_KEY_FILE:-}"           # optional host path to a key file -> Bearer auth on
PUBLISH_BIND="${PUBLISH_BIND:-}"           # empty = publish on all addresses; 127.0.0.1 = loopback only

# Model download settings (overridable via .env / exported env, same as above).
HF_MODEL="${HF_MODEL:-mistralai/NemoChonk-Nano-95B-A7B-Preview}"
HF_REVISION="${HF_REVISION:-9cd610c3f4de49ebdaed5ca745acee74757713d6}"  # Crucible catalog pin; empty = latest

[[ "${CTX}" =~ ^[0-9]+$ ]] && (( CTX > 0 )) || {
  echo "ERROR: CTX must be a positive integer (got '${CTX}')"; exit 1; }
[[ "${STREAMS}" =~ ^[0-9]+$ ]] && (( STREAMS >= 1 && STREAMS <= 8 )) || {
  echo "ERROR: STREAMS must be 1..8 (got '${STREAMS}')"; exit 1; }

# ---- preflight ---------------------------------------------------------------
command -v podman >/dev/null 2>&1 || { echo "podman is not on PATH"; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl is not on PATH"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 is not on PATH"; exit 1; }

[[ -e /dev/kfd && -d /dev/dri ]] || { echo "ERROR: /dev/kfd and/or /dev/dri not found — AMD GPU driver not loaded"; exit 1; }
if ! id -nG | grep -qw render; then
  echo "warning: current user is not in the 'render' group; rootless /dev/kfd access may fail"
fi

# memlock: informational only. Rootless podman clamps --ulimit memlock to the
# user session's hard limit; the flag below takes effect if it's already raised.
# If the engine later dies with HSA "Cannot allocate memory" pin errors, raise it
# once (optional, needs sudo — see README troubleshooting).
MEMLOCK_HARD="$(systemctl show "user@$(id -u).service" -p LimitMEMLOCK --value 2>/dev/null || echo unknown)"
if [[ "${MEMLOCK_HARD}" != "infinity" ]]; then
  echo "note: user session memlock limit is '${MEMLOCK_HARD}' (not infinity)"
  echo "      if you see HSA pin errors at runtime, raise it once (see README troubleshooting)"
fi

# ---- image -----------------------------------------------------------------
# The Containerfile pins the Crucible engine release; the image carries that
# pin in its config (CRUCIBLE_VERSION). Rebuild when the pin in the file
# differs from the one stamped in the cached image — bumping the Containerfile
# without this check would keep serving a stale engine forever.
CRUCIBLE_PIN="$(sed -n -E 's/^ARG CRUCIBLE_VERSION=(v[0-9][0-9.]*)$/\1/p' "${SCRIPT_DIR}/Containerfile" | head -1)"
[[ -n "${CRUCIBLE_PIN}" ]] || { echo "ERROR: could not read CRUCIBLE_VERSION from ${SCRIPT_DIR}/Containerfile"; exit 1; }
IMAGE_PIN=""
if podman image exists "${IMAGE}"; then
  IMAGE_PIN="$(podman image inspect "${IMAGE}" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
    | sed -n -E 's/^CRUCIBLE_VERSION=(v[0-9][0-9.]*)$/\1/p' | head -1)"
fi
if [[ -n "${IMAGE_PIN}" && "${IMAGE_PIN}" == "${CRUCIBLE_PIN}" ]]; then
  echo "Image ${IMAGE} exists with crucible ${CRUCIBLE_PIN}; skipping build."
else
  if [[ -n "${IMAGE_PIN}" ]]; then
    echo "Image ${IMAGE} is stale (crucible ${IMAGE_PIN}, Containerfile pins ${CRUCIBLE_PIN}); rebuilding."
  else
    echo "Building image ${IMAGE} (crucible ${CRUCIBLE_PIN}) ..."
  fi
  # --format docker: the Containerfile's HEALTHCHECK is ignored under the
  # default OCI format (podman warns and drops it).
  podman build \
    --format docker \
    -f "${SCRIPT_DIR}/Containerfile" \
    -t "${IMAGE}" \
    "${SCRIPT_DIR}"
  echo "[$(date -Is)] image ${IMAGE} built"
fi

# ---- model checkpoint (host-side, resumable) ---------------------------------
if [[ ! -f "${MODEL_DIR}/params.json" ]]; then
  echo "Model not found at ${MODEL_DIR} — downloading via hf ..."
  mkdir -p "${MODEL_DIR}"

  # --revision must be omitted (not passed empty): the CLIs reject ''.
  REV_ARGS=()
  if [[ -n "${HF_REVISION}" ]]; then REV_ARGS=(--revision "${HF_REVISION}"); fi

  # `hf` (the current huggingface_hub CLI) first, then the Python API as a
  # fallback. The repo is not gated; an exported HF_TOKEN (via .env or your
  # shell) is picked up automatically.
  if command -v hf >/dev/null 2>&1; then
    hf download "${HF_MODEL}" "${REV_ARGS[@]}" --local-dir "${MODEL_DIR}"
  elif python3 -c "import huggingface_hub" 2>/dev/null; then
    HF_REVISION_ENV="${HF_REVISION}" MODEL_DIR_ENV="${MODEL_DIR}" HF_MODEL_ENV="${HF_MODEL}" python3 -c "
import os
from huggingface_hub import snapshot_download
snapshot_download(
    repo_id=os.environ['HF_MODEL_ENV'],
    revision=os.environ.get('HF_REVISION_ENV') or None,
    local_dir=os.environ['MODEL_DIR_ENV'],
    resume_download=True,
)
"
  else
    echo "ERROR: hf or huggingface_hub not available on host."
    echo "       Install with:  pip install huggingface_hub[cli]"
    echo "       Or manually download the model to ${MODEL_DIR}"
    exit 1
  fi

  # Verify the download produced at least the expected marker files.
  if [[ ! -f "${MODEL_DIR}/params.json" ]]; then
    echo "ERROR: download completed but no params.json found in ${MODEL_DIR}"
    exit 1
  fi
  if [[ ! -f "${MODEL_DIR}/consolidated.safetensors.index.json" ]]; then
    echo "ERROR: download completed but no consolidated.safetensors.index.json found in ${MODEL_DIR}"
    exit 1
  fi
  echo "[$(date -Is)] model checkpoint ready at ${MODEL_DIR}"
else
  echo "Model checkpoint found at ${MODEL_DIR}; skipping download."
fi

# ---- container lifecycle (idempotent) ----------------------------------------
if podman ps -a --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
  if podman ps --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
    echo "Container ${CONTAINER_NAME} is already running"
    exit 0
  fi
  # Stopped container exists — remove it so we can recreate with fresh config.
  echo "Removing stopped container ${CONTAINER_NAME} ..."
  podman rm "${CONTAINER_NAME}" >/dev/null
fi

mkdir -p "${CACHE_DIR}"

echo "Starting ${CONTAINER_NAME} (port: ${PORT}, model: ${MODEL_DIR})"
echo "Model: ${MODEL_DIR} -> /models (ro)   Cache: ${CACHE_DIR} -> /cache"

# --ipc host + seccomp=unconfined are the crucible DOCKER.md tested rootless-podman
# settings; --group-add keep-groups carries the host render group for /dev/kfd;
# :z relabels binds for SELinux. CRUCIBLE_CONTAINER_OPEN_BIND (set in the image)
# is what makes --host 0.0.0.0 legal with no key inside the container.
SERVE_ARGS=(/models --host 0.0.0.0 --port 8790 --ctx "${CTX}" --streams "${STREAMS}")
# NemoChonk serves its native 1M window without YaRN, so the disk conversation
# cache (--state-dir) stays active at any --ctx. (The >262144 refusal is a
# YaRN-model rule in crucible setup/doctor, not a NemoChonk limit.)
SERVE_ARGS+=(--state-dir /cache/states)
if [[ "${DEFAULT_THINKING}" == on ]]; then SERVE_ARGS+=(--default-thinking on); fi
if [[ "${VISION}" == off ]]; then SERVE_ARGS+=(--no-vision); fi
if [[ -n "${LOOKUP}" ]]; then SERVE_ARGS+=(--lookup "${LOOKUP}"); fi
RUN_ARGS=()
ENV_ARGS=(-e XDG_CACHE_HOME=/cache)   # weights-digest cache lands in ${CACHE_DIR}
if [[ "${EXACT}" == on ]]; then ENV_ARGS+=(-e CRUCIBLE_EXACT=1); fi
if [[ -n "${ALLOWED_HOSTS}" ]]; then ENV_ARGS+=(-e "CRUCIBLE_ALLOWED_HOSTS=${ALLOWED_HOSTS}"); fi
if [[ -n "${API_KEY_FILE}" ]]; then
  # Server enforces: regular file, owned by the running user (rootless podman
  # container root == host user), mode 0600, 32..256 chars. Exit 78 otherwise.
  [[ -f "${API_KEY_FILE}" ]] || { echo "ERROR: API_KEY_FILE not found: ${API_KEY_FILE}"; exit 1; }
  RUN_ARGS+=(-v "${API_KEY_FILE}:/run/crucible-api-key:ro,z")
  SERVE_ARGS+=(--api-key-file /run/crucible-api-key)
fi

podman run -d \
  --name "${CONTAINER_NAME}" \
  --device /dev/kfd --device /dev/dri \
  --group-add keep-groups \
  --ipc host \
  --ulimit memlock=-1:-1 \
  --security-opt seccomp=unconfined \
  -p "${PUBLISH_BIND:+${PUBLISH_BIND}:}${PORT}:8790" \
  -v "${MODEL_DIR}:/models:ro,z" \
  -v "${CACHE_DIR}:/cache:z" \
  "${RUN_ARGS[@]}" \
  "${ENV_ARGS[@]}" \
  "${IMAGE}" \
  "${SERVE_ARGS[@]}" \
  >/dev/null

echo "Spawned container ${CONTAINER_NAME}"

# ---- readiness ---------------------------------------------------------------
log_follow_pid=""
cleanup() {
  if [[ -n "${log_follow_pid}" ]]; then
    # The follower runs in its own process group (setsid below): signal the whole
    # group so `podman logs -f` dies together with `tee`. Killing only the
    # pipeline's last pid leaves podman alive, and the `wait` below then blocks
    # forever right after a successful start.
    kill -- "-${log_follow_pid}" 2>/dev/null \
      || kill "${log_follow_pid}" 2>/dev/null || true
    wait "${log_follow_pid}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Stream the engine log to the terminal AND record it in .mistral5.log.
# setsid isolates the `podman logs -f | tee` pipeline in its own process group so
# cleanup can reap both ends (see above); without it, start.sh never returns.
setsid bash -c 'podman logs -f "$1" 2>&1 | tee -a "$2"' _ "${CONTAINER_NAME}" "${LOG_FILE}" &
log_follow_pid=$!

READY_URL="http://127.0.0.1:${PORT}/health"
echo "Waiting for HTTP readiness at ${READY_URL} (timeout ${READY_TIMEOUT}s)"
deadline=$(( $(date +%s) + READY_TIMEOUT ))
heartbeat=0
until curl -fsS "${READY_URL}" >/dev/null 2>&1; do
  if ! podman ps --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
    echo "Container exited before becoming ready"
    tail -n 200 "${LOG_FILE}" || true
    exit 1
  fi
  if (( $(date +%s) >= deadline )); then
    echo "Timed out after ${READY_TIMEOUT}s waiting for readiness"
    tail -n 200 "${LOG_FILE}" || true
    exit 1
  fi
  # The log itself is streaming above; only a light heartbeat every ~30s.
  if (( heartbeat % 6 == 0 )); then
    echo "  still starting..."
  fi
  heartbeat=$((heartbeat + 1))
  sleep 5
done

echo "Mistral 5 Nano (NemoChonk) is ready (ctx: ${CTX}, streams: ${STREAMS}, vision: ${VISION}, exact: ${EXACT})"
echo "OpenAI base URL: http://127.0.0.1:${PORT}/v1"
echo "Model ids: nemochonk-nano-95b-a7b-preview (aliases: nemochonk, crucible) + -prime variant"
[[ -z "${API_KEY_FILE}" ]] && echo "Auth: off (container open bind). Set API_KEY_FILE in .env to require Bearer keys."
echo "Try: curl -s http://127.0.0.1:${PORT}/v1/chat/completions -H 'Content-Type: application/json' -d '{\"model\":\"nemochonk\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with one word: ready.\"}],\"max_tokens\":64}'"
