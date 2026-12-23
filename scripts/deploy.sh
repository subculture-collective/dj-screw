#!/bin/sh
# Hourly job on the production server: deploy main when it has moved. Backs up
# the database, builds the web image, migrates, swaps both images and checks the
# result. A failed deploy restores the previous images and that revision is not
# retried.
set -eu
cd "$(dirname "$0")/.."
stack=${WOODROOM_STACK:-/mnt/spektr/server/data/woodroom}
compose() { docker compose --project-directory "$stack" -f "$stack/compose.yml" -p woodroom "$@"; }
setting() { sed -n "s/^$1=//p" "$stack/.env"; }

git pull --quiet --ff-only
revision=$(git rev-parse HEAD)
engine=$(sed -n 's/^ARCHIVE_ENGINE_IMAGE=//p' deploy/archive-core.env)
version=$(python3 -c 'import json; print(json.load(open("deploy/core-release.json"))["version"])')
image=woodroom-web:$revision
failed=$stack/runtime/failed-revision

if [ "$(setting WEB_IMAGE)" = "$image" ] && [ "$(setting ARCHIVE_ENGINE_IMAGE)" = "$engine" ]; then exit 0; fi
if [ "$revision" = "$(cat "$failed" 2>/dev/null)" ]; then
  echo "revision $revision failed before; fix main or delete $failed to retry" >&2
  exit 1
fi

docker build --quiet --network=host -f web/Dockerfile \
  --label "org.opencontainers.image.revision=$revision" \
  --label org.opencontainers.image.source=https://github.com/subculture-collective/dj-screw \
  -t "$image" web
docker pull --quiet "$engine"

umask 077
dump=$stack/backups/auto-$(date -u +%Y%m%dT%H%M%SZ)
compose exec -T db pg_dump -U arkhiv -Fc arkhiv > "$dump.partial" < /dev/null
mv "$dump.partial" "$dump.dump"
# Keep the ten newest automatic dumps; dumps made by hand have other names.
find "$stack/backups" -name 'auto-*.dump' | sort -r | tail -n +11 | xargs -r rm --

# The swap runs in a function so a failure anywhere in it reaches the rollback.
swap() {
  compose --profile operator run --rm -T operator migrate < /dev/null &&
    compose up -d --wait --wait-timeout 180 core web &&
    sleep 12 && # nginx caches the core's address for 10 seconds
    docker exec woodroom-web wget -qO- http://127.0.0.1/api/version | grep -qF "\"$version\"" &&
    docker exec woodroom-web wget -qO- http://127.0.0.1/ | grep -q '<title>Woodroom'
}

cp -p "$stack/.env" "$stack/.env.previous"
sed -i "s|^WEB_IMAGE=.*|WEB_IMAGE=$image|; s|^ARCHIVE_ENGINE_IMAGE=.*|ARCHIVE_ENGINE_IMAGE=$engine|" "$stack/.env"
if ! swap; then
  echo "revision $revision failed; restoring the previous images" >&2
  cp -p "$stack/.env.previous" "$stack/.env"
  echo "$revision" > "$failed"
  compose up -d --wait core web
  exit 1
fi
rm -f "$failed"
echo "deployed $revision with core $version"
