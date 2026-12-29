#!/usr/bin/env bash
# Checks bolo-edge (deploy/Caddyfile.edge) in front of stub backends, and who is on which network in compose.prod.yml:
# routing, headers, caching, compression, the https redirect, a forged X-Forwarded-For and WebSockets.
# Usage: bash deploy/test-edge.sh   (needs Docker; touches only its own bolo-edge-test-* containers and network)
set -euo pipefail
cd "$(dirname "$0")"

T="bolo-edge-test-$$"
cleanup() { docker rm -f "$T" "$T-stub" >/dev/null 2>&1 || true; docker network rm "$T" >/dev/null 2>&1 || true; }
trap cleanup EXIT
docker network create "$T" >/dev/null
docker run -d --name "$T-stub" --network "$T" --network-alias bolo-api --network-alias bolo-web \
  -v "$PWD/test/stub.mjs:/stub.mjs:ro" node:22-alpine node /stub.mjs >/dev/null
docker run -d --name "$T" --network "$T" --network-alias bolo-edge -m 48m -p 127.0.0.1::8080 \
  -v "$PWD/Caddyfile.edge:/etc/caddy/Caddyfile:ro" caddy:2.11.9-alpine >/dev/null
BASE="http://$(docker port "$T" 8080/tcp | head -1)"
for _ in $(seq 1 50); do curl -fs -o /dev/null "$BASE/" && break; sleep 0.2; done

fails=0
check() { # name, expected, actual
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: want '$2', got '$3'"; fails=$((fails + 1)); fi
}
header() { local p="$1" h="$2"; shift 2; curl -s -D - -o /dev/null "$@" "$BASE$p" | tr -d '\r' | grep -i "^$h:" | cut -d' ' -f2- | paste -sd'|' - || true; }
seen() { local p="$1" h="$2"; shift 2; curl -s "$@" "$BASE$p" | python3 -c "import json,sys; print(json.load(sys.stdin)['headers'].get('$h','(none)'))"; }
backend() { curl -s "$BASE$1" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['backend'], d['url'])"; }

echo "Routing"
check "/api/* goes to bolo-api" "api /api/me?x=1" "$(backend '/api/me?x=1')"
check "/ws/* goes to bolo-api" "api /ws/talk/1" "$(backend /ws/talk/1)"
check "/ goes to bolo-web" "web /" "$(backend /)"
check "anything else goes to bolo-web" "web /apiary" "$(backend /apiary)"

echo "Security headers"
for p in / /api/me /privacy /sw.js; do
  check "HSTS on $p" "max-age=31536000" "$(header $p Strict-Transport-Security)"
  check "nosniff on $p" "nosniff" "$(header $p X-Content-Type-Options)"
  check "Referrer-Policy on $p" "strict-origin-when-cross-origin" "$(header $p Referrer-Policy)"
  check "X-Frame-Options on $p" "DENY" "$(header $p X-Frame-Options)"
  check "Permissions-Policy on $p" "microphone=(self), camera=(), geolocation=()" "$(header $p Permissions-Policy)"
  check "no Server header on $p" "" "$(header $p Server)"
done

echo "Caching"
check "HTML keeps its Cache-Control and gains no-transform" "s-maxage=31536000, no-transform" "$(header /privacy Cache-Control)"
check "HTML without a Cache-Control gets no-transform" yes "$(header /bare Cache-Control | grep -q no-transform && echo yes || echo no)"
check "sw.js" "private, no-cache" "$(header /sw.js Cache-Control)"
check "worklets" "private, no-cache" "$(header /worklets/pcm-capture.js Cache-Control)"
check "_next/static stays immutable" "public, max-age=31536000, immutable" "$(header /_next/static/a.js Cache-Control)"
check "API Cache-Control is untouched" "no-store" "$(header /api/me Cache-Control)"

echo "Compression (Caddy skips a response that already says no-transform, so the order matters)"
check "HTML is gzipped for gzip, br" gzip "$(header /privacy Content-Encoding -H 'Accept-Encoding: gzip, br')"
check "HTML is zstd when offered" zstd "$(header /privacy Content-Encoding -H 'Accept-Encoding: zstd')"
check "compressed HTML still says no-transform" "s-maxage=31536000, no-transform" "$(header /privacy Cache-Control -H 'Accept-Encoding: gzip, br')"
check "already-gzipped HTML passes through once" "gzip" "$(header /gzipped Content-Encoding -H 'Accept-Encoding: gzip')"
check "the page arrives unmodified" "$(curl -s "$BASE/privacy" | shasum | cut -c1-12)" "$(curl -s --compressed "$BASE/privacy" | shasum | cut -c1-12)"
check "the email is in the page" yes "$(curl -s --compressed "$BASE/privacy" | grep -q 'mailto:someone@example.com' && echo yes || echo no)"

