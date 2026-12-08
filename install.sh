#!/usr/bin/env bash
# Tayyem Deploy installer for Linux (Debian, Ubuntu, Raspberry Pi OS; amd64 and arm64).
#
#   curl -fsSL https://apps.tayyem.dev/deploy/install.sh | sudo bash
#
# Installs Docker if needed, starts the panel and the router, and prints the address and the
# one-time setup code. Run it again to update; your apps and settings are kept.
#
# Options (environment variables):
#   TDP_IMAGE=...        panel image to run (default: the published one)
#   TDP_SKIP_PULL=1      use an image that's already loaded on this machine
#   TDP_PANEL_PORT=7070  port for opening the panel before its domain works
#   TDP_MODE=...         how visitors arrive (normally detected):
#                          public  the router takes ports 80 and 443 (a public or static IP)
#                          nginx   Nginx already runs here: Tayyem Deploy adds its own Nginx sites
#                          tunnel  through a Cloudflare tunnel, no ports opened
#   TDP_ROUTER_PORT=8480 in nginx mode, the local port Nginx forwards to
set -euo pipefail

TDP_IMAGE="${TDP_IMAGE:-ghcr.io/tayyemibraheem/tayyem-deploy:latest}"
APP_DIR=/opt/tayyem-deploy
DATA_DIR=/var/lib/tayyem-deploy
# A re-run keeps the choices of the first install unless they're given again.
SAVED_MODE=""; SAVED_ROUTER_PORT=""; SAVED_PANEL_PORT=""
if [ -f "$APP_DIR/install.env" ]; then
  SAVED_MODE="$(sed -n 's/^TDP_MODE=//p' "$APP_DIR/install.env")"
  SAVED_ROUTER_PORT="$(sed -n 's/^TDP_ROUTER_PORT=//p' "$APP_DIR/install.env")"
  SAVED_PANEL_PORT="$(sed -n 's/^TDP_PANEL_PORT=//p' "$APP_DIR/install.env")"
fi
TDP_MODE="${TDP_MODE:-$SAVED_MODE}"
TDP_PANEL_PORT="${TDP_PANEL_PORT:-${SAVED_PANEL_PORT:-7070}}"
TDP_ROUTER_PORT="${TDP_ROUTER_PORT:-${SAVED_ROUTER_PORT:-8480}}"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
fail() { printf '\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "Run this as root, for example: curl -fsSL <url> | sudo bash"
[ "$(uname -s)" = "Linux" ] || fail "This installer is for Linux. Windows support is coming later."
case "$(uname -m)" in
  x86_64|aarch64|arm64) ;;
  *) fail "This processor ($(uname -m)) isn't supported. Tayyem Deploy needs a 64-bit system (amd64 or arm64)." ;;
esac

bold "Tayyem Deploy installer"

# ---- Docker ---------------------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  info "Installing Docker (this takes a few minutes)…"
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
  sh /tmp/get-docker.sh >/tmp/tayyem-deploy-docker.log 2>&1 || fail "Docker install failed, see /tmp/tayyem-deploy-docker.log"
  rm -f /tmp/get-docker.sh
fi
systemctl enable --now docker >/dev/null 2>&1 || true
docker compose version >/dev/null 2>&1 || fail "Docker Compose is missing. Install the docker-compose-plugin package and run this again."
info "Docker $(docker version --format '{{.Server.Version}}') is ready."

# ---- Memory limits (Raspberry Pi OS turns them off by default) ---------------------------------------
NEEDS_REBOOT=0
if [ -f /sys/fs/cgroup/cgroup.controllers ] && ! grep -qw memory /sys/fs/cgroup/cgroup.controllers; then
  CMDLINE=""
  for f in /boot/firmware/cmdline.txt /boot/cmdline.txt; do [ -f "$f" ] && CMDLINE="$f" && break; done
  if [ -n "$CMDLINE" ]; then
    if ! grep -q "cgroup_enable=memory" "$CMDLINE"; then
      cp "$CMDLINE" "$CMDLINE.bak-tayyem-deploy"
      sed -i '1 s/$/ cgroup_enable=memory cgroup_memory=1/' "$CMDLINE"
    fi
    NEEDS_REBOOT=1
  else
    info "Warning: this system doesn't support memory limits, so one app could use all the memory."
  fi
