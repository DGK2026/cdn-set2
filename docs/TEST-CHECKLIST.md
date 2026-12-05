# Test checklist

- [x] Bash syntax and install-result parser checks on Ubuntu 24.04 / 26.04 CI runners
- [ ] Full deployment and client connectivity on a disposable Ubuntu 26.04 VPS
- [ ] Invalid hostname rejection
- [ ] Cloudflare mode and transport validation
- [ ] No apt update or apt upgrade
- [ ] SSH host key verification
- [ ] Certificate retrieval from certificate source server
- [ ] Certificate/key parsing and pair match
- [ ] Private key mode 0600
- [ ] Proxy mode enables Origin Pulls verification
- [x] DNS-only mode uses a publicly trusted ACME certificate and omits Origin Pulls verification
- [x] Nginx syntax test and reload are implemented (runtime test still pending)
- [ ] Landing page is responsive and does not transmit form values

## Implemented in version 0.3.0 (live deployment checks pending)

- [x] Latest stable 3X-UI installation code (release API, stable tag pinning)
- [x] SQLite default and localhost-only panel binding code
- [x] Apply random panel port and base path to 3X-UI
- [x] VLESS inbound API provisioning for selected transport
- [x] Xray sniffing configuration
- [x] Ten generated UUID clients and individual VLESS links
- [x] /root/clients.txt with mode 600 and SFTP retrieval instruction
- [ ] End-to-end tests through Cloudflare and DNS-only

## 3X-UI v3 integration checks

- [ ] Resolve latest stable GitHub release tag (exclude prereleases and dev-latest)
- [ ] Run upstream installer in documented unattended mode
- [ ] Read generated install-result file and verify panel service
- [ ] Apply requested admin credentials, panel port and Web Base Path using supported settings interface
- [x] Authenticate to the installed panel API using a cookie jar
- [x] Create VLESS inbound using the current documented inbound API
- [x] Create ten clients using current `/panel/api/clients/add` API
- [ ] Read back inbound and client records; verify all ten UUIDs are attached
- [ ] Run installed Xray config test/read-back validation before considering release
- [ ] Verify each URI against the saved inbound values

- [ ] Verify transport-specific Nginx directives with `nginx -t` for XHTTP, WS and gRPC
- [ ] Verify panel reverse proxy and landing page from outside the VPS
- [ ] Verify all ten clients by reading back the inbound and checking UUID uniqueness

## Recent implementation notes

- DNS-only deployments now request a publicly trusted ACME certificate with HTTP-01 webroot validation and retain the challenge location for automatic renewal. The operator must point the DNS record to this VPS and allow inbound TCP/80 and TCP/443 before installation.
- DNS-only mode no longer copies the Cloudflare Origin private key from certificate source server.
- Nginx deployment refuses to replace an enabled site owned by another configuration and restores the previous site file if `nginx -t` fails.
- The 3X-UI inbound API stores `settings`, `streamSettings`, and `sniffing` as JSON-encoded strings in the `Inbound` model; the installer sends those fields as strings, not nested JSON objects.
