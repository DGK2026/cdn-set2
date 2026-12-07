#!/usr/bin/env bash
# CDN Set 2 installer.
set -Eeuo pipefail
umask 077
readonly VERSION="0.3.0"
readonly CERT_DIR="/etc/ssl/cf"
readonly CERT_SOURCE_DIR="/etc/ssl/cf"
readonly WEB_ROOT="/var/www/cdn-installer"
readonly NGINX_AVAILABLE="/etc/nginx/sites-available/cdn-installer"
readonly NGINX_ENABLED="/etc/nginx/sites-enabled/cdn-installer"
readonly XRAY_LOCAL_PORT="10000"

log(){ printf '\n[INFO] %s\n' "$*"; }
die(){ printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }
prompt(){ local v; read -r -p "$2: " v; [[ -n "$v" ]] || die "Value cannot be empty."; printf -v "$1" '%s' "$v"; }
secret(){ local v; read -r -s -p "$2: " v; printf '\n'; [[ -n "$v" ]] || die "Value cannot be empty."; printf -v "$1" '%s' "$v"; }
random_hex(){ od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'; }
backup(){ if [[ -e "$1" ]]; then cp -a "$1" "$1.bak.$(date +%Y%m%d%H%M%S)"; fi; }

[[ "$EUID" -eq 0 ]] || die "Run as root."
[[ -r /etc/os-release ]] || die "Cannot identify operating system."
# Do not source os-release: its VERSION variable conflicts with this script's
# readonly VERSION constant in Bash. Read only the fields needed for OS checks.
OS_ID="$(sed -n 's/^ID=//p' /etc/os-release | head -n1 | tr -d '"')"
OS_VERSION_ID="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | head -n1 | tr -d '"')"
[[ "$OS_ID" == ubuntu ]] || die "Ubuntu is required."
case "$OS_VERSION_ID" in 22.04|24.04|26.04) ;; *) die "Supported versions are Ubuntu 22.04, 24.04 and 26.04." ;; esac
command -v apt-get >/dev/null || die "apt-get is required."
# Install only missing base tools. Never refresh package indexes or upgrade the OS.
missing=()
for spec in "curl:curl" "jq:jq" "openssh-client:ssh" "openssl:openssl" "coreutils:install" "util-linux:flock" "iproute2:ss" "python3:python3"; do
  pkg="${spec%%:*}"
  bin="${spec#*:}"
  command -v "$bin" >/dev/null 2>&1 || missing+=("$pkg")
done
if (("${#missing[@]}" > 0)); then
  log "Installing missing dependencies only: ${missing[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
fi
command -v ssh >/dev/null || die "ssh is required."
command -v scp >/dev/null || die "scp is required."
command -v openssl >/dev/null || die "openssl is required."
command -v shuf >/dev/null || die "shuf is required."
command -v curl >/dev/null || die "curl is required."
command -v jq >/dev/null || die "jq is required."
command -v ss >/dev/null || die "ss is required."

