#!/bin/bash
# usage: npm-set-forward.sh <subdomain>=<host>:<port> [...]
# Points existing <subdomain>.$NPM_DOMAIN proxy hosts at a new upstream (for
# example a container name instead of the server's LAN address).
# Settings (environment, or edit the default here):
#   NPM_DOMAIN    your domain; hosts are <subdomain>.$NPM_DOMAIN
set -euo pipefail
NPM_DOMAIN=${NPM_DOMAIN:-example.com}
docker exec -i -e MAP="$*" -e DOMAIN="$NPM_DOMAIN" nginx-proxy-manager sh -c 'cd /app && node - ' <<'JS'
(async () => {
  const Token = (await import('/app/models/token.js')).default;
  const t = await Token().create({ iss: 'api', attrs: { id: 1 }, scope: ['user'], expiresIn: '5m' });
  const h = { Authorization: 'Bearer ' + t.token, 'Content-Type': 'application/json' };
  const list = await (await fetch('http://127.0.0.1:81/api/nginx/proxy-hosts', { headers: h })).json();
  for (const m of process.env.MAP.split(/\s+/).filter(Boolean)) {
    const [n, up] = m.split('='); const [fh, fp] = up.split(':'); const dom = n + '.' + process.env.DOMAIN;
    const x = list.find(p => p.domain_names.includes(dom));
    if (!x) { console.log('no such host', dom); continue; }
    const r = await fetch('http://127.0.0.1:81/api/nginx/proxy-hosts/' + x.id, { method: 'PUT', headers: h, body: JSON.stringify({ forward_host: fh, forward_port: +fp }) });
    const j = await r.json(); console.log(r.status, dom, '->', j.forward_host + ':' + j.forward_port, 'was', x.forward_host + ':' + x.forward_port);
  }
})().catch(e => { console.log('error', e.message); process.exit(1); });
JS
