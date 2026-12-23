# Tracker action journal

Den TV and den-edge web use the same v1 event envelope inside a v2 encrypted settings row:

- Row name: `set:tracker-event:<UUID>`.
- `values.event.value` is `{ "string": "<JSON event>" }`; its stamp equals the event's `at`.
- Event: `{ schema: 1, id, at: [milliseconds,counter,device], before, after, changes }`.
- `before` and `after` are wire title/episode snapshots. Each changed tracked field has its old and new stamped values.
- Tracked fields: title status, reaction, deletion; episode progress. Imports and periodic playback positions do not manufacture user events.

Each immutable event occupies a separate row. It does not grow the title's bounded state row. State is a projection: merging the after snapshots repairs an interrupted projection write without throwing away concurrent edits. The relay still has its overall row quota; quota failures must remain visible/retryable, never trigger journal deletion.

## Persistence and delivery

TV title actions commit state and journal in one SQLite transaction. Episode actions persist the journal first, then update recoverable state. Web actions persist encrypted pending data in browser storage before attempting the network, then write the journal before its projection. Storage failures do not count as a successful save. Browser data must not be cleared while local actions are pending.

The TV bridges both sources to SIMKL. The web does not acquire tracker credentials or run a second delivery engine. A TV must be running for external delivery; browser-to-relay persistence does not mean SIMKL acknowledged it.

Delivery retains stable event IDs, per-provider receipts, supersession, and retry timestamps. Batches contain at most 100 commands. A failure does not acknowledge the command or advance its provider receipt; retry uses capped exponential backoff. Each provider's result is banked before proceeding to another provider. Disconnection is not delivery. Replaying an acknowledged event does not send it again.

Before sending, commands must still win the merged library state. A successful provider snapshot then checks for newer remote changes. A second local-current check follows that network read. Seen/Like/list entries that predate journals get an additive, presence-checked catch-up: it does not infer removals or overwrite existing ratings.

SIMKL snapshots are cached per credential fingerprint and persisted with server activity watermarks. After the initial sequential bootstrap, refreshes are activities-gated deltas. A reported removal triggers an ID-only enumeration. Empty, unavailable and incomplete snapshots are distinct. The shared log is checked while the TV is foregrounded; provider work is driven by UI syncs and due commands, not unconditional full-library polling.

## Undo and conflicts

Unseen, watchlist removal and rating clear require explicit user events. Unknown remote ordering is held rather than guessed. SIMKL bare movie/show removal also removes unrelated state: Den refuses it when it would destroy watched history, an independent rating or a watchlist entry outside the requested operation. Real, timestamped episode undo is scoped to one episode. Missing coverage for bulk-completed episodes cannot prove absence.

SIMKL does not give this client a transactional compare-and-set spanning a read and a write. A remote edit made in that final interval remains a distributed race; this is not an exactly-once or lossless bidirectional mirror guarantee. Held conflicts remain in the outbox for reconciliation instead of being silently declared delivered. History is preserved so resolution can be explicit.

Provider semantics also differ: SIMKL can auto-file a newly rated title into a watch status. Den follows returned provider state rather than issuing an extra compensating status change.

Reference: https://api.simkl.org/guides/sync and https://api.simkl.org/api-reference/simkl/remove-from-history.
