#!/bin/bash
# usage: npm-add-host.sh <subdomain> <forward_host> <forward_port> [scheme]
# Creates <subdomain>.$NPM_DOMAIN in Nginx Proxy Manager with the settings
# every host here uses (your wildcard certificate, force SSL, HTTP/2,
# websockets, block exploits).
# Settings (environment, or edit the defaults here):
#   NPM_DOMAIN    your domain; hosts are <subdomain>.$NPM_DOMAIN
#   NPM_CERT_ID   REQUIRED, no default: the numeric id of YOUR wildcard
#                 certificate in NPM. It is specific to your install: open
#                 SSL Certificates in the NPM UI, or list them with
#                 GET /api/nginx/certificates.
set -euo pipefail
NPM_DOMAIN=${NPM_DOMAIN:-example.com}
: "${NPM_CERT_ID:?set NPM_CERT_ID to the id of your wildcard certificate in NPM}"
name=$1; fh=$2; fp=$3; sch=${4:-http}
docker exec -i -e N="$name" -e FH="$fh" -e FP="$fp" -e SCH="$sch" -e DOMAIN="$NPM_DOMAIN" -e CERT="$NPM_CERT_ID" nginx-proxy-manager sh -c 'cd /app && node - ' <<'JS'
(async () => {
  let Token; try { Token = (await import('/app/models/token.js')).default; } catch (e) { Token = require('/app/models/token'); }
  const T = (typeof Token === 'function') ? Token() : new Token();
  const t = await T.create({ iss: 'api', attrs: { id: 1 }, scope: ['user'], expiresIn: '5m' });
  const h = { Authorization: 'Bearer ' + t.token, 'Content-Type': 'application/json' };
  const dom = process.env.N + '.' + process.env.DOMAIN;
  const list = await (await fetch('http://127.0.0.1:81/api/nginx/proxy-hosts', { headers: h })).json();
  if (!Array.isArray(list)) { console.log('list failed', JSON.stringify(list).slice(0, 200)); process.exit(1); }
  if (list.some(x => x.domain_names.includes(dom))) { console.log('exists', dom); return; }
  const r = await fetch('http://127.0.0.1:81/api/nginx/proxy-hosts', { method: 'POST', headers: h, body: JSON.stringify({
    domain_names: [dom], forward_scheme: process.env.SCH, forward_host: process.env.FH, forward_port: +process.env.FP,
    certificate_id: +process.env.CERT, ssl_forced: true, http2_support: true, allow_websocket_upgrade: true, block_exploits: true,
    caching_enabled: false, access_list_id: 0, advanced_config: '', hsts_enabled: false, hsts_subdomains: false, meta: {}, locations: [] }) });
  const j = await r.json(); console.log(r.status, j.id ? 'created id ' + j.id + ' ' + dom : JSON.stringify(j).slice(0, 300));
})().catch(e => { console.log('error', e.message); process.exit(1); });
JS
