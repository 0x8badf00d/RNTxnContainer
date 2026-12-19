import test from 'node:test';
import assert from 'node:assert/strict';
import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test('T2_FEAT09_05_NoBlockingMainSyncOrLegacyRCTBridgeInHostTeardown: Host lifecycle forbids DispatchQueue.main.sync, waitForCompletion, and legacy RCTBridge allocation', () => {
  const swiftFiles = [
    ...listFilesRecursive('Sources/KioskLifecycle', ['.swift']),
    ...listFilesRecursive('Sources/KioskIOS', ['.swift']),
    ...listFilesRecursive('ios/KioskReactNative', ['.swift']),
  ].map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));
  const objcFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.m', '.mm']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'objc' }),
  }));
  const all = [...swiftFiles, ...objcFiles];
  assert.ok(all.length > 0, 'Expected host lifecycle sources');

  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchor: Bridgeless RCTHost / RCTFabricSurface teardown must be present
  assert.match(
    combined,
    /\bRCTHost\b/,
    'ios/KioskReactNative must manage Bridgeless RCTHost',
  );
  assert.match(
    combined,
    /\bteardownNonBlocking\b|\bRetiringHostReaper\b|\bstop\b/,
    'Host lifecycle must implement non-blocking teardown',
  );

  const forbidden = [
    { name: 'DispatchQueue.main.sync', re: /DispatchQueue\s*\.\s*main\s*\.\s*sync\b/ },
    { name: 'dispatch_sync(dispatch_get_main_queue())', re: /dispatch_sync\s*\(\s*dispatch_get_main_queue\s*\(\s*\)/ },
    { name: 'waitForCompletion', re: /\bwaitForCompletion\b/ },
    { name: 'legacy [[RCTBridge alloc] init...]', re: /\[\s*\[\s*RCTBridge\s+alloc\s*\]/ },
    { name: 'legacy RCTBridge(', re: /\bRCTBridge\s*\(/ },
  ];

  for (const { file, code } of all) {
    for (const { name, re } of forbidden) {
      assert.equal(re.test(code), false, `Forbidden blocking/legacy API "${name}" found in ${file}`);
    }
  }
});

test('T2_FEAT09_06_NoWallClockTimeIntervalTimersInCoreOrLifecycle: Core, Lifecycle, and Timeclock forbid wall-clock timers and use monotonic systemUptime', () => {
  const dirs = ['Sources/KioskCore', 'Sources/KioskLifecycle', 'Sources/KioskTimeclock'];
  const filesByDir = new Map();
  const allFiles = [];

  for (const dir of dirs) {
    const implFiles = listFilesRecursive(dir, ['.swift']).filter(
      (file) => !/Anchor\.swift$/.test(file),
    );
    assert.ok(
      implFiles.length >= 1,
      `Expected at least 1 non-anchor Swift implementation file in ${dir}`,
    );
    const parsed = implFiles.map((file) => ({
      file,
      code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
    }));
    filesByDir.set(dir, parsed);
    allFiles.push(...parsed);
  }

  const coreCombined = filesByDir.get('Sources/KioskCore').map((entry) => entry.code).join('\n');
  const lifecycleCombined = filesByDir.get('Sources/KioskLifecycle').map((entry) => entry.code).join('\n');
  const timeclockCombined = filesByDir.get('Sources/KioskTimeclock').map((entry) => entry.code).join('\n');

  // Positive anchors per module so KioskCore alone cannot satisfy KioskLifecycle or KioskTimeclock
  assert.match(
    coreCombined,
    /systemUptime|mach_continuous_time|CLOCK_MONOTONIC/,
    'Sources/KioskCore must implement monotonic clock via systemUptime / mach_continuous_time / CLOCK_MONOTONIC',
  );
  assert.match(
    lifecycleCombined,
    /\bnowMonotonicMs\b/,
    'Sources/KioskLifecycle must compute timeouts using nowMonotonicMs',
  );
  assert.match(
    timeclockCombined,
    /\bnowMonotonicMs\b/,
    'Sources/KioskTimeclock must compute timeouts using nowMonotonicMs',
  );

  const forbiddenWallClock = [
    { name: 'Date().timeIntervalSince1970', re: /Date\s*\(\s*\)\s*\.\s*timeIntervalSince1970/ },
    { name: 'Date.now.timeIntervalSince1970', re: /Date\s*\.\s*now\s*\.\s*timeIntervalSince1970/ },
    { name: 'CFAbsoluteTimeGetCurrent()', re: /\bCFAbsoluteTimeGetCurrent\s*\(\s*\)/ },
    { name: 'Timer.scheduledTimer', re: /\bTimer\s*\.\s*scheduledTimer\b/ },
  ];

  for (const { file, code } of allFiles) {
    for (const { name, re } of forbiddenWallClock) {
      assert.equal(re.test(code), false, `Forbidden wall-clock timer API "${name}" found in ${file}`);
    }
  }
});

test('T2_FEAT11_06_PeripheralHoldBridgeExposesHooksWithoutUnboundedWatchdogBypass: KioskHostBridge exposes hold/activity/teardown hooks without unbounded watchdog bypass', () => {
  const bridgePath = 'ios/KioskReactNative/KioskHostBridge.swift';
  const bridgeCode = stripCStyleComments(readRepoFile(bridgePath), { language: 'swift' });

  // Positive anchors: bridge must expose peripheral hooks
  assert.match(bridgeCode, /\bnotifyActivity\b/, 'KioskHostBridge must expose notifyActivity');
  assert.match(bridgeCode, /\bsetHoldTeardown\b/, 'KioskHostBridge must expose setHoldTeardown');
  assert.match(bridgeCode, /\baddTeardownListener\b/, 'KioskHostBridge must expose addTeardownListener');

  // Also verify TeardownHoldController enforces bounded maxHoldDurationMs without infinite bypass
  const lifecycleFiles = listFilesRecursive('Sources/KioskLifecycle', ['.swift']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));
  assert.ok(lifecycleFiles.length > 0, 'Expected Swift files in Sources/KioskLifecycle');
  const lifecycleCombined = lifecycleFiles.map((entry) => entry.code).join('\n');

  assert.match(
    lifecycleCombined,
    /\bmaxHoldDurationMs\b/,
    'KioskLifecycle must enforce bounded maxHoldDurationMs watchdog',
  );

  const forbiddenBypass = [
    { name: 'disableWatchdog', re: /\bdisableWatchdog\b/i },
    { name: 'bypassWatchdog', re: /\bbypassWatchdog\b/i },
    { name: 'unlimitedHold', re: /\bunlimitedHold\b/i },
    { name: 'DispatchTime.distantFuture', re: /DispatchTime\s*\.\s*distantFuture/ },
  ];

  for (const { file, code } of [{ file: bridgePath, code: bridgeCode }, ...lifecycleFiles]) {
    for (const { name, re } of forbiddenBypass) {
      assert.equal(re.test(code), false, `Forbidden watchdog bypass "${name}" found in ${file}`);
    }
  }
});
