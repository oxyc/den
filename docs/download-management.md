# Download management

Den's downloads are **durable Hearth jobs** (`spec/wire/hearth-jobs-v1.md`) that prepare media on Hearth for
later streaming, not local offline media storage. Hearth owns job scheduling, execution, retries, and
retention; Den starts requests, renders Hearth's job snapshot, and forwards only the explicit actions Hearth
advertises on each item.

## Action meanings

- **Start (movie, episode, or season)** asks Hearth to resolve the neutral target (`film`, `episode`, or
  `season`) and start durable job work. Cancelled or failed history never blocks starting a title again.
- **Cancel** (and **Cancel season** for season requests) is offered only when Hearth advertises `cancel` on
  the job. Cancelled items remain visible in Hearth's durable history rather than being locally deleted.
- **Retry** is offered only when Hearth advertises `retry` on a failed job.
- **Play** is reached through the normal title detail and player, preserving profile policy, resume state,
  and source selection.

## Authority and recovery

- Downloads belong to authorized household Owner profiles; Kid and Visitor profiles follow profile policy.
- A refresh failure retains the last known Hearth snapshot and surfaces a retry action rather than presenting
  the queue as empty.
- When Hearth responds with HTTP `426` (`updateRequired`), Den latches the compatibility gate and refuses
  further download mutations until the client updates.
- Local offline download storage remains out of scope.
