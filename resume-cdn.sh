#!/usr/bin/env bash
# Resume the CDN deployment after 3X-UI and its VLESS clients are already installed.
# This script never installs/restarts 3X-UI and never modifies its database.
set -Eeuo pipefail
umask 077

die(){ printf '[ERROR] %s\n' "$*" >&2; exit 1; }
log(){ printf '[INFO] %s\n' "$*"; }

[[ "$EUID" -eq 0 ]] || die "Run as root."
command -v nginx >/dev/null 2>&1 || die "Nginx is not installed."
command -v python3 >/dev/null 2>&1 || die "python3 is required."
command -v openssl >/dev/null 2>&1 || die "openssl is required."
command -v curl >/dev/null 2>&1 || die "curl is required."
command -v jq >/dev/null 2>&1 || die "jq is required."
[[ -s /etc/x-ui/install-result.env ]] || die "Missing /etc/x-ui/install-result.env."
[[ -s /etc/x-ui/x-ui.db ]] || die "Missing 3X-UI SQLite database."
[[ -s /etc/ssl/cf/origin.crt && -s /etc/ssl/cf/origin.key && -s /etc/ssl/cf/cloudflare-aop.pem ]] || die "Cloudflare origin certificate files are incomplete."

# Parse only the settings this script needs; never source the shell file.
declare -A RESULT_SEEN=()
while IFS='=' read -r key value; do
  case "$key" in
    XUI_PANEL_PORT|XUI_WEB_BASE_PATH|XUI_USERNAME|XUI_PASSWORD|XUI_ACCESS_URL|XUI_API_TOKEN|XUI_DB_TYPE)
      [[ -z "${RESULT_SEEN[$key]:-}" ]] || die "Duplicate field in install-result.env: $key"
      RESULT_SEEN[$key]=1
      ;;
    ''|'#'*) continue ;;
    *) die "Unexpected field in install-result.env: $key" ;;
  esac
  case "$key" in
    XUI_PANEL_PORT) XUI_PANEL_PORT="$value" ;;
    XUI_WEB_BASE_PATH) XUI_WEB_BASE_PATH="$value" ;;
    XUI_DB_TYPE) XUI_DB_TYPE="$value" ;;
    XUI_USERNAME|XUI_PASSWORD|XUI_ACCESS_URL|XUI_API_TOKEN) : ;;
  esac