log "CDN Installer $VERSION"
prompt DOMAIN "Full hostname for this VPS (example cdn.example.com)"
[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || die "Enter a valid full domain name."
read -r -p "Cloudflare mode [proxy] (proxy or dns-only): " CF_MODE
CF_MODE="${CF_MODE:-proxy}"
CF_MODE="$(printf '%s' "$CF_MODE" | tr '[:upper:]' '[:lower:]')"
[[ "$CF_MODE" == proxy || "$CF_MODE" == dns-only ]] || die "Choose proxy or dns-only."
read -r -p "Transport [xhttp] (xhttp, ws or grpc): " TRANSPORT
TRANSPORT="${TRANSPORT:-xhttp}"
if [[ "$CF_MODE" == dns-only ]]; then
  prompt ACME_EMAIL "Email for ACME certificate renewal"
  [[ "$ACME_EMAIL" == *@*.* ]] || die "Invalid ACME email address."
fi
TRANSPORT="$(printf '%s' "$TRANSPORT" | tr '[:upper:]' '[:lower:]')"
[[ "$TRANSPORT" == xhttp || "$TRANSPORT" == ws || "$TRANSPORT" == grpc ]] || die "Unsupported transport."
prompt XUI_USERNAME "3X-UI administrator username"
secret XUI_PASSWORD "3X-UI administrator password"
secret XUI_PASSWORD_CONFIRM "Repeat 3X-UI administrator password"
[[ "$XUI_PASSWORD" == "$XUI_PASSWORD_CONFIRM" ]] || die "Passwords do not match."
unset XUI_PASSWORD_CONFIRM
PANEL_PORT=""
for attempt in $(seq 1 100); do
  candidate="$(shuf -i 20000-60000 -n 1)"
  if ! ss -H -lnt | awk -v p=":$candidate" '$4 ~ p"$" {found=1} END {exit !found}'; then PANEL_PORT="$candidate"; break; fi
done
[[ -n "$PANEL_PORT" ]] || die "Could not find a free panel TCP port."
BASE_PATH="/$(random_hex 16)/"
BASE_PATH_TOKEN="${BASE_PATH#/}"
BASE_PATH_TOKEN="${BASE_PATH_TOKEN%/}"
TRANSPORT_PATH="/api/v$(shuf -i 1-4 -n 1)/$(random_hex 8)"

printf '\nHostname: %s\nCloudflare: %s\nTransport: %s\nPlanned panel port: %s\nPlanned base path: %s\nTransport path: %s\n' "$DOMAIN" "$CF_MODE" "$TRANSPORT" "$PANEL_PORT" "$BASE_PATH" "$TRANSPORT_PATH"
if ss -H -lnt | grep -Eq ":$XRAY_LOCAL_PORT[[:space:]]"; then
  die "TCP port $XRAY_LOCAL_PORT is already in use; no changes made."
fi
read -r -p "Continue with certificate setup, 3X-UI, VLESS clients and Nginx deployment? [y/N]: " answer
[[ "$answer" =~ ^[Yy]$ ]] || exit 0

TMP="$(mktemp -d)"
cleanup(){
  if [[ "${ACME_CREATED:-0}" == 1 ]]; then
    rm -f "${ACME_LINK:-}" "${ACME_SITE:-}"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
  fi
  if [[ -n "${CERT_HOST:-}" && -n "${CERT_USER:-}" ]]; then ssh -O exit -o ControlPath="$TMP/ssh-%r@%h:%p" "$CERT_USER@$CERT_HOST" >/dev/null 2>&1 || true; fi
  [[ -z "${CERT_STAGE:-}" ]] || rm -rf "$CERT_STAGE"
  rm -rf "$TMP"
}
trap cleanup EXIT
install -d -m 700 "$CERT_DIR"
if [[ "$CF_MODE" == proxy ]]; then
prompt CERT_HOST "SSH address of the server containing Cloudflare certificates (IP or hostname)"
read -r -p "SSH username on certificate source server [root]: " CERT_USER
CERT_USER="${CERT_USER:-root}"
log "Checking Cloudflare certificate files on $CERT_HOST"
SSH_OPTS=(-o StrictHostKeyChecking=ask -o ControlMaster=auto -o ControlPersist=60 -o "ControlPath=$TMP/ssh-%r@%h:%p")
ssh "${SSH_OPTS[@]}" "$CERT_USER@$CERT_HOST" 'test -s /etc/ssl/cf/origin.crt && test -s /etc/ssl/cf/origin.key && test -s /etc/ssl/cf/cloudflare-aop.pem' || die "Cannot verify Cloudflare certificate files on the specified source server."
for f in origin.crt origin.key cloudflare-aop.pem; do
  scp "${SSH_OPTS[@]}" "$CERT_USER@$CERT_HOST:$CERT_SOURCE_DIR/$f" "$TMP/$f"
done
openssl x509 -in "$TMP/origin.crt" -noout >/dev/null || die "Invalid origin certificate."
openssl x509 -in "$TMP/origin.crt" -noout -checkhost "$DOMAIN" >/dev/null || die "Origin certificate does not cover $DOMAIN."
openssl pkey -in "$TMP/origin.key" -noout >/dev/null || die "Invalid origin private key."
openssl x509 -in "$TMP/cloudflare-aop.pem" -noout >/dev/null || die "Invalid Cloudflare Origin Pull CA certificate."
CERT_PUB="$(openssl x509 -in "$TMP/origin.crt" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
KEY_PUB="$(openssl pkey -in "$TMP/origin.key" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
[[ "$CERT_PUB" == "$KEY_PUB" ]] || die "Certificate and private key do not match."

# Preserve any existing material before replacing it. The backup directory is
# private because it contains the previous private key.
CERT_BACKUP=""
for f in origin.crt origin.key cloudflare-aop.pem; do
  if [[ -e "$CERT_DIR/$f" ]]; then
    if [[ -z "$CERT_BACKUP" ]]; then
      CERT_BACKUP="$(mktemp -d "$CERT_DIR/backup.$(date +%Y%m%d%H%M%S).XXXXXX")"
      chmod 700 "$CERT_BACKUP"
    fi
    cp -a "$CERT_DIR/$f" "$CERT_BACKUP/$f" || die "Could not back up existing $f."
  fi
done
if [[ -n "$CERT_BACKUP" ]]; then
  log "Existing certificate files backed up to $CERT_BACKUP"
fi

# Stage all three validated files on the destination filesystem, then rename
# them into place so downloads/validation never leave half-written PEM files.
CERT_STAGE="$(mktemp -d "$CERT_DIR/.stage.XXXXXX")"
chmod 700 "$CERT_STAGE"
install -m 644 "$TMP/origin.crt" "$CERT_STAGE/origin.crt"
install -m 600 "$TMP/origin.key" "$CERT_STAGE/origin.key"
install -m 644 "$TMP/cloudflare-aop.pem" "$CERT_STAGE/cloudflare-aop.pem"
mv -f "$CERT_STAGE/origin.crt" "$CERT_DIR/origin.crt"
mv -f "$CERT_STAGE/origin.key" "$CERT_DIR/origin.key"
mv -f "$CERT_STAGE/cloudflare-aop.pem" "$CERT_DIR/cloudflare-aop.pem"
rmdir "$CERT_STAGE"
fi

if ! command -v nginx >/dev/null 2>&1; then
  log "Installing missing Nginx package (without apt update/upgrade)"
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
fi

if [[ "$CF_MODE" == proxy ]]; then
  TLS="ssl_certificate $CERT_DIR/origin.crt;
    ssl_certificate_key $CERT_DIR/origin.key;
    ssl_client_certificate $CERT_DIR/cloudflare-aop.pem;
    ssl_verify_client on;"
else
  log "Obtaining publicly trusted TLS certificate for DNS-only mode"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends certbot
  ACME_WEBROOT="/var/www/certbot"
  ACME_SITE="/etc/nginx/sites-available/cdn-installer-acme"
  ACME_LINK="/etc/nginx/sites-enabled/cdn-installer-acme"
  [[ ! -e "$ACME_SITE" && ! -e "$ACME_LINK" ]] || die "Temporary ACME site path already exists; refusing to overwrite it."
  install -d -m 755 "$ACME_WEBROOT/.well-known/acme-challenge"
  cat > "$TMP/acme.conf" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root /var/www/certbot; default_type text/plain; }
    location / { return 404; }
}
EOF
  install -m 644 "$TMP/acme.conf" "$ACME_SITE"
  ln -s "$ACME_SITE" "$ACME_LINK"
  ACME_CREATED=1
  nginx -t || die "Temporary ACME Nginx configuration is invalid."
  systemctl enable --now nginx
  systemctl reload nginx
  certbot certonly --webroot -w "$ACME_WEBROOT" -d "$DOMAIN" --email "$ACME_EMAIL" --agree-tos --non-interactive --keep-until-expiring || die "ACME issuance failed; check DNS and inbound TCP/80."
  rm -f "$ACME_LINK" "$ACME_SITE"
  ACME_CREATED=0
  nginx -t || die "Nginx configuration invalid after removing temporary ACME site."
  TLS="ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;"
  install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
  printf "%s\\n" "#!/bin/sh" "systemctl reload nginx" > /etc/letsencrypt/renewal-hooks/deploy/cdn-installer-reload
  chmod 755 /etc/letsencrypt/renewal-hooks/deploy/cdn-installer-reload
