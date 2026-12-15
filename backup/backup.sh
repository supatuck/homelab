#!/bin/bash
# Weekly host-side backup: consistent db dumps + an rsync mirror of the
# homelab tree to the NAS share. Run as root from /etc/cron.d/homelab-backup
# -- root because several data dirs (postgres, npm certs) are unreadable
# otherwise. The NAS syncs /mnt/media/backups to B2 on its own; nothing here
# uploads offsite.

# bash, not sh: /bin/sh is dash, which has no pipefail. Without it a failing
# `docker exec ... | zstd` still exits 0 on zstd's success and writes a 13-byte
# empty archive that looks exactly like a real dump.
set -euo pipefail

REPO=/opt/homelab
DEST=/mnt/media/backups
MIRROR="$DEST/homelab"
DUMPS="$DEST/dumps/$(date +%F)"
KEEP_DUMPS=8
CONF=/root/.config/homelab-backup/backup.conf

log() { echo "$(date '+%F %T') $*"; }

# Failure alert: any non-zero exit (set -e, FATAL, lock held) pushes one ntfy
# message via host/notify.sh, which reads its token from
# ~/.config/homelab/ntfy.env (root's, under cron) and always exits 0 -- a down ntfy can
# never turn a good backup into a failed one.
notify_fail() {
  [ "$1" -eq 0 ] && return 0
  timeout 30 "$REPO/host/notify.sh" "Homelab backup FAILED" \
    "backup.sh exited $1 on $(hostname). See /var/log/homelab-backup.log" high || true
}
trap 'notify_fail $?' EXIT

# One run at a time.
exec 9>/run/homelab-backup.lock
flock -n 9 || { log "another run holds the lock; exiting"; exit 1; }

# The share must actually be mounted, or rsync would fill the local disk
# through the empty mountpoint directory.
mountpoint -q /mnt/media || { log "FATAL: /mnt/media not mounted"; exit 1; }
mkdir -p "$MIRROR" "$DEST/dumps"

log "=== backup start ==="

# --- consistent db dumps ----------------------------------------------------
# sqlite's online .backup needs real file locking, which CIFS cannot promise:
# dump everything to local disk first, copy to the NAS after.
STAGING=$(mktemp -d /var/tmp/homelab-backup.XXXXXX)
trap 'rc=$?; rm -rf "$STAGING"; notify_fail $rc' EXIT
mkdir -p "$STAGING/pg" "$STAGING/sqlite"

# postgres: pg_dump inside each db container; credentials resolve there.
# A container that is simply gone means the stack changed: warn and carry on,
# so one dropped service cannot take the mirror below down with it. A dump
# that fails on a container that IS running stays fatal.
for db in gitea-db calagopus-db jellystat-db authentik-db; do
  if ! docker inspect "$db" >/dev/null 2>&1; then
    log "WARN: $db not present, skipping dump"
    continue
  fi
  docker exec "$db" sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
    | zstd -q -3 -o "$STAGING/pg/$db.sql.zst"
done
# bitmagnet grows large but is rebuildable from DHT; the weekly
# cadence of this script is the cap on how often it is dumped. It sets no
# POSTGRES_USER, hence the explicit -U postgres.
# A failed bitmagnet dump is NOT fatal: one corrupt row makes pg_dump fail,
# and if that aborts the run before the mirror, nothing gets backed up at all
# until someone notices. The crawler index can be rebuilt; everything after
# this line cannot.
if docker inspect bitmagnet-db >/dev/null 2>&1; then
  if ! docker exec bitmagnet-db pg_dump -U postgres -d bitmagnet \
       | zstd -q -3 -o "$STAGING/pg/bitmagnet.sql.zst"; then
    rm -f "$STAGING/pg/bitmagnet.sql.zst"
    log "WARN: bitmagnet dump failed; continuing without it"
    timeout 30 "$REPO/host/notify.sh" "Backup: bitmagnet dump failed" \
      "The weekly backup carried on without the bitmagnet database dump. See /var/log/homelab-backup.log" high || true
  fi
else
  log "WARN: bitmagnet-db not present, skipping dump"
fi
# dispatcharr is an all-in-one image with Postgres inside; its role/db names
# are the image defaults (not in the exec env), the password is from
# dispatcharr/secrets.env.
if docker inspect dispatcharr >/dev/null 2>&1; then
  docker exec dispatcharr sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h /var/run/postgresql -U dispatch -d dispatcharr' \
    | zstd -q -3 -o "$STAGING/pg/dispatcharr.sql.zst"
else
  log "WARN: dispatcharr not present, skipping dump"
fi
# immich: pg_dumpall as Immich's backup docs prescribe (the restore path
# needs roles and the vector extensions). Immich also writes its own daily
# dumps to /mnt/media/immich/backups on the NAS; this one rides the NAS's
# offsite sync with the rest of the dumps.
if docker inspect immich-postgres >/dev/null 2>&1; then
  docker exec immich-postgres pg_dumpall --clean --if-exists -U postgres \
    | zstd -q -3 -o "$STAGING/pg/immich.sql.zst"
else
  log "WARN: immich-postgres not present, skipping dump"
fi

