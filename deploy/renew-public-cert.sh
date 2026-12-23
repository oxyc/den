#!/bin/sh
# Issue/renew the wildcard certificate for the public media zone (*.$DEN_PUBLIC_ZONE) by DNS-01.
# Nothing inbound is involved, so this never touches the firewall gate and may run while a film plays: a running
# proxy keeps the certificate it loaded, and the on-demand proxy loads whatever is installed when it next starts.
set -eu

ENV_FILE=${DEN_PUBLIC_ENV:-/opt/den/deploy/.env}
[ -f "$ENV_FILE" ] && { set -a; . "$ENV_FILE"; set +a; }
: "${DEN_PUBLIC_HOST:?set DEN_PUBLIC_HOST in deploy/.env}"
# The zone is the host without its random label. It holds only this record, which is what bounds the DNS token.
ZONE=${DEN_PUBLIC_ZONE:-${DEN_PUBLIC_HOST#*.}}
# acme.sh runs as root, reaches the network and holds the ACME account key, so it is a pinned checkout kept apart
# from /opt/den (which den-update rewrites) with its state under /var/lib/den (which is backed up). See deploy/README.md.
ACME_SH=${ACME_SH:-/opt/acme.sh/acme.sh}
ACME_HOME=${ACME_HOME:-/var/lib/den/acme}
CERT_DIR=${DEN_PUBLIC_CERT_DIR:-/etc/den/public-cert}
# The Cloudflare token lives outside /opt/den, so den-update cannot carry it. It needs Zone / DNS / Edit AND Zone / Zone /
# Read on the media zone alone: dns_cf reads the zone before it writes the challenge record (the "Edit zone DNS"
# template lacks the read, and the 403 lands mid-issuance).
CF_TOKEN_FILE=${CF_TOKEN_FILE:-/etc/den/cloudflare-dns.env}
# A pinned tool that upgrades itself is not pinned.
export AUTO_UPGRADE=0
# Un-installed, acme.sh falls back to /root/.acme.sh for its working directory. Point it at the state directory, so
# nothing it writes lands outside what is backed up, and /opt/acme.sh stays exactly the release. It still finds
# dnsapi/ beside itself.
export LE_WORKING_DIR="$ACME_HOME"

acme() { "$ACME_SH" --config-home "$ACME_HOME" --cert-home "$ACME_HOME/certs" "$@"; }

matching_pair() {
    cert_public=$(openssl x509 -in "$CERT_DIR/fullchain.pem" -pubkey -noout 2>/dev/null) || return 1
    key_public=$(openssl pkey -in "$CERT_DIR/key.pem" -pubout 2>/dev/null) || return 1
    [ "$cert_public" = "$key_public" ]
}

if [ "${1:-}" = check-age ]; then
    cert=$CERT_DIR/fullchain.pem
    [ -f "$cert" ] || { echo "public certificate is missing" >&2; exit 1; }
    [ -f "$CERT_DIR/key.pem" ] && matching_pair || {
        echo "public certificate and key do not match" >&2
        exit 1
    }
    # Renewal starts with 30 days left, so under 14 means several daily runs have failed. Read the certificate
    # itself: copying a stale file must not make it look fresh.
    openssl x509 -in "$cert" -noout -checkend 1209600 >/dev/null || {
        echo "public certificate has less than 14 days remaining" >&2
        exit 1
    }
    exit 0
fi

[ -x "$ACME_SH" ] || { echo "acme.sh is not installed at $ACME_SH" >&2; exit 2; }
# Refuse to run anything but the reviewed code. The hashes are of the files that are executed: a checkout's .git/HEAD
# says only what git believes is checked out, so an edited script (or an annotated tag's object hash) would pass it.
# The DNS plugin is sourced with the Cloudflare token in its environment, so it is pinned as well as acme.sh itself.
pinned() {
    set -- "$1" "$2" $(sha256sum "$1" 2>/dev/null)
    [ "${3:-}" = "$2" ] || {
        echo "$1 does not match its pinned sha256 $2" >&2
        exit 2
    }
}
: "${ACME_SH_SHA256:?set ACME_SH_SHA256 in deploy/.env to the sha256 of the reviewed acme.sh}"
: "${ACME_DNS_CF_SHA256:?set ACME_DNS_CF_SHA256 in deploy/.env to the sha256 of the reviewed dnsapi/dns_cf.sh}"
pinned "$ACME_SH" "$ACME_SH_SHA256"
pinned "$(dirname "$ACME_SH")/dnsapi/dns_cf.sh" "$ACME_DNS_CF_SHA256"
[ -f "$CF_TOKEN_FILE" ] || { echo "no Cloudflare DNS token at $CF_TOKEN_FILE" >&2; exit 2; }
[ "$(stat -c '%a %u' "$CF_TOKEN_FILE")" = "600 0" ] || {
    echo "$CF_TOKEN_FILE must be mode 0600 and owned by root" >&2
    exit 2
}

# Staging unless production is asked for by name. A production issuance spends a real rate limit and puts a public
# entry in Certificate Transparency, and provisioning enables the timer that calls this: an unset value must never
# mean "issue for real, unattended". Changing the server also forces a reissue, so going live is one deliberate edit.
server=${ACME_SERVER:-letsencrypt_test}
echo "acme.sh server: $server" >&2
state_file=$CERT_DIR/issued-for
desired_state=$(printf '%s\n%s' "$ZONE" "$server")
state_matches=0
if [ -f "$state_file" ] && [ "$(cat "$state_file")" = "$desired_state" ]; then
    state_matches=1
fi
pair_matches=0
if [ -f "$CERT_DIR/fullchain.pem" ] && [ -f "$CERT_DIR/key.pem" ] && matching_pair; then
    pair_matches=1
fi

# Most daily ticks stop here: no network and no certificate write while this certificate has more than 30 days left
# and was issued for exactly this zone and ACME server. The age check still alarms if issuance ever fails after that.
if [ "$pair_matches" -eq 1 ] && [ "$state_matches" -eq 1 ] && \
   openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkend 2592000 >/dev/null 2>&1; then
    exit 0
fi

install -d -m 0700 "$ACME_HOME"
exec 9>"$ACME_HOME/.renew.lock"
flock -n 9 || { echo "another renewal is running"; exit 0; }
install -d -m 0750 "$CERT_DIR"

set -a; . "$CF_TOKEN_FILE"; set +a
set +e
force=
[ "$state_matches" -eq 1 ] || force=--force
acme --issue --server "$server" --dns dns_cf -d "*.$ZONE" --keylength 2048 $force
issue_status=$?
set -e
# acme.sh returns 2 when the existing certificate is not due. That is a successful daily check, not a failed unit.
[ "$issue_status" -eq 0 ] || [ "$issue_status" -eq 2 ] || exit "$issue_status"
[ "$issue_status" -ne 2 ] || [ "$state_matches" -eq 1 ] || {
    echo "acme.sh did not issue for the changed public certificate configuration" >&2
    exit 1
}
if [ "$issue_status" -eq 0 ] || [ "$pair_matches" -eq 0 ] || \
   [ ! -f "$CERT_DIR/key.pem" ] || [ ! -f "$CERT_DIR/fullchain.pem" ]; then
    acme --install-cert -d "*.$ZONE" \
        --key-file "$CERT_DIR/key.pem" --fullchain-file "$CERT_DIR/fullchain.pem"
    chmod 0640 "$CERT_DIR/key.pem" "$CERT_DIR/fullchain.pem"
    matching_pair || { echo "installed public certificate and key do not match" >&2; exit 1; }
    if [ "$issue_status" -eq 0 ]; then
        state_tmp=$CERT_DIR/.issued-for.$$
        (umask 027 && printf '%s\n' "$desired_state" > "$state_tmp")
        mv "$state_tmp" "$state_file"
    fi
    # The on-demand public proxy loads whatever is installed when it next starts. The home-network one is always on and
    # keeps the certificate it started with, so without this it would carry the old one past its expiry, and home Wi-Fi
    # playback alone would start failing with nothing in the journal to say why. try-restart is a no-op when it is off.
    systemctl try-restart den-lan-proxy.service 2>/dev/null || true
fi