fi

# ---- How this machine is reached ---------------------------------------------------------------------
HOST_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
# Ask over IPv4 on purpose: on servers that also have IPv6 the answer would otherwise be the IPv6
# address, which never matches HOST_IP.
PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true)"
HAS_PUBLIC_IP=0
[ -n "$HOST_IP" ] && [ "$HOST_IP" = "$PUBLIC_IP" ] && HAS_PUBLIC_IP=1

# Which program listens on a TCP port ("" if none).
port_owner() { ss -ltnpH "( sport = :$1 )" 2>/dev/null | grep -o 'users:(("[^"]*' | head -1 | cut -d'"' -f2; }
router_owns_ports() { docker ps --format '{{.Names}}' 2>/dev/null | grep -qx tdp-router && [ "$(cat "$APP_DIR/mode" 2>/dev/null || echo)" = public ]; }

if [ -z "$TDP_MODE" ] || [ "$TDP_MODE" = auto ]; then
  if [ "$HAS_PUBLIC_IP" = 1 ]; then
    owner80="$(port_owner 80)"; owner443="$(port_owner 443)"
    if [ "$owner80" = nginx ] || [ "$owner443" = nginx ]; then
      TDP_MODE=nginx
    elif { [ -n "$owner80" ] || [ -n "$owner443" ]; } && ! router_owns_ports; then
      fail "Ports 80/443 are used by ${owner80:-$owner443}. Stop it, or install with TDP_MODE=tunnel."
    else
      TDP_MODE=public
    fi
  else
    TDP_MODE=tunnel
  fi
fi

case "$TDP_MODE" in
  public)
    if ! router_owns_ports; then
      for port in 80 443; do
        owner="$(port_owner $port)"
        [ -z "$owner" ] || fail "Port $port is already used by $owner. Tayyem Deploy's router needs ports 80 and 443 (or use TDP_MODE=nginx if it's Nginx)."
      done
    fi ;;
  nginx)
    command -v nginx >/dev/null 2>&1 || fail "TDP_MODE=nginx needs Nginx installed and running on this server."
    systemctl is-active --quiet nginx || fail "Nginx isn't running. Start it first: sudo systemctl start nginx"
    command -v python3 >/dev/null 2>&1 || fail "Nginx mode needs python3."
    if ss -ltnH "( sport = :$TDP_ROUTER_PORT )" 2>/dev/null | grep -q . && ! docker ps --format '{{.Names}}' | grep -qx tdp-router; then
      fail "Port $TDP_ROUTER_PORT is in use. Pick a free one with TDP_ROUTER_PORT=..."
    fi ;;
  tunnel) ;;
  *) fail "TDP_MODE must be public, nginx or tunnel." ;;
esac

# The setup port is only opened to the network on machines with a private address (a home or office
# network). Everywhere else it stays on this machine; reach it through an SSH tunnel.
is_private_ip() {
  case "$1" in
    10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
    *) return 1 ;;
  esac
}
if [ "$HAS_PUBLIC_IP" = 0 ] && is_private_ip "$HOST_IP"; then PANEL_BIND="0.0.0.0"; else PANEL_BIND="127.0.0.1"; fi
ss -ltnH "( sport = :$TDP_PANEL_PORT )" 2>/dev/null | grep -q . && ! docker ps --format '{{.Names}}' | grep -qx tdp-panel \
  && fail "Port $TDP_PANEL_PORT is in use. Pick another with TDP_PANEL_PORT=..."
