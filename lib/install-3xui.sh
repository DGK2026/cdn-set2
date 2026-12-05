#!/usr/bin/env bash
# Install latest stable 3X-UI using its official unattended installer.
# Source this file and call install_3xui; do not execute it standalone.
set -Eeuo pipefail

install_3xui() {
    local release_json tag installer_url result_file real_apt shim_dir install_rc
    command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; return 1; }
    command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; return 1; }
    command -v systemctl >/dev/null 2>&1 || { echo "systemctl is required" >&2; return 1; }
    command -v apt-get >/dev/null 2>&1 || { echo "apt-get is required" >&2; return 1; }
    [[ "${XUI_PANEL_PORT:-}" =~ ^[0-9]{1,5}$ ]] || { echo "Set XUI_PANEL_PORT before calling install_3xui." >&2; return 1; }
    ((10#${XUI_PANEL_PORT} >= 1024 && 10#${XUI_PANEL_PORT} <= 65535)) || { echo "XUI_PANEL_PORT is out of range." >&2; return 1; }
    [[ -n "${XUI_WEB_BASE_PATH:-}" && "$XUI_WEB_BASE_PATH" =~ ^[A-Za-z0-9_-]{16,64}$ ]] || { echo "Set a 16-64 character alphanumeric XUI_WEB_BASE_PATH." >&2; return 1; }
    [[ -n "${XUI_USERNAME:-}" && -n "${XUI_PASSWORD:-}" ]] || { echo "Set XUI_USERNAME and XUI_PASSWORD before calling install_3xui." >&2; return 1; }
    [[ "$EUID" -eq 0 ]] || { echo "Run as root" >&2; return 1; }

    if systemctl is-active --quiet x-ui 2>/dev/null || [[ -x /usr/local/x-ui/x-ui ]]; then
        echo "3X-UI already appears to be installed; refusing to overwrite it." >&2
        return 1
    fi

    echo "[3X-UI] Resolving latest stable GitHub release..."
    release_json="$(curl --fail --silent --show-error --location \
        -H 'Accept: application/vnd.github+json' \
        https://api.github.com/repos/MHSanaei/3x-ui/releases/latest)" || return 1
    tag="$(jq -er '.tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<<"$release_json")" || {
        echo "GitHub did not return a stable semantic release tag." >&2
        return 1
    }

    installer_url="https://raw.githubusercontent.com/MHSanaei/3x-ui/$tag/install.sh"
    echo "[3X-UI] Installing upstream stable release $tag (unattended; SQLite default)..."
    # The upstream installer normally runs apt-get update. This project explicitly
    # forbids it: use a scoped apt-get shim that treats only "update" as a no-op,
    # while forwarding package installation to the real binary. No upgrade allowed.
    local real_apt shim_dir
    real_apt="$(command -v apt-get)"
    shim_dir="$(mktemp -d)"
    cat > "$shim_dir/apt-get" <<'SHIM'
#!/usr/bin/env bash
case "${1:-}" in
  update) echo "[CDN installer] apt-get update skipped by policy."; exit 0 ;;
  upgrade|dist-upgrade|full-upgrade) echo "System upgrades are disabled by CDN installer policy." >&2; exit 90 ;;
  *) exec "$CDN_REAL_APT_GET" "$@" ;;
esac
SHIM
    chmod 700 "$shim_dir/apt-get"
    export CDN_REAL_APT_GET="$real_apt"
    local install_rc=0
    if ! PATH="$shim_dir:$PATH" XUI_NONINTERACTIVE=1 bash <(curl --fail --silent --show-error --location "$installer_url") "$tag"; then
        install_rc=1
    fi
    rm -rf "$shim_dir"
    unset CDN_REAL_APT_GET
    [[ "$install_rc" -eq 0 ]] || {
        echo "Upstream 3X-UI installation failed." >&2
        return 1
    }

    result_file="/etc/x-ui/install-result.env"
    [[ -s "$result_file" ]] || {
        echo "3X-UI result file is missing." >&2
        return 1
    }
    chmod 600 "$result_file"
    # Validate the expected fields without sourcing/executing a root-owned env file.
    python3 - "$result_file" <<'PYRESULT'
import re, shlex, sys
required = {"XUI_USERNAME", "XUI_PASSWORD", "XUI_PANEL_PORT", "XUI_WEB_BASE_PATH"}
allowed = required | {"XUI_ACCESS_URL", "XUI_API_TOKEN", "XUI_DB_TYPE"}
values = {}
with open(sys.argv[1], encoding="utf-8") as source:
    for raw in source:
        line = raw.rstrip("\n")
        if not line or line.lstrip().startswith("#"):
            continue
        match = re.fullmatch(r"([A-Z0-9_]+)=(.*)", line)
        if not match or match.group(1) not in allowed or match.group(1) in values:
            raise SystemExit("Unexpected or duplicate entry in install-result.env")
        try:
            parsed = shlex.split(match.group(2), posix=True)
        except ValueError:
            raise SystemExit("Malformed shell-escaped value in install-result.env")
        if len(parsed) != 1:
            raise SystemExit("Malformed value in install-result.env")
        values[match.group(1)] = parsed[0]
