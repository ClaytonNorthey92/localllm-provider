#!/usr/bin/env bash
# Smoke test for the hardened Ollama image.
#
# Builds the image with small models baked in (MODELS, space- or
# comma-separated), starts it with the hardened compose config (minus the GPU
# reservation), checks the hardening and network isolation, checks every model
# is listed by /api/tags, sends "hello" to each model through the keepalive
# proxy and fails unless each
# one replies.
# cloudflared is started with a fake token, off the egress network, only to
# check that it exposes no listeners to ollama.
#
# Run from the repo root. Requires docker + compose plugin, jq and python3.
#   bash ci/smoke-test.sh
# Image versions and digests come from .env.example (the single place to bump
# them); any of them already set in the environment wins.
set -euo pipefail

for key in OLLAMA_VERSION OLLAMA_DIGEST CLOUDFLARED_VERSION CLOUDFLARED_DIGEST GO_IMAGE DISTROLESS_STATIC_IMAGE; do
  if [[ -z "${!key:-}" ]]; then
    val="$(sed -n "s/^${key}=//p" .env.example | tail -n1 | tr -d '\r')"
    [[ -n "$val" ]] || { echo "::error::${key} not set and not found in .env.example"; exit 1; }
    printf -v "$key" '%s' "$val"
  fi
  export "${key?}"
done
echo "ollama/ollama:${OLLAMA_VERSION}@${OLLAMA_DIGEST}"
echo "cloudflare/cloudflared:${CLOUDFLARED_VERSION}@${CLOUDFLARED_DIGEST}"
export MODELS="${MODELS:-${MODEL:-smollm2:135m smollm2:360m}}"
read -r -a models <<<"${MODELS//,/ }"
(( ${#models[@]} > 0 )) || { echo "::error::MODELS is empty"; exit 1; }
export OLLAMA_MEM_LIMIT="${OLLAMA_MEM_LIMIT:-4g}"
# Pad almost immediately in CI so the inference requests exercise padding.
export KEEPALIVE_INTERVAL="${KEEPALIVE_INTERVAL:-100ms}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.23.0}"
BUSYBOX_IMAGE="${BUSYBOX_IMAGE:-busybox:1.37.0}"
NETWORK="localllm_llm_internal"

# Fake, randomly generated tunnel token in the right format (base64 JSON with
# account tag, tunnel id and secret). It is not a credential for anything.
CI_TUNNEL_TOKEN_FILE="$(mktemp)"
export CI_TUNNEL_TOKEN_FILE
printf '{"a":"%s","t":"%s","s":"%s"}' \
  "$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" \
  "$(cat /proc/sys/kernel/random/uuid)" \
  "$(head -c 32 /dev/urandom | base64 -w0)" | base64 -w0 >"$CI_TUNNEL_TOKEN_FILE"
chmod 0444 "$CI_TUNNEL_TOKEN_FILE"   # readable by the container's uid 65532

compose() { docker compose -f docker-compose.yml -f ci/compose.ci.yml --profile tunnel "$@"; }

cleanup() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    echo "::group::container logs (failure)"
    compose logs --no-color || true
    echo "::endgroup::"
  fi
  [[ -n "${listener_pid:-}" ]] && kill "$listener_pid" 2>/dev/null || true
  compose down --volumes --rmi local || true
  rm -f "$CI_TUNNEL_TOKEN_FILE"
  exit "$rc"
}
trap cleanup EXIT

# Fail unless a TCP/HTTP request to $1 fails within 5s, run from network $2.
expect_unreachable() {
  local url=$1 net=$2
  if docker run --rm --network "$net" "$CURL_IMAGE" -s -o /dev/null -m 5 "$url"; then
    echo "::error::${url} is reachable from ${net}"; exit 1
  fi
  echo "ok: ${url} unreachable from ${net}"
}

# Fail unless container $1 ($2 = name for messages) logs to json-file capped at 1 MB.
expect_log_cap() {
  local cid=$1 name=$2 cfg
  cfg="$(docker inspect -f '{{json .HostConfig.LogConfig}}' "$cid")"
  echo "${name} log config: ${cfg}"
  if ! echo "$cfg" | jq -e '.Type == "json-file" and .Config["max-size"] == "1m" and .Config["max-file"] == "1"' >/dev/null; then
    echo "::error::${name} logs are not capped at 1 MB (want json-file, max-size=1m, max-file=1)"; exit 1
  fi
  echo "ok: ${name} logs capped at 1 MB"
}

server_major="$(docker version -f '{{.Server.Version}}' | cut -d. -f1)"
if (( server_major < 28 )); then
  echo "::error::Docker Engine >= 28 required for gateway_mode_ipv4=isolated (have $(docker version -f '{{.Server.Version}}'))"
  exit 1
fi

echo "::group::Build image (OLLAMA_VERSION=${OLLAMA_VERSION}, MODELS=${models[*]})"
compose build --pull ollama keepalive
echo "::endgroup::"

echo "::group::Start ollama"
compose up -d --wait --wait-timeout 300 ollama keepalive
compose ps ollama keepalive
echo "::endgroup::"

echo "::group::Check hardening"
cid="$(compose ps -q ollama)"
user="$(docker inspect -f '{{.Config.User}}' "$cid")"
ro="$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$cid")"
caps="$(docker inspect -f '{{.HostConfig.CapDrop}}' "$cid")"
secopt="$(docker inspect -f '{{.HostConfig.SecurityOpt}}' "$cid")"
ports="$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$cid")"
echo "user=${user} read_only=${ro} cap_drop=${caps} security_opt=${secopt} ports=${ports}"
[[ "$user" == "65532:65532" ]] || { echo "::error::container not running as 65532:65532"; exit 1; }
[[ "$ro" == "true" ]]          || { echo "::error::root filesystem is not read-only"; exit 1; }
[[ "$caps" == *ALL* ]]         || { echo "::error::capabilities not dropped"; exit 1; }
[[ "$secopt" == *no-new-privileges* ]] || { echo "::error::no-new-privileges not set"; exit 1; }
if docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{$p}} {{end}}{{end}}' "$cid" | grep -q .; then
  echo "::error::ollama publishes ports on the host"; exit 1
