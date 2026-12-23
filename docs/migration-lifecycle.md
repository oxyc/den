# Migration lifecycle

Temporary migration code needs a defined end state and a retirement plan. Permanent compatibility and recovery
behavior must remain independently usable. This document is design policy for future changes; it does not imply
that an old rollout is still active.

## Boundaries

- Keep permanent runtime invariants and operations outside migration-named modules, API operations, feature gates,
  storage namespaces, and configuration. A key reset, validator, or constructor that remains useful after rollout
  gets a neutral name from the start.
- Give each migration its own default-off gate. Do not use that gate for recovery or a steady-state feature.
- Give each migration its own durable namespace. When state must move, read old and new, write only new, and remove
  the old reader in a later release after the remaining-old-state metric reaches zero.
- Fresh installations write the final representation without temporary migration journals or transport. Stored
  provenance that the final schema requires is runtime data, even if its historical field name is `migration`.
- Keep compatibility readers only for an identified supported producer or stored representation. `legacy` is not a
  reason by itself; record what still writes or holds the format.

## Required lifecycle record

The implementation PR links a retirement issue containing:

- the owning repository and operator;
- the first release that can migrate and the first release that writes only the final form;
- the exact completion evidence, including every device or service that the server cannot inspect;
- counters for eligible, pending, failed, completed, and last-seen legacy input;
- the minimum compatible client/service versions;
- the backup or rollback retention deadline;
- the configuration, routes, code, tests, fixtures, namespaces, and production data to remove;
- the ordered release, deploy, soak, quarantine, rollback, and deletion gates;
- a disposition for every target: iOS/iPadOS, tvOS, Browser, LG/webOS and Samsung/Tizen are each marked changed,
  checked, excluded (say why, e.g. Tizen's capability exclusion) or unverified, with linked work;
- the visible success, empty, partial, stale, error and retry behavior, with localization and accessibility where
  the user sees it;
- the operator alert or runbook owner;
- privacy and data minimization: which secrets or personal data the retired code leaves behind and who purges them;
- performance evidence: startup and steady-state I/O, CPU, memory, network and service cost, and bundle or
  lazy-boundary impact, or an explicit not-applicable reason;
- where the finite reader, writer or marker lives (`file:line` at a named commit), updated by the PR that
  retires it.

Do not use an issue's age, a healthy current release, or the absence of recent errors as completion evidence.

## Rollout shape

1. Add the final representation and a default-off migrator. Preserve the old reader.
2. Deploy consumers before producers and prove mixed-version behavior.
3. Enable a bounded canary and observe migration counters and failures.
4. Enable the rollout. New writes use only the final form.
5. Record completion evidence and a retention deadline.
6. Disable the migration entry point while keeping recovery available independently.
7. After the compatibility and retention windows, remove client coordinators and server transport.
8. Quarantine durable artifacts, exercise restart and rollback, then delete them after the stated window.
9. Remove obsolete readers, counters, gates and namespace compatibility only after their own input/rollback gates
   pass. Close the retirement issue and retain its evidence; do not delete the record.

## Authority, coordination and recovery

Each migration records its own supported initiators, authentication and eligibility checks, whether initiation is
explicit or automatic, and the server boundary that enforces those decisions. A hostname check in browser code
is not authorization. The retired Owner split's host/trigger contract is historical evidence, not a standing
requirement to recreate that endpoint. Browser-local storage adapters have a separate compatibility lifecycle.

For server-coordinated shared household changes:

- Reuse the durable exclusive lock when operations conflict with existing household writes or key reset. Do not
  create an independent lock that permits those operations to race. Refusals must not reveal other attempts.
- Allocate or derive the operation identity once and make every durable step idempotent. Reloads, retries and
  competing clients resume or observe that operation instead of creating new destinations or journals.
- Keep reads available where the contract permits. Keep the fenced commit bounded; do long copy or validation
  work before that boundary or against an immutable snapshot.
- Separate recovery from new initiation. Disabling a rollout must not disable inspection, safe resume, rollback
  or repair of an already durable attempt.
- Define server-verifiable completion where possible. Name decrypted or device-only acceptance explicitly;
  server ciphertext and request silence cannot substitute for those checks.

Use a typed request and an explicit final-state predicate for each migration. Do not add a general migration
framework or new runtime surface solely to satisfy this document.

## Tests that make retirement possible

- A fresh-install test proves no temporary rollout journal or server attempt is created.
- A mixed-version test proves rollout ordering and rollback.
- Restart/failure tests cover every durable transition.
- A default-off test proves the migration surface is absent without disabling steady-state behavior.
- A retirement test runs with migration transport removed and all steady-state operations enabled.
- Namespace moves have tests for old-only, new-only, and both-present state; the old-only case is deleted with the
  compatibility reader, not left as an eternal fixture.

## Naming

Use the domain operation for permanent concepts (`profile_snapshot`, `profile_directory`, `profile_reset`) and the
specific rollout for temporary concepts (`owner_split_v1`). Avoid generic names such as `migration_generation` for
state that another permanent operation will later need.

## Review question

Before merge, a reviewer should be able to answer: “What exact evidence lets us delete this, and which PR will that
deletion touch?” If the answer is unknown, the migration boundary is not finished.
