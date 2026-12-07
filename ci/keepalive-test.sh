#!/usr/bin/env bash
# Unit tests for the keepalive proxy (keepalive/), run in the same pinned Go
# image that builds it (GO_IMAGE from .env.example, unless already set).
# No network: the module has no dependencies.
#
# Run from the repo root. Requires docker.
#   bash ci/keepalive-test.sh
set -euo pipefail

if [[ -z "${GO_IMAGE:-}" ]]; then
  GO_IMAGE="$(sed -n 's/^GO_IMAGE=//p' .env.example | tail -n1 | tr -d '\r')"
  [[ -n "$GO_IMAGE" ]] || { echo "::error::GO_IMAGE not set and not found in .env.example"; exit 1; }
fi
echo "Go image: ${GO_IMAGE}"

docker run --rm --network none \
  -v "$PWD/keepalive:/src:ro" -w /src \
  -e GOTOOLCHAIN=local -e GOFLAGS=-mod=readonly \
  "$GO_IMAGE" \
  sh -euc 'test -z "$(gofmt -l .)" || { echo "::error::gofmt needed:"; gofmt -l .; exit 1; }
           go vet ./...
           go test -race -count=1 -v ./...'
