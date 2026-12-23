import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const script = fileURLToPath(new URL('../no-stubs.sh', import.meta.url));

function fixture(swift) {
  const root = mkdtempSync(join(tmpdir(), 'den-no-stubs-'));
  mkdirSync(join(root, 'App/Den'), { recursive: true });
  mkdirSync(join(root, 'Sources/DenKit'), { recursive: true });
  mkdirSync(join(root, 'den-trailers/src'), { recursive: true });
  writeFileSync(join(root, 'App/Den/Fixture.swift'), swift);
  return root;
}

function run(root) {
  return spawnSync(script, [], {
    encoding: 'utf8',
    env: { ...process.env, DEN_NO_STUBS_TESTING: '1', DEN_NO_STUBS_TEST_ROOT: root },
  });
}

test('refuses a fixture root outside the explicit test seam', () => {
  const root = fixture('Button("Cancel", role: .cancel) {}\n');
  try {
    const result = spawnSync(script, [], {
      encoding: 'utf8',
      env: { ...process.env, DEN_NO_STUBS_TEST_ROOT: root },
    });
    assert.equal(result.status, 2);
    assert.match(result.stderr, /fixture root requires DEN_NO_STUBS_TESTING=1/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('accepts a fail-fast precondition and SwiftUI cancel dismissal', () => {
  const root = fixture(`
    precondition(value != nil, "required")
    Button("Cancel", role: .cancel) {}
  `);
  try {
    const result = run(root);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /no-stubs: clean/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('still rejects preconditionFailure as an unimplemented marker', () => {
  const root = fixture('preconditionFailure("not implemented")\n');
  try {
    const result = run(root);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /preconditionFailure\(\) in shipped code/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('still rejects an empty non-cancel button', () => {
  const root = fixture('Button("Save") {}\n');
  try {
    const result = run(root);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /empty Button action/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('still rejects an arbitrary empty cancel-role button', () => {
  const root = fixture('Button("Save", role: .cancel) {}\n');
  try {
    const result = run(root);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /empty Button action/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
