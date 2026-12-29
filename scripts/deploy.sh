#!/usr/bin/env bash
# Build both images locally for linux/amd64, ship them over SSH and restart Bolo on the shared VM.
# Usage: scripts/deploy.sh [sha]   Deploys that commit (default HEAD), built from a clean detached copy of it (so work in
#        progress in this tree can never leak into an image, and the tag always means exactly that commit).
#        SKIP_SMOKE=1 leaves out the public smoke test (only for a deploy before DNS points at the VM).
#        To roll back, don't pass an old sha here — see docs/RUNBOOK.md → Rollback (it reuses the image on the VM).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/box.sh

# An explicit commit (scripts/ship.sh passes the one CI checked) or HEAD.
SHA="$(git rev-parse --short "${1:-HEAD}")"
# The VM is shared with Clinioo, whose own deploys need 2 GB free. Checked again after the images are on it.
SPACE='free=$(df -Pm / | awk "NR==2 {print \$4}"); [ "$free" -ge 2048 ] || { echo "only $free MB free on /; need 2048"; exit 1; }'
box "test -f /opt/web-sites/bolo/bolo.env || { echo 'missing /opt/web-sites/bolo/bolo.env (see deploy/bolo.env.example)'; exit 1; }; $SPACE"

echo "==> Building $SHA (clean copy of the commit)"
BUILD="$(mktemp -d)/bolo-$SHA"
git worktree add --detach -q "$BUILD" "$SHA"
trap 'git worktree remove --force "$BUILD" >/dev/null 2>&1 || true' EXIT
# Its own node_modules from pnpm's local store (a symlink would make Next trace files outside the copy).
(cd "$BUILD/web" && pnpm install --frozen-lockfile --prefer-offline --silent)
(cd "$BUILD/api" && ./gradlew bootJar -q --console=plain)
(cd "$BUILD/web" && pnpm build > /dev/null)
docker buildx build --platform linux/amd64 -t "bolo-api:$SHA" --load "$BUILD/api"
docker buildx build --platform linux/amd64 -t "bolo-web:$SHA" --load "$BUILD/web"

echo "==> Shipping images"
docker save "bolo-api:$SHA" "bolo-web:$SHA" | gzip -1 | box 'gunzip | docker load'
scp -q -o BatchMode=yes -i "$BOX_KEY" "$BUILD/deploy/compose.prod.yml" "$BOX_HOST:/opt/web-sites/bolo/compose.yml"
scp -q -o BatchMode=yes -i "$BOX_KEY" "$BUILD/deploy/Caddyfile.edge" "$BOX_HOST:/opt/web-sites/bolo/Caddyfile.new"

echo "==> Starting"
box "set -e; $SPACE; cd /opt/web-sites/bolo
  PREV=\$(cat TAG 2>/dev/null || true)
  # Written in place: bolo-edge mounts this one file, and reads it only when it starts.
  if cmp -s Caddyfile.new Caddyfile; then EDGE_CHANGED=; else EDGE_CHANGED=1; cat Caddyfile.new > Caddyfile; fi
  IMAGE_TAG=$SHA docker compose --env-file bolo.env -p bolo -f compose.yml up -d --remove-orphans
  [ -z \"\$EDGE_CHANGED\" ] || docker restart bolo-edge >/dev/null
  for i in \$(seq 1 60); do
    if docker exec bolo-edge wget -T 3 -qO- http://127.0.0.1:8080/api/actuator/health 2>/dev/null | grep -q UP \
       && docker exec bolo-edge wget -T 3 -qO- http://127.0.0.1:8080/ >/dev/null 2>&1; then break; fi
    sleep 2
    if [ \$i = 60 ]; then echo 'Bolo did not become healthy'; docker logs --tail 40 bolo-api; exit 1; fi
  done
  echo $SHA > TAG
  # Keep the current and previous tags for rollback; remove older Bolo images only, never another tenant's.
  # A redeploy of the same sha keeps the true previous tag (PREV is only advanced when the sha changes).
  if [ \"\$PREV\" = '$SHA' ]; then PREV=\$(cat PREV_TAG 2>/dev/null || true); else echo \"\$PREV\" > PREV_TAG; fi
  for repo in bolo-api bolo-web; do
    docker images \"\$repo\" --format '{{.Tag}}' | grep -v -x -e '$SHA' -e \"\$PREV\" -e '<none>' | xargs -r -I{} docker rmi \"\$repo:{}\" >/dev/null || true
  done
  free -m | awk '/Mem:/ {print \"VM memory available: \" \$7 \" MB\"}'"
echo "==> Deployed $SHA"
if [[ "${SKIP_SMOKE:-}" == 1 ]]; then echo "public smoke test skipped"; else scripts/smoke.sh; fi
