# syntax=docker/dockerfile:1
# check=skip=InvalidDefaultArgInFrom
#
# Hardened vLLM image with ONE Hugging Face model baked in. Build one image per
# model (docker-compose.vllm.yml does this, one service per model).
#   - Based on the official vllm/vllm-openai image, pinned by digest. vLLM is a
#     large Python/CUDA application and Triton compiles kernels at runtime with
#     the system C compiler, so this is not distroless. Instead the final stage
#     removes the shells, apt/dpkg and pip, and strips setuid/setgid bits.
#   - Runs as uid/gid 65532 (same as the Ollama image).
#   - Model weights are root-owned and read-only to the runtime user.
#   - Needs no network at runtime (HF_HUB_OFFLINE, no usage stats).
#
# Runtime isolation (read-only rootfs, dropped caps, network isolation, GPU)
# is enforced by docker-compose.vllm.yml + firewall/tunnel-egress.sh, not here.

ARG VLLM_VERSION
# sha256:... of the vllm/vllm-openai:${VLLM_VERSION} multi-arch index.
ARG VLLM_DIGEST

############################
# Stage 1: fetch the model #
############################
FROM vllm/vllm-openai:${VLLM_VERSION}@${VLLM_DIGEST} AS fetch

# Hugging Face repo id, e.g. Qwen/Qwen3.8-27B-FP8.
ARG MODEL
# Commit sha of that repo, so the weights are reproducible.
ARG MODEL_REVISION

# The token (for gated models) comes from a BuildKit secret and never lands in
# a layer. An empty or missing secret is fine for public models.
RUN --mount=type=secret,id=hf_token,required=false \
    set -eu; \
    if [ -z "${MODEL}" ] || [ -z "${MODEL_REVISION}" ]; then \
      echo "error: MODEL and MODEL_REVISION must both be set" >&2; exit 1; \
    fi; \
    if [ -s /run/secrets/hf_token ]; then HF_TOKEN="$(cat /run/secrets/hf_token)"; export HF_TOKEN; fi; \
    mkdir -p /models/model; \
    python3 -c 'import sys; from huggingface_hub import snapshot_download; \
snapshot_download(repo_id=sys.argv[1], revision=sys.argv[2], local_dir="/models/model")' \
      "${MODEL}" "${MODEL_REVISION}"; \
    rm -rf /models/model/.cache; \
    ls -la /models/model; \
    chown -R 0:0 /models; \
    chmod -R a=rX,u+w /models

#############################
# Stage 2: hardened runtime #
#############################
FROM vllm/vllm-openai:${VLLM_VERSION}@${VLLM_DIGEST} AS final

ARG MODEL
ARG MODEL_REVISION
LABEL org.opencontainers.image.title="hardened-vllm" \
      org.opencontainers.image.description="vLLM serving ${MODEL}, non-root, no shell" \
      vllm.model="${MODEL}" \
      vllm.model.revision="${MODEL_REVISION}"

# Model weights: root-owned, world-readable, not writable by the runtime user.
COPY --from=fetch --chown=0:0 /models /models

# One RUN, shells removed last (it needs /bin/sh until then).
#  - passwd/group entry for 65532: torch and getpass look the uid up.
#  - no package managers or pip: nothing to install software with at runtime.
#  - no setuid/setgid binaries.
#  - gcc and ldconfig stay: Triton runs them (without a shell) to build and
#    load its kernels. Ubuntu's /sbin/ldconfig is a /bin/sh wrapper around
#    ldconfig.real (it only exists for dpkg triggers, and dpkg is gone), so it
#    is pointed at the real binary; otherwise Triton's `ldconfig -p` fails with
#    "no such file or directory" once the shells are removed.
RUN set -eu; \
    if [ -x /sbin/ldconfig.real ]; then ln -sf ldconfig.real /sbin/ldconfig; fi; \
    grep -q ':65532:' /etc/group  || echo 'nonroot:x:65532:' >> /etc/group; \
    grep -q ':65532:' /etc/passwd || echo 'nonroot:x:65532:65532:nonroot:/cache:/usr/sbin/nologin' >> /etc/passwd; \
    rm -rf /vllm-workspace/examples /vllm-workspace/benchmarks; \
    rm -f /usr/bin/apt /usr/bin/apt-get /usr/bin/apt-cache /usr/bin/apt-config /usr/bin/apt-key /usr/bin/apt-mark \
          /usr/bin/dpkg /usr/bin/dpkg-* /usr/local/bin/pip /usr/local/bin/pip3* /usr/bin/pip /usr/bin/pip3* \
          /usr/local/bin/uv /usr/local/bin/uvx /usr/bin/uv /usr/bin/uvx; \
    find / -xdev -perm /6000 -type f -exec chmod a-s {} +; \
    rm -f /bin/sh /bin/bash /bin/dash /bin/rbash /usr/bin/sh /usr/bin/bash /usr/bin/dash /usr/bin/rbash

# Fail the build if ldconfig can't run without a shell (exec form, no shell).
RUN ["/sbin/ldconfig", "-p"]

ENV HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1 \
    HF_HUB_DISABLE_TELEMETRY=1 \
    VLLM_NO_USAGE_STATS=1 \
    DO_NOT_TRACK=1 \
    HOME=/cache \
    USER=nonroot \
    XDG_CACHE_HOME=/cache \
    VLLM_CACHE_ROOT=/cache/vllm \
    VLLM_CONFIG_ROOT=/cache/vllm-config \
    TRITON_CACHE_DIR=/cache/triton \
    TORCHINDUCTOR_CACHE_DIR=/cache/inductor \
    NUMBA_CACHE_DIR=/cache/numba \
    FLASHINFER_WORKSPACE_BASE=/cache \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,utility

USER 65532:65532
WORKDIR /tmp

EXPOSE 8000

# Exec form: no shell required. Loading a large model and capturing CUDA
# graphs can take many minutes, hence the long start period.
HEALTHCHECK --interval=30s --timeout=10s --start-period=900s --retries=3 \
    CMD ["python3", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=5)"]

# `vllm` is a Python console script: the kernel runs it via its shebang, no
# shell involved. --served-model-name and tuning flags come from compose.
# trust_remote_code is deliberately never enabled.
ENTRYPOINT ["vllm", "serve", "/models/model"]
CMD ["--host", "0.0.0.0", "--port", "8000"]
