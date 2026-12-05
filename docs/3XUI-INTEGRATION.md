# 3X-UI and Xray integration notes

This file records the upstream contract used by the installer implementation. It is not a substitute for end-to-end testing against the pinned release.

## Upstream installation

The official 3X-UI README documents unattended installation with \`XUI_NONINTERACTIVE=1\`. The installer generates credentials and stores its result in \`/etc/x-ui/install-result.env\`. SQLite is the default database. The upstream installer verifies release archive SHA-256 sidecars.

The project must resolve the latest stable release tag from GitHub Releases (never use the rolling \`dev-latest\` build), then invoke the upstream install script with that exact tag and unattended mode. After installation, read the result file, set the requested administrator credentials and apply the generated port/base path through the supported 3X-UI configuration interface. Do not assume the random values printed by the upstream installer match the values required by this project.

## API contract

The current 3X-UI API documents session authentication at \`POST /login\` with JSON \`username\` and \`password\`. Inbound endpoints are under \`/panel/api/inbounds\`.

- \`GET /list\` lists inbounds.
- \`POST /add\` creates an inbound using protocol, port, settings, streamSettings, sniffing, remark, expiryTime, total and enable.
- \`POST /addClient\` adds a client to an existing inbound.
- The API accepts nested JSON objects for settings, streamSettings and sniffing; legacy JSON-encoded strings are also accepted.
- Client records for VLESS use a UUID in \`id\`.

The current API docs warn that link-generation endpoints honour forwarded headers only when the request comes from a configured trusted proxy. This installer should therefore generate VLESS URIs deterministically from the exact inbound parameters rather than scrape a proxy-dependent URL.

### Current client API (v3)

The current upstream documentation describes clients as first-class entities under `/panel/api/clients`. The current controller registers `POST /panel/api/clients/add`; its JSON body is `{ "client": { ... }, "inboundIds": [<id>] }`. The `client` object uses `id` for the VLESS UUID, `email` for the unique client label, `subId` for a subscription identifier, and `enable` for the enabled state. The installer explicitly supplies a unique 16-character hexadecimal `subId` rather than relying on a server fallback. The older `POST /panel/api/inbounds/addClient` route is not the selected integration.

## XHTTP configuration shape

The current 3X-UI transport form uses:

\`\`\`json
{
  "network": "xhttp",
  "security": "none",
  "xhttpSettings": {
    "path": "/generated-path",
    "host": "",
    "mode": "auto"
  }
}
\`\`\`

TLS is terminated at Nginx/Cloudflare, so the client link uses TLS on port 443 while the local Xray inbound is plain HTTP behind Nginx. The XHTTP path must be identical in the inbound, Nginx location and each generated VLESS link.

## Required validation before release

1. Confirm the selected stable release supports XHTTP and the API payload shape.
2. Install on a disposable Ubuntu VPS and read back the inbound from \`GET /list\`.
3. Create clients through the current `/panel/api/clients/add` endpoint and verify each is attached to the target inbound.\n4. Validate Xray configuration using the Xray binary installed by 3X-UI.
5. Verify ten distinct client UUIDs appear in the inbound and in \`clients.txt\`.
6. Verify the generated URI fields (type, security, SNI, host, path, mode, port and UUID) match the actual inbound.
7. Verify Nginx TLS and Cloudflare Origin Pulls mode separately from DNS-only mode.
8. Do not publish a release or tell the operator to run it until the above checks pass.


## Installer provisioning flow (v3.12.0 API contract)

The current installer flow performs a local panel login using JSON credentials and a cookie jar, creates one VLESS inbound through `POST /panel/api/inbounds/add`, then creates ten clients through `POST /panel/api/clients/add`. The inbound is configured with:
- Protocol `vless`, listener `127.0.0.1:10000`.
- `settings`: `clients=[]`, `decryption=none`, empty fallbacks.
- `streamSettings.security=none`; TLS is terminated by Nginx.
- Selected transport: XHTTP (`mode=auto`), WebSocket or gRPC.
- Sniffing enabled with `destOverride=[http,tls,quic]` and `routeOnly=false`.

Each client receives a separate random UUID, a unique email label and a unique 16-character hexadecimal subscription ID. Individual VLESS URIs are written to `/root/clients.txt` with mode 600. No subscription URL is generated or shared.

Nginx routes the selected transport path to the loopback Xray inbound. WebSocket uses upgrade headers; gRPC uses `grpc_pass` and a prefix location for service method paths; XHTTP disables proxy buffering and request buffering.

This is source-level integration only. A successful API response and a syntactically valid Nginx configuration do not replace a real disposable-VPS connection test. The installer must remain marked development-only until all transport modes, TLS modes, panel access, and ten-client read-back have been exercised end to end.


## CSRF handling

A test against a current 3X-UI v3 release showed that provisioning can be rejected at `POST /login` with HTTP 403 when the CSRF handshake is missing. The cause was the missing CSRF handshake, not invalid credentials. The installer fetches a CSRF token before login, then fetches a fresh token after login because current 3X-UI releases create a new session. Every API POST carries the current cookie and token. If an API POST still returns HTTP 403, the installer refreshes the token and retries that request once; if the retry fails, it prints the HTTP status and response body to make the actual rejection diagnosable. This mirrors the frontend's one-time CSRF refresh/retry behavior. End-to-end provisioning and Nginx deployment still require verification.
