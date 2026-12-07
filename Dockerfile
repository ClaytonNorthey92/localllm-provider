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
