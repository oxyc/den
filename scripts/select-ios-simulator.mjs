#!/usr/bin/env node

import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export function selectIOSSimulator(inventory, productFamily, minimumMajorVersion = 0) {
  const deviceFamilies = new Map(
    (inventory.devicetypes ?? []).map((type) => [type.identifier, type.productFamily]),
  );
  const compatibleRuntimes = (inventory.runtimes ?? [])
    .filter((runtime) =>
      runtime.platform === 'iOS' &&
      runtime.isAvailable !== false &&
      Number.parseInt(runtime.version, 10) >= minimumMajorVersion)
    .sort((left, right) =>
      right.version.localeCompare(left.version, undefined, { numeric: true }));
  // Any state counts: a run that starts while the previous one is still booting or shutting the simulator down
  // must not find "no simulator". xcodebuild waits for a transitional device itself.
  const candidates = compatibleRuntimes
    .flatMap((runtime) => inventory.devices?.[runtime.identifier] ?? [])
    .filter((device) =>
      device.isAvailable !== false &&
      deviceFamilies.get(device.deviceTypeIdentifier) === productFamily,
    );
  return candidates.find((device) => device.state === 'Booted') ?? candidates[0];
}

export function selectIPhoneSimulator(inventory, minimumMajorVersion = 18) {
  return selectIOSSimulator(inventory, 'iPhone', minimumMajorVersion);
}

async function main() {
  let input = '';
  for await (const chunk of process.stdin) input += chunk;
  const family = process.argv[2] ?? 'iphone';
  const productFamily = { iphone: 'iPhone', ipad: 'iPad' }[family];
  if (!productFamily) {
    console.error('usage: select-ios-simulator.mjs [iphone|ipad] [minimum-major-version]');
    process.exitCode = 64;
    return;
  }
  const minimumMajorVersion = Number.parseInt(process.argv[3] ?? (family === 'iphone' ? '18' : '0'), 10);
  const selected = selectIOSSimulator(JSON.parse(input), productFamily, minimumMajorVersion);
  if (!selected) process.exitCode = 1;
  else process.stdout.write(`${selected.udid}\n`);
}

const invokedPath = process.argv[1] ? resolve(process.argv[1]) : '';
if (invokedPath === resolve(fileURLToPath(import.meta.url))) await main();