fi
if ! docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" | grep -qx 'OLLAMA_NO_CLOUD=1'; then
  echo "::error::OLLAMA_NO_CLOUD=1 not set (cloud features enabled)"; exit 1
fi
echo "ok: OLLAMA_NO_CLOUD=1"
expect_log_cap "$cid" ollama
echo "::endgroup::"

echo "::group::Check keepalive proxy hardening"
ka_cid="$(compose ps -q keepalive)"
ka_user="$(docker inspect -f '{{.Config.User}}' "$ka_cid")"
ka_ro="$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$ka_cid")"
ka_caps="$(docker inspect -f '{{.HostConfig.CapDrop}}' "$ka_cid")"
ka_secopt="$(docker inspect -f '{{.HostConfig.SecurityOpt}}' "$ka_cid")"
ka_nets="$(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$ka_cid")"
echo "user=${ka_user} read_only=${ka_ro} cap_drop=${ka_caps} security_opt=${ka_secopt} networks=${ka_nets}"
[[ "$ka_user" == "65532:65532" ]] || { echo "::error::keepalive not running as 65532:65532"; exit 1; }
[[ "$ka_ro" == "true" ]]          || { echo "::error::keepalive root filesystem is not read-only"; exit 1; }
[[ "$ka_caps" == *ALL* ]]         || { echo "::error::keepalive capabilities not dropped"; exit 1; }
[[ "$ka_secopt" == *no-new-privileges* ]] || { echo "::error::keepalive no-new-privileges not set"; exit 1; }
[[ "$ka_nets" == "${NETWORK} " ]] || { echo "::error::keepalive must be on ${NETWORK} only (got: ${ka_nets})"; exit 1; }
if docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{$p}} {{end}}{{end}}' "$ka_cid" | grep -q .; then
  echo "::error::keepalive publishes ports on the host"; exit 1
fi
expect_log_cap "$ka_cid" keepalive
echo "::endgroup::"

