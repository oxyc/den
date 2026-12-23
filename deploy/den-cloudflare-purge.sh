#!/bin/sh
# den-cloudflare-purge — drop cached answers from Cloudflare by cache tag, once what they say has changed.
#
#   den-cloudflare-purge atlas    # purge everything tagged `atlas` (and anything still owed)
#   den-cloudflare-purge          # only retry what an earlier run could not purge
#
# The public name is fronted by Cloudflare, which keeps each service's GET answers for as long as their
# `s-maxage` says — up to a month. That is only safe because this runs whenever the data behind an answer
# changes: den-update after it deploys a service, atlas-dataset-sync after atlas loads a new dataset. A
# change to an answer's SHAPE is not purged; it gets a new URL, so a client a release behind keeps the
# answer it understands.
#
# A purge that fails is OWED, not forgotten: its tags stay in $PENDING, every later run sends them first,
# and the run exits non-zero so the calling unit shows in `systemctl --failed`. Forgetting one would leave
# a month of stale answers with nothing to say so.
#
# The token lives in /etc/den/cloudflare-purge.env (mode 0600, root, by hand — never in .env or git):
#   CF_Purge_Token=…     an API token with only Zone › Cache Purge › Purge, on the one zone
#   CF_Purge_Zone_ID=…
# A box without the file does not purge at all; that is a skip, not a failure.
set -eu

CONF="${DEN_PURGE_CONF:-/etc/den/cloudflare-purge.env}"
PENDING="${DEN_PURGE_PENDING:-/var/lib/den/cloudflare-purge.pending}"
API="${DEN_PURGE_API:-https://api.cloudflare.com/client/v4}"

log() { echo "den-cloudflare-purge: $*"; }

if [ ! -f "$CONF" ]; then
    log "no $CONF on this box — nothing is purged"
    exit 0
fi
# shellcheck disable=SC1090
. "$CONF"
if [ -z "${CF_Purge_Token:-}" ] || [ -z "${CF_Purge_Zone_ID:-}" ]; then
    log "$CONF lacks CF_Purge_Token or CF_Purge_Zone_ID" >&2
    exit 1
fi

mkdir -p "$(dirname "$PENDING")"
# One purge at a time: den-update and the dataset sync can both run at once, and a tag appended while
# another run is clearing the list must not be cleared with it.
exec 9>"$PENDING.lock"
flock 9

for tag in "$@"; do
    # A tag becomes JSON below, so it is held to the characters the services send.
    case "$tag" in
        "" | *[!a-z0-9-]*) log "refusing tag '$tag'" >&2; exit 1 ;;
    esac
    grep -qxF "$tag" "$PENDING" 2>/dev/null || echo "$tag" >> "$PENDING"
done
[ -s "$PENDING" ] || exit 0

tags="$(sed 's/.*/"&"/' "$PENDING" | paste -sd, -)"
names="$(tr '\n' ' ' < "$PENDING")"
if ! answer="$(curl -sS -m 30 -X POST "$API/zones/$CF_Purge_Zone_ID/purge_cache" \
    -H "Authorization: Bearer $CF_Purge_Token" -H 'Content-Type: application/json' \
    --data "{\"tags\":[$tags]}" 2>&1)"; then
    log "could not reach Cloudflare; still owed: ${names}— $(printf '%.200s' "$answer")" >&2
    exit 1
fi
case "$answer" in
    *'"success":true'*) : ;;
    *) log "Cloudflare refused the purge; still owed: ${names}— $(printf '%.300s' "$answer")" >&2; exit 1 ;;
esac
rm -f "$PENDING"
log "purged $names"
