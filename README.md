# Mistral 5 Nano (NemoChonk Nano) — one-command Podman deploy (AMD Strix Halo)

Serves [mistralai/NemoChonk-Nano-95B-A7B-Preview](https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview)
(**Mistral 5 Nano**, ~64 GB, `4.41 bpw` MXFP4 + Q4/Q5/Q6, vision, built-in `-prime` variant) with the
[Crucible](https://github.com/jaedync/crucible-strix-halo) engine in a rootless Podman container on an
AMD Strix Halo (Ryzen AI Max+ 395, gfx1151). OpenAI-compatible API on host port **8080**, no auth by
default. One command brings it up; one command tears it down.

```bash
cp .env.sample .env   # optional — every var has a default
./start.sh            # build (cached) -> download model -> run -> wait healthy
./stop.sh
```

## What's here

| File            | Role                                                                                                                              |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `Containerfile` | Thin wrapper over the official prebuilt Crucible runtime `ghcr.io/jaedync/crucible-strix-halo:v0.57.0` (gfx1151 plugins, ROCm 10.2 HIP runtime); adds `curl` + a `HEALTHCHECK`. |
| `start.sh`      | One-command entrypoint: preflight → build (cached) → download checkpoint (resumable) → run → health-poll.                           |
| `stop.sh`       | Stops the container with a 130 s grace period (the server saves conversation states on SIGTERM); idempotent.                        |
| `.env.sample`   | Optional overrides — copy to `.env`.                                                                                                |

The ~64 GB checkpoint is **not** baked into the image; it is bind-mounted read-only at `/models`. The image is built on first run (a thin layer over the pulled base) and cached for subsequent launches.

## Requirements

- **Podman** (rootless) — `podman --version` ≥ 5.x
- **AMD GPU driver** present: `/dev/kfd` and `/dev/dri/renderD128` exist
- Current user in the **`render`** (and ideally `video`) group — check with `id -nG`
- **~70 GB free disk**: ~64 GB weights + image + caches
- **128 GB unified RAM** for the default config (packed weights + 4 streams × 1M context — shared dynamic KV pool, ~68 GiB admission). `CTX=262144` fits 96 GB boxes
- `curl`, `python3`, and `hf` (from `pip install huggingface_hub[cli]` or `uv tool install huggingface-hub`) or the `huggingface_hub` Python package on the host for the first-model download
- **Kernel params (128 GB boxes, recommended by Crucible's QUICKSTART):** `amdgpu.gttsize=126976 ttm.pages_limit=32505856` on the kernel command line; check with `tr ' ' '\n' < /proc/cmdline | grep -E 'gttsize|pages_limit'`

No root/sudo is required for the normal path. Podman runs rootless; GPU access comes from `--group-add keep-groups` (carries your host `render` group into the container) plus SELinux `:z` bind relabeling.

## Quick start

```bash
cp .env.sample .env      # optional
./start.sh
```

First run:

1. Pulls the prebuilt Crucible runtime and builds the thin recipe image (a few minutes).
2. Downloads the ~64 GB checkpoint to `./models` (resumable via `hf`, with a `huggingface_hub` Python fallback; the repo is **not gated** — no token needed).
3. Starts the container and streams the engine log to `.mistral5.log`.
4. Exits "ready" once `/health` returns 200 (64 GB load takes minutes).

Then:

```bash
curl -s http://127.0.0.1:8080/v1/models | jq -r '.data[0].id'
# -> nemochonk-nano-95b-a7b-preview
```

Tear down:

```bash
./stop.sh
```

Re-running `./start.sh` after the first time skips the build and the download and reaches ready faster (conversation states and crucible caches live in `./.cache`).

## Configuration

Copy `.env.sample` to `.env` and edit. Precedence (highest first): **exported shell env → `.env` → `start.sh` defaults.**

| Var                | Default                                      | Meaning                                                            |
| ------------------ | -------------------------------------------- | -------------------------------------------------------------------- |
| `IMAGE`            | `mistral5-nano-strix:latest`                 | Image tag                                                            |
| `CONTAINER_NAME`   | `mistral5-nano-strix`                        | Container name                                                       |
| `PORT`             | `8080`                                       | Host publish port (container always listens on 8790)                 |
| `PUBLISH_BIND`     | *(empty = all addresses)*                    | `127.0.0.1` = loopback-only publish                                  |
| `MODEL_DIR`        | `./models`                                   | Where the checkpoint lives / downloads to                            |
| `CACHE_DIR`        | `./.cache`                                   | Conversation states (`--state-dir`) + crucible caches                |
| `LOG_FILE`         | `./.mistral5.log`                            | Engine output log                                                    |
| `READY_TIMEOUT`    | `3600`                                       | Seconds to wait for the health endpoint                              |
| `CTX`              | `1048576`                                    | Context window per slot; NemoChonk's native window is 1M (noPE model — no YaRN) |
| `STREAMS`          | `4`                                          | Concurrent streams, 1..8 (crucible's own default is 1)               |
| `EXACT`            | `off`                                        | `on` = `CRUCIBLE_EXACT=1`: original MXFP8+BF16 weights — bit-exact verification mode, measured ~88 tok/s prefill at 8K (~25× slower, not for serving); `off` = packed Q4/Q5/Q6 path (4.41 bpw), the production default |
| `VISION`           | `on`                                         | `off` = `--no-vision` (saves 3.63 GiB, no image input)               |
| `DEFAULT_THINKING` | `on`                                         | `on` passes `--default-thinking on`                                  |
| `LOOKUP`           | *(engine default)*                           | n-gram prompt lookup depth; `7` = measured copy-task speed           |
| `ALLOWED_HOSTS`    | *(unset)*                                    | `CRUCIBLE_ALLOWED_HOSTS` — extra Host names (reverse proxy / LAN DNS), comma list |
| `API_KEY_FILE`     | *(unset = no auth)*                          | Host path to a 0600 key file → Bearer auth on every route but `/health` |
| `HF_MODEL`         | `mistralai/NemoChonk-Nano-95B-A7B-Preview`   | HuggingFace model repo                                               |
| `HF_REVISION`      | `9cd610c3…` (Crucible catalog pin)           | Pin a commit SHA; empty = latest                                     |
| `HF_TOKEN`         | *(unset)*                                    | Optional HuggingFace token — higher download rate limits             |

## How it works

The `Containerfile` is a thin wrapper, not a source build:

1. Base: `ghcr.io/jaedync/crucible-strix-halo:v0.57.0` — ubuntu 24.04 + ROCm 10.2 HIP runtime + the crucible server with all gfx1151 plugins, `ENTRYPOINT ["crucible","serve"]`. It ships no model.
2. The recipe adds `curl` (the base purges it) and a `HEALTHCHECK` on `/health`.
3. The `CRUCIBLE_VERSION` pin is stamped into the image config; `start.sh` rebuilds when the Containerfile pin differs from the one in the cached image — bump the pin, re-run, done.

Runtime wiring:

- **Open bind.** Crucible normally refuses `--host 0.0.0.0` without an API key. The image sets `CRUCIBLE_CONTAINER_OPEN_BIND=1`, which makes the keyless public bind legal **only inside a container** — the server checks that `/.dockerenv` (Docker) or `/run/.containerenv` (Podman) exists. Podman creates that file, so the container starts keyless; on a plain host the same command exits with code 2.
- **Checkpoint.** `crucible serve /models` takes the checkpoint dir as first positional arg and auto-detects the family from `params.json` (the completeness marker `start.sh` checks, alongside `consolidated.safetensors.index.json`). The `-prime` variant is advertised automatically.
- **Cache.** `/cache` holds `--state-dir` conversation states (disk conversation cache — active at any `--ctx` because NemoChonk's 1M window is native, not YaRN) and `XDG_CACHE_HOME` (weights-digest cache). Both survive container recreation.
- **Readiness.** `GET /health` returns 200 `{"status":"ok",...}` only after the engine is ready; `start.sh` polls it.
- **Stop.** The server saves conversation states on SIGTERM (up to ~2 min), so `stop.sh` uses `podman stop -t 130`.

## Security

**No auth by default.** The default config publishes `8080` on **all interfaces** with no key — anyone who can reach the host can send requests (and burn your GPU). Treat it as a trusted-LAN service. Hardening knobs:

- `PUBLISH_BIND=127.0.0.1` — loopback-only publish.
- `API_KEY_FILE=~/.config/crucible/api-key` — Bearer auth on every route but `/health`. Make the key: `mkdir -p -m 700 ~/.config/crucible && ( umask 077; python3 -c 'import secrets; print("crucible-" + secrets.token_urlsafe(32))' > ~/.config/crucible/api-key )`. The server enforces: regular file, owned by the running user, mode 0600, 32..256 chars.
- **DNS rebinding (from DOCKER.md):** with no key, a web page in your browser can reach a published port through DNS rebinding — even a loopback-published one. Fix it with a key, or set `ALLOWED_HOSTS=localhost,127.0.0.1,[::1]` so the server refuses any other `Host` name (add your reverse proxy's name to the list).
- **Never `--network host` without a key** — it opens the port on every host address and `-p` no longer limits it.

## Troubleshooting

**First launch is slow (minutes)** — the engine mmaps and verifies the 64 GB checkpoint before `/health` turns green; `READY_TIMEOUT=3600` covers it. Subsequent launches are faster (warm caches in `./.cache`).

**`Cannot allocate memory` / HSA pin errors at startup** — the user session's `memlock` limit is too low for ROCm memory pinning. `start.sh` only warns about this (it does not block). If the engine actually fails to pin, raise it once (needs sudo):

```bash
sudo mkdir -p /etc/systemd/system/user@.service.d
printf '[Service]\nLimitMEMLOCK=infinity\n' | sudo tee /etc/systemd/system/user@.service.d/10-memlock.conf
sudo systemctl daemon-reload
# then log out and back in
```

**Container exits with code 2** — public bind without a key while the container env is missing: the server did not find `/run/.containerenv` (or `CRUCIBLE_CONTAINER_OPEN_BIND` was overridden). Make sure you run under podman and did not clear the image's env.

**Container exits with code 78** — bad API key file: not a regular file, wrong owner, mode looser than 0600, or length outside 32..256 chars. Recreate it with the `umask 077` recipe above.

**Vision + `/dev/shm`** — with vision on (default), each request's resized pixels are written to `/dev/shm`: ~11.1 MB per 2560×1440 image; podman's default 64 MB shm holds ~4 such images (larger requests spill to the container temp dir). Raise with `--shm-size=1g` in `start.sh` if you batch big images, or set `VISION=off` to drop the vision tower entirely (saves 3.63 GiB).

**SELinux `Permission denied` on `/models`** — confirm the `:z` suffix on the binds (start.sh sets it). If you relabeled the directory manually, `restorecon -R` it or just re-run `./start.sh`.

**Host OOM under load** — close other apps, lower `CTX` (e.g. `CTX=131072 ./start.sh`), reduce `STREAMS`, or set `VISION=off`.

**`hf: command not found`** — install `huggingface_hub` on the host (`pip install huggingface_hub[cli]` or `uv tool install huggingface-hub`); start.sh tries `hf` first, then the `huggingface_hub` Python API.

**Container exits immediately** — check logs:

```bash
podman logs mistral5-nano-strix
```

Common causes: missing GPU driver (`/dev/kfd` not present), `memlock` too low, or the model directory missing `params.json`.

## Model speed reference (AMD Strix Halo, Ryzen AI Max+ 395, 128 GB)

Published by the [Crucible README](https://github.com/jaedync/crucible-strix-halo#readme) for the nemochonk pack (v0.53.0):

| 16K prefill | 1 stream (greedy / vendor-sampled) | 8 streams aggregate (greedy / sampled) |
| ---: | ---: | ---: |
| 2,529 tok/s | 97.5 / 93.4 tok/s | 221.0 / 218.5 tok/s |

## Benchmark (this deployment)

Measured on this exact setup (Ryzen AI Max+ 395, Radeon 8060S gfx1151, 128 GB unified RAM, Crucible v0.57.0, `--ctx 262144 --streams 4` — benchmark is single-stream, C=1 — vision on, thinking off via `enable_thinking: false`, greedy `temperature: 0`) on 2026-12-24.

Method: a unique UUID salt at the start of every prompt so the prefix/conversation cache cannot answer any run; prefill = `usage.prompt_tokens` / wall time with `max_tokens: 1`; decode = (tokens − 1) / (last − first streamed token) with `max_tokens: 128`, counting both `delta.content` and `delta.reasoning_content` chunks — even with thinking off the server still emits ~20 template reasoning tokens per response and they are part of `completion_tokens`. Text is a slice of the Crucible repository markdown (real English prose, no repetition). Median of 3 runs per cell. The actual prompt tokens come from the server's usage accounting (the slice is a fixed character count, so each rep lands slightly off the target): 1,680 / 11,248 / 50,223 / 177,128 — the 128K row is a ~177K-token prefill, comfortably inside the `--ctx 262144` window.

| Context (target) | Prompt tokens (actual) | Prefill (tok/s) | Decode (tok/s) |
|---|---|---:|---:|
| 1K   | 1,680   | 1,942.2 | 97.1  |
| 8K   | 11,248  | 2,236.4 | 93.1  |
| 32K  | 50,223  | 2,177.1 | 113.8 |
| 128K | 177,128 | 1,989.2 | 85.1  |

These are served-engine numbers (thermal state and text-dependent acceptance vary a few percent between runs). They line up with the published v0.53.0 figures above — prefill within ~12–23 % of the 2,529 tok/s 16K reference, decode 85–114 tok/s against the 97.5 tok/s C=1 greedy reference — without changing the pack, engine, or settings.

Measured on the packed path at `--ctx 262144 --streams 4`; the deployment now defaults to `--ctx 1048576 --streams 4` (NemoChonk's native 1M window per slot, shared dynamic KV pool). A spot-check after the switch reproduced the 8K row (prefill 2,183, decode 90.2 tok/s), and a 350,317-token passkey retrieval at the new default prefilled at 1,803 tok/s and answered correctly — the 1M window is live, not just advertised. `EXACT=on` (original MXFP8+BF16 weights) is available but is a bit-exact verification mode: measured 88 tok/s prefill at 8K (~25× slower), not a serving configuration.

## Notes

- **1M context is native, not extrapolated.** NemoChonk is a noPE hybrid (GDP mixers + sparse MQA) with `max_position_embeddings: 1048576` — no YaRN, so `--state-dir` stays active at the full window and four concurrent 1M slots share one dynamic paged KV pool (~68 GiB admission on 128 GB).
- Nemochonk sidecars (abliterated mode, `full-k54` trunk, DFlash2 drafters) are out of scope for this recipe — see Crucible's [`docs/models/nemochonk.md`](https://github.com/jaedync/crucible-strix-halo/blob/main/docs/models/nemochonk.md) for the full option list.
- **Docker instead of Podman** — the same `Containerfile` works under Docker with `--device /dev/kfd --device /dev/dri --group-add video,render --ipc host --ulimit memlock=-1:-1`; the open-bind rule works there too (`/.dockerenv`).

## Licence

- Engine: [jaedync/crucible-strix-halo](https://github.com/jaedync/crucible-strix-halo) — Apache-2.0
- Model weights: [mistralai/NemoChonk-Nano-95B-A7B-Preview](https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview) — Mistral 5 Open-Weight License
- This recipe: authored and published by [piotreknow02](https://github.com/piotreknow02) — provided as-is, without warranty