echo "::group::Check network isolation"
ollama_ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"${NETWORK}\").IPAddress}}" "$cid")"
echo "ollama IP on ${NETWORK}: ${ollama_ip}"

# 1. The isolated bridge must have no host address.
if ip -4 -o addr show dev br-llm-int | grep -q inet; then
  ip -4 addr show dev br-llm-int
  echo "::error::br-llm-int has a host IPv4 address (gateway_mode_ipv4=isolated not applied)"
  exit 1
fi
echo "ok: br-llm-int has no host IPv4 address"

# 2. The host cannot reach ollama.
if curl -s -o /dev/null -m 5 "http://${ollama_ip}:11434/"; then
  echo "::error::host can reach ollama at ${ollama_ip}:11434"; exit 1
fi
echo "ok: host cannot reach ollama at ${ollama_ip}:11434"

# 3. Ollama cannot reach the host. Start a listener on every host address and
#    prove it is reachable from an ordinary container (so a failure below
#    means isolation, not a missing listener), then try from ollama's own
#    network namespace.
listen_port=18080
python3 -m http.server "$listen_port" --bind 0.0.0.0 --directory "$(mktemp -d)" >/dev/null 2>&1 &
listener_pid=$!
sleep 1
bridge_gw="$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')"
if ! docker run --rm --network bridge "$CURL_IMAGE" -s -o /dev/null -m 5 "http://${bridge_gw}:${listen_port}/"; then
  echo "::error::control failed: host listener not reachable from the default bridge"; exit 1
fi
echo "ok: control: host listener reachable from the default bridge at ${bridge_gw}"
read -r -a host_ips <<<"$(hostname -I)"
for ip in "${host_ips[@]}"; do
  [[ "$ip" == *:* ]] && continue   # IPv4 only; the network has no IPv6
  expect_unreachable "http://${ip}:${listen_port}/" "container:${cid}"
done

# 4. Ollama cannot reach the internet by IP.
expect_unreachable "https://1.1.1.1/" "container:${cid}"

# 5. No DNS leak: Docker's embedded resolver must not forward external names
#    for an internal-only container. curl exit 6 = "could not resolve host";
#    any other failure means the name resolved (the query left the host).
set +e
docker run --rm --network "container:${cid}" "$CURL_IMAGE" -s -o /dev/null -m 10 http://ollama.com/
dns_rc=$?
set -e
if [[ $dns_rc -ne 6 ]]; then
  echo "::error::external DNS name resolved from ollama (curl exit ${dns_rc}, expected 6)"; exit 1
fi
echo "ok: external DNS names do not resolve from ollama"
echo "::endgroup::"

echo "::group::Check cloudflared exposes nothing to ollama"
# Same command line as production, fake token, no egress network.
compose up -d --no-deps cloudflared
cf_cid="$(compose ps -q cloudflared)"
expect_log_cap "$cf_cid" cloudflared
# Control: wait until cloudflared's metrics server answers on its own loopback,
# so the checks below run against a live process with its listeners open.
metrics_up=0
for _ in $(seq 1 60); do
  if docker run --rm --network "container:${cf_cid}" "$CURL_IMAGE" -sf -o /dev/null -m 3 http://127.0.0.1:2000/metrics 2>/dev/null; then
    metrics_up=1; break
  fi
  sleep 1
done
if (( ! metrics_up )); then
  echo "::error::control failed: cloudflared metrics never came up on 127.0.0.1:2000"
  compose logs --no-color cloudflared
  exit 1
fi
echo "ok: control: cloudflared metrics answering on its loopback"

# Every TCP listener in cloudflared's network namespace must be loopback-only.
# /proc/net/tcp{,6}: field 2 is local addr:port (hex), field 4 state (0A = LISTEN).
listeners="$(docker run --rm --network "container:${cf_cid}" "$BUSYBOX_IMAGE" \
  sh -c 'cat /proc/net/tcp; cat /proc/net/tcp6 2>/dev/null; true' | awk '$4 == "0A" { print $2 }')"
