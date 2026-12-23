# Deployment

Woodroom is live at https://woodroom.subcult.tv/ since 2026-11-21. The owner
authorized the public deployment, including public playback of the
collection's supported audio. Since 2026-11-22 the audio is served from our own
copy of the originals (ADR 0004).

## Where it runs

| Item | Value |
| --- | --- |
| Host | The production server, Compose project `woodroom` in `$DATA_ROOT/woodroom` (`WOODROOM_STACK` in `scripts/deploy.sh`) |
| Services | `db` (PostgreSQL 17), `core` (the pin in `deploy/archive-core.env`), `web` (`woodroom-web:<main commit>`), `operator` profile for jobs |
| Networks | `core` 10.254.80.0/24 and `api` 10.254.81.0/24, both internal; `web` also joins `projects`, where Caddy reaches it as `woodroom-web` |
| Audio | `media/dj-screw-discography-local/<identifier>/<file>`, 6,294 MP3s (58.2 GB), mounted read-only at `/media` in `core` and `operator`. No recovery copy: recovery is downloading again |
| Collections | `VHNESS_COLLECTIONS=dj-screw-discography,dj-screw-discography-local`. The site uses the `local_preserve` collection; the `source_stream` one stays for rollback |
| Configuration | `.env` (`ARCHIVE_ENGINE_IMAGE`, `WEB_IMAGE`); secrets in `runtime/` (mode 600 except the PostgreSQL password file) |
| nginx | `nginx.conf` beside the compose file replaces the image's config: it proxies `/api` to `woodroom-core`, because another app already answers to `api` on `projects` |
| Edge | Caddy site `sites/woodroom.Caddyfile`, imported at the end of the main Caddyfile; the tunnel's `*.subcult.tv` rule already reaches Caddy |
| Monitoring | Monitoring-host blackbox probes of `/` and `/api/version`; alert `WoodroomDown` (`alerts/woodroom.yml`) |

The core runs with `ARKHIV_PUBLIC=0`, like Lineage. Caddy allows only `GET` and
`HEAD`, `/api/version`, `/api/source-catalog/v1/*`, and playback resolution and
reviewed media (`.../representations/*/resolve` and `.../media`) with
`action=play`; every other API path returns 404.

## Automatic deploys

`woodroom-deploy.timer` on the production server runs `scripts/deploy.sh` every hour from the
checkout in `/srv/apps/woodroom`. When `main` has moved it builds the web image,
backs up the database to `backups/auto-*.dump` (the ten newest are kept), runs
the migrations, swaps the web image and the core pin together, and checks the
page and the core version. Arkhiv's consumer registry lists this repository, so
new engine and viewer releases arrive as pull requests, merge when the checks
pass and go live with the next run.

```bash
sudo systemctl start woodroom-deploy.service   # deploy now
journalctl -u woodroom-deploy.service -n 50    # what the last run did
```

If a deploy fails, the previous images come back and the revision is recorded in
`runtime/failed-revision`. Later runs skip it until `main` moves or that file is
deleted. Migrations are not undone; restore the dump if one must be.

The timer does not touch `compose.yml` or `nginx.conf` in the stack folder.
To stop automatic deploys: `sudo systemctl disable --now woodroom-deploy.timer`.
To go back to an older build, stop the timer first, then follow the steps below.

## Deploy by hand

From a checkout of `main` on the development host:

```bash
rev=$(git rev-parse HEAD)
docker build --network=host -f web/Dockerfile \
  --label org.opencontainers.image.revision=$rev \
  --label org.opencontainers.image.source=https://github.com/subculture-collective/dj-screw \
  -t woodroom-web:$rev web
docker run --rm --network none --entrypoint nginx woodroom-web:$rev -t
docker save woodroom-web:$rev | ssh "$PRODUCTION_HOST" docker load
```

Then on the production server, record the previous image, switch and check:

```bash
cd $DATA_ROOT/woodroom
cp .env .env.before-$rev
sed -i "s/^WEB_IMAGE=.*/WEB_IMAGE=woodroom-web:$rev/" .env
docker compose -p woodroom up -d web
curl -fsS https://woodroom.subcult.tv/ | grep -c '<title>Woodroom'
```

Roll back by restoring the saved `.env` and running `up -d web` again.

## Upgrade the core

Take a backup first (`docker compose -p woodroom exec db pg_dump -U arkhiv -Fc arkhiv > backups/woodroom-$(date -u +%Y%m%dT%H%M%SZ).dump`),
set `ARCHIVE_ENGINE_IMAGE` to the new pin, run
`docker compose -p woodroom --profile operator run --rm operator migrate`, then
`docker compose -p woodroom up -d core`.

## Catalog jobs

Run engine commands through the `operator` profile, which can reach Internet
Archive:

```bash
cd $DATA_ROOT/woodroom
op() { docker compose -p woodroom --profile operator run --rm -T operator "$@"; }
op discover-catalog --collection dj-screw-discography-local --pages 1 --items 100 --delay 1s --timeout 10m
op review-source-audio-batch --collection dj-screw-discography-local --items 100 --timeout 30m \
  --recovery-receipt /receipts/RECEIPT.json --notes "..."
```

Discovery and reviews resume from the database. The database holds only
metadata imported from Internet Archive and the playback reviews; it can be
rebuilt from the collection, but take a dump before upgrades.

## Self-hosted audio

The engine plays an item only when every selected track is on disk with the
size and MD5 of the retained source snapshot and the size and SHA-256 of the
checksum receipt. To add or refresh audio, on the production server:

```bash
cd $DATA_ROOT/woodroom
python3 -I inputs/mirror_audio.py media/dj-screw-discography-local     # scripts/mirror_audio.py
python3 -I inputs/source_audio_receipt.py --collection dj-screw-discography-local \
  --root media/dj-screw-discography-local --host "$(hostname)" \
  --output runtime/receipts/dj-screw-local-receipt-$(date -u +%Y-%m-%d).json  # from Arkhiv's scripts/
op review-source-audio-batch --collection dj-screw-discography-local --items 100 --timeout 30m \
  --recovery-receipt /receipts/dj-screw-local-receipt-YYYY-MM-DD.json --notes "..."
```

The mirror keeps only files that match Internet Archive's size and MD5 and
resumes where it stopped. The receipt is written over the primary copy: by the
owner's decision there is no independent copy, so its hash in each review
records the files' checksums, and recovery means running the mirror again.
Items with a missing or changed file stay unplayable and are retried after an
hour. The budget (75 GB) covers the collection folder; the reserve (50 GiB) is
free space `$DATA_ROOT` must keep. Raise them only with `review-budget`.

Roll back to streaming by deploying a frontend whose `brand.collection` is
`dj-screw-discography`; that collection keeps its reviews.
