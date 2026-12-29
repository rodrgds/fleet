# rgo-app on the NAS (app.rgo.pt)

The web version of rgo-app, for the phone and any other browser on the tailnet.
The Mac app syncs its vault with this copy while it is open (`"sync"` in its
`config.json`). `modules/apps/rgo-app` opens the app at login on both
workstations. It replaced Ignis at obsidian.rgo.pt. The app's own documentation is in its
repository (`web/README.md`).

```text
phone ──tailnet──▶ DSM nginx (app.rgo.pt, 443) ──▶ app (127.0.0.1:8787)
                                                      │ reads and writes
CouchDB secondbrain ◀── livesync (rgo-app user) ──▶ ./vault
                                  website drafts ──▶ rgo-vps:4322/_preview
```

There is no login: nginx only answers tailnet addresses, and the app refuses
any other Host or Origin. Anyone on the tailnet can read and change the notes.

## Why it has its own login and copy of the vault

Renaming or trashing a note deletes a document in CouchDB. `vault-agent` may not
delete, and one refused delete stops the LiveSync daemon until the document is
put right by hand. On 24 December 2026, just after Ignis was pointed at the
agents' folder, that is what happened. So this project has a `rgo-app` CouchDB
user that may delete, with its own daemon and folder, and `vault-agent` keeps
its rule. Never mount `/volume1/docker/vault-agent/vault` here.

A trashed note stays in `./vault/.trash`, which LiveSync does not sync.

## Files

| File | Installed as |
| --- | --- |
| `compose.yaml`, `livesync-settings.json`, `count_deletions.py`, `../vault-publish/render_settings.py` | `/volume1/docker/rgo-app/`, root 0644 |
| `nginx.conf` | `/usr/local/etc/nginx/conf.d/http.rgo-app.conf` |
| `install.sh` | run from the staging folder, as root |
| `Dockerfile`, `deploy.sh` | stay here |

## Update

From a workstation, after building the web version in the app's repository:

```bash
web/server/build linux && web/build
~/.config/home/modules/shared/rgo-app/deploy.sh
```

It needs no root. `deploy.sh --rollback` returns to the version before. Open
windows move to a new version by themselves once nobody is using them.

## Installation

1. **CouchDB user.** From a tailnet workstation. curl prompts for the CouchDB
   admin password (user `livesync`). The user needs no design document.

   ```bash
   COUCH=https://rgo-nas.long-barometric.ts.net:8443
   umask 077
   openssl rand -base64 33 | tr -d '/+=\n' > ~/rgo-app-pw
   python3 -c 'import json,sys; print(json.dumps({"name":"rgo-app","password":open(sys.argv[1]).read(),"roles":[],"type":"user"}))' ~/rgo-app-pw \
     | curl -fsS -u livesync -X PUT "$COUCH/_users/org.couchdb.user:rgo-app" -H 'Content-Type: application/json' --data-binary @-
   curl -fsS -u livesync "$COUCH/secondbrain/_security"
   ```

   Add `"rgo-app"` to `members.names` in that document, keep every other entry,
   and `PUT` it back to the same URL.

2. **Stage** in `/volume1/homes/kraktoos/rgo-app-stage` (send a tar stream over
   ssh): the files above, `rgo-app-pw`, and `rgo-app-idkey` holding the
   `obsidian_livesync_id_key_encrypted` sops secret.

3. **Install**, as root on the NAS:

   ```bash
   cd /volume1/homes/kraktoos/rgo-app-stage
   bash install.sh folders "$PWD"   # first sync, takes a few minutes
   bash install.sh site "$PWD"      # certificate and nginx
   bash install.sh tailnet          # only if website previews time out
   rm -r /volume1/homes/kraktoos/rgo-app-stage
   ```

   `folders` backs up the database first. It starts the live sync only when the
   first copy has every file of vault-agent's folder and has deleted nothing.

4. **DNS**: `app.rgo.pt`, type A, `100.88.5.41`, not proxied.

5. `deploy.sh` from the workstation.

6. **Check** on the phone: create a note, rename it and trash it. Each step must
   reach another device, and
   `docker logs --since 10m rgo-app-livesync-1` must not say `Replication denied`.

A change takes 20 to 35 seconds to reach another device: LiveSync syncs every
write to a disk that needs about 0.3 s each time. The app itself saves at once.

## Ignis

Retired on 29 December 2026.

`install.sh retire-ignis` stops obsidian.rgo.pt. The Compose file, its data in
`/volume1/docker/ignis` and its Docker volumes stay, and the nginx site moves to
`/usr/local/etc/nginx/rgo-retired`. `install.sh restore-ignis` undoes it. After
a few weeks without needing it, delete those, the `obsidian.rgo.pt` DNS record
and its block in `/volume1/docker/obsidian-caddy/Caddyfile`. Keep the
`obsidian-caddy` project: it renews the certificate for app.rgo.pt.
