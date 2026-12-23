import assert from 'node:assert/strict';
import {
  chmodSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';

import { selectIPhoneSimulator, selectIOSSimulator } from '../select-ios-simulator.mjs';

const customPhoneID = '11111111-2222-3333-4444-555555555555';
const customTabletID = '66666666-7777-8888-9999-AAAAAAAAAAAA';
const inventory = {
  devicetypes: [
    { identifier: 'phone-type', productFamily: 'iPhone' },
    { identifier: 'tablet-type', productFamily: 'iPad' },
  ],
  runtimes: [
    {
      identifier: 'com.apple.CoreSimulator.SimRuntime.iOS-27-0',
      platform: 'iOS',
      version: '27.0',
      isAvailable: true,
    },
  ],
  devices: {
    'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
      {
        name: 'iPhone-looking iPad',
        udid: customTabletID,
        state: 'Booted',
        isAvailable: true,
        deviceTypeIdentifier: 'tablet-type',
      },
      {
        name: 'Den Issue 647 iPhone',
        udid: customPhoneID,
        state: 'Booted',
        isAvailable: true,
        deviceTypeIdentifier: 'phone-type',
      },
    ],
  },
};

test('selects a custom-named iPhone by runtime and device-family identity', () => {
  assert.equal(selectIPhoneSimulator(inventory)?.udid, customPhoneID);
});

test('selects custom-named iPhone and iPad destinations by device-family identity', () => {
  assert.equal(selectIOSSimulator(inventory, 'iPhone')?.udid, customPhoneID);
  assert.equal(selectIOSSimulator(inventory, 'iPad')?.udid, customTabletID);
  assert.equal(selectIOSSimulator(inventory, 'Apple TV'), undefined);
});

test('prefers a booted device, then the newest compatible runtime', () => {
  const ordered = {
    ...inventory,
    runtimes: [
      { identifier: 'ios-26', platform: 'iOS', version: '26.4', isAvailable: true },
      { identifier: 'ios-27', platform: 'iOS', version: '27.0', isAvailable: true },
    ],
    devices: {
      'ios-26': [{ ...inventory.devices['com.apple.CoreSimulator.SimRuntime.iOS-27-0'][1], udid: 'old-booted' }],
      'ios-27': [{ ...inventory.devices['com.apple.CoreSimulator.SimRuntime.iOS-27-0'][1], udid: 'new-shutdown', state: 'Shutdown' }],
    },
  };
  assert.equal(selectIOSSimulator(ordered, 'iPhone')?.udid, 'old-booted');
  ordered.devices['ios-26'][0].state = 'Shutdown';
  assert.equal(selectIOSSimulator(ordered, 'iPhone')?.udid, 'new-shutdown');
});

test('a simulator still booting or shutting down is selected rather than reported absent', () => {
  for (const state of ['Booting', 'Shutting Down', 'Creating']) {
    const transitional = {
      ...inventory,
      devices: {
        'com.apple.CoreSimulator.SimRuntime.iOS-27-0': inventory.devices['com.apple.CoreSimulator.SimRuntime.iOS-27-0']
          .map((device) => ({ ...device, state })),
      },
    };
    assert.equal(selectIOSSimulator(transitional, 'iPhone')?.udid, customPhoneID, state);
  }
});

test('destination wrapper accepts custom names and reports an absent family', () => {
  const temporary = mkdtempSync(join(tmpdir(), 'den-ios-destination-'));
  try {
    const bin = join(temporary, 'bin');
    mkdirSync(bin);
    const fixture = join(temporary, 'simulators.json');
    writeFileSync(fixture, JSON.stringify(inventory));
    const xcrun = join(bin, 'xcrun');
    writeFileSync(xcrun, '#!/bin/sh\nif [ "$1 $2" = "simctl list" ]; then exec /bin/cat "$DEN_SIMCTL_FIXTURE"; fi\nexit 64\n');
    chmodSync(xcrun, 0o755);
    const run = (family, fixturePath = fixture) => spawnSync(
      '/bin/bash', ['scripts/ios-test-destination.sh', family], {
        cwd: new URL('../..', import.meta.url),
        encoding: 'utf8',
        env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, DEN_SIMCTL_FIXTURE: fixturePath },
      },
    );
    assert.equal(run('iphone').stdout.trim(), `platform=iOS Simulator,id=${customPhoneID}`);
    assert.equal(run('ipad').stdout.trim(), `platform=iOS Simulator,id=${customTabletID}`);

    const phoneOnly = join(temporary, 'phone-only.json');
    writeFileSync(phoneOnly, JSON.stringify({
      ...inventory,
      devices: {
        'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [inventory.devices['com.apple.CoreSimulator.SimRuntime.iOS-27-0'][1]],
      },
    }));
    const missing = run('ipad', phoneOnly);
    assert.equal(missing.status, 1);
    assert.match(missing.stderr, /no available iPad simulator/);
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
});

test('canonical wrapper uses the runnable package test scheme', () => {
  const temporary = mkdtempSync(join(tmpdir(), 'den-test-ios-'));
  try {
    const bin = join(temporary, 'bin');
    mkdirSync(bin);
    const fixture = join(temporary, 'simulators.json');
    const argumentsPath = join(temporary, 'xcodebuild-arguments');
    writeFileSync(fixture, JSON.stringify(inventory));

    const commands = {
      xcrun: `#!/bin/sh\nif [ "$1 $2 $3" = "simctl list --json" ]; then exec /bin/cat "$DEN_SIMCTL_FIXTURE"; fi\nexit 64\n`,
      xcodebuild: `#!/bin/sh\n/usr/bin/printf '%s\\n' "$@" > "$DEN_XCODEBUILD_ARGUMENTS"\n`,
      git: '#!/bin/sh\nexit 0\n',
    };
    for (const [name, contents] of Object.entries(commands)) {
      const path = join(bin, name);
      writeFileSync(path, contents);
      chmodSync(path, 0o755);
    }

    const result = spawnSync('/bin/bash', ['scripts/test-ios.sh'], {
      cwd: new URL('../..', import.meta.url),
      encoding: 'utf8',
      timeout: 10_000,
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        IOS_DESTINATION: '',
        IOS_DERIVED_DATA_PATH: join(temporary, 'derived-data'),
        DEN_SIMCTL_FIXTURE: fixture,
        DEN_XCODEBUILD_ARGUMENTS: argumentsPath,
      },
    });
    assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
    assert.match(result.stdout, new RegExp(`platform=iOS Simulator,id=${customPhoneID}`));
    const args = readFileSync(argumentsPath, 'utf8').trim().split('\n');
    assert.deepEqual(args.slice(0, 4), ['test', '-scheme', 'DenKit-Package', '-destination']);
    assert.equal(args[4], `platform=iOS Simulator,id=${customPhoneID}`);
    assert.equal(args.includes('-project'), false);
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
});
