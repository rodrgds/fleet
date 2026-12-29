#!/bin/bash
# Ships the web build of rgo-app to rgo-nas. Needs no root once README.md's
# installation is done.
#
#   deploy.sh [APP_DIR]      build output of `web/server/build linux` and `web/build`
#   deploy.sh --rollback     go back to the version before this one
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
nas=${RGO_NAS:-kraktoos@rgo-nas}
docker=/usr/local/bin/docker
# The NAS key is saved under its short name.
remote() { ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes -o HostKeyAlias=rgo-nas "$nas" "$@"; }
restart="$docker compose --project-directory /volume1/docker/rgo-app up -d --no-deps app"

if [ "${1:-}" = --rollback ]; then
    remote "$docker tag rgo-app:previous rgo-app:current && $restart"
else
    app=${1:-$HOME/dev/rgo-app}
    rev=$(git -C "$app" rev-parse --short HEAD)
    context=$(mktemp -d)
    trap 'rm -rf "$context"' EXIT
    cp "$here/Dockerfile" "$context/"
    cp "$app/build/web/server-linux-amd64" "$context/rgo"
    cp -R "$app/build/web/static" "$context/static"
    chmod -R a+rX "$context"
    # macOS adds pax headers that the NAS's Docker mistakes for a Dockerfile.
    COPYFILE_DISABLE=1 tar --format ustar -C "$context" -cf - . | remote "$docker build -q -t rgo-app:$rev -"
    remote "$docker tag rgo-app:current rgo-app:previous 2>/dev/null || true
        $docker tag rgo-app:$rev rgo-app:current && $restart"
fi

for _ in 1 2 3 4 5 6 7 8 9 10; do
    code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' https://app.rgo.pt/ || true)
    [ "$code" = 200 ] && { echo "app.rgo.pt answers"; exit 0; }
    sleep 1
done
echo "app.rgo.pt answers $code; go back with: $0 --rollback" >&2
exit 1
