# Deployment guardrails

These rules apply to everything under `deploy/`. Read `deploy/README.md` before changing a service image,
the updater, or the live host.

## The box's `.env`

`/opt/den/deploy/.env` on the target is the only source of every service's config and secrets;
`render-env.sh` turns it into `/etc/den/env/*.env` and podman secrets. It lives in the same directory as the
shipped deploy tree, so:

- Ship the tree by extracting over the existing directory (`tar -x -C /opt/den`). Never move, rename or remove
  `/opt/den/deploy` to make way for a fresh copy: `.env` stays behind in the old directory, nothing can be rendered
  and the nightly backup only logs that it is missing.
- Never print it, cat it, grep its values, or source it into your own shell output. Key names only:
  `cut -d= -f1 /opt/den/deploy/.env`. One live value: `podman exec <unit> printenv NAME`.
- Change a value: `cp -p .env .env.bak-<UTC stamp>`, add or edit that one line, run
  `/opt/den/deploy/render-env.sh /opt/den/deploy/.env`, restart the unit, and check its startup line. Delete old
  backups afterwards: they hold the secrets too.
- Missing? Do not render. The latest copy is in restic (`restic snapshots`, then
  `restic restore <id> --include /opt/den/deploy/.env --target <staging dir>`); compare key names before putting it
  in place, and check `/etc/den/env/` timestamps to see what the live render was made from. The restic credentials
  are the operator's to supply; do not look for them.

## Embedding ownership

- `den-atlas` builds and signs `ghcr.io/oxyc/den-atlas-embed`.
- The deployed service, network name, and HTTP API remain `den-embed`.
- `den-dataset` owns the embedding-space canary, chooses the exact image digest used by its GitHub Actions
  job, embeds the corpus, and publishes the dataset.
- This repository only deploys that already-validated service image. It does not decide that an image is
  corpus-compatible.

## Never infer vector compatibility from metadata

Model, dimensions, vector epoch, and token cap are the comparable engine identity. They must match, but they
are not sufficient: two builds can report the same identity and return different vectors. `runtime` is
human-readable provenance, not part of that comparison; it may legitimately name the older build that
created unchanged corpus rows. Compatibility means that den-dataset's committed byte-exact canary passes
for the candidate's immutable `ghcr.io/...@sha256:...` reference.

The host CPU is part of this contract because ONNX Runtime selects CPU-specific kernels. In particular:

- Never treat an amd64 container run through Apple Silicon Docker emulation as parity evidence, whether it
  passes or fails.
- Use den-dataset's `embed image parity` workflow. It runs the exact digest on an allowed native x86_64
  GitHub runner and uses the same canary as corpus production. A native check on the target host is useful
  additional evidence, not a replacement for that workflow.
- Never regenerate or weaken the canary to make a candidate pass.
- A failed or invalid comparison means keep the current digest and investigate. It does not by itself
  authorize a corpus rebuild, vector-epoch bump, environment change, or deployment.

## Rollout order

For a compatible replacement, keep `/etc/den/hold/den-embed` in place and:

1. Pass den-dataset's parity workflow for the exact candidate digest.
2. Pin den-dataset's `DEN_EMBED_IMAGE` to that exact digest.
3. Confirm the deploy updater trusts the image's actual owning release workflow.
4. Explicitly run `den-update den-embed`; never rely on the unattended timer for this service.
5. Verify `/health`, a real `/embed`, the den-dataset canary, and Atlas health after the update.

Do not enable Atlas in-process embedding (`EMBED_LOCAL`) as part of an image-ownership or service rollout.
That is a separate change and needs its own validation and rollout decision.

If the embedding space is intentionally changing, stop and follow den-dataset's `docs/OPERATE.md`: bump the
space identity, rebuild the complete corpus, publish it, and coordinate consumers. Do not improvise that
sequence from this repository.
