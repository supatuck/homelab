#!/bin/bash
# usage: npm-sso.sh on|off <subdomain> [<subdomain> ...]
# Puts the <subdomain>.$NPM_DOMAIN proxy host behind Authentik forward-auth
# (or takes it out again) by setting the host's "Advanced" nginx config.
# Settings (environment, or edit the defaults here):
#   NPM_DOMAIN    your domain; hosts are <subdomain>.$NPM_DOMAIN
#   AUTH_HOST     where Authentik is reached; default auth.$NPM_DOMAIN
set -euo pipefail
NPM_DOMAIN=${NPM_DOMAIN:-example.com}
AUTH_HOST=${AUTH_HOST:-auth.$NPM_DOMAIN}
mode=$1; shift
docker exec -i -e MODE="$mode" -e NAMES="$*" -e DOMAIN="$NPM_DOMAIN" -e AUTH="$AUTH_HOST" nginx-proxy-manager sh -c 'cd /app && node - ' <<'JS'
const SNIPPET = `# --- authentik forward-auth (managed by npm-sso.sh) ---
proxy_buffers 8 16k;
proxy_buffer_size 32k;
port_in_redirect off;

location / {
    auth_request     /outpost.goauthentik.io/auth/nginx;
    error_page       401 = @goauthentik_proxy_signin;
    auth_request_set $auth_cookie $upstream_http_set_cookie;
    add_header       Set-Cookie $auth_cookie;

    auth_request_set $authentik_username $upstream_http_x_authentik_username;
    auth_request_set $authentik_groups   $upstream_http_x_authentik_groups;
    auth_request_set $authentik_email    $upstream_http_x_authentik_email;
    auth_request_set $authentik_name     $upstream_http_x_authentik_name;
    proxy_set_header X-authentik-username $authentik_username;
    proxy_set_header X-authentik-groups   $authentik_groups;
    proxy_set_header X-authentik-email    $authentik_email;
    proxy_set_header X-authentik-name     $authentik_name;

    proxy_set_header Upgrade    $http_upgrade;
    proxy_set_header Connection $http_connection;
    proxy_http_version 1.1;
    include conf.d/include/proxy.conf;
}

location /outpost.goauthentik.io {
    proxy_pass              http://authentik-server:9000/outpost.goauthentik.io;
    proxy_set_header        Host $host;
    proxy_set_header        X-Original-URL $scheme://$http_host$request_uri;
    add_header              Set-Cookie $auth_cookie;
    auth_request_set        $auth_cookie $upstream_http_set_cookie;
    proxy_pass_request_body off;
    proxy_set_header        Content-Length "";
}

location @goauthentik_proxy_signin {
    internal;
    add_header Set-Cookie $auth_cookie;
    return 302 https://${process.env.AUTH}/outpost.goauthentik.io/start?rd=$scheme://$http_host$request_uri;
}
# --- end authentik forward-auth ---`;
(async () => {
  const Token = (await import('/app/models/token.js')).default;
  const t = await Token().create({ iss: 'api', attrs: { id: 1 }, scope: ['user'], expiresIn: '5m' });
  const h = { Authorization: 'Bearer ' + t.token, 'Content-Type': 'application/json' };
  const list = await (await fetch('http://127.0.0.1:81/api/nginx/proxy-hosts', { headers: h })).json();
  for (const n of process.env.NAMES.split(/\s+/).filter(Boolean)) {
    const dom = n + '.' + process.env.DOMAIN; const x = list.find(p => p.domain_names.includes(dom));
    if (!x) { console.log('no such host', dom); continue; }
    const has = (x.advanced_config || '').includes('authentik forward-auth');
    let adv = x.advanced_config || '';
    if (process.env.MODE === 'on') {
      if (has) { console.log('already on', dom); continue; }
      if (adv.trim()) { console.log('SKIP (has other advanced config)', dom); continue; }
      adv = SNIPPET;
    } else {
      if (!has) { console.log('already off', dom); continue; }
      adv = adv.replace(/# --- authentik forward-auth[\s\S]*# --- end authentik forward-auth ---/, '').trim();
    }
    const r = await fetch('http://127.0.0.1:81/api/nginx/proxy-hosts/' + x.id, { method: 'PUT', headers: h, body: JSON.stringify({ advanced_config: adv }) });
    const j = await r.json(); console.log(r.status, process.env.MODE, dom, j.meta && j.meta.nginx_online === false ? 'NGINX ERROR ' + (j.meta.nginx_err || '') : 'ok');
  }
})().catch(e => { console.log('error', e.message); process.exit(1); });
JS
