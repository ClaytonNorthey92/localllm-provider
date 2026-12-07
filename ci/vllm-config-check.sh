#!/usr/bin/env bash
# Static checks for the vLLM stack (docker-compose.vllm.yml + vllm/Dockerfile).
#
# The vLLM image needs a GPU to start and is too large for hosted CI runners,
# so nothing is built or run here. Instead this renders the compose file with
# the values from .env.example and checks the hardening on every service, the
# keepalive routes, and that cloudflared and the networks are identical to
# docker-compose.yml. It also lints vllm/Dockerfile with `docker build --check`
# (no build).
#
# Run from the repo root. Requires docker + compose plugin and jq.
#   bash ci/vllm-config-check.sh
set -euo pipefail

ENV_FILE=.env.example
compose() { docker compose --env-file "$ENV_FILE" "$@"; }

# compose may want the tunnel token file to exist. Create an empty one only if
# there is none, and remove only what was created here.
created=()
cleanup() { local p; for p in "${created[@]}"; do rm -rf "$p"; done; }
trap cleanup EXIT
if [[ ! -e secrets ]]; then mkdir secrets; created+=(secrets); fi
if [[ ! -e secrets/tunnel_token ]]; then : >secrets/tunnel_token; created+=(secrets/tunnel_token); fi

echo "::group::Render compose files"
vllm_cfg="$(compose -f docker-compose.vllm.yml config --format json)"
ollama_cfg="$(compose -f docker-compose.yml config --format json)"
echo "$vllm_cfg" | jq -r '.services | keys[]'
echo "::endgroup::"

