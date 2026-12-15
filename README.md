# homelab

> **Template notice.** This is a sanitized snapshot of a real, running stack.
> Placeholders to make your own before it will run: `example.com` (your
> domain), `192.0.2.x` addresses (RFC 5737 documentation range; substitute
> your LAN, including the NAS address in `host/docker-wait-media`), the
> `/opt/homelab` paths in `backup/` and `collections/`, every value in
> `.env.example` (copy to `.env`, fill in, never commit), the five
> `*/secrets.env.example` files (copy each to `secrets.env`) and
> `scrutiny/config/scrutiny.yaml.example`. Group IDs like
> `992`/`44` (render/video) are distro-specific; check yours with
> `getent group render video`.

A Docker Compose stack of about 60 containers on a single Linux box, fronted
by Nginx Proxy Manager with Authentik single sign-on, monitored by Uptime
Kuma + Beszel + a Glance dashboard, alerting through a self-hosted ntfy, with
media on a CIFS-mounted NAS and everything else on local NVMe.

This repo tracks only what is needed to rebuild the stack: the compose files,
two locally-built images, the dashboard, a few small config files, the backup
and host helper scripts, and this file. Everything else in the working
directory is runtime state and is deliberately untracked (see
[Secrets and the gitignore](#secrets-and-the-gitignore)).

## Layout

```
docker-compose.yml       index only: name, include list, networks, one volume
compose.infra.yml        proxy, single sign-on, monitoring, backups, ops tooling
compose.media.yml        jellyfin, live TV, the *arr stack, audiobooks
compose.download.yml     the VPN tunnels and everything that lives inside them
compose.apps.yml         gitea + CI runner, vaultwarden, calagopus, ntfy, immich
.env                     secrets and per-host config (never committed)
.env.example             committed template for the above
*/secrets.env.example    templates for the five per-service secrets files
.sops.yaml.example       SOPS rule template for encrypted copies of the secrets
renovate.json            Renovate rules for the pinned images
.gitea/workflows/        the weekly Renovate run on the Gitea Actions runner
backup/                  weekly dump + rsync mirror, nightly dumps for restic
collections/             jellyfin studio-coverage report script and cron unit
host/                    docker-waits-for-the-NAS guard, ntfy publish helper,
                         secrets.sh (SOPS) and npm/ (proxy host + SSO helpers)
scrutiny/config/         scrutiny.yaml.example (notify URL placeholder)
configarr/config/        naming + custom-format sync definition for the *arr apps
gitea-runner/            Actions runner config (labels, capacity, per-job limits)
ntfy/server.yml          ntfy server config (no secrets in it)
wholphin/                home-row and Seerr config for the Wholphin TV client plugin
sabnzbd|qbittorrent/config/scripts/   audiobook import script (same file twice)
couchdb/                 local.ini with the settings Obsidian LiveSync needs
pia-wireguard/scripts/   port-forward sync script the VPN container runs
gpu-exporter/            local image: Intel Arc metrics + health endpoint
beszel-agent-gpu/        local image: beszel agent with working Arc GPU stats
glance/config|assets/    dashboard definition and theme (only tracked glance files)
```

`docker compose up -d` at the root brings up everything via the `include:`
list. Each domain file is self-contained enough to reason about alone, and
the comment above each service is the detailed documentation; this file is
the map.

## Services

Ports are host ports; those of the apps behind the login wall are bound to
`127.0.0.1` (see [Single sign-on](#single-sign-on)). Anything without a port is either internal-only,
reached through its `<name>.example.com` proxy host, or reachable through
another container's network namespace. Services with no login of their own
(tunarr, pinchflat, jackett, whisper, scrutiny) must stay LAN/VPN only or go
behind [single sign-on](#single-sign-on).

### Infrastructure — `compose.infra.yml`

| Service | Port | Notes |
|---|---|---|
| nginx-proxy-manager | 80, 443, 81 | SSL termination and routing for `*.example.com` |
| uptime-kuma | 3001 | monitors + alerting; feeds the dashboard status line |
| beszel | 8090 | host metrics hub |
| beszel-agent | — | local build, host network; see [Custom images](#custom-images) |
| gpu-exporter | — | local build; Arc GPU metrics + `/health.json` for Glance |
| dozzle | 8080 | live container logs |
| portainer | 9000, 9443 | |
| autoheal | — | restarts containers labelled `autoheal=true` when they go unhealthy |
| socket-proxy-ro, socket-proxy-ctl | — | filtered Docker API on two closed networks, so tools do not mount the raw socket: `-ro` (list, logs, events) serves Dozzle and Glance; `-ctl` adds start/restart/stop for autoheal and the Configarr scheduler. Portainer, Wings and beszel-agent still use the socket directly |
| authentik-server, authentik-worker, authentik-db | — | single sign-on at `auth.example.com`; see [Single sign-on](#single-sign-on). Pinned |
| scrutiny | — | SMART health and history for the drives at `scrutiny.example.com` (no login of its own), failure alerts to ntfy |
| backrest | — | restic snapshots with a web UI at `backrest.example.com` (own login); see [Storage](#storage) |

### Media — `compose.media.yml`

| Service | Port | Notes |
|---|---|---|
| jellyfin | — | macvlan `192.0.2.41` for DLNA/discovery + proxy network; QSV transcode and HDR tonemapping on the Arc B580 via `/dev/dri`. Pinned tag |
| tunarr | 8010 | live-TV channels built from the Jellyfin libraries; VAAPI on the Arc; see [Live TV](#live-tv). Pinned |
| dispatcharr | — | stream/guide manager for free (FAST) channels; runs inside the `pia-us` VPN namespace, so it is `pia-us:9191` to other containers. Pinned |
| jellyseerr | 9600 | requests |
| wizarr | — | Jellyfin invitations/onboarding; proxy-only so its forwarded headers can be trusted. Pinned |
| jellystat + jellystat-db | — | Jellyfin watch statistics; reads only Jellyfin's API. Own Postgres. Pinned |
| pinchflat | — | YouTube channel/playlist downloader into `/mnt/media/youtube` for a Jellyfin library. No login. Pinned by digest |
| audiobookshelf | — | audiobook and podcast server; mounts only its two library folders. Needs websockets on its proxy host. Pinned |
| audiobookrequest | — | request UI for audiobooks: searches Prowlarr, hands the grab to the download client, and the import script files the result into Audiobookshelf. Pinned |
| prowlarr | 9200 | indexers |
| jackett | — | indexer proxy for the odd indexer Prowlarr has no definition for (added to Prowlarr as Generic Torznab). Pinned |
| radarr / radarr4k | 9300 / 9301 | HD and 4K libraries are separate instances |
| sonarr / sonarr4k | 9400 / 9401 | |
| houndarr | 127.0.0.1:8877 | paced missing/cutoff searches for all four arr instances instead of a bulk "Search All". Pinned |
| cleanuparr | — | queue janitor: strikes stalled and failed-import downloads, blocklists and re-searches. Start it in Dry Run. Pinned (security fixes) |
| configarr + configarr-scheduler | — | run-to-completion job that keeps naming and custom formats identical on all four arr instances; Ofelia starts it weekly. See [Configarr](#configarr) |
| bazarr / bazarr4k | 9500 / 9501 | subtitles |
| whisper | — | speech-to-text for Bazarr's Whisper provider (subgen, whisper.cpp on the Arc via Vulkan) at `http://whisper:9000`; CPU and memory capped. Pinned |
| tdarr | 8265, 8266 | transcode pipeline |
| checkrr | 8585 | library corruption scans |
| flaresolverr | 8191 | |
| byparr | 8192 | |

### Downloads — `compose.download.yml`

Everything here except the VPN containers themselves runs with
`network_mode: "service:pia-wireguard"`: the containers share the VPN's
network namespace, so if WireGuard is down they have **no** network rather
than a leaking one. Consequence: their ports are published **on the
pia-wireguard container**, and `depends_on` the VPN is required or a client
that starts first is stranded on a dead namespace.

| Service | Port (via pia-wireguard) | Notes |
|---|---|---|
| pia-wireguard | — | Private Internet Access, WireGuard, port forwarding on |
| qbittorrent | 9100 (UI), 6881 | internal UI port 8081, moved off 8080 |
| sabnzbd | 9700 | internal port 8085, set in sabnzbd.ini |
| flood | 9101 | alternative torrent UI |
| bitmagnet | 3333 (UI + Torznab), 3334 (DHT) | |
| bitmagnet-db | — | pgautoupgrade (tracks latest postgres major) |
| pia-us | — | **second** tunnel with its own exit region (`PIA_US_LOCATION`), port forwarding off, same kill switch and account. Not for downloads: Dispatcharr lives in its namespace |

### Apps — `compose.apps.yml`

| Service | Port | Notes |
|---|---|---|
| gitea | 8100, 2222 (SSH) | git.example.com; GitHub theme (lutinglt/gitea-github-theme); + gitea-db (postgres) |
| gitea-runner | — | Actions runner, docker-in-docker so jobs never see the host socket; memory-capped. Pinned. See [First boot](#first-boot) |
| glance | 8200 | dashboard, 3 pages; paper-and-ink theme in `glance/assets/custom.css` |
| stirling-pdf | 8500 | |
| vaultwarden | 8800 | signups/invitations controlled from `.env` |
| it-tools | 8900 | |
| couchdb | 5984 | Obsidian LiveSync backend |
| calagopus | 8000 | panel.example.com; game server panel (Rust Pterodactyl rewrite). NPM host needs **Websockets Support** on or the console hangs. + calagopus-db (postgres), calagopus-cache (valkey) |
| calagopus-wings | 2022 (SFTP) | node daemon. HTTP API unpublished — the panel proxies it over `proxy`. Game ports are published per-server by wings, see [Game servers](#game-servers) |
| ntfy | 127.0.0.1:2586 | self-hosted push notifications; see [Alerts](#alerts). Pinned |
| immich | — | photo and video backup: immich-server, immich-machine-learning (OpenVINO on the Arc), immich-redis (valkey), immich-postgres. Originals on the NAS, database/thumbs/models on local disk. Proxy host needs websockets, a large `client_max_body_size` and long timeouts (Immich's reverse-proxy docs). Pinned; bump all four together |

## Live TV

Two sources feed Jellyfin's Live TV, each as an M3U tuner plus an XMLTV guide:

- **Tunarr** builds "network" channels out of your own libraries. Tuner
  `http://tunarr:8000/api/channels.m3u`, guide
  `http://tunarr:8000/api/xmltv.xml`. Keep Tunarr's XMLTV window longer than
  Jellyfin's guide refresh interval (72 h works with the daily refresh) so
  the guide never runs dry. Media is mounted at the same `/data` path
  Jellyfin reports, so Tunarr reads files from disk.
- **Dispatcharr** fronts free, ad-supported (FAST) channels and direct
  station feeds. You supply playlists and guide sources in its UI; Jellyfin
  reads one merged tuner at `http://pia-us:9191/output/m3u` and one guide at
  `http://pia-us:9191/output/epg`. A stream profile that remuxes the best
  HLS variant with ffmpeg `-c copy` keeps it transcode-free and still lets
  Dispatcharr fail over to a backup stream.

Gotchas that cost real time:

- **Set a non-zero tuner count on M3U tuners in Jellyfin.** With a count of
  0 Jellyfin offers direct play, the client pulls one endless MPEG-TS
  download, and a bursty upstream trips the player's read timeout: channels
  stop after a few minutes. Any non-zero count makes Jellyfin remux to HLS
  (near-zero CPU) and the bursts are absorbed by the segment playlist.
- **After adding or renumbering channels**, run Dashboard → Scheduled Tasks →
  Refresh Guide. A changed stream URL or channel number makes Jellyfin create
  a *new* channel item, so anything keyed on the item (favourites, tags) does
  not carry over.
- **Restricted profiles.** Jellyfin has no per-channel allowlist; the
  workable pattern is a tag on every channel the restricted user must not
  see, listed in that user's blocked tags. New channels arrive untagged, so
  re-tag after every line-up change (script it against the Jellyfin API).
- **Dispatcharr inside the VPN namespace.** It has no network of its own:
  the proxy host forwards to `pia-us:9191` and the name `dispatcharr` does
  not resolve. `localhost` is `::1` first in there and the kill switch drops
  all IPv6, so Redis/Celery are pointed at `127.0.0.1`; for the same reason
  `docker exec dispatcharr python3 manage.py ...` needs
  `-e POSTGRES_HOST=/var/run/postgresql` or it hangs. Streams start a few
  seconds slower through a tunnel; raise Dispatcharr's stream startup timeout
  if channels fail over before the first frame.
- **Tunnel restarts.** When `pia-us` is restarted, Dispatcharr is left in a
  dead namespace with no `eth0`. Its healthcheck tests for exactly that, so
  autoheal restarts it onto the new namespace a minute or two later. If
  `pia-us` was *recreated* (new container id), run
  `docker compose up -d dispatcharr`.
- The VPN is optional for Dispatcharr; the compose comment says what to
  change to run it on the `proxy` network instead.

### Wholphin Companion

`wholphin/home.yaml` and `wholphin/seerr.yaml` are the source for the
Wholphin Companion Jellyfin plugin, which pre-configures the Wholphin
Android TV client's home rows and points it at Seerr. Put your own library
ids in `home.yaml` (`GET /Library/VirtualFolders`), then push:

```sh
jq -n --rawfile v wholphin/home.yaml '{Value:$v}' \
  | curl -X POST -H "Authorization: MediaBrowser Token=$JELLYFIN_API_KEY" \
    -H 'Content-Type: application/json' --data @- "$JELLYFIN_URL/wholphin/config/home"
# same with seerr.yaml -> /wholphin/config/seerr
```

Or paste them into Dashboard → Plugins → Wholphin → YAML tab.

## Configarr

`configarr/config/config.yml` is scoped narrowly on purpose: it syncs the
naming scheme and five resolution custom formats to all four arr instances
and scores a handful of TRaSH "unwanted" formats at -10000 on the existing
quality profiles. It does not import TRaSH profiles, quality definitions or
positive scores, and never deletes unmanaged formats, so it cannot change
which acceptable release wins. The header of the file explains each choice,
including the local format copy in `cfs/`.

It needs `configarr/config/secrets.yml` (mode 600, untracked) with
`SONARR_API_KEY`, `SONARR4K_API_KEY`, `RADARR_API_KEY` and `RADARR4K_API_KEY`.

```sh
docker compose run --rm -e DRY_RUN=true configarr   # preview
docker compose run --rm configarr                   # apply
docker compose stop configarr-scheduler             # pause the weekly run
```

The container exits after one sync, so `restart: "no"` is deliberate and it
is hidden from Glance's container list.

## Audiobooks

AudioBookRequest picks a release through Prowlarr and the download client
fetches it under the category `audiobooks`, but nothing moves the result.
`audiobooks-import.py` does: it matches the finished job to the request,
renames the folder to `/mnt/media/audiobooks/<Author>/<Title>/` (one rename
on the same share, no copying), asks Audiobookshelf to scan and match it,
and marks the request fulfilled. The same file is wired in twice:

- SABnzbd: Settings → Categories → `audiobooks` → script `audiobooks-import.py`
- qBittorrent: "Run on torrent finished":
  `/config/scripts/audiobooks-import.py --qbit "%L" "%N" "%F" "%I"`

Each copy reads `audiobooks-import.env` next to it (mode 600, untracked):
`ABR_URL`, `ABR_API_KEY`, `ABS_URL`, `ABS_API_KEY`, `ABS_LIBRARY_ID`. Both
clients sit in the VPN namespace, where Docker names do not resolve through
`resolv.conf`; the script asks Docker's DNS at `127.0.0.11` itself.

## Networking

- **`proxy`** (bridge): every web UI joins it; NPM routes hostnames to
  container names, so host ports above are mostly a debugging convenience.
- **`jellyfin_lan`** (macvlan on `eth0`): gives Jellyfin a real LAN address
  (`192.0.2.41`, range `192.0.2.40/29`) so DLNA and client discovery work.
  Note macvlan means the *host* cannot reach that IP directly — test from
  another machine.
- **`docker-ro`** and **`docker-ctl`** (internal bridges, no route out):
  carry nothing but the filtered Docker API of the two socket proxies. Only
  the containers that need it are attached (Dozzle and Glance to `-ro`,
  autoheal and the Configarr scheduler to `-ctl`) and they reach it as
  `tcp://socket-proxy-ro:2375` / `tcp://socket-proxy-ctl:2375`.
- **VPN namespaces**: `pia-wireguard` for the download clients and `pia-us`
  for Dispatcharr; see the sections above. Inside either, `resolv.conf`
  points at public DNS, so container names only resolve via `127.0.0.11`.
- Two services trust `X-Forwarded-*` from the proxy network and need its
  subnet: `CALAGOPUS_TRUSTED_PROXIES` in `.env` and
  `HOUNDARR_TRUSTED_PROXIES` in `compose.media.yml`. Check yours with
  `docker network inspect proxy`.

## Storage

- **Media** lives on a NAS CIFS share mounted at `/mnt/media` by
  `/etc/fstab` — credentials in `/root/.smbcred`, mounted with
  `x-systemd.automount` so boot-time network races cannot leave it empty.
  Docker waits for the share itself: `host/docker-wait-media` runs as
  `ExecStartPre` of docker.service (drop-in
  `host/docker.service.d/mnt-media.conf`) and retries the mount until it is
  really there, so containers cannot start against an unmounted path, and a
  switch or NAS that boots slower than the host only delays Docker. A plain
  `RequiresMountsFor=/mnt/media` is not enough: a failed dependency is never
  retried, so one lost boot race leaves Docker down for good. Bypass while
  the NAS is down: `touch /run/docker-skip-media-wait` (media paths will be
  empty). Install once with
  `sudo install -m755 host/docker-wait-media /usr/local/sbin/ &&
  sudo install -m644 host/docker.service.d/mnt-media.conf /etc/systemd/system/docker.service.d/ &&
  sudo systemctl daemon-reload`.
  Containers bind-mount the host path and never see SMB credentials.
- **CIFS caveats.** inotify does not work on CIFS: anything watching for new
  files must poll, so turn folder watchers off (Tdarr, Audiobookshelf) and
  schedule scans. Databases must not live on the share (Immich,
  Audiobookshelf and every Postgres here keep theirs on local disk). The
  share is case-insensitive, so a case-only rename looks like a deleted file
  to the arr apps. And never walk the whole share from a script; ask the
  apps' APIs for file lists instead.
- **Application state** (every `./<service>/` directory) is bind-mounted from
  this directory on local NVMe, and backed up weekly (Sunday 03:30) by a
  host cron job — no backup container. `backup/backup.sh` takes consistent
  postgres/sqlite dumps, then rsync-mirrors this tree to
  `/mnt/media/backups` on the NAS (8 weeks of dumps kept); the NAS itself
  syncs that folder to Backblaze B2. A non-zero exit pushes an ntfy alert.
  Install once with
  `sudo cp backup/homelab-backup.cron /etc/cron.d/homelab-backup`; logs in
  `/var/log/homelab-backup.log`. Restore procedure: `backup/RESTORE.md`.
- **Versioned snapshots** run next to that mirror, not instead of it.
  **Backrest** (a web UI and scheduler for restic) snapshots this tree every
  night into a restic repository on the NAS (`/mnt/media/backups/restic`),
  so a file deleted or corrupted yesterday is still in last week's snapshot.
  Databases cannot be copied while they run, so `backup/nightly-dumps.sh`
  first writes fresh, uncompressed dumps to `./backup/nightly-dumps` (restic
  compresses and deduplicates them itself). It needs no root; put it in the
  login user's crontab some time before the snapshot, for example:
  `30 1 * * * /opt/homelab/backup/nightly-dumps.sh >>/opt/homelab/backup/nightly-dumps.log 2>&1`.
  In Backrest's UI create the repository at `/repos/restic` and one plan
  over `/userdata/homelab` with the same excludes as the `rsync` call in
  `backup/backup.sh` (for example daily at 02:15, keep 7 daily / 4 weekly /
  6 monthly, a weekly prune and a monthly check). **Without the repository
  password the snapshots cannot be read**: keep a copy in your password
  manager. Restores land in `./backrest/restore`.
- **Game server files** are the one exception to the `./<service>/` rule: they
  live at `/var/lib/calagopus-wings/` outside this tree. See below for why —
  and note they are therefore *not* covered by `backup/backup.sh` yet.

## Game servers

Calagopus is a Rust reimplementation of Pterodactyl, split here into the panel
(`calagopus`) and the node daemon (`calagopus-wings`).

**How the ports actually work.** Wings does not host game servers inside
itself. It holds this host's docker socket and creates each server as a
*sibling* container on the same daemon, handing it the port bindings from its
allocation. So a server on 25565 publishes 25565 the moment it is created,
and `calagopus-wings` must **not** publish that range itself — doing so takes
the ports hostage and every server fails to bind. Allocations are configured
in the panel UI, not in compose. The range set up here is **25565–25575**:
one Velocity/BungeeCord proxy on 25565 plus up to ten backends.

**The subnet collision.** Wings defaults its game-server network
(`calagopus_nw`) to `172.18.0.0/16`, which is exactly what `proxy` already
occupies here. Docker refuses the overlapping pool and server creation fails
with no obvious cause. `config.yml` is therefore edited after the panel
generates it, to move the v4 interface to `172.20.0.0/16` (172.17/172.18/
172.19 are taken by `bridge`, `proxy`, `homelab_default`).

**Identical paths.** The four `/etc|var/lib|log|tmp/calagopus-wings` mounts use
the same path on both sides of the colon on purpose. Wings asks the *host*
daemon to bind-mount world files into each game container, so the path it
names must resolve identically on the host — remapping the left side into
`./calagopus/` breaks container creation. This is why they sit outside the
repo.

**Sizing.** The control plane is ~350–500 MB total (panel ~90 MB, postgres
~150 MB, valkey ~20 MB, wings ~100 MB). The JVMs are the real cost: budget
~0.5–1 GB for a Velocity proxy, 1.5–2 GB for a small lobby, 3–4 GB for a
Paper survival server, and 6–10 GB for anything heavily modded. Minecraft's
tick loop is single-threaded per server, so figure roughly one fast core per
populated server. A four-server network lands near 9–10 GB on a 32 GB host.

**Blast radius.** Wings holds a read-write docker socket, which is
root-equivalent on whatever daemon it shares with your other services. That
is inherent to every Pterodactyl-style panel. Keep panel registration
disabled, hand out subusers rather than admin accounts, and consider a
separate host for Wings if the rest of the stack matters to you.

## Secrets and the gitignore

`.gitignore` is an **allowlist**: first line `*`, then explicit `!` entries
for each tracked file. New source files must be allowlisted or they silently
stay untracked; the payoff is that no data directory or secret can ever be
committed by accident.

- `.env` holds the stack-wide secrets, documented per consumer. Copy
  `.env.example` and fill it in. Verify it is ignored:
  `git check-ignore -v .env`. Compose reads it only via `${VAR}`
  interpolation, so a variable no compose file names reaches no container.
- Five services load a generated secrets file of their own with `env_file:`
  — `dispatcharr/`, `jellystat/`, `audiobookrequest/`, `immich/` and
  `authentik/secrets.env` (mode 600, untracked). Each has a tracked
  `secrets.env.example` naming the variables.
- App-level keys live with the app and stay untracked too:
  `configarr/config/secrets.yml`, `scrutiny/config/scrutiny.yaml`, the
  `audiobooks-import.env` files, and everything the web UIs store in their
  own databases.
- `docker compose config` output contains resolved plaintext secrets. If you
  must write it to disk, use `./.compose-check/` (gitignored, 700/600), never
  `/tmp`.

### Encrypted copies (SOPS)

Optional, and for your own private copy of this repo: `host/secrets.sh`
keeps SOPS-encrypted copies of `.env`, the five `*/secrets.env` files and
`configarr/config/secrets.yml` under `secrets/`, so the secrets are versioned
and travel with the repo. The plaintext files stay where the stack and the
host scripts read them (mode 600, untracked), so day to day nothing changes
except one step after editing a secret. This template ships no `secrets/`
and no key; set up your own:

```sh
# 1. install sops and age (distro packages or the upstream release binaries)
# 2. generate YOUR key pair; the command prints the public key (age1...)
mkdir -p ~/.config/sops/age
age-keygen -o ~/.config/sops/age/keys.txt
# 3. tell SOPS to use it for everything under secrets/
cp .sops.yaml.example .sops.yaml     # then replace the age1... placeholder
mkdir -p secrets
# 4. first encryption, then commit .sops.yaml and secrets/
host/secrets.sh encrypt
```

```sh
host/secrets.sh status     # which plaintext files changed since the last encrypt
host/secrets.sh encrypt    # after editing a secret: refresh secrets/, then commit
host/secrets.sh decrypt    # new machine or restore: write the plaintext files
```

Keep a copy of `~/.config/sops/age/keys.txt` in your password manager:
without it the encrypted copies cannot be read. Ciphertext is still best
kept in a private repository; do not publish your `secrets/`.

## Single sign-on

Authentik (`auth.example.com`) is the one place accounts live. It is used in
two ways:

- **Login wall at the proxy** (forward-auth) for apps with no login of their
  own and for the download pipeline. The app's NPM proxy host carries a
  snippet in its Advanced tab that asks Authentik before every request; no
  session means a redirect to the sign-in page, and one sign-in covers every
  `*.example.com` app (the cookie is set for the whole domain). Good
  candidates: scrutiny, tunarr, pinchflat, whisper, jackett, dozzle, tdarr,
  bitmagnet, checkrr, it-tools, and the arr and download apps (sonarr,
  radarr, prowlarr, bazarr, qbittorrent, flood, sabnzbd), which keep their
  own login behind the wall. In Authentik this is one proxy provider in
  "forward auth (domain level)" mode on the embedded outpost, and one
  application; who may pass is decided by that application's bindings.
- **"Sign in with Authentik"** (OIDC) inside apps that support it, for
  example Gitea, Immich, Audiobookshelf, Portainer and Beszel. Each gets its
  own OAuth2/OpenID provider and application in Authentik and the client
  id/secret pasted into the app. Local logins keep working, and an existing
  account is linked the first time its user signs in this way (Gitea asks
  for the local password once, Immich matches by email, Audiobookshelf by
  username). Redirect URIs to allow on each provider, relative to the app's
  own address unless a scheme is shown:

  | App | Redirect URIs |
  |---|---|
  | Gitea | `/user/oauth2/<name>/callback` (`<name>` = the authentication source's name in Gitea) |
  | Immich | `/auth/login`, `/user-settings`, `app.immich:///oauth-callback` (mobile app) |
  | Audiobookshelf | `/auth/openid/callback`, `/auth/openid/mobile-redirect` |
  | Portainer | `/` |
  | Beszel | `/api/oauth2-redirect` |

  Jellyfin is the odd one out: its SSO plugin can lag behind Jellyfin
  releases. If it has no build for your version, the LDAP plugin with an
  Authentik LDAP outpost is the alternative.

Three helpers drive Nginx Proxy Manager from the host. All read `NPM_DOMAIN`
(default `example.com`); `npm-add-host.sh` also **requires `NPM_CERT_ID`**,
the numeric id of your wildcard certificate in NPM, which differs on every
install (look it up under SSL Certificates in the NPM UI).

```sh
export NPM_DOMAIN=example.com NPM_CERT_ID=<id of your wildcard certificate>
host/npm/npm-add-host.sh <subdomain> <container> <port>     # new proxy host
host/npm/npm-sso.sh on|off <subdomain>...                   # login wall on/off
host/npm/npm-set-forward.sh <subdomain>=<container>:<port>  # change upstream
```

They mint a short-lived token inside the NPM container, so no credentials
are stored anywhere. `npm-sso.sh` refuses to touch a host that already has
other Advanced config.

So that the wall cannot be walked around, the walled apps do not publish a
port on the LAN: their ports are bound to `127.0.0.1` in the compose files
(host scripts and cron jobs still reach them there) and their proxy hosts
point at the containers, not at the host's address. `http://<host>:<port>`
does not answer for them from another machine; use the `example.com`
address. Container-to-container traffic (Jellyfin to `http://tunarr:8000`,
the arr apps to `pia-wireguard:8081`) never passes the proxy and is
unaffected. Third-party clients that talk to a walled app's API through its
proxy host stop working behind the wall; they need a separate, unwalled
host reachable only over your VPN. If you do not use the wall for an app,
drop the `127.0.0.1:` prefix from its `ports:` entry to get the LAN port
back.

If Authentik is down, the walled hosts answer 500 until it is back
(`host/npm/npm-sso.sh off <subdomain>` opens one up in an emergency).
Its database is in both backups (`authentik-db` dumps).

## Custom images

Two images are built locally, both because upstream could not see the Intel
Arc B580 (Battlemage, `xe` driver):

- **`gpu-exporter/`** — reads engine busy-ticks straight from the xe PMU
  (video engines live on gt1 on this card), serves Prometheus-style metrics
  for the dashboard plus `/health.json`, an aggregate of Uptime Kuma used by
  Glance's status line. Needs `CAP_PERFMON`.
- **`beszel-agent-gpu/`** — the upstream agent image only ships
  `intel_gpu_top` (i915-only, fails on Battlemage). This build compiles
  nvtop 3.3.2 and wraps it in a shim that fills in the `device_name` nvtop
  returns as null, without which Beszel drops every GPU sample.

After editing either: `docker compose build <service> && docker compose up -d <service>`.

## First boot

A bare `docker compose up -d` gets most of the way; these need a hand:

- **NIC**: set the macvlan `parent:` in `docker-compose.yml` to your real
  interface (`ip link` shows it; the file ships with `eth0`).
- **Secrets files**: `cp <service>/secrets.env.example <service>/secrets.env`
  for dispatcharr, jellystat, audiobookrequest, immich and authentik, fill
  them in and `chmod 600` them; compose refuses to start without them.
- **scrutiny**: `cp scrutiny/config/scrutiny.yaml.example
  scrutiny/config/scrutiny.yaml`, put your ntfy token and topic in the
  notify URL, `chmod 600` it, and set the `devices:` list in
  `compose.infra.yml` to your drives.
- **authentik**: the first start creates the `akadmin` account from the
  bootstrap values in `authentik/secrets.env`. Add the `auth` proxy host
  (forward to `authentik-server:9000`), sign in, then create the forward-auth
  provider and application described under [Single sign-on](#single-sign-on).
- **backrest**: create `/mnt/media/backups/restic` on the share, then set
  the login, repository and plan in its web UI (see [Storage](#storage)).
- **sabnzbd**: boots on internal port 8080 until you set `port = 8085` in
  `./sabnzbd/config/sabnzbd.ini` (created on first start) and restart it;
  only then does the published `9700:8085` mapping work.
- **checkrr**: create `./checkrr/config/checkrr.yaml` before first start,
  or docker creates a directory at that path.
- **beszel-agent**: restart-loops until you add the system in the beszel
  hub UI and paste the key/token pair into `.env`.
- **calagopus-wings**: paste the panel-generated `config.yml` into
  `/etc/calagopus-wings/` on the host before starting wings.
- **immich**: create `/mnt/media/immich` on the share before first start.
  Immich drops `.immich` marker files into its data folders and afterwards
  refuses to start without them, which is what protects you when the share
  is not mounted.
- **gitea-runner**: needs a one-off registration. Create a registration
  token in Gitea (Site Administration → Actions → Runners), then
  `docker exec -it gitea-runner gitea-runner register --no-interactive --instance https://git.example.com --token <token>`
  (flags as in the runner's docs; check `register --help` on your image
  version). The result is stored in `./gitea-runner/data/.runner`; to
  re-register, delete that file and run it again.
- **ntfy**: create a publishing user, give it write access to your topic and
  mint a token: `docker exec -it ntfy ntfy user add <user>`,
  `ntfy access <user> <topic> write-only`, `ntfy token add <user>`. See
  [Alerts](#alerts).
- **configarr**: write `configarr/config/secrets.yml` (see
  [Configarr](#configarr)) or the first run fails.
- **houndarr**: set `HOUNDARR_TRUSTED_PROXIES` to your proxy network's subnet.

## Operations

```bash
docker compose up -d                 # apply compose changes
docker compose up --dry-run          # check what would change first
docker compose logs -f <service>     # or use dozzle
docker compose build <service>       # rebuild a local image
```

- **Updates**: the long-lived basics track `:latest`, so `docker compose
  pull && docker compose up -d` updates them. gitea-db, calagopus-db and
  bitmagnet-db run pgautoupgrade images that migrate their data dirs across
  majors on their own (note the PGDATA override in compose
  — postgres 18+ images silently ignore the bind mount without it).
- **Pinned on purpose**: anything whose upgrades migrate a database one-way
  or that is young enough to break between releases carries an explicit tag
  — jellyfin, tunarr, dispatcharr, wizarr, jellystat (+ its postgres),
  audiobookshelf, audiobookrequest, jackett, houndarr, cleanuparr,
  configarr, ofelia, whisper, gitea-runner, ntfy, authentik (+ its postgres
  major) and the four immich images
  (pinchflat by digest, because upstream stopped publishing version tags).
  `compose pull` leaves those alone; bump the tag yourself after a backup
  and a look at the release notes, one service at a time. Other deliberate
  exceptions: uptime-kuma tracks `:2` because upstream parks `:latest` on the
  frozen 1.x line, and beszel-agent is a local build (upstream's Intel
  tooling can't read Battlemage). gitea's GitHub-theme templates are
  version-locked to the Gitea minor: after a pull that lands a new minor,
  install the matching lutinglt/gitea-github-theme release, or move
  `gitea/data/gitea/templates` aside to fall back to the stock layout.
- **Image updates for the pinned ones**: Renovate watches them.
  `.gitea/workflows/renovate.yml` runs on the Gitea runner once a week (and
  on demand from the Actions tab) and opens one pull request per newer image
  in this repo, labelled `backup-first` for the apps with one-way database
  migrations. Merging changes only the compose file; update the host by hand
  afterwards (`git pull && docker compose pull <service> && docker compose
  up -d <service>`). Rules are in `renovate.json`: floating tags are skipped
  and database majors are never proposed. To set it up, put your Gitea URL
  and `<owner>/homelab` in the workflow, create a bot account with write
  access to the repo, and add two repo secrets: `RENOVATE_TOKEN` (the bot's
  access token) and `RENOVATE_GITHUB_COM_TOKEN` (a read-only GitHub token so
  release notes can be fetched).
- **VPN namespaces**: a VPN container only needs recreating when *its* image
  changes; otherwise recreate the dependents alone and they rejoin the
  existing namespace with no VPN restart.
- **Do not** run `docker compose down` casually: the VPN-namespace containers
  make teardown ordering matter. Restart individual services instead.
- **Health**: Uptime Kuma is the source of truth; the Glance Home page
  headline reads from it via gpu-exporter's `/health.json`.

## Alerts

Everything pushes to one topic on the self-hosted **ntfy**
(`https://ntfy.example.com`). If that hostname only resolves on your LAN or
VPN, phones get alerts only while connected to it.

- **Publishing**: a dedicated user holds a write-only token for the topic.
  Inside Docker publish to `http://ntfy:80/<topic>`; from the host use
  `host/notify.sh "Title" "Message" [priority]`, which reads `NTFY_URL`
  (`http://127.0.0.1:2586`), `NTFY_TOPIC` and `NTFY_TOKEN` from
  `~/.config/homelab/ntfy.env` (mode 600, outside the repo) and always exits
  0, so a down ntfy never breaks the calling job.
- **Wire in**: Uptime Kuma (an ntfy notification provider, set as default
  and attached to every monitor), `backup/backup.sh` (any non-zero exit),
  `backup/nightly-dumps.sh` (any failed dump), Scrutiny (the notify URL in
  `scrutiny.yaml`), Cleanuparr and Dispatcharr (their own notification
  settings), and your own cron jobs via `notify.sh`.
- **Phone**: ntfy app → add server `https://ntfy.example.com` → sign in →
  subscribe to the topic.
- **iPhone caveat**: with no `upstream-base-url`, iOS gets no instant push
  and shows messages when the app is opened or polls. Adding
  `upstream-base-url: "https://ntfy.sh"` to `ntfy/server.yml` makes pushes
  instant; it sends only a message ID (no content) to ntfy.sh.

## Worth doing early

- Attach notification channels to Uptime Kuma before you need them — red
  monitors that page no one are just decoration.
- Run `PRAGMA integrity_check` on your SQLite-backed apps once in a while;
  snapshots copy corruption just as faithfully as they copy data.
- Make a failed dump of a *rebuildable* database non-fatal in your backup
  script; otherwise one corrupt row there silently stops every backup after
  it. `backup/backup.sh` does this for bitmagnet.