done < /etc/x-ui/install-result.env
[[ "${XUI_PANEL_PORT:-}" =~ ^[0-9]{1,5}$ ]] || die "Invalid XUI_PANEL_PORT in install-result.env."
((10#$XUI_PANEL_PORT >= 1024 && 10#$XUI_PANEL_PORT <= 65535)) || die "XUI_PANEL_PORT out of range."
[[ "${RESULT_SEEN[XUI_WEB_BASE_PATH]:-}" == 1 ]] || die "Missing XUI_WEB_BASE_PATH in install-result.env."
[[ "${RESULT_SEEN[XUI_DB_TYPE]:-}" == 1 && "${XUI_DB_TYPE:-}" == sqlite ]] || die "resume-cdn requires the SQLite database."

BASE_TOKEN="${XUI_WEB_BASE_PATH#/}"
BASE_TOKEN="${BASE_TOKEN%/}"
[[ "$BASE_TOKEN" =~ ^[A-Za-z0-9_-]{16,64}$ ]] || die "Invalid 3X-UI Web Base Path."

read -r -p "Full domain name for this VPS: " DOMAIN
[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || die "Invalid full domain name."

openssl x509 -in /etc/ssl/cf/origin.crt -noout >/dev/null || die "Invalid origin certificate."
openssl x509 -in /etc/ssl/cf/origin.crt -noout -checkhost "$DOMAIN" >/dev/null || die "Origin certificate does not cover $DOMAIN."
openssl pkey -in /etc/ssl/cf/origin.key -noout >/dev/null || die "Invalid origin private key."
CERT_PUB="$(openssl x509 -in /etc/ssl/cf/origin.crt -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
KEY_PUB="$(openssl pkey -in /etc/ssl/cf/origin.key -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
[[ "$CERT_PUB" == "$KEY_PUB" ]] || die "Origin certificate and private key do not match."
openssl x509 -in /etc/ssl/cf/cloudflare-aop.pem -noout >/dev/null || die "Invalid Origin Pull CA certificate."

# Read the actual VLESS inbound from the existing 3X-UI database.
INBOUND_JSON="$(python3 - <<'PY'
import json, sqlite3, sys
db = sqlite3.connect("/etc/x-ui/x-ui.db")
db.row_factory = sqlite3.Row
rows = db.execute("SELECT id, port, protocol, stream_settings, settings FROM inbounds WHERE protocol='vless' AND port=10000").fetchall()
if len(rows) != 1:
    sys.exit("Expected exactly one VLESS inbound on port 10000; found %d" % len(rows))
r = rows[0]
def obj(v):
    if isinstance(v, str):
        return json.loads(v or "{}")
    return v or {}
stream = obj(r["stream_settings"])
settings = obj(r["settings"])
network = stream.get("network", "")
if network not in ("xhttp", "ws", "grpc"):
    sys.exit("Unsupported inbound transport: %s" % network)
cfg = stream.get(network + "Settings", {})
path = cfg.get("path") or cfg.get("serviceName") or ""
if network == "grpc":
    path = "/" + path.lstrip("/")
if not path.startswith("/") or not path[1:] or any(ch in path for ch in "\\r\\n{};"):
    sys.exit("Invalid or missing transport path in inbound.")
clients = settings.get("clients", [])
clients = [c for c in clients if c.get("enable", True) and c.get("id")]
if len(clients) != 10:
    sys.exit("Expected exactly 10 enabled clients in inbound settings; found %d" % len(clients))
print(json.dumps({
    "id": r["id"], "port": r["port"], "network": network, "path": path,
    "clients": [{"uuid": c["id"], "email": c.get("email") or ("client%02d" % (i + 1)), "flow": c.get("flow", "")} for i, c in enumerate(clients)]
}))
PY
)" || die "Could not read the existing VLESS inbound."
TRANSPORT="$(jq -er '.network' <<<"$INBOUND_JSON")"
TRANSPORT_PATH="$(jq -er '.path' <<<"$INBOUND_JSON")"
INBOUND_ID="$(jq -er '.id' <<<"$INBOUND_JSON")"
CLIENT_COUNT="$(jq -er '.clients | length' <<<"$INBOUND_JSON")"
[[ "$CLIENT_COUNT" -eq 10 ]] || die "Existing inbound has $CLIENT_COUNT enabled clients, expected 10."

# Always regenerate external links from UUIDs stored in this inbound.
# Never reuse the loopback inbound port or stale links from a previous run.
python3 - "$INBOUND_JSON" /root/clients.txt "$DOMAIN" <<'PYLINKS'
import json, sys
from urllib.parse import urlencode, quote
data = json.loads(sys.argv[1])
out, domain = sys.argv[2], sys.argv[3]
network, path = data["network"], data["path"]
links = []
for client in data["clients"]:
    uuid, email = client["uuid"], client["email"]
    params = {"encryption": "none", "security": "tls", "sni": domain, "host": domain}
    if network == "xhttp":
        params.update(type="xhttp", path=path, mode="auto")
    elif network == "ws":
        params.update(type="ws", path=path)
    elif network == "grpc":
        params.update(type="grpc", serviceName=path.lstrip("/"))
    if client.get("flow"):
        params["flow"] = client["flow"]
    links.append("vless://%s@%s:443?%s#%s" % (uuid, domain, urlencode(params), quote(email, safe="")))
with open(out, "w", encoding="utf-8") as f:
    f.write("\n".join(links) + "\n")
PYLINKS
chmod 600 /root/clients.txt
[[ "$(grep -c '^vless://' /root/clients.txt)" -eq 10 ]] || die "Generated client links are incomplete."
[[ "$(sed -E 's#^vless://([^@]+)@.*#\1#' /root/clients.txt | sort -u | wc -l)" -eq 10 ]] || die "Generated client UUIDs are not unique."

WEB_ROOT="/var/www/cdn-installer"
SITE="/etc/nginx/sites-available/cdn-installer-$DOMAIN"
LINK="/etc/nginx/sites-enabled/cdn-installer-$DOMAIN"
SITE_PRESENT=0
if [[ -e "$SITE" || -L "$SITE" || -e "$LINK" || -L "$LINK" ]]; then
    [[ -f "$SITE" && -L "$LINK" && "$(readlink -f "$LINK")" == "$SITE" ]] || die "Conflicting Nginx site path exists; refusing to replace it."
    # Adopt/update only a site that clearly matches this installer's previous layout.
    grep -Fq "server_name $DOMAIN;" "$SITE" || die "Existing site does not match the requested domain."
    grep -Fq "ssl_certificate /etc/ssl/cf/origin.crt;" "$SITE" || die "Existing site is not a recognized CDN installer site."
    grep -Fq "ssl_client_certificate /etc/ssl/cf/cloudflare-aop.pem;" "$SITE" || die "Existing site is not a recognized Cloudflare Origin Pull site."
    grep -Fq "proxy_pass http://127.0.0.1:$XUI_PANEL_PORT/" "$SITE" || die "Existing panel proxy does not match install-result.env."
    SITE_PRESENT=1
fi
LISTEN_443="$(ss -H -lntp | awk '$4 ~ /:443$/')"
if [[ -n "$LISTEN_443" && "$LISTEN_443" != *nginx* ]]; then
    die "TCP 443 is occupied by a process other than Nginx; no Nginx changes made."
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ -s "$SCRIPT_DIR/templates/landing-page.html" ]] || die "Missing templates/landing-page.html."
TMP="$(mktemp -d)"
BACKUP=""
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT

