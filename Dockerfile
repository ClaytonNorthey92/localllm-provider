# syntax=docker/dockerfile:1
#
# Hardened Ollama image with one or more models baked in.
#   - Final image is distroless: no shell, no package manager, no setuid binaries.
#   - Runs as uid/gid 65532 (distroless "nonroot").
#   - Model weights are root-owned and read-only to the runtime user.
#   - Needs no network at runtime (models are already present).
#
# Runtime isolation (read-only rootfs, dropped caps, network isolation, GPU)
# is enforced by docker-compose.yml + firewall/tunnel-egress.sh, not here.

ARG OLLAMA_VERSION
# sha256:... of the ollama/ollama:${OLLAMA_VERSION} multi-arch index.
ARG OLLAMA_DIGEST
ARG DISTROLESS_IMAGE=gcr.io/distroless/cc-debian12:nonroot

#############################
# Stage 1: fetch the models #
#############################
FROM ollama/ollama:${OLLAMA_VERSION}@${OLLAMA_DIGEST} AS fetch

# One or more Ollama model tags, separated by spaces and/or commas.
# All models land in one layer, so changing the list re-pulls all of them.
ARG MODELS=qwen3.8:27b
ENV OLLAMA_MODELS=/models \
    OLLAMA_HOST=127.0.0.1:11434

# Start a temporary server, wait for it, pull each model, then lock down perms.
RUN set -eu; \
    models="$(printf '%s' "${MODELS}" | tr ',' ' ')"; \
    if [ -z "$(printf '%s' "$models" | tr -d ' \t\n')" ]; then \
      echo "error: MODELS is empty; set at least one model tag" >&2; exit 1; \
    fi; \
    mkdir -p /models; \
    ollama serve >/tmp/serve.log 2>&1 & \
    pid=$!; \
    for i in $(seq 1 60); do ollama list >/dev/null 2>&1 && break; sleep 1; done; \
    for m in $models; do echo "pulling ${m}"; ollama pull "${m}"; done; \
    ollama list; \
    kill "$pid"; wait "$pid" || true; \
    chown -R 0:0 /models /usr/lib/ollama /usr/bin/ollama; \
    chmod -R a=rX,u+w /models /usr/lib/ollama; \
    chmod 0755 /usr/bin/ollama

##################################################################
# Optional stage: one-shot preloader (docker-compose `preload`)   #
##################################################################
# Loads every model into the server's VRAM at startup, so the first request
# doesn't wait on a tensor load (which can outlast the tunnel's idle timeout).
# Same pinned base as `fetch` but with no model weights; it only talks to
# ollama:11434 over the internal network. Not part of the final image.
FROM ollama/ollama:${OLLAMA_VERSION}@${OLLAMA_DIGEST} AS preload

ARG MODELS=qwen3.8:27b
ENV MODELS=${MODELS} \
    OLLAMA_HOST=ollama:11434 \
    HOME=/tmp

USER 65532:65532
WORKDIR /tmp

# An empty-prompt generate loads the model and returns without generating;
# the server's OLLAMA_KEEP_ALIVE=-1 then keeps it resident. Fails unless every
# model shows up in `ollama ps` afterwards.
COPY --chown=0:0 --chmod=0555 <<'EOF' /usr/local/bin/preload-models
#!/bin/sh
set -eu
models="$(printf '%s' "$MODELS" | tr ',' ' ')"
[ -n "$(printf '%s' "$models" | tr -d ' \t\n')" ] || { echo "error: MODELS is empty" >&2; exit 1; }
for m in $models; do
  echo "loading ${m}"
  start=$(date +%s)
  ollama run "$m" '' </dev/null
  echo "loaded ${m} in $(( $(date +%s) - start ))s"
done
loaded="$(ollama ps)"
printf '%s\n' "$loaded"
for m in $models; do
  case "${m##*/}" in *:*) want="$m" ;; *) want="${m}:latest" ;; esac
  printf '%s\n' "$loaded" | awk 'NR>1 {print $1}' | grep -qxF "$want" || {
    echo "error: ${want} is not loaded (check OLLAMA_MAX_LOADED_MODELS and VRAM)" >&2
    exit 1
  }
done
echo "all models loaded"
EOF

ENTRYPOINT ["/usr/local/bin/preload-models"]
CMD []

#############################
# Stage 2: hardened runtime #
#############################
FROM ${DISTROLESS_IMAGE} AS final

ARG MODELS=qwen3.8:27b
LABEL org.opencontainers.image.title="hardened-ollama" \
      org.opencontainers.image.description="Ollama serving ${MODELS}, non-root, distroless" \
      ollama.models="${MODELS}"

# Binary + runner libraries (CUDA libs live under /usr/lib/ollama).
COPY --from=fetch --chown=0:0 /usr/bin/ollama /usr/bin/ollama
COPY --from=fetch --chown=0:0 /usr/lib/ollama /usr/lib/ollama
# Model weights: root-owned, world-readable, not writable by the runtime user.
COPY --from=fetch --chown=0:0 /models /models

ENV OLLAMA_HOST=0.0.0.0:11434 \
    OLLAMA_MODELS=/models \
    OLLAMA_NOPRUNE=1 \
    OLLAMA_KEEP_ALIVE=-1 \
    OLLAMA_NO_CLOUD=1 \
    HOME=/tmp \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,utility

USER 65532:65532
WORKDIR /tmp

EXPOSE 11434

# Exec form: no shell required.
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD ["/usr/bin/ollama", "list"]

ENTRYPOINT ["/usr/bin/ollama"]
CMD ["serve"]
