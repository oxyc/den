#!/bin/sh
# Tests for den-cloudflare-purge.sh. POSIX sh, run under dash as well as bash.
#
#   sh deploy/den-cloudflare-purge.test.sh
#
# `curl` and `flock` are fakes on PATH; nothing reaches Cloudflare. What matters is that a purge Cloudflare did not
# confirm is never forgotten, and that the token never ends up anywhere but the request.
set -eu

ROOT="$(mktemp -d)"
SCRIPT="$(cd "$(dirname "$0")" && pwd)/den-cloudflare-purge.sh"
trap 'rm -rf "$ROOT"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL - $1" >&2; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$3], got [$2]"; fi; }

BIN="$ROOT/bin"
mkdir -p "$BIN"
PATH="$BIN:$PATH"
export PATH

# `curl`: records its arguments and answers as $CTL says.
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$CURL_LOG"
[ -f "$CTL/unreachable" ] && { echo "curl: (6) Could not resolve host" >&2; exit 6; }
[ -f "$CTL/refused" ] && { echo '{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}'; exit 0; }
echo '{"success":true,"errors":[],"messages":[],"result":{"id":"z"}}'
EOF
# macOS has no flock; the lock itself is not what is under test.
printf '#!/bin/sh\nexit 0\n' > "$BIN/flock"
chmod +x "$BIN/curl" "$BIN/flock"

CTL="$ROOT/ctl"
CONF="$ROOT/purge.env"
PENDING="$ROOT/state/purge.pending"
export CTL CURL_LOG="$ROOT/curl.log"

reset() {
    rm -rf "$CTL" "$ROOT/state" "$CURL_LOG"
    mkdir -p "$CTL"
    : > "$CURL_LOG"
    printf 'CF_Purge_Token=secret-token\nCF_Purge_Zone_ID=zone123\n' > "$CONF"
}
run() {
    RC=0
    DEN_PURGE_CONF="$CONF" DEN_PURGE_PENDING="$PENDING" sh "$SCRIPT" "$@" > "$ROOT/out" 2> "$ROOT/err" || RC=$?
}
count() { c="$(grep -c -- "$1" "$2" 2>/dev/null || true)"; echo "${c:-0}"; }

reset
run atlas
check "a purge succeeds" "$RC" "0"
check "it purges by tag, on the zone" "$(count 'zones/zone123/purge_cache' "$CURL_LOG")" "1"
check "naming the tag" "$(count '{"tags":\["atlas"\]}' "$CURL_LOG")" "1"
check "nothing is owed after" "$([ -e "$PENDING" ] && echo owed || echo clear)" "clear"
check "the token is not printed" "$(count secret-token "$ROOT/out") $(count secret-token "$ROOT/err")" "0 0"

reset
: > "$CTL/unreachable"
run atlas
check "an unreachable Cloudflare fails the run" "$([ "$RC" != 0 ] && echo failed)" "failed"
check "and the tag is owed" "$(cat "$PENDING")" "atlas"
check "and it says so" "$(count 'could not reach Cloudflare; still owed: atlas' "$ROOT/err")" "1"
rm -f "$CTL/unreachable"
run
check "a later run with no tags pays what is owed" "$(count '{"tags":\["atlas"\]}' "$CURL_LOG")" "2"
check "and clears it" "$([ -e "$PENDING" ] && echo owed || echo clear)" "clear"

reset
: > "$CTL/refused"
run atlas
check "a refused purge fails the run" "$([ "$RC" != 0 ] && echo failed)" "failed"
check "and says why" "$(count 'Authentication error' "$ROOT/err")" "1"
run atlas reel
check "an owed tag is not listed twice" "$(sort "$PENDING" | tr '\n' ' ')" "atlas reel "
rm -f "$CTL/refused"
run
check "every owed tag goes in one request" "$(tail -n 1 "$CURL_LOG" | grep -c '{"tags":\["atlas","reel"\]}')" "1"
check "and the run clears them" "$([ -e "$PENDING" ] && echo owed || echo clear)" "clear"

reset
run
check "nothing owed and nothing asked is no request" "$(count . "$CURL_LOG")" "0"
run 'atlas"]}'
check "a tag that is not a plain name is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "before anything is sent" "$(count . "$CURL_LOG")" "0"

reset
rm -f "$CONF"
run atlas
check "a box without the token skips, successfully" "$RC" "0"
check "and sends nothing" "$(count . "$CURL_LOG")" "0"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