fi

log "Installing 3X-UI (official stable release, SQLite)"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ -r "$SCRIPT_DIR/lib/install-3xui.sh" ]] || die "Missing lib/install-3xui.sh. Run from a full repository checkout."
export XUI_USERNAME XUI_PASSWORD XUI_PANEL_PORT="$PANEL_PORT" XUI_WEB_BASE_PATH="$BASE_PATH_TOKEN" XUI_DB_TYPE="sqlite"
. "$SCRIPT_DIR/lib/install-3xui.sh"
install_3xui || die "3X-UI installation failed."
XUI_BIN="/usr/local/x-ui/x-ui"
[[ -x "$XUI_BIN" ]] || die "3X-UI command was not found after installation."
"$XUI_BIN" setting -username "$XUI_USERNAME" -password "$XUI_PASSWORD" -port "$PANEL_PORT" -webBasePath "$BASE_PATH_TOKEN" || die "Could not apply 3X-UI credentials and panel settings."
"$XUI_BIN" setting -listenIP "127.0.0.1" || die "Could not bind 3X-UI to loopback."
systemctl restart x-ui || die "Could not restart 3X-UI."
sleep 2
XUI_API_ROOT="http://127.0.0.1:$PANEL_PORT/$BASE_PATH_TOKEN"
CLIENTS_FILE="/root/clients.txt"
INBOUND_ID="$(provision_vless_clients "$XUI_API_ROOT" "$DOMAIN" "$TRANSPORT" "$TRANSPORT_PATH" "$XRAY_LOCAL_PORT" "$CLIENTS_FILE")" || die "VLESS provisioning failed."
unset XUI_USERNAME XUI_PASSWORD XUI_PANEL_PORT XUI_WEB_BASE_PATH

