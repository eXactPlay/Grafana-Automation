#!/usr/bin/env bash
# Sets up Prometheus + Loki + Promtail + Node Exporter on Debian (no Grafana).
# - Installs Docker Engine & Compose v2 from Docker's official repo
# - Brings up services via docker compose
# - Opens UFW ports if UFW is active
# - Prints detected server IP and endpoints for Prometheus/Loki

set -euo pipefail

# -------- Config (edit if you like) --------
STACK_DIR="/opt/observability"
PROM_PORT=9090
LOKI_PORT=3100
NODEEXP_PORT=9100
PROMTAIL_HTTP_PORT=9080
LOKI_IMAGE="grafana/loki:2.9.0"
PROMTAIL_IMAGE="grafana/promtail:2.9.0"
PROM_IMAGE="prom/prometheus:latest"
NODEEXP_IMAGE="prom/node-exporter:latest"
# ------------------------------------------

say()  { echo -e "\033[1;32m[+] $*\033[0m"; }
warn() { echo -e "\033[1;33m[!] $*\033[0m"; }
die()  { echo -e "\033[1;31m[✗] $*\033[0m"; exit 1; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "Please run as root (sudo)."
  fi
}

detect_ip() {
  local ip=""
  ip="$(curl -4s --max-time 3 ifconfig.co || true)"
  if [[ -z "$ip" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  if [[ -z "$ip" ]]; then ip="UNKNOWN"; fi
  echo "$ip"
}

install_docker_official() {
  say "Installing Docker Engine & Compose v2 from official repo…"
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg lsb-release

  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg

  local CODENAME ARCH
  if command -v lsb_release >/dev/null 2>&1; then
    CODENAME="$(lsb_release -cs)"
  else
    CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
  fi
  ARCH="$(dpkg --print-architecture)"

  echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian ${CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker

  say "Docker:   $(docker --version)"
  say "Compose:  $(docker compose version | head -n1)"
}

write_files() {
  say "Creating stack directory at ${STACK_DIR}…"
  mkdir -p "${STACK_DIR}"
  cd "${STACK_DIR}"

  say "Writing docker-compose.yml…"
  cat > docker-compose.yml <<YAML
version: "3.9"

services:
  prometheus:
    image: ${PROM_IMAGE}
    container_name: prometheus
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prom_data:/prometheus
    ports:
      - "${PROM_PORT}:9090"
    restart: unless-stopped

  node-exporter:
    image: ${NODEEXP_IMAGE}
    container_name: node-exporter
    command:
      - --path.procfs=/host/proc
      - --path.sysfs=/host/sys
      - --path.rootfs=/rootfs
      - --collector.filesystem.mount-points-exclude=^/(sys|proc|dev|host|etc)($|/)
    pid: host
    volumes:
      - /proc:/host/proc:ro
      - /sys:/host/sys:ro
      - /:/rootfs:ro
    ports:
      - "${NODEEXP_PORT}:9100"
    restart: unless-stopped

  loki:
    image: ${LOKI_IMAGE}
    container_name: loki
    command: -config.file=/etc/loki/local-config.yaml
    ports:
      - "${LOKI_PORT}:3100"
    volumes:
      - loki_data:/loki
    restart: unless-stopped

  promtail:
    image: ${PROMTAIL_IMAGE}
    container_name: promtail
    volumes:
      - /var/log:/var/log:ro
      - ./promtail-config.yml:/etc/promtail/config.yml:ro
    command: -config.file=/etc/promtail/config.yml
    ports:
      - "${PROMTAIL_HTTP_PORT}:9080"
    restart: unless-stopped

volumes:
  prom_data:
  loki_data:
YAML

  say "Writing prometheus.yml (scrapes itself + node-exporter)…"
  cat > prometheus.yml <<YAML
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["prometheus:9090"]

  - job_name: node
    static_configs:
      - targets: ["node-exporter:9100"]
YAML

  say "Writing promtail-config.yml (sends logs to local Loki)…"
  cat > promtail-config.yml <<YAML
server:
  http_listen_port: ${PROMTAIL_HTTP_PORT}
  grpc_listen_port: 0

positions:
  filename: /tmp/promtail-positions.yaml

clients:
  - url: http://loki:${LOKI_PORT}/loki/api/v1/push
    # NOTE: inside the compose network, the Loki service is reachable at http://loki:3100
    # The above uses published ${LOKI_PORT} on host; feel free to switch to:
    # url: http://loki:3100/loki/api/v1/push

scrape_configs:
  - job_name: varlogs
    static_configs:
      - targets: [localhost]
        labels:
          job: varlogs
          __path__: /var/log/*.log
YAML
}

maybe_open_firewall() {
  if command -v ufw >/dev/null 2>&1; then
    if ufw status | head -n1 | grep -qi "active"; then
      say "UFW active — opening ${PROM_PORT}, ${LOKI_PORT}, ${NODEEXP_PORT}, ${PROMTAIL_HTTP_PORT}…"
      ufw allow ${PROM_PORT}/tcp || true
      ufw allow ${LOKI_PORT}/tcp || true
      ufw allow ${NODEEXP_PORT}/tcp || true
      ufw allow ${PROMTAIL_HTTP_PORT}/tcp || true
    else
      warn "UFW not active; skipping firewall changes."
    fi
  else
    warn "UFW not installed; skipping firewall changes."
  fi
}

start_stack() {
  cd "${STACK_DIR}"
  say "Pulling images and starting services…"
  docker compose pull
  docker compose up -d
}

print_summary() {
  local IP; IP="$(detect_ip)"
  echo
  say "All set. Detected server IP: ${IP}"
  echo "Endpoints (add to your existing Grafana instance):"
  echo "  • Prometheus  => http://${IP}:${PROM_PORT}"
  echo "  • Loki        => http://${IP}:${LOKI_PORT}"
  echo
  echo "Other local endpoints:"
  echo "  • node-exporter => http://${IP}:${NODEEXP_PORT}"
  echo "  • promtail stat => http://${IP}:${PROMTAIL_HTTP_PORT}"
  echo
  echo "Quick checks:"
  echo "  • Prometheus ready:  curl -s http://localhost:${PROM_PORT}/-/ready"
  echo "  • Loki ready:        curl -s http://localhost:${LOKI_PORT}/ready"
  echo "  • Targets:           curl -s 'http://localhost:${PROM_PORT}/api/v1/targets' | jq '.data.activeTargets | length' || true"
}

main() {
  require_root
  install_docker_official
  write_files
  maybe_open_firewall
  start_stack
  print_summary
}

main "$@"
