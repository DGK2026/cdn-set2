#!/usr/bin/env bash
# Regenerate external VLESS client links from the existing 3X-UI SQLite inbound.
# Does not modify 3X-UI, Xray, inbound settings, or client UUIDs.
set -Eeuo pipefail
umask 077

[[ "$EUID" -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
DOMAIN="${1:-}"
[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || {
  echo "Usage: $0 full.domain.name" >&2
  exit 2
}
DB="/etc/x-ui/x-ui.db"
OUT="/root/clients.txt"
[[ -s "$DB" ]] || { echo "Missing $DB" >&2; exit 1; }

python3 - "$DB" "$DOMAIN" "$OUT" <<'PY'
import json, sqlite3, sys
from urllib.parse import urlencode, quote

db_path, domain, output = sys.argv[1:]
db = sqlite3.connect(db_path)
db.row_factory = sqlite3.Row
rows = db.execute(
    "SELECT id, port, protocol, stream_settings, settings "
    "FROM inbounds WHERE protocol='vless' AND port=10000"
).fetchall()
if len(rows) != 1:
    raise SystemExit("Expected exactly one VLESS inbound on port 10000.")
row = rows[0]
def obj(value):
    return json.loads(value or "{}") if isinstance(value, str) else (value or {})
stream, settings = obj(row["stream_settings"]), obj(row["settings"])
network = stream.get("network")
if network not in ("xhttp", "ws", "grpc"):
    raise SystemExit("Unsupported transport: %s" % network)
cfg = stream.get(network + "Settings", {})
path = cfg.get("path") or cfg.get("serviceName") or ""
if network == "grpc":
    path = "/" + path.lstrip("/")
if not path.startswith("/") or not path[1:] or any(c in path for c in "\r\n{};"):
    raise SystemExit("Invalid transport path in inbound.")
clients = [c for c in settings.get("clients", []) if c.get("enable", True) and c.get("id")]
if len(clients) != 10:
    raise SystemExit("Expected 10 enabled clients; found %d." % len(clients))
links = []
for i, client in enumerate(clients, 1):
    uuid = client["id"]
    label = client.get("email") or ("client%02d" % i)
    params = {"encryption":"none", "security":"tls", "sni":domain, "host":domain}
    if network == "xhttp":
        params.update(type="xhttp", path=path, mode="auto")
    elif network == "ws":
        params.update(type="ws", path=path)
    else:
        params.update(type="grpc", serviceName=path.lstrip("/"))
    if client.get("flow"):
        params["flow"] = client["flow"]
    links.append("vless://%s@%s:443?%s#%s" % (uuid, domain, urlencode(params), quote(label, safe="")))
if len({line.split("@",1)[0] for line in links}) != 10:
    raise SystemExit("Client UUIDs are not unique.")
with open(output, "w", encoding="utf-8") as f:
    f.write("\n".join(links) + "\n")
print("Generated 10 client links from the existing inbound.")
print("Domain: %s | Transport: %s | Path: %s | Port: 443 | TLS: on" % (domain, network, path))
print("File: %s (mode 600)" % output)
PY
chmod 600 "$OUT"