if not required.issubset(values) or not values["XUI_USERNAME"] or not values["XUI_PASSWORD"]:
    raise SystemExit("Incomplete install-result.env")
if not values["XUI_PANEL_PORT"].isdigit() or not 1024 <= int(values["XUI_PANEL_PORT"]) <= 65535:
    raise SystemExit("Invalid panel port in install-result.env")
if not re.fullmatch(r"[A-Za-z0-9_-]{16,64}", values["XUI_WEB_BASE_PATH"].strip("/")):
    raise SystemExit("Invalid Web Base Path in install-result.env")
if values.get("XUI_DB_TYPE", "sqlite") != "sqlite":
    raise SystemExit("3X-UI did not install with the required SQLite database.")
PYRESULT

    echo "[3X-UI] Installed release $tag. Generated panel credentials are in $result_file (root-only)."
}


# Configure one local VLESS inbound and create ten independent UUID clients.
# Requires XUI_API_ROOT, DOMAIN, TRANSPORT, TRANSPORT_PATH and XUI credentials.
provision_vless_clients() {
    local api_root="$1" domain="$2" transport="$3" transport_path="$4" xray_port="$5" out_file="$6"
    local cookie_file response inbound_json inbound_id client_json email uuid subid link i
    local stream_json settings_json sniff_json csrf_response csrf_token
    cookie_file="$(mktemp)"
    response="$(mktemp)"
    inbound_json="$(mktemp)"
    client_json="$(mktemp)"
    trap 'rm -f "$cookie_file" "$response" "$inbound_json" "$client_json"' RETURN

    refresh_csrf_token() {
        local token_response
        token_response="$(curl --fail --silent --show-error --location \
            -b "$cookie_file" -c "$cookie_file" "$api_root/csrf-token")" || {
            echo "Could not obtain CSRF token for the current 3X-UI session." >&2
            return 1
        }
        csrf_token="$(jq -er '.obj | strings | select(length > 0)' <<<"$token_response")" || {
            echo "3X-UI returned an invalid CSRF token." >&2
            return 1
        }
    }
    api_post() {
        local url="$1" body="$2" post_response http_code attempt
        post_response="$(mktemp)"
        for attempt in 1 2; do
            http_code="$(curl --silent --show-error --location \
                -b "$cookie_file" -c "$cookie_file" \
                -H 'Content-Type: application/json' \
                -H "X-CSRF-Token: $csrf_token" \
                -X POST --data "$body" -o "$post_response" -w '%{http_code}' "$url")" || {
                echo "3X-UI API transport failed for $url." >&2
                rm -f "$post_response"
                return 1
            }
            if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
                cat "$post_response"
                rm -f "$post_response"
                return 0
            fi
            if [[ "$http_code" == "403" && "$attempt" == "1" ]]; then
                echo "[3X-UI] API returned 403; refreshing CSRF token and retrying once..." >&2
                refresh_csrf_token || { rm -f "$post_response"; return 1; }
                continue
            fi
            echo "3X-UI API returned HTTP $http_code for $url:" >&2
            cat "$post_response" >&2
            rm -f "$post_response"
            return 1
        done
        rm -f "$post_response"
        return 1
    }
    api_ok() {
        jq -e '.success == true' "$response" >/dev/null 2>&1
    }
    api_get() {
        curl --fail --silent --show-error --location \
            -b "$cookie_file" -c "$cookie_file" "$1"
    }

    echo "[3X-UI] Obtaining CSRF token..." >&2
    refresh_csrf_token || return 1

    echo "[3X-UI] Authenticating to local panel API..." >&2
    jq -n --arg username "$XUI_USERNAME" --arg password "$XUI_PASSWORD" \
        '{username:$username,password:$password}' > "$client_json"
    api_post "$api_root/login" "$(cat "$client_json")" > "$response" || {
        echo "3X-UI login request failed." >&2; return 1;
    }
    api_ok || { jq -r '.msg // "3X-UI login rejected"' "$response" >&2; return 1; }

    # Login creates a fresh session; mint its CSRF token using the updated cookie.
    echo "[3X-UI] Refreshing CSRF token for authenticated session..." >&2
    refresh_csrf_token || return 1

    case "$transport" in
      xhttp)
        stream_json="$(jq -cn --arg path "$transport_path" \
          '{network:"xhttp",security:"none",xhttpSettings:{path:$path,host:"",mode:"auto",headers:{},xPaddingBytes:"100-1000"}}')"
        ;;
      ws)
        stream_json="$(jq -cn --arg path "$transport_path" \
          '{network:"ws",security:"none",wsSettings:{path:$path,headers:{}}}')"
        ;;
      grpc)
        stream_json="$(jq -cn --arg path "${transport_path#/}" \
          '{network:"grpc",security:"none",grpcSettings:{serviceName:$path,authority:"",multiMode:false}}')"
        ;;
      *) echo "Unsupported transport: $transport" >&2; return 1 ;;
    esac
    settings_json='{"clients":[],"decryption":"none","fallbacks":[]}'
    sniff_json='{"enabled":true,"destOverride":["http","tls","quic"],"routeOnly":false}'
    jq -n --arg listen "127.0.0.1" --argjson port "$xray_port" \
      --arg remark "CDN-$transport" --arg settings "$settings_json" \
      --arg stream "$stream_json" --arg sniff "$sniff_json" \
      '{remark:$remark,enable:true,listen:$listen,port:$port,protocol:"vless",settings:$settings,streamSettings:$stream,sniffing:$sniff,tag:"cdn-vless-local"}' > "$inbound_json"

    echo "[3X-UI] Creating VLESS inbound on 127.0.0.1:$xray_port..." >&2
    api_post "$api_root/panel/api/inbounds/add" "$(cat "$inbound_json")" > "$response" || {
        echo "Inbound API request failed." >&2; return 1;
    }
    api_ok || { jq -r '.msg // "Inbound creation failed"' "$response" >&2; return 1; }
    inbound_id="$(jq -er '.obj.id' "$response")" || {
        echo "Inbound created but API did not return its numeric ID." >&2; return 1;
    }

    : > "$out_file"
    chmod 600 "$out_file"
    for i in $(seq -w 1 10); do
        uuid="$(cat /proc/sys/kernel/random/uuid)"
        subid="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
        email="client${i}@${domain}"
        jq -n --arg email "$email" --arg uuid "$uuid" --arg subid "$subid" \
          --argjson inbound "$inbound_id" \
          '{client:{id:$uuid,email:$email,subId:$subid,enable:true,security:"auto",flow:"",totalGB:0,expiryTime:0,limitIp:0},inboundIds:[$inbound]}' > "$client_json"
        api_post "$api_root/panel/api/clients/add" "$(cat "$client_json")" > "$response" || {
            echo "Client creation request failed for $email." >&2; return 1;
        }
        api_ok || { jq -r '.msg // "Client creation failed"' "$response" >&2; return 1; }

        case "$transport" in
          xhttp) link="vless://$uuid@$domain:443?encryption=none&security=tls&sni=$domain&host=$domain&type=xhttp&path=$transport_path&mode=auto#CDN-$i" ;;
          ws) link="vless://$uuid@$domain:443?encryption=none&security=tls&sni=$domain&host=$domain&type=ws&path=$transport_path#CDN-$i" ;;
          grpc) link="vless://$uuid@$domain:443?encryption=none&security=tls&sni=$domain&host=$domain&type=grpc&serviceName=${transport_path#/}#CDN-$i" ;;
        esac
        printf '%s\n' "$link" >> "$out_file"
    done

    api_get "$api_root/panel/api/inbounds/list" > "$response" || {
        echo "Could not read back the inbound list." >&2; return 1;
    }
    jq -e --argjson id "$inbound_id" '
      .success == true and
      ([.obj[] | select(.id == $id and .protocol == "vless")][0] |
        .id == $id and
        ((.settings | if type == "string" then fromjson else . end).clients | length) == 10)
    ' "$response" >/dev/null || {
        echo "Inbound read-back verification failed; expected ten VLESS clients." >&2; return 1;
    }
    [[ "$(grep -c '^vless://' "$out_file")" -eq 10 ]] || {
        echo "Expected exactly ten VLESS links in $out_file." >&2; return 1;
    }
    # Compare the exact UUID set from the saved inbound against the emitted URI set.
    python3 - "$response" "$inbound_id" "$out_file" <<'PYVERIFY'
import json, re, sys
payload = json.load(open(sys.argv[1], encoding="utf-8"))
inbound_id = int(sys.argv[2])
inbounds = [item for item in payload.get("obj", []) if item.get("id") == inbound_id]
if len(inbounds) != 1:
    raise SystemExit("Expected exactly one matching inbound in API read-back.")
settings = inbounds[0].get("settings") or {}
if isinstance(settings, str):
    settings = json.loads(settings)
db_ids = [client.get("id") for client in settings.get("clients", [])
          if client.get("enable", True) and client.get("id")]
links = []
for line in open(sys.argv[3], encoding="utf-8"):
    match = re.match(r"^vless://([0-9a-fA-F-]{36})@", line.strip())
    if not match:
        raise SystemExit("Malformed VLESS URI in generated client file.")
    links.append(match.group(1).lower())
if len(db_ids) != 10 or len(set(db_ids)) != 10:
    raise SystemExit("Inbound does not contain ten distinct enabled client UUIDs.")
if len(links) != 10 or len(set(links)) != 10 or set(links) != {v.lower() for v in db_ids}:
    raise SystemExit("Generated VLESS URI UUID set does not exactly match the inbound.")
PYVERIFY
    echo "$inbound_id"
}
