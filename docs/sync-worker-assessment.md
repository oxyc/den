# Optional sync worker — assessment only

Status: not implemented or deployed. Separate from the shared `den-core` extraction.

## Scope and trust

A single-household worker could deliver explicitly queued Den actions while the TV is off. It must use
the same conflict policy as clients, persist per-provider receipts, and serialize delivery per account.
It is not an Atlas resource: Atlas handles public title/discovery data, not private library state.

Den-edge currently stores ciphertext only (`src/main.rs` in its repository). Running a worker beside it
must not silently give the relay plaintext access. A worker would need its own explicitly paired device
identity, library decryption capability, provider credentials, and revocation procedure. At-rest encryption
does not protect secrets from the host administrator while the worker is running. A separate process and
restricted service account reduce accidental exposure, not that fundamental trust requirement.

TV and worker must not both independently drain the same account: local SQLite receipts alone do not
coordinate hosts. Choose one delivery owner initially; safe failover would require a fenced ownership
protocol and shared receipts. Provider APIs do not offer a transactional compare-and-set over our read
and write, so do not advertise exactly-once delivery.

## Provisional single-household resource budget

These are engineering budgets, NOT measured consumption or guaranteed ceilings. Benchmark before deployment.

| Resource | Initial budget / measurement |
| --- | --- |
| CPU | No dedicated core. Mostly idle/network-bound; measure bootstrap JSON parsing and large replay CPU time. |
| Memory | Start test runs with a 128–256 MiB budget; measure peak RSS on a large episode library before selecting a limit. Stream/paginate where supported; do not hold multiple full responses and decoded copies concurrently. |
| Storage | SQLite for projection, pending actions, receipts and watermarks. Provision 0.5–1 GiB initially including WAL/backups; measure actual bytes per event and retention growth. No posters, videos or semantic vectors. |
| Network | One deliberate initial import; activity-gated deltas afterward. Large episode bootstraps can be several to tens of MB according to SIMKL. Backlog writes use homogeneous batches, not one request per episode. |
| Runtime | One small service/container on the existing host, no GPU, Redis or new database server. |

For planning, 10,000 events at an assumed 2–8 KiB per serialized event mean roughly 20–80 MiB of raw
journal data, before indexes, receipts, WAL, encryption/base64 overhead and backups. Measure actual event
sizes; there is currently no safe history-compaction policy. The relay's row quota remains a separate limit.

## API usage and outage recovery

SIMKL's current guide prohibits unconditional background sync timers without active user interaction.
An always-running process should therefore be idle without pending user work: wake on a Den action,
perform a preflight activity check/delta as needed, deliver sequential batches, then return to idle.
Manual refresh remains possible. Confirm provider acceptance of unattended delayed retries before release.
An autonomous periodic mirror of remote edits is not assumed to be permitted.

For comparison, a timer every 30 seconds would make 2,880 checks per account per day even with no work;
every 15 minutes is still 96. These are arithmetic examples, not recommended polling schedules.

Outage recovery keeps the original action IDs/timestamps, fetches current state before destructive work,
discards superseded intent from delivery (not history), banks successful provider receipts, and backs off
on failures. No periodic full re-import. SIMKL accepts old delta watermarks after long offline gaps;
bootstrap is necessary only when the cache cannot be recovered. Quota/storage failures must stop sends
and remain visible. Retry-After, account revocation, and provider lock errors need explicit handling.

Reference: [SIMKL sync guide](https://api.simkl.org/guides/sync), checked 2026-09-12.

## Before approving implementation

1. Benchmark synthetic 10k/100k episode datasets and 10k queued actions: RSS, CPU, disk growth, request count.
2. Verify idle produces zero tracker calls; test provider failure, partial acceptance and restart mid-batch.
3. Specify pairing/revocation, secret storage, backup exclusions and the single delivery owner.
4. Confirm background retry policy with providers; keep remote reconciliation user/event-triggered.
5. Expose last successful sync, pending/held counts, storage errors and credential problems without logging secrets.