# The installer runs with umask 077; explicitly make the public document root traversable by Nginx.
install -d -m 755 "$WEB_ROOT"
[[ -f "$(dirname "$0")/templates/landing-page.html" ]] || die "Missing templates/landing-page.html. Run from a full repository checkout."
install -m 644 "$(dirname "$0")/templates/landing-page.html" "$WEB_ROOT/index.html"
sed -i 's|@@SITE_NAME@@|Northstar|g; s|@@ACCENT@@|#6b8cff|g' "$WEB_ROOT/index.html"


case "$TRANSPORT" in
  grpc)
    TRANSPORT_PROXY="location ^~ $TRANSPORT_PATH/ {
        grpc_pass grpc://127.0.0.1:$XRAY_LOCAL_PORT;
        grpc_set_header Host \$host;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
    }"
    ;;
  ws)
    TRANSPORT_PROXY="location = $TRANSPORT_PATH {
        proxy_pass http://127.0.0.1:$XRAY_LOCAL_PORT;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \"upgrade\";
        proxy_set_header Host \$host;
        proxy_read_timeout 3600s;
    }"
    ;;
  xhttp)
    TRANSPORT_PROXY="location ^~ $TRANSPORT_PATH {
        proxy_pass http://127.0.0.1:$XRAY_LOCAL_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }"
    ;;
esac
cat > "$TMP/site.conf" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
        default_type text/plain;
    }
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl http2;
    server_name $DOMAIN;
    $TLS
    ssl_protocols TLSv1.2 TLSv1.3;
    root $WEB_ROOT;
    index index.html;
    location = / { try_files /index.html =404; }
    location ^~ $BASE_PATH {
        proxy_pass http://127.0.0.1:$PANEL_PORT/$BASE_PATH_TOKEN/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }

    $TRANSPORT_PROXY
}
EOF
if [[ -e "$NGINX_ENABLED" || -L "$NGINX_ENABLED" ]]; then
  [[ "$(readlink -f "$NGINX_ENABLED" 2>/dev/null || true)" == "$NGINX_AVAILABLE" ]] || die "Nginx enabled-site path is already owned by another configuration; refusing to replace it."