# sqlite: online .backup straight off the live files. Same rule as the pg
# dumps -- a path that has gone away is drift (warn), a .backup that errors on
# a file that IS there is fatal. sqlite3 does not fail on a missing file, it
# helpfully creates an empty one, so the -f test has to come first.
sqlite_dump() {
  if [ ! -f "$1" ]; then
    log "WARN: $1 not present, skipping dump"
    return 0
  fi
  sqlite3 "$1" ".backup '$2'"
}
sqlite_dump "$REPO/vaultwarden/data/db.sqlite3"           "$STAGING/sqlite/vaultwarden.sqlite3"
sqlite_dump "$REPO/uptime-kuma/data/kuma.db"              "$STAGING/sqlite/kuma.db"
sqlite_dump "$REPO/npm/data/database.sqlite"              "$STAGING/sqlite/npm.sqlite"
sqlite_dump "$REPO/jellyfin/config/data/data/jellyfin.db" "$STAGING/sqlite/jellyfin.db"
sqlite_dump "$REPO/tunarr/data/db.db"                     "$STAGING/sqlite/tunarr.db"
sqlite_dump "$REPO/houndarr/data/houndarr.db"             "$STAGING/sqlite/houndarr.db"
sqlite_dump "$REPO/wizarr/data/database/database.db"      "$STAGING/sqlite/wizarr.db"
sqlite_dump "$REPO/pinchflat/config/db/pinchflat.db"      "$STAGING/sqlite/pinchflat.db"
sqlite_dump "$REPO/cleanuparr/config/cleanuparr.db"       "$STAGING/sqlite/cleanuparr.db"
sqlite_dump "$REPO/cleanuparr/config/users.db"            "$STAGING/sqlite/cleanuparr-users.db"
sqlite_dump "$REPO/ntfy/lib/user.db"                      "$STAGING/sqlite/ntfy-user.db"
sqlite_dump "$REPO/audiobookshelf/config/absdatabase.sqlite" "$STAGING/sqlite/audiobookshelf.sqlite"
sqlite_dump "$REPO/audiobookrequest/config/db.sqlite"     "$STAGING/sqlite/audiobookrequest.sqlite"

rm -rf "$DUMPS"
mkdir -p "$DUMPS"
cp -r "$STAGING/pg" "$STAGING/sqlite" "$DUMPS/"
log "dumps done: $(du -sh "$DUMPS" | cut -f1)"

# Retention: the newest KEEP_DUMPS dated dump dirs survive.
ls -1d "$DEST/dumps"/*/ | sort | head -n -"$KEEP_DUMPS" | xargs -r rm -rf

# --- mirror -----------------------------------------------------------------
# CIFS cannot hold ownership or modes (the mount forces uid/gid), so none are
# preserved; RESTORE.md covers re-owning on the way back. Excludes match what
# the previous backup tool skipped: rebuildable artwork, caches, models. Raw postgres
# data dirs are excluded because they are torn while the db runs -- the dumps
# above are the restore path. The last three are symlink farms CIFS refuses.
RSYNC_RC=0
rsync -rlt --delete --delete-excluded \
  --exclude '/.compose-check/' \
  --exclude '/jellyfin/config/cache/' \
  --exclude '/jellyfin/cache/' \
  --exclude '/jellyfin/config/data/metadata/' \
  --exclude '/jellyfin/config/data/transcodes/' \
  --exclude '/tdarr/transcode_cache/' \
  --exclude '/tunarr/data/data.ms/' \
  --exclude '/tunarr/data/cache/' \
  --exclude '/tunarr/data/logs/' \
  --exclude '/tunarr/data/streams/' \
  --exclude '/npm/data/logs/' \
  --exclude '/bitmagnet/db/' \
  --exclude '/gitea/db/' \
  --exclude '/calagopus/postgres/' \
  --exclude '/whisper/models/' \
  --exclude '/ntfy/cache/' \
  --exclude '/dispatcharr/data/db/' \
  --exclude '/dispatcharr/data/cache/' \
  --exclude '/dispatcharr/data/logs/' \
  --exclude '/jellystat/db/' \
  --exclude '/authentik/db/' \
  --exclude '/backrest/cache/' \
  --exclude '/backrest/restore/' \
  --exclude '/scrutiny/influxdb/' \
  --exclude '/backup/nightly-dumps.new/' \
  --exclude '/audiobookshelf/metadata/cache/' \
  --exclude '/audiobookshelf/metadata/logs/' \
  --exclude '/audiobookshelf/metadata/streams/' \
  --exclude '/immich/postgres/' \
  --exclude '/immich/thumbs/' \
  --exclude '/immich/encoded-video/' \
  --exclude '/immich/model-cache/' \
  "$REPO"/ "$MIRROR"/ || RSYNC_RC=$?

case $RSYNC_RC in
  0)     log "mirror done" ;;
  23|24) log "mirror done, some files skipped/vanished mid-copy (rc=$RSYNC_RC)"; RSYNC_RC=0 ;;
  *)     log "FATAL: rsync failed rc=$RSYNC_RC"; exit "$RSYNC_RC" ;;
esac

# --- dead-man switch --------------------------------------------------------
# Reaches this line only on success. PUSH_URL (a Kuma push monitor) comes
# from backup.conf; unset means the switch is not wired up yet.
if [ -f "$CONF" ]; then . "$CONF"; fi
if [ -n "${PUSH_URL:-}" ]; then
  curl -fsS -o /dev/null "$PUSH_URL" || log "WARN: kuma push failed"
fi

log "=== backup complete ==="