# Readable form of a /proc/net/tcp IPv4 entry (little-endian hex), else as-is.
fmt_listener() {
  local a=${1%%:*} p=$((16#${1##*:}))
  if [[ ${#a} -eq 8 ]]; then
    echo "$((16#${a:6:2})).$((16#${a:4:2})).$((16#${a:2:2})).$((16#${a:0:2})):${p}"
  else
    echo "[${a}]:${p}"
  fi
}
echo "TCP listeners in cloudflared's network namespace:"
while read -r l; do [[ -n "$l" ]] && echo "  $(fmt_listener "$l")"; done <<<"$listeners"
# Allowed: 127.0.0.0/8 (first octet 7F is the last hex byte; this includes
# Docker's embedded DNS on 127.0.0.11), ::1, and IPv4-mapped ::ffff:127.x.
bad="$(echo "$listeners" | grep -v -E \
  -e '^[0-9A-F]{6}7F:' \
  -e '^00000000000000000000000001000000:' \
  -e '^0000000000000000FFFF0000[0-9A-F]{6}7F:' | grep . || true)"
if [[ -n "$bad" ]]; then
  while read -r l; do
    [[ -n "$l" ]] && echo "::error::cloudflared listens on a non-loopback address: $(fmt_listener "$l")"
  done <<<"$bad"
  exit 1
fi
echo "ok: cloudflared listens only on loopback"

# And from ollama's network namespace, cloudflared's ports are closed.
while read -r l; do
  [[ -z "$l" ]] && continue
  port=$((16#${l##*:}))
  expect_unreachable "http://cloudflared:${port}/" "container:${cid}"
done <<<"$listeners"
expect_unreachable "http://cloudflared:2000/metrics" "container:${cid}"

compose stop cloudflared
echo "::endgroup::"

# Ollama publishes no ports; reach it from a throwaway container on its
# internal network, the same way cloudflared does in production.
ollama_api() { docker run --rm --network "$NETWORK" "$CURL_IMAGE" -sS --fail-with-body "$@"; }

echo "::group::Check all models are baked in"
tags="$(ollama_api --max-time 30 http://ollama:11434/api/tags)"
echo "$tags" | jq -r '.models[].name'
for m in "${models[@]}"; do
  # Ollama lists an untagged name as name:latest.
  want="$m"; [[ "${m##*/}" == *:* ]] || want="${m}:latest"
  if ! echo "$tags" | jq -e --arg n "$want" 'any(.models[]; .name == $n)' >/dev/null; then
    echo "::error::model ${m} is not in /api/tags"; exit 1
  fi
  echo "ok: ${m} present"
done
echo "::endgroup::"

echo "::group::Check keepalive proxy passes requests through"
ka_tags="$(ollama_api --max-time 30 http://keepalive:8080/api/tags)"
if [[ "$(echo "$ka_tags" | jq -S .)" != "$(echo "$tags" | jq -S .)" ]]; then
  echo "::error::/api/tags through keepalive differs from ollama's"; exit 1
fi
echo "ok: /api/tags through keepalive matches ollama"
echo "::endgroup::"

# Inference goes through keepalive, the way production traffic does. CI sets
# KEEPALIVE_INTERVAL very short, so slow CPU replies are usually padded; the
# padding logic itself is covered by the Go unit tests (ci/keepalive-test.sh).
for m in "${models[@]}"; do
  echo "::group::Inference: \"hello\" to ${m} (via keepalive)"
  payload="$(jq -nc --arg m "$m" \
    '{model: $m, prompt: "hello", stream: false, options: {num_predict: 32}}')"
  resp="$(ollama_api --max-time 300 \
    -H 'Content-Type: application/json' \
    -d "$payload" http://keepalive:8080/api/generate)"
  pad="${resp%%[! ]*}"
  echo "leading keep-alive spaces: ${#pad}"
  echo "$resp" | jq .
  echo "::endgroup::"

  if ! echo "$resp" | jq -e '.done == true and ((.response // "") | gsub("\\s"; "") | length > 0)' >/dev/null; then
    echo "::error::no response from model ${m}"
    exit 1
  fi
  echo "${m} replied: $(echo "$resp" | jq -r .response)"
done
echo "Smoke test passed."
