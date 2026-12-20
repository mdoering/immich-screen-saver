#!/bin/sh
# Throwaway: starts an HTTP (8765) and a self-signed HTTPS (8766) server for the host probe.
# Stop with Ctrl-C.
set -eu

HOSTNAME_LOCAL="$(scutil --get LocalHostName)"
LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
DIR="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$DIR"' EXIT INT TERM

echo '{"version":"spike"}' > "$DIR/version.json"
openssl req -x509 -newkey rsa:2048 -nodes -days 7 \
    -subj "/CN=${HOSTNAME_LOCAL}.local" \
    -keyout "$DIR/key.pem" -out "$DIR/cert.pem" 2>/dev/null

cd "$DIR"
python3 -m http.server 8765 --bind 0.0.0.0 >/dev/null 2>&1 &
python3 - <<'PY' >/dev/null 2>&1 &
import http.server, ssl
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("cert.pem", "key.pem")
srv = http.server.ThreadingHTTPServer(("0.0.0.0", 8766), http.server.SimpleHTTPRequestHandler)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY

cat <<URLS
Servers running (Ctrl-C to stop). Paste these into the Probe's Options, one per line:

http://${LAN_IP:-<LAN-IP>}:8765/version.json
http://${HOSTNAME_LOCAL}.local:8765/version.json
https://${HOSTNAME_LOCAL}.local:8766/version.json
https://your-immich.example/api/server/version

Replace the last line with your own server's /api/server/version URL.
URLS
wait