echo "::group::Check docker-compose.vllm.yml"
# Every line printed by this jq program is a violation.
violations="$(echo "$vllm_cfg" | jq -r --argjson ollama "$ollama_cfg" '
  def served_name: (.command // []) as $c
    | ($c | index("--served-model-name")) as $i
    | if $i == null then null else $c[$i + 1] end;
  def host_of: capture("^https?://(?<h>[^:/]+)").h? // null;
  def routes: (.environment.KEEPALIVE_ROUTES // "")
    | [splits("[\\s,]+") | select(length > 0) | split("=")
       | {name: .[0], host: ((.[1:] | join("=")) | host_of)}];

  . as $cfg
  | ($cfg.services | to_entries | map(select(.key | startswith("vllm-")))) as $vllm
  | ($cfg.services.keepalive // {}) as $ka

  # Hardening on every service.
  | ( $cfg.services | to_entries[] | .key as $n | .value as $s
      | ( if $s.user != "65532:65532" then "\($n): user is \($s.user // "unset"), want 65532:65532" else empty end ),
        ( if $s.read_only != true then "\($n): read_only is not true" else empty end ),
        ( if (($s.cap_drop // []) | index("ALL")) == null then "\($n): cap_drop does not include ALL" else empty end ),
        ( if (($s.security_opt // []) | any(startswith("no-new-privileges"))) | not
          then "\($n): no-new-privileges not set" else empty end ),
        ( if ($s.ports // []) | length > 0 then "\($n): publishes ports" else empty end ),
        ( if ($s.volumes // []) | length > 0 then "\($n): has volumes" else empty end ),
        ( if $s.privileged == true then "\($n): privileged" else empty end ),
        ( if $s.network_mode != null then "\($n): network_mode is set" else empty end ),
        ( if ($s.pid // "") == "host" or ($s.ipc // "") == "host" then "\($n): shares a host namespace" else empty end ),
        ( if ($s.logging.driver != "json-file"
              or $s.logging.options["max-size"] != "1m"
              or $s.logging.options["max-file"] != "1")
          then "\($n): logs not capped at 1 MB (want json-file, max-size=1m, max-file=1)" else empty end )
    ),

  # vLLM services.
    ( if ($vllm | length) == 0 then "no vllm-* services" else empty end ),
    ( $vllm[] | .key as $n | .value as $s
      | ( if ($s.networks | keys) != ["llm_internal"]
          then "\($n): must be on llm_internal only (got \($s.networks | keys | join(",")))" else empty end ),
        ( if $s.ipc != "private" then "\($n): ipc is not private" else empty end ),
        ( ["HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "VLLM_NO_USAGE_STATS", "DO_NOT_TRACK"][] as $k
          | if ($s.environment[$k] // "") != "1" then "\($n): \($k)=1 not set" else empty end ),
        ( if (($s.tmpfs // []) | any(startswith("/tmp:") and test("(^|,)noexec(,|$)"))) | not
          then "\($n): /tmp tmpfs is not noexec" else empty end ),
        ( ($s.tmpfs // [])[] | select((test("(^|,)nosuid(,|$)") and test("(^|,)nodev(,|$)")) | not)
          | "\($n): tmpfs \(.) is missing nosuid/nodev" ),
        ( if (($s.command // []) | any(test("trust-remote-code"))) then "\($n): --trust-remote-code is enabled" else empty end ),
        ( if ($s | served_name) == null or ($s | served_name) == ""
          then "\($n): no --served-model-name" else empty end ),
        ( ($s | served_name) as $m
          | if ($ka | routes | any(.name == $m and .host == $n)) | not
            then "\($n): KEEPALIVE_ROUTES has no \"\($m)=http://\($n):...\" entry" else empty end )
    ),

  # keepalive.
    ( if ($ka.networks | keys) != ["llm_internal"] then "keepalive: must be on llm_internal only" else empty end ),
    ( ($ka.environment.KEEPALIVE_UPSTREAM // "" | host_of) as $h
      | if ($vllm | any(.key == $h)) | not
        then "keepalive: KEEPALIVE_UPSTREAM does not point at a vllm-* service" else empty end ),
    ( $ka | routes | group_by(.name)[] | select(length > 1) | "keepalive: model \(.[0].name) routed twice" ),
    ( $ka | routes[] | . as $r
      | if ($vllm | any(.key == $r.host)) | not
        then "keepalive: route \($r.name) points at \($r.host // "an invalid URL"), not a vllm-* service" else empty end ),

  # Networks.
    ( if $cfg.networks.llm_internal.internal != true then "llm_internal is not internal" else empty end ),
    ( if $cfg.networks.llm_internal.driver_opts["com.docker.network.bridge.gateway_mode_ipv4"] != "isolated"
      then "llm_internal: gateway_mode_ipv4 is not isolated" else empty end ),

  # Same cloudflared and networks as the Ollama stack (names differ by project).
    ( if $cfg.services.cloudflared != $ollama.services.cloudflared
      then "cloudflared differs from docker-compose.yml" else empty end ),
    ( if ($cfg.networks | map_values(del(.name))) != ($ollama.networks | map_values(del(.name)))
      then "networks differ from docker-compose.yml" else empty end )
')"

if [[ -n "$violations" ]]; then
  while read -r v; do echo "::error::${v}"; done <<<"$violations"
  exit 1
fi
echo "ok: every service non-root, read-only, no caps, no-new-privileges, no ports/volumes, logs capped"
echo "ok: vLLM services internal-only, offline, routed by keepalive"
echo "ok: cloudflared and networks identical to docker-compose.yml"
echo "::endgroup::"

echo "::group::Lint vllm/Dockerfile"
vllm_version="$(sed -n 's/^VLLM_VERSION=//p' "$ENV_FILE" | tail -n1 | tr -d '\r')"
vllm_digest="$(sed -n 's/^VLLM_DIGEST=//p' "$ENV_FILE" | tail -n1 | tr -d '\r')"
docker build --check \
  --build-arg VLLM_VERSION="$vllm_version" \
  --build-arg VLLM_DIGEST="$vllm_digest" \
  vllm/
echo "::endgroup::"

echo "vLLM config check passed."
