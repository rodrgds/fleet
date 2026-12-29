#!/bin/bash
# Root steps on rgo-nas for app.rgo.pt. See README.md. Each command can be
# repeated, and none of them touches vault-agent, vault-mirror or CouchDB.
#
#   install.sh folders STAGE   project folder, settings and the first sync
#   install.sh site STAGE      certificate and nginx site
#   install.sh tailnet         lets the NAS open connections to the tailnet
#   install.sh retire-ignis    stops obsidian.rgo.pt and keeps everything it had
#   install.sh restore-ignis   brings obsidian.rgo.pt back
set -euo pipefail
export PATH=/usr/local/bin:/usr/syno/bin:/usr/syno/sbin:$PATH
project=/volume1/docker/rgo-app
caddy=/volume1/docker/obsidian-caddy
sites=/usr/local/etc/nginx/conf.d
kept=/usr/local/etc/nginx/rgo-retired
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

reload_nginx() { nginx -t 2>&1 | tail -2 && nginx -s reload; }

case "${1:-}" in
folders)
    stage=$2
    gid=$(python3 -c 'import grp; print(grp.getgrnam("vault-sync").gr_gid)')
    for d in "$project" "$project/db" "$project/vault" "$project/secrets"; do
        mkdir -p "$d"
        # DSM gives new folders an inherited ACL that opens them to every user.
        synoacltool -del "$d" >/dev/null 2>&1 || true
        synoacltool -del-archive "$d" is_support_ACL >/dev/null 2>&1 || true
    done
    # Readable, so that deploy.sh can use the Compose file without root.
    chown root:root "$project" && chmod 0755 "$project"
    chown "vault-sync:$gid" "$project/db" "$project/vault" "$project/secrets"
    chmod 2700 "$project/db" "$project/secrets" "$project/vault"
    printf 'VAULT_SYNC_UID=%s\nVAULT_SYNC_GID=%s\n' "$(id -u vault-sync)" "$gid" >"$project/.env"
    chmod 0644 "$project/.env"
    for f in compose.yaml livesync-settings.json render_settings.py count_deletions.py; do
        install -o root -g root -m 0644 "$stage/$f" "$project/$f"
    done
    cd "$project"
    python3 -I render_settings.py --password-file "$stage/rgo-app-pw" \
        --id-key-file "$stage/rgo-app-idkey" --couchdb-uri http://127.0.0.1:5984 \
        --out secrets/settings.json
    chown "vault-sync:$gid" secrets/settings.json
    # This login may delete, so the live sync only starts once the first copy is
    # whole and has deleted nothing.
    sudo -u vault-sync /usr/bin/python3 -I /usr/local/lib/vault-publish/backup_couchdb.py
    before=$(python3 -I count_deletions.py secrets/settings.json)
    docker compose run --rm livesync --settings /config/settings.json --vault /vault sync </dev/null >"$stage/sync.log" 2>&1
    docker compose run --rm livesync --settings /config/settings.json --vault /vault mirror </dev/null >"$stage/mirror.log" 2>&1
    after=$(python3 -I count_deletions.py secrets/settings.json)
    names() { (cd "$1" && find . -type f -not -path '*/.*' | sort); }
    missing=$(comm -23 <(names /volume1/docker/vault-agent/vault) <(names "$project/vault") | wc -l)
    echo "deleted notes: $before before, $after after; files: $(names "$project/vault" | wc -l), missing next to vault-agent: $missing"
    [ "$before" = "$after" ] && [ "$missing" = 0 ] || { echo "not starting the live sync" >&2; exit 1; }
    docker compose up -d livesync
    ;;
site)
    stage=$2
    if ! grep -q '^app.rgo.pt:18443' "$caddy/Caddyfile"; then
        cp -p "$caddy/Caddyfile" "$caddy/Caddyfile.before-rgo-app"
        # Only for the certificate: nginx serves the site itself.
        printf '\napp.rgo.pt:18443 {\n\tbind 127.0.0.1\n\ttls {\n\t\tdns cloudflare {env.CLOUDFLARE_API_TOKEN}\n\t}\n\trespond 404\n}\n' >>"$caddy/Caddyfile"
        docker restart obsidian-caddy >/dev/null
    fi
    cert=$caddy/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/app.rgo.pt/app.rgo.pt.crt
    for _ in $(seq 60); do [ -s "$cert" ] && break; sleep 2; done
    [ -s "$cert" ] || { echo "no certificate yet: docker logs obsidian-caddy" >&2; exit 1; }
    install -o root -g root -m 0644 "$stage/nginx.conf" "$sites/http.rgo-app.conf"
    if ! reload_nginx; then
        rm "$sites/http.rgo-app.conf"
        echo "nginx refused the site, so it was taken out again" >&2
        exit 1
    fi
    ;;
tailnet)
    # Tailscale falls back to userspace mode when it starts before this unit
    # (docs/nas-performance-2026-11-22.md), as it did on 26 November. The restart
    # drops SSH over the tailnet for a few seconds, so it runs detached.
    systemctl start --no-block tailscale-tun.service
    ;;
retire-ignis)
    docker compose --project-directory /volume1/docker/ignis down
    mkdir -p "$kept"
    if [ -e "$sites/http.obsidian.conf" ]; then mv "$sites/http.obsidian.conf" "$kept/"; fi
    reload_nginx
    ;;
restore-ignis)
    docker compose --project-directory /volume1/docker/ignis up -d
    mv "$kept/http.obsidian.conf" "$sites/"
    reload_nginx
    ;;
*)
    sed -n '2,11p' "$0" >&2
    exit 2
    ;;
esac