echo "http to https"
redirect() { curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: bolo.eliooo.org' "$@"; }
check "http is sent to https, same host and URI" "301 https://bolo.eliooo.org/x/y?a=1&b=2" "$(redirect -H 'X-Forwarded-Proto: http' "$BASE/x/y?a=1&b=2")"
check "https is not redirected" "200 " "$(redirect -H 'X-Forwarded-Proto: https' "$BASE/")"
check "no X-Forwarded-Proto is not redirected" "200 " "$(redirect "$BASE/")"
check "the API is told https" https "$(seen /api/me x-forwarded-proto -H 'X-Forwarded-Proto: https')"

echo "Client address (guest limits)"
check "the API sees CF-Connecting-IP" 203.0.113.7 "$(seen /api/session x-forwarded-for -H 'CF-Connecting-IP: 203.0.113.7')"
check "a forged X-Forwarded-For has no effect" 203.0.113.7 "$(seen /api/session x-forwarded-for -H 'X-Forwarded-For: 6.6.6.6, 203.0.113.7' -H 'CF-Connecting-IP: 203.0.113.7')"
check "two forged X-Forwarded-For headers have no effect" 203.0.113.7 "$(seen /api/session x-forwarded-for -H 'X-Forwarded-For: 6.6.6.6' -H 'X-Forwarded-For: 7.7.7.7' -H 'CF-Connecting-IP: 203.0.113.7')"
check "without CF-Connecting-IP a forged one is dropped" no "$(seen /api/session x-forwarded-for -H 'X-Forwarded-For: 6.6.6.6' | grep -q '6\.6\.6\.6' && echo yes || echo no)"

echo "WebSocket"
ws() { docker exec "$T-stub" node -e "
  const w = new WebSocket('ws://bolo-edge:8080/ws/$1'); const done = (s) => { console.log(s); process.exit(); };
  w.onopen = () => w.send('hi'); w.onmessage = (e) => done(e.data); w.onerror = () => done('refused'); setTimeout(() => done('timeout'), 5000);"; }
check "a frame goes there and back" yes "$(ws talk/1 | grep -q '^hi from ' && echo yes || echo no)"
check "a refused upgrade stays refused" refused "$(ws refused)"
check "an upgrade answers 101" 101 "$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$BASE/ws/talk/1" || true)"

echo "Under load, inside the 48 MB cap"
seq 1 1500 | xargs -P 40 -n 25 sh -c 'for i; do printf "url = %s/privacy\noutput = /dev/null\n" "$0"; done | curl -s --compressed -K - ' "$BASE" || true
check "not killed for memory" "false true" "$(docker inspect "$T" --format '{{.State.OOMKilled}} {{.State.Running}}')"
docker stats --no-stream --format '      memory {{.MemUsage}}' "$T"

echo "compose.prod.yml"
conf="$(mktemp -d)"; cp compose.prod.yml "$conf/compose.yml"; cp bolo.env.example "$conf/bolo.env"
compose="$(cd "$conf" && IMAGE_TAG=x docker compose --env-file bolo.env -p bolo -f compose.yml config --format json)"
facts() { python3 -c "
import json,sys
c = json.load(sys.stdin); s = c['services']; on = lambda n: ' '.join(sorted(k for k, v in s.items() if n in v['networks']))
print($1)" <<<"$compose"; }
check "only bolo-edge is on web_edge" "bolo-edge" "$(facts "on('web_edge')")"
check "the app network" "bolo-api bolo-edge bolo-web" "$(facts "on('bolo_app')")"
check "the database is alone with bolo-api" "bolo-api bolo-db" "$(facts "on('bolo_internal')")"
check "bolo_app can reach out, bolo_internal can't" "False True" "$(facts "c['networks']['bolo_app'].get('internal', False), c['networks']['bolo_internal'].get('internal', False)")"
check "no published ports" "[]" "$(facts "[k for k, v in s.items() if v.get('ports')]")"
check "every service has a memory cap and log limits" "[]" "$(facts "[k for k, v in s.items() if not v.get('mem_limit') or 'max-size' not in v.get('logging', {}).get('options', {})]")"
# A loose tag (17-alpine) is shared with the VM's other apps: pulling it here moves it under them.
check "shared images have an exact version" "[]" "$(facts "[k for k, v in s.items() if not v['image'].startswith('bolo-') and v['image'].split(':')[-1].split('-')[0].count('.') < 1 + (k == 'bolo-edge')]")"
check "the volumes keep their names" "bolo_bolo_media bolo_bolo_pgdata" "$(facts "' '.join(sorted(v['name'] for v in c['volumes'].values()))")"

echo
if [[ "$fails" -eq 0 ]]; then echo "all checks passed"; else echo "$fails check(s) failed"; exit 1; fi