install -d -m 755 "$WEB_ROOT"
install -m 644 "$SCRIPT_DIR/templates/landing-page.html" "$TMP/index.html"
sed -i 's|@@SITE_NAME@@|Northstar|g; s|@@ACCENT@@|#6b8cff|g' "$TMP/index.html"
install -m 644 "$TMP/index.html" "$WEB_ROOT/index.html"

case "$TRANSPORT" in
  xhttp)
    TRANSPORT_PROXY="location ^~ $TRANSPORT_PATH {
        proxy_pass http://127.0.0.1:10000;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }"
    ;;
  ws)
    TRANSPORT_PROXY="location = $TRANSPORT_PATH {
        proxy_pass http://127.0.0.1:10000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \"upgrade\";
        proxy_set_header Host \$host;
        proxy_read_timeout 3600s;
    }"
    ;;
  grpc)
    TRANSPORT_PROXY="location ^~ $TRANSPORT_PATH/ {
        grpc_pass grpc://127.0.0.1:10000;
        grpc_set_header Host \$host;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
    }"
    ;;
esac

cat > "$TMP/site.conf" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl http2;
    server_name $DOMAIN;
    ssl_certificate /etc/ssl/cf/origin.crt;
    ssl_certificate_key /etc/ssl/cf/origin.key;
    ssl_client_certificate /etc/ssl/cf/cloudflare-aop.pem;
    ssl_verify_client on;
    ssl_protocols TLSv1.2 TLSv1.3;
    root $WEB_ROOT;
    index index.html;
    location = / { try_files /index.html =404; }
    location ^~ /$BASE_TOKEN/ {
        proxy_pass http://127.0.0.1:$XUI_PANEL_PORT/$BASE_TOKEN/;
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

# Back up only the exact target site before updating it. Preserve all unrelated sites.
if [[ "$SITE_PRESENT" == 1 ]]; then
    BACKUP="$SITE.cdn-installer-backup.$(date +%Y%m%d%H%M%S)"
    cp -a "$SITE" "$BACKUP"
else
    if [[ -e /etc/nginx/sites-available/default ]]; then
        BACKUP="/etc/nginx/sites-available/default.cdn-installer-backup.$(date +%Y%m%d%H%M%S)"
        cp -a /etc/nginx/sites-available/default "$BACKUP"
    fi
    ln -s "$SITE" "$LINK"
fi
install -m 644 "$TMP/site.conf" "$SITE"
if ! nginx -t; then
    if [[ "$SITE_PRESENT" == 1 ]]; then
        cp -a "$BACKUP" "$SITE"
    else
        rm -f "$LINK" "$SITE"
    fi
    die "Nginx test failed; previous target configuration restored."
fi
systemctl enable --now nginx
systemctl reload nginx
nginx -t >/dev/null || die "Nginx validation failed after reload."

log "CDN site deployed without reinstalling or modifying 3X-UI."
printf 'Domain: %s\nTransport: %s\nTransport path: %s\nInbound ID: %s\nClients: %s\nPanel: https://%s/%s/\n' "$DOMAIN" "$TRANSPORT" "$TRANSPORT_PATH" "$INBOUND_ID" "$CLIENT_COUNT" "$DOMAIN" "$BASE_TOKEN"
