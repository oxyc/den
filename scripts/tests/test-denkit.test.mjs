import assert from 'node:assert/strict';
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';

test('DenKit wrapper bounds an idle SwiftPM lane and retains its last attributed output', () => {
  const temporary = mkdtempSync(join(tmpdir(), 'den-test-denkit-'));
  try {
    const bin = join(temporary, 'bin');
    mkdirSync(bin);
    const swift = join(bin, 'swift');
    const printed = join(temporary, 'printed');
    writeFileSync(swift, `#!/bin/sh
echo 'Test Case "DenKitTests.OwningTest" passed'
: > '${printed}'
trap 'exit 143' TERM
while :; do /bin/sleep 1; done
`);
    chmodSync(swift, 0o755);
    // The wrapper sleeps before every timeout check. Holding its sleeps until the lane has printed makes "the lane
    // printed, then went idle" the scenario under test on any machine, instead of a race the lane loses when it starts
    // slowly.
    const sleep = join(bin, 'sleep');
    writeFileSync(sleep, `#!/bin/sh
while [ ! -e '${printed}' ]; do /bin/sleep 0.01; done
exec /bin/sleep "$@"
`);
    chmodSync(sleep, 0o755);
    // The wrapper runs `sample` (a >=1s profiler pass that grows to several seconds on a loaded machine) before it
    // kills the lane. This test is about the bound and the retained output, so a stub keeps the wrapper's
    // post-timeout work independent of machine load and inside the spawn's hang guard.
    const sample = join(bin, 'sample');
    writeFileSync(sample, '#!/bin/sh\nexit 0\n');
    chmodSync(sample, 0o755);
    const log = join(temporary, 'last.log');
    const result = spawnSync('/bin/bash', ['scripts/test-denkit.sh', '--skip', 'Anything'], {
      cwd: new URL('../..', import.meta.url),
      encoding: 'utf8',
      timeout: 10_000,
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        DENKIT_TEST_TIMEOUT_SECONDS: '1',
        DENKIT_TEST_LOG: log,
      },
    });
    assert.equal(result.status, 124, `${result.stdout}\n${result.stderr}`);
    assert.match(result.stderr, /timed out after 1s/);
    assert.match(result.stderr, /DenKitTests\.OwningTest/);
    assert.match(readFileSync(log, 'utf8'), /DenKitTests\.OwningTest/);
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
});

test('DenKit wrapper preserves an ordinary SwiftPM failure status', () => {
  const temporary = mkdtempSync(join(tmpdir(), 'den-test-denkit-status-'));
  try {
    const bin = join(temporary, 'bin');
    mkdirSync(bin);
    const swift = join(bin, 'swift');
    writeFileSync(swift, '#!/bin/sh\nexit 7\n');
    chmodSync(swift, 0o755);
    const result = spawnSync('/bin/bash', ['scripts/test-denkit.sh'], {
      cwd: new URL('../..', import.meta.url),
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        DENKIT_TEST_LOG: join(temporary, 'last.log'),
      },
    });
    assert.equal(result.status, 7, `${result.stdout}\n${result.stderr}`);
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
});