case "$TDP_MODE" in
  public) info "Visitors will arrive directly, on ports 80 and 443." ;;
  nginx)  info "Visitors will arrive through this server's Nginx (it forwards to 127.0.0.1:$TDP_ROUTER_PORT)." ;;
  tunnel) info "Visitors will arrive through a Cloudflare tunnel." ;;
esac

# ---- Files ---------------------------------------------------------------------------------------------
install -d -m 0755 "$APP_DIR"
install -d -m 0700 "$DATA_DIR" "$DATA_DIR/panel" "$DATA_DIR/router-data" "$DATA_DIR/router-config"
install -d -m 0755 "$DATA_DIR/panel/nginx"
printf 'TDP_MODE=%s\nTDP_ROUTER_PORT=%s\nTDP_PANEL_PORT=%s\n' "$TDP_MODE" "$TDP_ROUTER_PORT" "$TDP_PANEL_PORT" >"$APP_DIR/install.env"
echo "$TDP_MODE" >"$APP_DIR/mode"

cat >"$APP_DIR/router-initial.json" <<'JSON'
{
  "admin": { "listen": "unix//run/tdp/caddy-admin.sock" },
  "apps": { "http": { "servers": { "main": {
    "listen": [":80"],
    "automatic_https": { "disable": true },
    "routes": [{ "handle": [{ "handler": "static_response", "status_code": 503, "body": "Tayyem Deploy is starting." }] }]
  } } } }
}
JSON

case "$TDP_MODE" in
  public) ROUTER_PORTS='    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"' ;;
  nginx) ROUTER_PORTS="    ports:
      - \"127.0.0.1:$TDP_ROUTER_PORT:80\"" ;;
  *) ROUTER_PORTS="" ;;
esac

cat >"$APP_DIR/compose.yml" <<YAML
# Written by the Tayyem Deploy installer. Run the installer again instead of editing this file.
name: tayyem-deploy

services:
  router:
    image: caddy:2-alpine
    container_name: tdp-router
    restart: unless-stopped
    command: ["caddy", "run", "--resume", "--config", "/etc/tdp/router-initial.json"]
$ROUTER_PORTS
    volumes:
      - ./router-initial.json:/etc/tdp/router-initial.json:ro
      - $DATA_DIR/router-data:/data
      - $DATA_DIR/router-config:/config
      - admin-socket:/run/tdp
    networks: [apps, panel, edge]
    mem_limit: 256m
    cpus: 1.0
    logging: { driver: json-file, options: { max-size: "10m", max-file: "3" } }

  panel:
    image: $TDP_IMAGE
    container_name: tdp-panel
    restart: unless-stopped
    depends_on: [router]
    environment:
      TDP_HOST_IP: "$HOST_IP"
      TDP_ROUTER_MODE: "$TDP_MODE"
    ports:
      - "$PANEL_BIND:$TDP_PANEL_PORT:3000"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - $DATA_DIR/panel:/data
      - admin-socket:/run/tdp
    networks: [panel]
    mem_limit: 768m
    cpus: 1.0
    logging: { driver: json-file, options: { max-size: "10m", max-file: "3" } }

networks:
  apps: { name: tdp-net-apps }
  panel: { name: tdp-net-panel }
  edge: { name: tdp-net-edge }

volumes:
  admin-socket: {}
YAML

