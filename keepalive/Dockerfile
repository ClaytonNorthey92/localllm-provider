# syntax=docker/dockerfile:1
#
# Keep-alive proxy between cloudflared and Ollama (see main.go).
#   - Static Go binary, standard library only (no third-party modules).
#   - Unit tests run during the build; a failing test fails the image build.
#   - Final image is distroless static: no shell, no libc, runs as 65532.

# Pinned by tag + digest in .env (GO_IMAGE, DISTROLESS_STATIC_IMAGE).
ARG GO_IMAGE
ARG DISTROLESS_STATIC_IMAGE

FROM ${GO_IMAGE} AS build
WORKDIR /src
ENV CGO_ENABLED=0 GOFLAGS=-trimpath GOTOOLCHAIN=local
COPY go.mod ./
COPY *.go ./
RUN go vet ./... \
 && go test -count=1 ./... \
 && go build -ldflags='-s -w' -o /out/keepalive .

FROM ${DISTROLESS_STATIC_IMAGE} AS final
LABEL org.opencontainers.image.title="localllm-keepalive" \
      org.opencontainers.image.description="Pads slow non-streaming Ollama responses so Cloudflare doesn't time them out"
COPY --from=build --chown=0:0 --chmod=0555 /out/keepalive /keepalive
USER 65532:65532
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD ["/keepalive", "healthcheck"]
ENTRYPOINT ["/keepalive"]
