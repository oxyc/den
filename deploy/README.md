# Den backend stack: deploy and updates

The companion services Den's apps talk to. Their owning repositories build and publish signed container images to
GHCR; this directory is the kit that runs them on one Linux host. It is generic: every site-specific value (addresses,
domains, secrets) lives in one gitignored `.env` on the host, never in this repository.

| Service | Image | Host port | Role |
|---|---|---|---|
| den-hearth | `ghcr.io/oxyc/den-hearth` | 8080 Scout, 8092 Reel, 8093 Subtitles, 8095 Remux (8090 combined) | Stremio streams, trailers, subtitles, signed HLS sessions: one container ([below](#den-hearth-scout-reel-subtitles-remux)) |
| den-hearth-controller | `ghcr.io/oxyc/den-hearth-controller` | none (host network) | optional Apple TV Companion wake sidecar ([below](#apple-tv-wake-controller)) |
| den-atlas | `ghcr.io/oxyc/den-atlas` | 8081 | dataset-backed discovery |
| den-embed | `ghcr.io/oxyc/den-atlas-embed` | internal | embeddings; API-compatible service published and signed by den-atlas |
| den-edge | `ghcr.io/oxyc/den-edge` | 8094, 8096 | sync relay and web app; the Cast sender/away player on its own host |
| den-mcp | `ghcr.io/oxyc/den-mcp` | internal | MCP server for assistants, behind den-edge |

## Invoking from another repository

The kit is meant to be run from a site repository (your own infrastructure repo) that pins a Den tag and holds the
site's own `.env`. Nothing site-specific lives in Den: a different site changes the env file, never this tree.

Inputs:

| Input | Meaning |
|---|---|
| Den tag | The release of this repository to deploy, e.g. `vX.Y.Z`. Pin it in the site repository. |
| Site env file | Path to the site's `.env`, built from [`.env.example`](.env.example). Kept private; it holds secrets. |
| Target | A Debian-class host (or a container on one) with systemd, podman and Quadlet, reachable over ssh as root. |

Commands (from a machine with git and ssh; `HOST` is whatever `ssh` reaches, `-- <cmd>` is how you run a command on
the target, for example `incus exec den --` when the target is a container):

```bash
# 1. Take the deploy/ tree at the pinned tag. git archive sends tracked files only, so no .env travels with it.
git clone --depth 1 --branch "$DEN_TAG" https://github.com/oxyc/den.git den-at-tag
git -C den-at-tag archive --format=tar -o "$PWD/deploy.tar" HEAD deploy

# 2. Extract it over /opt/den on the target. Extract over the existing directory: never move or remove
#    /opt/den/deploy, because the live .env sits inside it.
ssh "$HOST" 'tar -x -C /opt/den' < deploy.tar

# 3. First install only: put the site env file in place (mode 0600), then provision.
ssh "$HOST" 'umask 077; cat > /opt/den/deploy/.env' < "$SITE_ENV"
ssh "$HOST" '/opt/den/deploy/provision-podman.sh'
```

Upgrading the kit is steps 1 and 2 with a newer tag, then `provision-podman.sh` (it restarts only the units whose
files changed, see "Provisioning"). Changing the site's values is editing `.env` and running `render-env.sh`
(see "The environment"). A script that systemd runs from `/usr/local/bin` is an installed copy: see
"Installed copies" for how to confirm it matches the tree.

## How it is deployed

**Quadlet + rootful podman** on one host (or in an unprivileged container on it). No docker, no compose, no
Watchtower. `provision-podman.sh` installs `quadlet/*.container` plus the shared `den.network` into
`/etc/containers/systemd/`, runs them as systemd services, and enables `den-update.timer`.

- Each unit names `Image=ghcr.io/oxyc/<image>:latest`; `den-update` pins the digest it verified in a drop-in
  (`<unit>.container.d/10-digest.conf`) over it.
- Every addon image runs as the same non-root uid, 65532. Writable state lives in host dirs bind-mounted from
  `/var/lib/den/`: `atlas-data`, `hearth-cache`, `edge-data`, `apple-tv-controller`, `edge-provider-cache`, all but the
  dataset owned by 65532. `edge-data` is den-edge's real state (library logs, inboxes, pairing), not a cache: den-restic
  backs it up (see "Rebuilding the box"). Provider answers (TMDB, OMDb, content warnings, SkipDB, shared title metadata)
  live in `edge-provider-cache`: they survive image and container replacement but are deliberately absent from
  restic, because providers and clients can rebuild them. Provisioning never ages or clears this tree; den-edge applies
  each provider's retention policy. Do not clear or shrink it as generic disk cleanup.
- Reel's downloaded-media cache is a separate cache under `hearth-cache`, capped by `REEL_CACHE_MAX_BYTES`. Size it to
  the disk; do not lower it from a filesystem snapshot alone.
- **den-edge's and den-hearth's host ports are systemd sockets** (`quadlet/den-edge.socket`: `:8094`, `:8096`;
  `quadlet/den-hearth.socket`: `:8080`, `:8090`, `:8092`, `:8093`, `:8095`; installed to `/etc/systemd/system`, which
  Quadlet does not read), not published ports. systemd keeps them open while the container is replaced, so a deploy
  (`den-update`) or a restart queues connections in the kernel for the second the new container takes, instead of
  refusing them. The container gets them from fd 3. Paths between containers by name on `den.network` are not covered
  and still see the restart's second of refusals. The sockets bind `0.0.0.0` (IPv4), so LAN, tailnet and tunnel peers
  keep their real addresses for `TRUSTED_PROXIES`; a caller on the box itself is seen as `127.0.0.1`. To stop either
  for real (restoring `edge-data`), stop its socket as well, or the next request starts it again.
  Switching an existing box over: [socket switch-over](#socket-switch-over).
- **Provisioning restarts only what changed** (`unit-stamp.sh`): a unit is restarted when its Quadlet file, drop-ins
  (not den-update's `10-digest.conf`), socket, env file or a file it mounts differs from what it was last started with
  by provisioning, or when it is not running. A re-run that changes nothing restarts nothing. The stamps are in
  `/var/lib/den/provisioned/<unit>`; delete one (or `systemctl restart` the unit) to restart it regardless.
- Logs: every container and Podman itself writes to journald; the journal is in RAM, capped at 40 MB
  (`provision-podman.sh`), so it is gone after a restart, by design. `LOG_REQUESTS` is on: one line per request, config
  segments and query strings redacted. `podman logs --since 1h den-hearth` on the target.
- Watchdog: `den-watchdog.timer` observes every five minutes and emits only state transitions: failed `den-*` units,
  Edge/Hearth/Atlas health degradation, bounded Edge error bursts, stale update/dataset/backup work, and authenticated
  Hearth/Atlas metric failures when their tokens are configured. If Edge, Hearth or Atlas fails to answer `/health`
  (transport error or timeout, never an HTTP 200 degraded answer) on two consecutive ticks outside its startup grace,
  the watchdog restarts that unit (rate-limited by `DEN_WATCHDOG_RESTART_COOLDOWN`, default 30 min) and emits a
  `RESTARTED:` alert without adding any continuous healthcheck timer. Alerts always land in
  `journalctl -u den-watchdog`; set `DEN_WATCHDOG_NTFY_URL` (and optional token) for phone push. A failed ntfy
  delivery fails the unit and retains the old state, so the same transition retries on the next tick.
- Device logs: `den-log-collector.service` (`log-collector.py`, plain python3, no container) takes the redacted debug
  log a personal Den build ships when its gitignored `App/Config/Secrets.xcconfig` sets
  `DEN_REMOTE_LOG_HOST = <den-ip>:8787` and the token matching `DEVICE_LOG_TOKEN`. It lands in its own journald
  namespace (RAM, capped at 20 MB, so it cannot evict the addons' logs): `journalctl --namespace=den-device -f`.
- Debugging a request: every addon sends `Server-Timing` (where the time went) and `X-Den-Degraded: <reason>` on a
  stale or fallback answer; den-scout also takes `?debug=1` on a stream request.
- Every addon serves `GET /metrics` (Prometheus text) behind `METRICS_TOKEN` and 404s without it. Nothing scrapes it:
  read it on demand with `curl -H "Authorization: Bearer $METRICS_TOKEN" http://<den-ip>:8080/metrics`.

### The environment

`/opt/den/deploy/.env` is the one source of every service's config and secrets, and is never committed.
[`.env.example`](.env.example) lists every variable, all optional, with its meaning. `render-env.sh` maps the prefixed
keys onto the names each addon reads (`SCOUT_CONFIG_KEY` becomes `CONFIG_KEY` in den-hearth's scout) and writes one env
file per unit into `/etc/den/env/`, giving each service only its own keys.

The site is described by four facts; every address is derived from them (den-edge's `GET /routes` table, the LAN map,
the public names, each addon's public base URL, the trusted proxies), and any derived value can still be set on its own:

| Variable | Meaning |
|---|---|
| `DEN_LAN` | the box's LAN address, e.g. `192.0.2.10` |
| `DEN_PROXY` | the host running Tailscale Serve (its `X-Forwarded-For` is trusted), e.g. `192.0.2.20` |
| `DEN_TAILNET` | Tailscale Serve's origin, den-edge at its root, e.g. `https://box.tail0000.ts.net:8443` |
| `DEN_PUBLIC` | the domain of the public `d`, `d-api`, `d-scout`, `d-play`, `d-subs`, `d-atlas`, `den-tv` and `cast` names, e.g. `example.com` |

Each is optional: without `DEN_PUBLIC` nothing is public, without `DEN_TAILNET` nothing is on the tailnet, and a box
reached only at home needs `DEN_LAN` alone. Further groups (public media host and certificate, sealed config keys,
metrics tokens, backup, trusted proxies, feature gates) are documented in the example file.

To change a value: `cp -p .env .env.bak-<UTC stamp>`, edit that one line, run
`/opt/den/deploy/render-env.sh /opt/den/deploy/.env`, restart the affected unit and check its startup line, then delete
the backup (it holds the secrets too). Do not print or paste the file; to read one live value ask the service
(`podman exec <unit> printenv NAME`). Re-running `provision-podman.sh` also re-renders every env file from `.env` and
drops hand edits to the rendered files.

- **Secrets.** A container's env file is what `podman inspect` prints, so `render-env.sh` keeps the containers'
  secrets (non-empty `*_KEY`, `*_KEYS_PREV`, `*_SECRET`, `*_SECRETS_PREV`, `*_TOKEN`, `*_PASSWORD`; never
  `*_PUBLIC_KEY[S]`) out of `den-{edge,hearth,atlas,mcp,embed}.env`. Each becomes a podman secret `<unit>_<NAME>`, handed
  to the container as the same variable by `/etc/containers/systemd/<unit>.container.d/40-secrets.conf`; render-env
  reloads systemd when that drop-in changes, and den-update's probe gets the same secrets. The drop-in carries a digest
  of the values so a rotation restarts the unit; it is keyed with the root-only random
  `/var/lib/den/secrets-digest.key` (made on first render). `render-env.sh` refuses a secret left at an example value
  (`changeme`, ...). The host services' env files (restic, the log collector, the public listener) are unchanged.
- **Trusted proxies.** A bare `EDGE_TRUSTED_PROXIES` entry may supply `X-Forwarded-For`; only `cf:<ip>` entries may
  supply `CF-Connecting-IP`. `render-env.sh` refuses to give both kinds of authority to one address, so a tunnel
  connector needs a source address distinct from Tailscale Serve.
- **Hosted TV face.** The public `https://den-tv.<DEN_PUBLIC>` face serves LG/webOS TVs and must stay outside
  interactive Cloudflare Access, which TVs cannot complete. Each exact `TV_WEB_HOSTS` name selects den-edge's TV face:
  normal API and service routes run first with their ordinary authorization, and unmatched GET/HEAD requests fall back
  to the TV shell. Treat the whole host as an app, not static files. Allowed cross-origin requests receive an exact
  Origin echo and `Vary: Origin`; never permit the opaque `null` origin globally. Packaged Samsung/Tizen builds compile
  the `d-api` API and `d` service origins instead: add the installed widget's exact origin to `WEB_ORIGINS`.
- **Installing the media addons.** Install them through Hearth's one page at `<private-edge-origin>/den/configure`; the
  resulting manifest is under `/den`. Atlas remains independently installable at `d-atlas`. den-edge's `GET /routes` on
  `d.<DEN_PUBLIC>` is `ROUTES_PUBLIC` (public names only, no LAN or tailnet address) while `d-api`, the LAN and the
  tailnet serve the full table. Set `EDGE_ROUTES_PUBLIC=` (empty) to serve the full table everywhere.
- **Tailnet HTTPS.** `tailscale serve` on the proxy host publishes one origin for `DEN_TAILNET`: `/` to den-edge
  (`:8094`), `/atlas` to `:8081`, `/scout` to `:8080`, `/remux` to `:8095/remux`. `serve` strips the mount path, so
  `/atlas/health` reaches atlas's `/health`; Remux's routes are under `/remux` already, so its target keeps the path.
  Set it up once with `tailscale serve --bg --https=<port> http://<DEN_LAN>:8094` and `--set-path <path> <target>`
  for each of the others; tailscaled keeps it across reboots.

### Socket switch-over

One time per box and unit, only for a box provisioned before the sockets existed (a fresh box does it itself). `U` is
`den-edge` or `den-hearth`; do den-edge first. Do not re-run `provision-podman.sh` for this: it re-renders every env
file from `.env`.

If the container is not handed the sockets (an image older than den-edge#582 / den-hearth#89), systemd holds the ports,
nobody reads them, and every request hangs. So the trial runs first and the rollback is short and fixed. Do not roll
`U` back to an image older than those releases while its socket is installed; roll the unit back first.

1. Release `U` with socket activation and let `den-update U` deploy it.
2. Extract this tree over `/opt/den` (see "Invoking from another repository").
3. Trial on spare ports: `/opt/den/deploy/socket-trial.sh U`. It runs the same image under a throwaway socket on
   loopback with scratch state, checks `/health` and the `serving on an inherited socket` log lines, restarts it three
   times under a curl loop and reports refused/failed requests. Go on only on `PASS`.
4. Switch (`cd /opt/den/deploy`):
   ```bash
   U=den-edge   # or den-hearth
   cp -p /etc/containers/systemd/$U.container /root/$U.container.pre-socket
   install -m 0644 quadlet/$U.container /etc/containers/systemd/
   install -m 0644 quadlet/$U.socket /etc/systemd/system/
   systemctl daemon-reload
   systemctl stop $U.service          # the old unit holds the ports until now: one refusal window, a second
   systemctl enable --now $U.socket
   systemctl start $U.service
   ```
   The Reel public route is gated by `den-public-reel-rollout`; run `den-update --probe-hearth` after starting hearth.
5. Verify: `systemctl is-active $U.socket`, `ss -ltnp | grep systemd`, `curl http://<DEN_LAN>:8094/health` (den-edge)
   or `den-update --probe-hearth`, and `podman logs $U 2>&1 | grep 'inherited socket'` (2 lines for den-edge, 5 for
   den-hearth). Then `systemctl restart $U` with a curl loop against one of its ports: nothing is refused.

Roll back (also the fix if step 5 hangs):

```bash
systemctl stop $U.service
systemctl disable --now $U.socket
rm /etc/systemd/system/$U.socket
cp -p /root/$U.container.pre-socket /etc/containers/systemd/$U.container
systemctl daemon-reload
systemctl start $U.service        # publishes its ports itself again
```

Keep `/root/$U.container.pre-socket` until the socket has survived a `den-update` deploy.

### Public media (Cast and away playback)

`cast.<DEN_PUBLIC>` reaches den-edge through a tunnel on host `:8096`. den-edge answers that host (`CAST_ORIGIN`) with
the static Cast page and nothing else; `den-update` refuses a den-edge image that answers it otherwise. The page
launches Google's Default Media Receiver unless `EDGE_CAST_APP_ID` names a registered receiver of your own.

Video never traverses the tunnel: member-authenticated den-edge session creation returns a signed
`https://<DEN_PUBLIC_HOST>/remux/s/...` URL. Forward public TCP/443 to the box and leave router UPnP disabled; no other
public port is needed.

The gate starts closed. On a valid member session, den-edge asks `den-public-listener` (over a Unix socket) to admit
the exact browser IPv4 address, or both address families for a Cast receiver whose egress address is unknowable. Only
then is the TLS proxy (`den-public-proxy`, Caddy) started. Caddy has no access log and proxies only the strict signed
session path shapes and methods; den-remux still verifies the signature. When the session gauge returns to zero (and
no Reel lease remains) the grants are removed, Caddy stops and the nft table is removed. New TCP/443 connections are
rate-limited per source. At idle the helper and the proxy have zero resident processes and write no persistent state.
The listener is enabled only when `DEN_PUBLIC_HOST`, `/etc/den/cloudflare-dns.env` and at least one signed-media
purpose (`METRICS_TOKEN` or `REEL_PLAY_SECRET`) exist.

Signed Reel media at `/reel/m/s/<blob>` is prepared as a transaction: only `GET`, `HEAD` and `OPTIONS` reach den-reel on
loopback, and the route is installed only when `REEL_PLAY_SECRET` is non-empty (an unsigned Reel accepts caller-built
media blobs). Before a changed secret renders, provisioning persists a rollout marker that keeps public Caddy from
starting, stops the listener and withdraws the Reel fragment; it restarts den-hearth, requires the signed bounded-media
validator response, adapts the full Caddy configuration with the pinned image, persists the fragment and removes the
marker last. A failure or reboot at any step leaves the route closed; rerunning resumes. `den-update` uses the same
prepare/prove/publish sequence around every den-hearth replacement and rollback.

**The public name.** Media is served on one random label under a zone that holds nothing else
(`DEN_PUBLIC_HOST=<label>.<zone>`), never under `DEN_PUBLIC` and never behind the tunnel. The address is dynamic, so the
certificate names the host, not the address. It is a wildcard (`*.<zone>`) from Let's Encrypt by DNS-01, so Certificate
Transparency lists only the wildcard and renewal needs no inbound port. Two timers, both enabled by provisioning:

- `den-public-cert.timer` (daily): `den-renew-public-cert` issues or renews the wildcard when under 30 days remain; the
  following check fails the unit below 14 days.
- `den-public-host.timer` (every 5 minutes): `den-public-host-update` keeps the one A record on the home address. Two
  independent probes (`PUBLIC_IP_PROBES`, default Cloudflare's trace and ipify) must name the same global IPv4 before
  anything is written, a garbage answer is ignored, and writes are at least 5 minutes apart.

**The DNS token** is the one standing third-party credential on the box: a Cloudflare token scoped to the media zone
alone with **both** Zone / DNS / Edit **and** Zone / Zone / Read, and an expiry (acme.sh's `dns_cf` reads the zone
before it writes the challenge record, and fails with a 403 mid-issuance on DNS Edit alone). It lives in
`/etc/den/cloudflare-dns.env` (mode 0600, root, never under `/opt/den`, in an image or in a repository) as `CF_Token=`,
`CF_Account_ID=` and `CF_Zone_ID=`, with the values **unquoted**. Note the expiry somewhere that will be seen: an expired
token silently stops both the address updates and the renewals.

acme.sh runs as root, reaches the network and holds the ACME account key, so it is a pinned release that nothing
upgrades: code at `/opt/acme.sh` (never under `/opt/den`, which `den-update` rewrites), state under
`/var/lib/den/acme`. Take the release tarball of a reviewed tag and run it straight from the extracted tree:

```bash
curl -fsSL -o /tmp/acme.tar.gz https://github.com/acmesh-official/acme.sh/archive/refs/tags/<reviewed-tag>.tar.gz
install -d /opt/acme.sh && tar -xzf /tmp/acme.tar.gz -C /opt/acme.sh --strip-components=1
sha256sum /opt/acme.sh/acme.sh /opt/acme.sh/dnsapi/dns_cf.sh      # into ACME_SH_SHA256 and ACME_DNS_CF_SHA256
```

**Do not run `acme.sh --install`**: it rewrites the shebang, so the installed file no longer equals the published
release and cannot be verified. The wrapper passes `--config-home` and `--cert-home` on every call; only
`den-public-cert.timer` may call acme.sh, and never by hand. The wrapper refuses to run any file whose sha256 is not
the pinned `ACME_SH_SHA256` / `ACME_DNS_CF_SHA256`; verify those off-box against the same tag
(`gh api -H 'Accept: application/vnd.github.raw' 'repos/acmesh-official/acme.sh/contents/acme.sh?ref=<tag>' | sha256sum`).
After the first staging run, confirm `/var/lib/den/acme/account.conf` carries `AUTO_UPGRADE='0'`. **It issues from Let's
Encrypt staging unless `ACME_SERVER=letsencrypt` is set by name**: a production issuance spends a rate limit and puts
a public entry in Certificate Transparency. A newly registered zone can answer NXDOMAIN from public resolvers for a
while: if a first DNS-01 run fails, check `dig <host> @1.1.1.1` before suspecting the token.

**Home Wi-Fi.** A phone on the home network cannot use the public address (most routers do not loop it back in).
`DEN_LAN_HOST` is a second random label in the same zone, kept pointed at `DEN_LAN` by the updater and served over https
by `den-lan-proxy`: Caddy with the same wildcard certificate, always on, bound to the LAN address alone on port 8449 and
proxying to den-remux. den-edge hands the browser that origin as `lanBase` next to the public one. Both `DEN_LAN_HOST`
and `DEN_LAN` must be set: without either nothing is published or bound. `den-lan-proxy` also imports the public
listener's Reel fragment, so signed trailers take the same way in at home. A router that does loop the public name back
delivers it to `:443` from a LAN address; while a lease is open the firewall admits the `/24` around `DEN_LAN` (or
`DEN_LAN_CIDR`) ahead of the grants, with a NEW connection metered like a public visitor (30/second, burst 60). Every
other private address is dropped. The LAN name is **not access control** (den-remux is on plain http on the LAN anyway)
and it puts the LAN address in public DNS, which reveals the subnet; the updater refuses to write anything but a
private address there. Where a router filters public names that resolve to private addresses (DNS rebind protection)
the name will not resolve and the player falls back to the public address.

Checks after provisioning:

```bash
systemctl status den-public-listener.socket den-public-cert.timer den-public-host.timer
nft list table inet den_public
systemctl is-active den-public-proxy       # inactive while no session exists
journalctl -u den-public-host -n 5         # "<host> already points at <address>" once it has run
openssl x509 -in /etc/den/public-cert/fullchain.pem -noout -subject -enddate    # CN=*.<zone>
curl -I https://<public-host>/health       # empty 404, never a health response
```

### Assistants (den-mcp)

Claude and ChatGPT connect to Den as a custom MCP connector at `https://d.<DEN_PUBLIC>/mcp` and search Den's index
(titles, people, filters, "more like this"). Discovery only: no library, watchlist or key reaches them.

- **den-edge is the OAuth server** (`/.well-known/oauth-authorization-server`, `/oauth/register|authorize|token|revoke`)
  and relays `/mcp` to `den-mcp:8080` on den.network. den-mcp has no host port; it asks `den-atlas:8080` by name.
- **One origin, the web app's.** `d` has no Cloudflare Access app, so the assistant's servers register, trade codes for
  tokens and call `/mcp` there, and the person approving is sent to `https://d.<DEN_PUBLIC>/connect`.
- **Browser Integrity Check.** Cloudflare can answer some User-Agents with a 403 (error 1010) before the tunnel. A
  connector that fails to add with nothing in den-edge's log was stopped there: look in Cloudflare's Security Events and
  skip the check for `/mcp`, `/oauth/*` and `/.well-known/oauth-*`.
- **Tokens** are den-edge's Ed25519 JWS, 15 minutes, checked by den-mcp with the public key alone. Refresh tokens rotate
  and live in `edge-data/oauth/` (backed up with `edge-data`).
- **Off until configured.** den-mcp runs only once `render-env.sh` has an origin for it and `MCP_TOKEN_PUBLIC_KEYS`
  (it writes `/etc/den/env/den-mcp.enabled`, the unit's `ConditionPathExists`). Without it the unit is skipped and
  den-update leaves it alone.
- **Cutting someone off.** Settings > Assistants > Disconnect ends a connection at its next call. Revoking a guest's
  invite ends every connection made in its name; a library key reset ends its members'.

Turning it on, once:

```bash
# 1. A signing key (a secret) into .env, then render and restart den-edge:
python3 -c 'import os,base64;print(base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode())'
#    EDGE_OAUTH_SIGNING_KEY=<that>   in /opt/den/deploy/.env
/opt/den/deploy/render-env.sh /opt/den/deploy/.env && systemctl restart den-edge
# 2. Its public half, from den-edge's startup line, into .env for den-mcp:
podman logs den-edge 2>&1 | grep -o 'oauth=on([^)]*)'      # ... key <PUBLIC>
#    MCP_TOKEN_PUBLIC_KEYS=<PUBLIC>
/opt/den/deploy/render-env.sh /opt/den/deploy/.env && systemctl restart den-mcp
# 3. Checks (through den-edge)
curl -s https://d.<DEN_PUBLIC>/.well-known/oauth-protected-resource/mcp
curl -si https://d.<DEN_PUBLIC>/mcp -X POST | grep -i www-authenticate   # 401 naming the resource metadata
```

Then add `https://d.<DEN_PUBLIC>/mcp` as a custom connector in the assistant; it registers itself and sends you to Den
Web to allow it. **Rotating the key:** add the new public key to `MCP_TOKEN_PUBLIC_KEYS` beside the old
(comma-separated), restart den-mcp, then change `EDGE_OAUTH_SIGNING_KEY` and restart den-edge; drop the old public key
15 minutes later. Connections survive it.

### Detected intro and credits

When SkipDB has no times for an episode, den-edge's `/skipdb` falls back to den-remux's `/segments`. Both read one
shared secret, `SEGMENTS_KEY`, which `render-env.sh` writes unprefixed into `den-edge.env` and as `REMUX_SEGMENTS_KEY`
into `den-hearth.env`. Empty leaves detection off. A scan finds the episode's releases through den-remux's own scout
install, so `REMUX_SCOUT_INSTALL_URL` must be set too (a `/configure` link: origin plus the config segment, no
`/manifest.json`). To turn it on, put `SEGMENTS_KEY=$(head -c 32 /dev/urandom | base64)` in `.env`, render, and restart
den-edge and den-hearth.

## den-hearth (Scout, Reel, Subtitles, Remux)

[`oxyc/den-hearth`](https://github.com/oxyc/den-hearth) runs Scout, Reel, Subtitles and Remux as one process, and is the
only unit that serves them. `:8090` is Hearth's combined boundary: the sole installable addon is under `/den`,
aggregate health is `/health`, and operational routes sit under `/scout`, `/reel`, `/subs` and `/remux`. The transport
ports remain for those operational routes: `:8080` Scout, `:8092` Reel, `:8093` Subtitles and `:8095` Remux. They are
not standalone addon roots.

| What | Where |
|---|---|
| Quadlet unit | `quadlet/den-hearth.container` (image `ghcr.io/oxyc/den-hearth`; aliases `den-scout`, `den-reel`, `den-subtitles`, `den-remux` on `den.network`, so den-edge reaches Remux at `http://den-remux:8095`) |
| GPU | `den-hearth.container.d/20-gpu.conf`, written by provisioning where `/dev/dri/renderD128` exists |
| State | `/var/lib/den/hearth-cache/{scout,reel,subs,remux}` (65532), left out of restic |
| Environment | `/etc/den/env/den-hearth.env`, rendered by `render-env.sh` |
| Updates | `den-update` like every other unit, with Hearth's strict proof (below) |

**The environment.** Hearth reads `SCOUT_*`, `REEL_*`, `SUBS_*` and `REMUX_*`, which win over the bare name for that
service alone. `render-env.sh` builds `den-hearth.env` with the service prefix put on every name and emits only
prefixed names, so no bare `PORT`, `CACHE_DIR` or `METRICS_TOKEN` reaches a service it was not written for.
`HEARTH_SCOUT_PORT`, `HEARTH_REEL_PORT`, `HEARTH_SUBS_PORT` and `HEARTH_REMUX_PORT` give each service its port, and
`HEARTH_PUBLIC_BASE_URL` is only the origin of the combined `/den` paths (default: the public Edge web origin, then the
LAN `:8090` listener). Each service builds absolute URLs from its own `<SERVICE>_PUBLIC_BASE_URL`. The combined
listener's counters are at `:8090/metrics` behind `HEARTH_METRICS_TOKEN` (else `METRICS_TOKEN`); missing or wrong
authorization returns 404.

### Apple TV wake controller

`den-hearth-controller` is an optional sidecar. It uses Apple TV Companion discovery, so it runs on the host network,
but publishes no port. Its sole local API is `/run/den-controller/controller.sock`, a mode-0600 Unix socket in a
uid-65532 directory mounted into both controller and Hearth. `/var/lib/den/apple-tv-controller` is mounted at `/state`
in the controller alone and holds its Edge credential, pairing credentials and target mappings.

A fresh installation is condition-gated and does not crash-loop before enrollment. Verify and pin the image first, then
use the wrapper for every interactive operation (it stops the service while the CLI owns the pairing store):

```bash
den-update den-hearth-controller
den-hearth-controller-setup enroll
den-hearth-controller-setup discover
den-hearth-controller-setup pair --id <apple-tv-id>
den-hearth-controller-setup apps --id <apple-tv-id>
den-hearth-controller-setup target --device-id <den-device-id> --apple-tv-id <apple-tv-id> --bundle-id <bundle-id>
podman exec den-hearth-controller den-hearth-controller health --require-running
```

`HEARTH_CONTROLLER_EDGE_URL` defaults to the host-network route `http://127.0.0.1:8094`.

### Managed playback rollout

Playback has two independent gates: `HEARTH_MANAGED_PLAYBACK` lets Hearth choose direct managed HLS or Remux, and
`EDGE_DEN_PLAYBACK_ENABLED` exposes the authenticated owner/guest surface. Both default to `0`. After the matching
Hearth and Edge releases are deployed, activate Hearth first and Edge second (set the value, render, restart,
`curl -fsS http://127.0.0.1:8090/health`, then Edge and `:8094`). Rollback is configuration-only: set both to `0`,
render, restart Edge before Hearth.

### Smoke test

`den-update --probe-hearth` probes the running unit. `DEN_HEARTH_LEGACY=off den-update den-hearth` proves the throwaway
candidate with its transport-port listeners off (`HEARTH_*_PORT=0`); after replacement the live unit is still checked
on `:8090` and every operational port. To check a hardware transcode by hand, run Hearth in a separate container with
the same env file, `--device /dev/dri/renderD128` and `--group-add` of the device's gid, publish `127.0.0.1:18090:8090`,
and run `ffmpeg-remux` with VAAPI inside it; `podman rm -f` it afterwards.

**Old units.** `den-scout`, `den-reel`, `den-subtitles` and `den-remux` no longer exist in this tree. On a box that still
has them, `provision-podman.sh` retires them once, after `den-hearth` is active (never while it is down): their Quadlet
files, drop-ins, env files, hold files and the swap's drop-ins and markers. It is idempotent and logs what it removed.
The old cache directories (`/var/lib/den/{scout-cache,reel-cache,subtitles-cache,remux-scratch}`) are left to delete by
hand.

## Releasing and updating

Images publish **only on a `v*` git tag** in each service repository (per-push CI just runs tests). Each
`docker-publish.yml` runs its full CI against the tagged commit, tags the amd64 image `:X.Y.Z`, `:X.Y`, `:X`, `:sha` and
`:latest`, and fails unless the tag equals the repository's release version. Follow that repository's release helper
rather than pushing a tag around its gates.

### How the box picks it up

Daily, for every addon, through **`den-update`** (`deploy/den-update.sh`, installed to `/usr/local/bin/den-update`).
A brand-new release is not on the box until the next run; that is expected.

It compares the pinned digest against GHCR `:latest`; if they match, which is nearly always, it stops there having
pulled and started nothing. That is why no addon image carries a HEALTHCHECK: a continuous one would keep the box awake.

When there is something new, the image is proved in a throwaway container on its own network **before** anything
touches the running service, then its digest is pinned in `<unit>.container.d/10-digest.conf`, the service restarted
and proved again. Either proof failing restores the previous digest (instant: that image is still local). It pins by
digest because `:latest` is overwritten in place. `den-update` refuses a unit if an active, later `*.conf` drop-in sets
`[Container] Image=`, since that would win over `10-digest.conf`; rename such an override to a non-`.conf` file first.
`DEN_QUADLET_SEARCH_DIRS` overrides the Quadlet search roots (tests and unusual hosts).

Every release is checked against its keyless Sigstore signature before it is pulled: an image its repository's
`docker-publish` workflow did not sign is refused. The probe is per-addon: `curl /health` would not do for den-embed
(its `/health` is `ok` with the model missing), so it embeds a string and checks the vector, and before any den-embed pin
changes it runs the dataset release's signed byte-exact canary against the exact candidate digest. den-atlas's
`/health` is genuinely computed and is read with its manifest. Hearth must report aggregate health, serve its one
`com.den.hearth` manifest at `/den/manifest.json`, keep the retired per-service manifest/configure routes and
`/den/migrate` absent (404), reject a wrong Remux login, and answer health on every transport port. The probes prove
the binary starts, binds and routes, not that debrid, subtitles or video sources behind it still work.

Every addon drains in-flight requests on SIGTERM for up to 8 s. `podman-auto-update.timer` is disabled: it pulled
`:latest` with no verification and nothing to roll back to.

```bash
den-update              # verify + pin, every addon
den-update --dry-run    # say what would change, change nothing
den-update den-embed    # just one
```

(Run these on the target, for example `ssh HOST -- den-update`.)

### Going back (or to any release) without a new release

A release that passes its probes and is still bad in use is undone on the box in seconds, with no CI:

```bash
env TUF_ROOT=/var/lib/den/sigstore den-update --rollback den-edge          # the release before this one
env TUF_ROOT=/var/lib/den/sigstore den-update --to den-edge X.Y.Z          # any published release, older or newer
env TUF_ROOT=/var/lib/den/sigstore den-update --to den-edge sha256:<digest>
den-update --history den-edge                                              # what this box ran, newest first
```

Both take the normal path from the signature check on: verify the signature, prove the image in a throwaway
container, pin, restart, prove it live (rolling back on failure), republish Reel for den-hearth, and purge the unit's
CDN tags. Only where the digest comes from differs. `--to X.Y.Z` (a leading `v` is fine) resolves that tag in GHCR.
`--rollback` takes the newest digest in the history other than the current one and not rolled back from, falling back to
the previous managed pin (`10-digest.conf.prev`) on a box with no history. Hearth moves additionally enforce the
completed retirement and combined-install boundary: the oldest accepted release and its exact digest are pinned in
`den-update.sh` (`HEARTH_MIN_ROLLBACK_VERSION`); older releases stay in history but are not deployable.

- **History.** `/var/lib/den/den-update/<unit>.history` gets one line per deployment that was verified and proved live:
  time, digest, version and how it got there (`update`, `to`, `rollback`).
- **Signing.** A digest is deployed only if its signature verifies now or, for `--to`/`--rollback`, if this box has a
  history line for it (it verified and deployed that digest earlier, which covers a Sigstore outage). An unsigned or
  unknown digest is refused before it is pulled.
- **No pull when kept.** After each deployment the last `DEN_KEEP_PREVIOUS` (default 1) digests the unit ran are held by
  a created, never-started, networkless container named `den-update-keep-<unit>-<digest prefix>`, so `--rollback`
  needs no pull. Mind the disk: den-embed is about 700 MB, den-hearth about 350 MB.
- **It sticks.** The digest a `--to`/`--rollback` left is written to `/var/lib/den/den-update/<unit>.rejected`. The daily
  run skips it, and a rebuild of that version, until a newer release; `--to` that release deploys it anyway.
- **Time.** The signature check is a few seconds; a kept image is back in roughly 10 to 20 s. den-hearth takes longer
  (it probes all its ports twice) and den-embed's first `/embed` loads the model (up to a minute).

### Turning one feature off instead

When the problem is one feature rather than the release, a switch in `.env` is faster: edit it, run `render-env.sh`,
restart the one unit.

| Feature | Off switch (`.env`) | Unit |
|---|---|---|
| Apple TV profiles | `EDGE_PROFILES_TV=0` | den-edge |
| Web profiles (preview / real) | empty `EDGE_PROFILES_PREVIEW_HOSTS` / `EDGE_PROFILES_HOSTS` | den-edge |
| Profile-key reset routes | `EDGE_PROFILE_RESET_ENABLED=0` (the default) | den-edge |
| Unified Den playback, guest installs | `EDGE_DEN_PLAYBACK_ENABLED=0`, then `HEARTH_MANAGED_PLAYBACK=0` | den-edge, den-hearth |
| Guest playback through Remux | empty `GRANT_EDGE_SECRET` | den-edge |
| Detected intro/credits fallback | empty `SEGMENTS_KEY` | den-edge |
| SIMKL sign-in | empty `EDGE_SIMKL_CLIENT_ID` | den-edge |
| Assistant connector / its library writes | empty `EDGE_OAUTH_SIGNING_KEY` or `MCP_TOKEN_PUBLIC_KEYS` / empty `MCP_WRITE_PUBLIC_KEY` | den-edge, den-mcp |
| Shared TMDB, guest trailer bytes, OMDb | `EDGE_TMDB_DAILY_MAX`, `EDGE_MEDIA_DAILY_MAX_BYTES`, `EDGE_OMDB_DAILY_MAX` (ceilings) | den-edge |
| New libraries | `EDGE_NEW_LIBRARIES=members` | den-edge |
| Den's own Cast receiver | empty `EDGE_CAST_APP_ID` | den-edge |

These have no off switch, so going back means `den-update --to`/`--rollback`: **Cast** (`render-env.sh` renders
`CAST_ORIGIN=${EDGE_CAST_ORIGIN:-https://cast.$DEN_PUBLIC}`, and an empty value falls back to the default), **the TV
kill-switch and update gate** (constants in den-edge's `src/handler.rs`), **the web app and TV web app** (served from the
den-edge image) and **anything inside Hearth beyond managed playback** (Scout ranking, Remux transcoding, Reel,
Subtitles).

### Holding an addon back from the unattended run

A file `/etc/den/hold/<unit>` (its contents are the reason, and are logged) makes the daily timer skip that addon.
Naming the unit on the command line still updates it, so a hold removes the unattended path rather than locking the unit.

**Hold `den-embed` (`/etc/den/hold/den-embed`), because its output is not interchangeable between builds.** Two
builds of the same model and version can return different int8 vectors for identical input, so den-atlas would score
live queries against a corpus embedded by another build. Model, dimensions, vector epoch and token cap must match but
do not prove parity; only den-dataset's committed byte-exact canary passing for the candidate's immutable
`ghcr.io/...@sha256:...` reference does. Moving the embed image is therefore a corpus decision (see
[`AGENTS.md`](AGENTS.md)). An explicit `den-update den-embed` is nevertheless fail-closed: the mounted dataset must
include the signed `embed-canary.json` identity, and the exact candidate must reproduce it byte-for-byte before and
after restart. The canary must be run on native amd64: results from Apple Silicon emulation are not evidence. Keep
`EMBED_LOCAL` off; in-process inference is a separate rollout. `den-update --rollback den-embed` reruns the current
dataset's byte proof even when the signature service is offline.

A successful update prunes every image no container uses, except the previous digest per unit kept for `--rollback`.
The on-demand Caddy image is held the same way (provisioning pins its digest and references it from a stopped,
networkless cache container, so pruning cannot turn the first playback into a pull).

### Installed copies

**Copying the tree is not enough** for anything systemd runs from `/usr/local/bin`: `provision-podman.sh` `install`s
those from `deploy/`, and extracting the tree alone leaves the timer running whatever was installed last time (every
tick reports success while doing the old thing). The scripts that work this way:
`atlas-dataset-sync.sh`, `den-update.sh`, `den-hearth-controller-setup.sh`, `den-cloudflare-purge.sh`,
`public_listener.py`, `renew-public-cert.sh`, `public_host_updater.py` and `log-collector.py`. After a tree change that
touches one, either re-provision, or install it and diff (empty output is the only proof they agree):

```bash
install -m 0755 /opt/den/deploy/atlas-dataset-sync.sh /usr/local/bin/atlas-dataset-sync
diff /opt/den/deploy/atlas-dataset-sync.sh /usr/local/bin/atlas-dataset-sync
```

Check them all at once (silence means every installed copy matches the tree):

```bash
for p in atlas-dataset-sync.sh:atlas-dataset-sync den-update.sh:den-update \
         den-hearth-controller-setup.sh:den-hearth-controller-setup \
         den-cloudflare-purge.sh:den-cloudflare-purge \
         public_listener.py:den-public-listener renew-public-cert.sh:den-renew-public-cert \
         public_host_updater.py:den-public-host-update log-collector.py:den-log-collector; do
  diff -q /opt/den/deploy/${p%%:*} /usr/local/bin/${p##*:}
done
```

### Verifying den-dataset's publisher

`atlas-dataset-sync` (daily timer; `systemctl start atlas-dataset-sync.service` runs it now) accepts only a
`dataset.meta.json` proven by either of two publisher identities before it fetches a blob:

- the keyless Sigstore bundle made by `oxyc/den-dataset`'s `.github/workflows/daily.yml` on `refs/heads/main`;
- during migration, the legacy Ed25519 signature verified by `DATASET_SIGNING_KEY` from `.env`.

The workflow identity and GitHub OIDC issuer are pinned in the script. Cosign uses the same persistent
`TUF_ROOT=/var/lib/den/sigstore` as `den-update`; a missing bundle, another workflow/repository/branch and an unsigned
manifest are refused while atlas keeps serving the current dataset. The Ed25519 fallback is an explicit opt-in through
`/etc/den/env/atlas-dataset-sync.env`. It needs OpenSSL 3; the tests need it too:
`DEN_OPENSSL=$(nix build nixpkgs#openssl.bin --no-link --print-out-paths)/bin/openssl sh deploy/atlas-dataset-sync.test.sh`.

### Rolling the dataset back

`data-latest` is a MOVING release tag and `gh release upload --clobber` overwrites in place, so the previous generation
is gone the moment a publish lands. Copy it off first, every asset (`gh release download data-latest -R oxyc/den-dataset
--clobber` into a dated directory), and check that atlas would load it, reading the exit code without a pipe:
`den-atlas check <dir>; echo $?`.

| code | meaning | what the box does with it |
|---|---|---|
| 0 | fit to serve | swapped in |
| 1 | BROKEN: a store that will not read, a mixed generation, unreadable facts | refused, always |
| 2 | DEGRADED: loads and serves, but declares no store | a routine tick refuses it; a tick recovering a stopped unit takes it |

To roll back, put the old assets back first and the old `dataset.meta.json` LAST (the box gates on the manifest bytes),
then start `atlas-dataset-sync.service`. A sync straight after a publish can read the OLD bytes, because release assets
are served through a CDN that lags the API: compare the size the API reports with the size the download URL returns
before reading one "already current" as proof. The sync withdraws the live descriptor before replacing anything and
restores it last, so an interruption leaves a marker rather than a half-served generation; the NEXT tick then stops the
unit first, so a rollback target that reads BROKEN leaves atlas down until a good release lands.

## CDN cache purge

If a CDN (Cloudflare) fronts the public web name it keeps each GET answer for as long as its `s-maxage` says. Every
cacheable answer carries a `Cache-Tag` naming what it is built from (`atlas`, `reel`), and `den-cloudflare-purge <tag...>`
drops those when that changes: `den-update` after deploying a service (by the tags its live `/manifest.json` carries,
and directly with the `reel` tag for Hearth), and `atlas-dataset-sync` after atlas loads a new dataset. A purge the CDN
did not confirm is kept in `/var/lib/den/cloudflare-purge.pending`, retried on every later run, and fails the unit
until it goes through. A change to an answer's shape is never purged: it gets a new URL.

Personalized, authenticated and unclassified API responses default to `Cache-Control: no-store`; a CDN rule for the TV
shell must never manufacture cacheability for them. Keep CDN rules scoped to static answers, not to the `den-tv`
hostname as a whole.

The token is in `/etc/den/cloudflare-purge.env` (mode 0600, by hand, never in `.env`): `CF_Purge_Token`, an API token
with only Zone > Cache Purge > Purge on the zone, and `CF_Purge_Zone_ID`. Without the file nothing is purged. Purge by
hand with `den-cloudflare-purge atlas`; do the same for `reel` after rotating `REEL_PLAY_SECRET` past
`REEL_PLAY_SECRETS_PREV`, because reel's cached answers hold play links signed with the old secret.

## Rebuilding the box

`den-restic` backs up, daily, what nothing else can recreate: `/opt/den/deploy/.env`, `/var/lib/den/edge-data` without
its `generation` file and its `grants` directory (guest invites hold a copy of the host's addon installs, so they stay
out of the bucket; reissue them after a restore), and the whole `/var/lib/den/apple-tv-controller` tree. Provider
caches are persistent but kept out of backup by `/etc/den/restic-excludes`. Images re-pull, and the rest of
`/var/lib/den` is caches and fetched data. `RESTIC_PASSWORD` is the one secret you cannot get back: keep it in a
password manager. The repository URL and the bucket keys can be rebuilt from the storage provider's dashboard. Backup
and retention run through `den-restic-maintenance`, which serializes them, runs plain `restic unlock` and retries the
blocked phase once on a repository-lock error, and never uses `--remove-all`.

1. Recreate the host or container and extract this tree (see "Invoking from another repository"), without `.env`.
2. Restore `.env` **before** provisioning. Without it every env file renders with defaults, empty sealing keys
   included. Do it from an interactive shell on the target so the password stays out of shell history:
   ```bash
   apt-get install -y --no-install-recommends restic
   read -rs RESTIC_PASSWORD; export RESTIC_PASSWORD RESTIC_REPOSITORY=s3:https://... AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
   restic restore latest --target / --include /opt/den/deploy/.env
   ```
3. `/opt/den/deploy/provision-podman.sh`. This starts den-edge on an empty `edge-data`.
4. Restore `edge-data` and controller state with both services stopped, clearing what they wrote first (the empty store
   minted a generation that a device may have adopted; with the file gone den-edge mints another, so devices read the
   log again):
   ```bash
   systemctl stop den-edge.socket den-edge den-hearth-controller   # the socket too, or a request restarts den-edge
   rm -rf /var/lib/den/edge-data/*
   set -a; . /etc/den/env/den-restic.env; set +a
   restic restore latest --target / --include /var/lib/den/edge-data --include /var/lib/den/apple-tv-controller
   chown -R 65532:65532 /var/lib/den/apple-tv-controller
   chmod 0700 /var/lib/den/apple-tv-controller
   systemctl start den-edge.socket den-edge
   test ! -e /var/lib/den/apple-tv-controller/enabled || systemctl start den-hearth-controller
   ```
   Devices then find a new generation, read the log from the start and write back anything newer than the snapshot.
   Provider caches are not restored and warm again.
5. den-remux's browser key (`remux-browser-key.txt`) is not backed up. Mint a new one as `.env.example` describes and
   log each browser in again.

The storage layout split (provider caches out of `edge-data`) is applied by the first provisioning: it durably marks the
migration incomplete, stops den-edge, atomically renames each whole directory, verifies, clears the marker and starts
it again. A failure or reboot after only a prefix moved leaves den-edge deliberately stopped; rerunning completes the
renames. Cross-filesystem moves and populated directories on both sides are refused before the service stops.

## If something is compromised

"Reset library key" on the TV (Settings > Linked devices) moves the library to a new key and log and deletes the old
log, so a leaked library key reads and writes nothing from then on. Every paired device is dropped and pairs again.

- **A lost or stolen phone, tablet or computer.** Unlink it on the TV: den-edge erases the link's inbox. The device
  still holds the library key, so reset it as well. If it saw a TMDB or OMDb key, rotate that with the service.
- **The server.** den-edge stores only ciphertext (library logs and sealed inboxes), but it also serves the Den web app,
  so whoever runs it can serve a page that reads a browser's library key. Rotate scout's `CONFIG_KEY` (with nothing left
  in `CONFIG_KEYS_PREV`) and the debrid token behind it, every key in `.env`, and the TMDB and OMDb keys; then reset the
  library key and pair every device again.
- **The GitHub organization.** Images are signed by the release workflow and `den-update` checks that, but whoever can
  push a tag can run the workflow. Stop `den-update.timer`, go back to a known-good digest from
  `den-update --history <unit>` (`--rollback`, or `--to <unit> sha256:...`; not `--to X.Y.Z`, since an attacker can
  retag), and treat the Den web app as having served hostile JavaScript: rotate as for the server and pair every browser
  again. The Apple TV app is built locally and is unaffected.
- **The Apple ID.** The iCloud Keychain holds the TV's library key, link keys and every service credential. Change the
  password, remove devices you do not know, then rotate as for the server.

## Gotchas

- `:latest` tracks every release, so a breaking change that still passes its probe **auto-deploys within a day**.
  `den-update --rollback`/`--to` marks the release it left so the daily run does not redeploy it, but the next release
  still deploys. Restoring a drop-in by hand lasts only until the next run. To hold a service back from every release,
  add `/etc/den/hold/<unit>`.
- When the target is a container reached through its host (`ssh HOST incus exec NAME -- cmd`), ssh joins its arguments
  and the host shell re-splits them, so `bash -c '...'` loses its quotes. Run the binary directly or put the whole
  remote command in one single-quoted ssh argument; `incus exec` does forward piped stdin.