fi
NGINX_OLD_CONFIG=0
if [[ -e "$NGINX_AVAILABLE" ]]; then cp -a "$NGINX_AVAILABLE" "$TMP/nginx-previous.conf"; NGINX_OLD_CONFIG=1; fi
backup "$NGINX_AVAILABLE"
install -m 644 "$TMP/site.conf" "$NGINX_AVAILABLE"
if [[ ! -e "$NGINX_ENABLED" && ! -L "$NGINX_ENABLED" ]]; then ln -s "$NGINX_AVAILABLE" "$NGINX_ENABLED"; fi
if ! nginx -t; then
  if [[ "$NGINX_OLD_CONFIG" == 1 ]]; then cp -a "$TMP/nginx-previous.conf" "$NGINX_AVAILABLE"; else rm -f "$NGINX_AVAILABLE"; fi
  die "Nginx configuration test failed; previous site configuration was restored."
fi
systemctl enable --now nginx
systemctl reload nginx
nginx -t || die "Nginx configuration test failed after VLESS route installation."
systemctl reload nginx || die "Nginx reload failed."
# Print one compact, aligned completion report. Never print passwords or UUIDs here.
printf '\\n'
printf '%s\\n' '============================================================'
printf '%s\\n' '                 CDN SET 2 — ГОТОВО'
printf '%s\\n' '============================================================'
printf '\\n'
printf '  %-22s %s\\n' 'Домен:' "$DOMAIN"
printf '  %-22s %s\\n' 'Cloudflare:' "$CF_MODE"
printf '\\n'
printf '%s\\n' '  [ ВЕБ-САЙТ И ПАНЕЛЬ ]'
printf '  %-22s %s\\n' 'Сайт-заглушка:' "https://$DOMAIN/"
printf '  %-22s %s\\n' 'Панель 3X-UI:' "https://$DOMAIN$BASE_PATH"
printf '  %-22s %s\\n' 'Локальный порт панели:' "$PANEL_PORT"
printf '\\n'
printf '%s\\n' '  [ VLESS ]'
printf '  %-22s %s\\n' 'Транспорт:' "$TRANSPORT"
printf '  %-22s %s\\n' 'Путь:' "$TRANSPORT_PATH"
printf '  %-22s %s\\n' 'Локальный порт Xray:' "$XRAY_LOCAL_PORT"
printf '  %-22s %s\\n' 'ID inbound:' "$INBOUND_ID"
printf '\\n'
printf '%s\\n' '  [ КЛИЕНТСКИЕ ССЫЛКИ ]'
printf '  %-22s %s\\n' 'Количество:' '10'
printf '  %-22s %s\\n' 'Файл:' "$CLIENTS_FILE"
printf '  %-22s %s\\n' 'Права доступа:' '600 (только root)'
printf '  Получить файл: подключитесь к VPS по SFTP под root и скачайте clients.txt из /root/.'
printf '\\n'
printf '%s\\n' '  [ ИТОГОВАЯ ПРОВЕРКА ]'
printf '  %-22s %s\\n' 'Конфигурация Nginx:' 'OK (nginx -t)'
if systemctl is-active --quiet nginx; then
  printf '  %-22s %s\\n' 'Служба Nginx:' 'АКТИВНА'
else
  printf '  %-22s %s\\n' 'Служба Nginx:' 'НЕ АКТИВНА'
fi
if systemctl is-active --quiet x-ui; then
  printf '  %-22s %s\\n' 'Служба 3X-UI:' 'АКТИВНА'
else
  printf '  %-22s %s\\n' 'Служба 3X-UI:' 'НЕ АКТИВНА'
fi
printf '\\n'
printf '%s\\n' '============================================================'
printf '%s\\n' '      Установка завершена. Данные сохранены на VPS.'
printf '%s\\n' '============================================================'
