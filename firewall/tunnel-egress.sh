#!/usr/bin/env bash
#
# Restrict the cloudflared container's egress to Cloudflare Tunnel endpoints.
#
# Applies to traffic entering the host from the br-tunnel bridge
# (docker-compose network "tunnel_egress", subnet 172.30.99.0/24):
#   - FORWARD (via DOCKER-USER): allow only TCP/UDP 7844 to Cloudflare tunnel
#     edge ranges and DNS to 1.1.1.1 / 1.0.0.1; drop everything else
#     (internet, LAN, RFC1918, other containers).
#   - INPUT: drop everything to the host itself (no host services reachable).
#   - IPv6: drop all.
#
# The ollama container is on an internal-only network and needs no rules.
#
# Safe to re-run: rules live in dedicated chains that are flushed each time.
# Run as root AFTER `docker compose up` has created br-tunnel (Docker creates
# DOCKER-USER on startup). Re-run after reboot / Docker restart; see the
# systemd unit at the bottom of this file.
#
# Usage: sudo ./firewall/tunnel-egress.sh [apply|remove]

set -euo pipefail

BRIDGE="br-tunnel"
FWD_CHAIN="TUNNEL-EGRESS"
IN_CHAIN="TUNNEL-HOST"

# Cloudflare Tunnel edge (region1.v2.argotunnel.com / region2.v2.argotunnel.com).
# Source: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/deploy-tunnels/tunnel-with-firewall/
CF_TUNNEL_V4=(198.41.192.0/24 198.41.200.0/24)
DNS_SERVERS=(1.1.1.1 1.0.0.1)

if [[ $EUID -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

ensure_chain() { # table-cmd chain
  "$1" -N "$2" 2>/dev/null || true
  "$1" -F "$2"
}

ensure_jump() { # table-cmd parent chain
  local cmd=$1 parent=$2 chain=$3
  "$cmd" -C "$parent" -i "$BRIDGE" -j "$chain" 2>/dev/null \
    || "$cmd" -I "$parent" 1 -i "$BRIDGE" -j "$chain"
}

remove_jump() { # table-cmd parent chain
  local cmd=$1 parent=$2 chain=$3
  while "$cmd" -D "$parent" -i "$BRIDGE" -j "$chain" 2>/dev/null; do :; done
  "$cmd" -F "$chain" 2>/dev/null || true
  "$cmd" -X "$chain" 2>/dev/null || true
}

apply() {
  if ! iptables -nL DOCKER-USER >/dev/null 2>&1; then
    echo "DOCKER-USER chain not found; is Docker running?" >&2
    exit 1
  fi
  if ! ip link show "$BRIDGE" >/dev/null 2>&1; then
    echo "warning: $BRIDGE does not exist yet; rules will apply once it is created" >&2
  fi

  # ---- FORWARD: what cloudflared may reach ----
  ensure_chain iptables "$FWD_CHAIN"
  iptables -A "$FWD_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  for net in "${CF_TUNNEL_V4[@]}"; do
    iptables -A "$FWD_CHAIN" -d "$net" -p tcp --dport 7844 -j RETURN
    iptables -A "$FWD_CHAIN" -d "$net" -p udp --dport 7844 -j RETURN
  done
  for dns in "${DNS_SERVERS[@]}"; do
    iptables -A "$FWD_CHAIN" -d "$dns" -p udp --dport 53 -j RETURN
    iptables -A "$FWD_CHAIN" -d "$dns" -p tcp --dport 53 -j RETURN
  done
  iptables -A "$FWD_CHAIN" -m limit --limit 6/min -j LOG --log-prefix "tunnel-egress-drop: "
  iptables -A "$FWD_CHAIN" -j DROP
  ensure_jump iptables DOCKER-USER "$FWD_CHAIN"

  # ---- INPUT: nothing on the host is reachable from the tunnel bridge ----
  ensure_chain iptables "$IN_CHAIN"
  iptables -A "$IN_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  iptables -A "$IN_CHAIN" -j DROP
  ensure_jump iptables INPUT "$IN_CHAIN"

  # ---- IPv6: drop everything from the bridge ----
  if command -v ip6tables >/dev/null 2>&1; then
    ensure_chain ip6tables "$FWD_CHAIN"
    ip6tables -A "$FWD_CHAIN" -j DROP
    ensure_jump ip6tables FORWARD "$FWD_CHAIN"
    ensure_chain ip6tables "$IN_CHAIN"
    ip6tables -A "$IN_CHAIN" -j DROP
    ensure_jump ip6tables INPUT "$IN_CHAIN"
  fi

  echo "tunnel egress rules applied for $BRIDGE"
}

remove() {
  remove_jump iptables DOCKER-USER "$FWD_CHAIN"
  remove_jump iptables INPUT "$IN_CHAIN"
  if command -v ip6tables >/dev/null 2>&1; then
    remove_jump ip6tables FORWARD "$FWD_CHAIN"
    remove_jump ip6tables INPUT "$IN_CHAIN"
  fi
  echo "tunnel egress rules removed"
}

case "${1:-apply}" in
  apply) apply ;;
  remove) remove ;;
  *) echo "usage: $0 [apply|remove]" >&2; exit 2 ;;
esac

# ---------------------------------------------------------------------------
# Persistence: /etc/systemd/system/tunnel-egress.service
#
# [Unit]
# Description=Restrict cloudflared container egress to Cloudflare
# After=docker.service
# Requires=docker.service
# PartOf=docker.service
#
# [Service]
# Type=oneshot
# RemainAfterExit=yes
# ExecStart=/path/to/localllm-provider/firewall/tunnel-egress.sh apply
# ExecStop=/path/to/localllm-provider/firewall/tunnel-egress.sh remove
#
# [Install]
# WantedBy=docker.service
#
# Then: sudo systemctl daemon-reload && sudo systemctl enable --now tunnel-egress
# ---------------------------------------------------------------------------
