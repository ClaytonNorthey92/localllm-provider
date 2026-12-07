# syntax=docker/dockerfile:1
#
# Keep-alive (and, for vLLM, model-routing) proxy between cloudflared and the model server(s) (see main.go).
#   - Static Go binary, standard library only (no third-party modules).
#   - Unit tests are not run here; CI runs them (ci/keepalive-test.sh).
#   - Final image is distroless static: no shell, no libc, runs as 65532.

# Pinned by tag + digest in .env (GO_IMAGE, DISTROLESS_STATIC_IMAGE).
ARG GO_IMAGE
ARG DISTROLESS_STATIC_IMAGE

FROM ${GO_IMAGE} AS build
WORKDIR /src
ENV CGO_ENABLED=0 GOFLAGS=-trimpath GOTOOLCHAIN=local
COPY go.mod main.go ./
RUN go build -ldflags='-s -w' -o /out/keepalive .

FROM ${DISTROLESS_STATIC_IMAGE} AS final
LABEL org.opencontainers.image.title="localllm-keepalive" \
      org.opencontainers.image.description="Pads slow non-streaming Ollama/vLLM responses so Cloudflare doesn't time them out; routes vLLM requests by model"
COPY --from=build --chown=0:0 --chmod=0555 /out/keepalive /keepalive
USER 65532:65532
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD ["/keepalive", "healthcheck"]
ENTRYPOINT ["/keepalive"]
