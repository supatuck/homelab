#!/bin/bash
# Nightly consistent database dumps for the restic snapshot (the Backrest
# plan that runs a little later, e.g. dumps 01:30, snapshot 02:15). Runs from
# the login user's crontab -- no root needed: everything goes through the
# Docker API. Install with `crontab -e`:
#   30 1 * * * /opt/homelab/backup/nightly-dumps.sh >>/opt/homelab/backup/nightly-dumps.log 2>&1 Dumps land UNCOMPRESSED in
# ./backup/nightly-dumps (restic compresses and deduplicates them itself, and
# compressed files would defeat the deduplication) and are overwritten every
# night; the history lives in the restic snapshots.
# Not dumped here: bitmagnet (huge, rebuildable; weekly in backup.sh) and
# immich (writes its own daily dumps to the NAS).
set -uo pipefail
REPO=/opt/homelab
OUT="$REPO/backup/nightly-dumps"
NEW="$OUT.new"
fail=""
log() { echo "$(date '+%F %T') $*"; }

rm -rf "$NEW"; mkdir -p "$NEW/pg" "$NEW/sqlite"

pg() { # name, container, command run inside it
  docker inspect "$2" >/dev/null 2>&1 || { log "WARN: $2 not present"; return 0; }
  if docker exec "$2" sh -c "$3" > "$NEW/pg/$1.sql" && [ -s "$NEW/pg/$1.sql" ]; then :; else
    rm -f "$NEW/pg/$1.sql"; fail="$fail $1"; log "FAIL: $1"
  fi
}
pg gitea       gitea-db     'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
pg calagopus   calagopus-db 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
pg jellystat   jellystat-db 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
pg authentik   authentik-db 'pg_dump -U authentik -d authentik'
pg dispatcharr dispatcharr  'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h /var/run/postgresql -U dispatch -d dispatcharr'

# sqlite: online .backup in a throwaway container running as root, because
# several of these files are not readable by the login user. Paths are
# relative to the repo; a file that is gone is skipped.
docker run --rm -i --user 0:0 -v "$REPO:/repo" -v "$NEW/sqlite:/out" --entrypoint sh keinos/sqlite3:latest -s <<'IN' || fail="$fail sqlite"
rc=0
while read -r src dst; do
  [ -f "/repo/$src" ] || { echo "WARN: $src not present"; continue; }
  sqlite3 "/repo/$src" ".timeout 30000" ".backup '/out/$dst'" || { echo "FAIL: $src"; rc=1; }
done <<LIST
vaultwarden/data/db.sqlite3 vaultwarden.sqlite3
uptime-kuma/data/kuma.db kuma.db
npm/data/database.sqlite npm.sqlite
jellyfin/config/data/data/jellyfin.db jellyfin.db
tunarr/data/db.db tunarr.db
houndarr/data/houndarr.db houndarr.db
wizarr/data/database/database.db wizarr.db
pinchflat/config/db/pinchflat.db pinchflat.db
cleanuparr/config/cleanuparr.db cleanuparr.db
cleanuparr/config/users.db cleanuparr-users.db
ntfy/lib/user.db ntfy-user.db
audiobookshelf/config/absdatabase.sqlite audiobookshelf.sqlite
audiobookrequest/config/db.sqlite audiobookrequest.sqlite
sonarr/config/sonarr.db sonarr.db
sonarr4k/config/sonarr.db sonarr4k.db
radarr/config/radarr.db radarr.db
radarr4k/config/radarr.db radarr4k.db
prowlarr/config/prowlarr.db prowlarr.db
LIST
chmod -R a+rX /out
exit $rc
IN

if [ -n "$fail" ]; then
  log "nightly dumps FAILED:$fail (previous dumps kept)"
  timeout 30 "$REPO/host/notify.sh" "Nightly dumps failed" "backup/nightly-dumps.sh:$fail. Previous dumps kept; see backup/nightly-dumps.log" high || true
  docker run --rm --user 0:0 -v "$REPO/backup:/b" --entrypoint rm keinos/sqlite3:latest -rf /b/nightly-dumps.new
  exit 1
fi
docker run --rm --user 0:0 -v "$REPO/backup:/b" --entrypoint sh keinos/sqlite3:latest -c 'rm -rf /b/nightly-dumps && mv /b/nightly-dumps.new /b/nightly-dumps'
log "nightly dumps done: $(du -sh "$OUT" | cut -f1)"