# ---- Nginx mode: the host side --------------------------------------------------------------------------
setup_nginx() {
  if ! command -v certbot >/dev/null 2>&1; then
    info "Installing certbot…"
    if command -v apt-get >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot >/dev/null || fail "Installing certbot failed."
    else
      fail "Install certbot first, then run this again."
    fi
  fi
  install -d -m 0755 /usr/local/lib/tayyem-deploy /etc/nginx/tayyem-deploy /var/www/tayyem-deploy-acme
  # The helper ships inside the panel image, so updates bring a matching helper.
  docker run --rm --entrypoint cat "$TDP_IMAGE" /app/host/nginx-sync.py >/usr/local/lib/tayyem-deploy/nginx-sync.new \
    || fail "Couldn't copy the Nginx helper out of $TDP_IMAGE."
  install -m 0755 /usr/local/lib/tayyem-deploy/nginx-sync.new /usr/local/lib/tayyem-deploy/nginx-sync
  rm -f /usr/local/lib/tayyem-deploy/nginx-sync.new

  # Our sites live in their own folder, included from one file; nothing else in Nginx is changed.
  cat >/etc/nginx/conf.d/tayyem-deploy.conf <<'NGINX'
# Tayyem Deploy: one site per deployed app, written by /usr/local/lib/tayyem-deploy/nginx-sync.
# Removed by "tdp uninstall".
map $http_upgrade $tdp_connection_upgrade {
    default upgrade;
    ''      close;
}
include /etc/nginx/tayyem-deploy/*.conf;
NGINX
  if ! nginx -t >/dev/null 2>&1; then
    rm -f /etc/nginx/conf.d/tayyem-deploy.conf
    fail "Nginx's configuration test failed after adding Tayyem Deploy's include, so it was removed again. Run: sudo nginx -t"
  fi
  systemctl reload nginx

  cat >/etc/systemd/system/tdp-nginx-sync.service <<UNIT
[Unit]
Description=Tayyem Deploy: apply Nginx sites and certificates
After=nginx.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /usr/local/lib/tayyem-deploy/nginx-sync
UNIT
  cat >/etc/systemd/system/tdp-nginx-sync.path <<UNIT
[Unit]
Description=Tayyem Deploy: watch for domain changes

[Path]
PathChanged=$DATA_DIR/panel/nginx/desired.json
Unit=tdp-nginx-sync.service

[Install]
WantedBy=multi-user.target
UNIT
  cat >/etc/systemd/system/tdp-nginx-sync.timer <<UNIT
[Unit]
Description=Tayyem Deploy: retry pending certificates

[Timer]
OnBootSec=2min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now tdp-nginx-sync.path tdp-nginx-sync.timer >/dev/null 2>&1
}

# ---- The tdp command -------------------------------------------------------------------------------------
cat >/usr/local/bin/tdp <<'SH'
#!/usr/bin/env bash
# Tayyem Deploy helper. Run "tdp help".
set -euo pipefail
cd /opt/tayyem-deploy
case "${1:-help}" in
  status)     docker compose ps; echo; docker ps --filter label=tdp.managed=1 --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' ;;
  logs)       docker compose logs --tail "${2:-100}" -f panel ;;
  setup-code)
    [ "$(id -u)" -eq 0 ] || { echo "Run it with sudo: sudo tdp setup-code" >&2; exit 1; }
    cat /var/lib/tayyem-deploy/panel/setup-code 2>/dev/null || echo "Setup is already finished." ;;
  restart)    docker compose restart ;;
  update)     docker compose pull panel router && docker compose up -d
              if [ "$(cat /opt/tayyem-deploy/mode 2>/dev/null)" = nginx ]; then
                docker run --rm --entrypoint cat "$(docker compose config --images | grep -v caddy | head -1)" /app/host/nginx-sync.py >/usr/local/lib/tayyem-deploy/nginx-sync.new \
                  && install -m 0755 /usr/local/lib/tayyem-deploy/nginx-sync.new /usr/local/lib/tayyem-deploy/nginx-sync; rm -f /usr/local/lib/tayyem-deploy/nginx-sync.new
              fi ;;
  nginx)
    [ "$(id -u)" -eq 0 ] || { echo "Run it with sudo: sudo tdp nginx" >&2; exit 1; }
    [ "$(cat /opt/tayyem-deploy/mode 2>/dev/null)" = nginx ] || { echo "This install doesn't use Nginx."; exit 0; }
    echo "Applying Nginx sites and certificates…"
    python3 /usr/local/lib/tayyem-deploy/nginx-sync --print ;;
  uninstall)
    echo "This stops Tayyem Deploy and removes the panel, the router and every app it runs."
    echo "Your data folder /var/lib/tayyem-deploy is kept unless you delete it yourself."
    read -r -p "Type UNINSTALL to continue: " answer </dev/tty
    [ "$answer" = "UNINSTALL" ] || { echo "Cancelled."; exit 1; }
    docker ps -aq --filter label=tdp.managed=1 | xargs -r docker rm -f
    docker rm -f buildx_buildkit_tdp-builder0 >/dev/null 2>&1 || true
    docker volume rm buildx_buildkit_tdp-builder0_state >/dev/null 2>&1 || true
    docker compose down
    if [ -f /etc/nginx/conf.d/tayyem-deploy.conf ]; then
      systemctl disable --now tdp-nginx-sync.path tdp-nginx-sync.timer >/dev/null 2>&1 || true
      rm -f /etc/systemd/system/tdp-nginx-sync.* && systemctl daemon-reload
      rm -f /etc/nginx/conf.d/tayyem-deploy.conf && rm -rf /etc/nginx/tayyem-deploy /var/www/tayyem-deploy-acme
      nginx -t >/dev/null 2>&1 && systemctl reload nginx
      for c in /etc/letsencrypt/live/tdp-*; do [ -d "$c" ] && certbot delete --cert-name "$(basename "$c")" --non-interactive >/dev/null 2>&1; done
      echo "Tayyem Deploy's Nginx sites and certificates were removed; your other Nginx sites are untouched."
    fi
    rm -f /usr/local/bin/tdp
    echo "Removed. DNS records and the Cloudflare tunnel stay in your Cloudflare account; delete them there if you no longer need them." ;;
  *) echo "Usage: tdp status | logs [lines] | setup-code | restart | update | nginx | uninstall" ;;
esac
SH
chmod 0755 /usr/local/bin/tdp

# ---- Start -----------------------------------------------------------------------------------------------
cd "$APP_DIR"
if [ "${TDP_SKIP_PULL:-0}" != 1 ]; then
  info "Downloading Tayyem Deploy…"
  docker compose pull --quiet
fi
docker compose up -d --remove-orphans --quiet-pull >/dev/null 2>&1 || { docker compose up -d --remove-orphans; fail "Starting the containers failed (see above)."; }
info "Starting…"

for _ in $(seq 1 60); do
  if curl -fsS --max-time 2 "http://127.0.0.1:$TDP_PANEL_PORT/api/state" >/dev/null 2>&1; then break; fi
  sleep 2
done
curl -fsS --max-time 2 "http://127.0.0.1:$TDP_PANEL_PORT/api/state" >/dev/null 2>&1 || fail "The panel didn't start. See: tdp logs"
if [ "$TDP_MODE" = nginx ]; then
  info "Connecting to this server's Nginx…"
  setup_nginx
fi

echo
bold "Tayyem Deploy is running."
CODE="$(cat "$DATA_DIR/panel/setup-code" 2>/dev/null || true)"
if [ -n "$CODE" ]; then
  if [ "$PANEL_BIND" = 127.0.0.1 ]; then
    info "Finish setup from your computer. Open an SSH tunnel to this server:"
    info "    ssh -L $TDP_PANEL_PORT:localhost:$TDP_PANEL_PORT <you>@$PUBLIC_IP"
    info "then open http://localhost:$TDP_PANEL_PORT"
  else
    info "Finish setup in a browser on the same network: http://$HOST_IP:$TDP_PANEL_PORT"
  fi
  echo
  bold "  Setup code: $CODE"
  echo
  info "You'll need a Cloudflare API token for your domain."
else
  if [ "$PANEL_BIND" = 127.0.0.1 ]; then
    info "Setup was already done. Open your panel's address."
  else
    info "Setup was already done. Open your panel's address, or http://$HOST_IP:$TDP_PANEL_PORT on this network."
  fi
fi
if [ "$NEEDS_REBOOT" = 1 ]; then
  echo
  bold "One more step: restart this machine (sudo reboot) to turn on memory limits for apps."
  info "Everything starts again by itself after the restart."
fi
