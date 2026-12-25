# Mistral 5 Nano (NemoChonk Nano) via Crucible — thin recipe image over the
# official prebuilt Crucible runtime for AMD Strix Halo (gfx1151).
# The base (ghcr.io/jaedync/crucible-strix-halo) ships the crucible server +
# all gfx1151 plugins on ubuntu:24.04 with the ROCm 10.2 HIP runtime, and
# ENTRYPOINT ["crucible","serve"]. It holds no model — bind-mount /models (ro).
#
# The base sets CRUCIBLE_CONTAINER_OPEN_BIND=1 (0.0.0.0 without a key is legal
# inside a container), CRUCIBLE_PLE_HOST=1, CRUCIBLE_NO_UPDATE_CHECK=1.
# Bump the pin below to upgrade the engine; start.sh rebuilds when this pin
# differs from the one stamped in the cached image.
ARG CRUCIBLE_VERSION=v0.57.0
FROM ghcr.io/jaedync/crucible-strix-halo:${CRUCIBLE_VERSION}

# The base purges curl after the ROCm apt install; the healthcheck needs it.
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl \
    && rm -rf /var/lib/apt/lists/*

# Re-declare after FROM (ARG scope resets); stamped into image config so
# start.sh can detect a stale cached image, same pattern as KYOJIN_REVISION.
ARG CRUCIBLE_VERSION
ENV CRUCIBLE_VERSION=${CRUCIBLE_VERSION}

EXPOSE 8790
HEALTHCHECK --interval=30s --timeout=10s --start-period=30m --retries=3 \
  CMD curl -fsS http://127.0.0.1:8790/health || exit 1
# ENTRYPOINT inherited: /opt/crucible/bin/crucible serve <ckpt> <server flags>
