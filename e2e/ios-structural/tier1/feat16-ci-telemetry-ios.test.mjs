import test from 'node:test';
import assert from 'node:assert/strict';

import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT16_05_CIWorkflowsCoverLinuxAndMacOSiOSVerification: .github/workflows defines Linux and macOS/iOS CI jobs running Swift, JS, lockfile, podspec, and ObjC++ ARC checks',
  () => {
    const workflowFiles = listFilesRecursive('.github/workflows', ['.yml', '.yaml']);
    assert.ok(
      workflowFiles.length >= 2,
      `Expected >= 2 CI workflow files under .github/workflows (Linux + macOS/iOS), found: ${workflowFiles.join(', ')}`
    );

    const combinedYaml = workflowFiles.map((f) => readRepoFile(f)).join('\n');

    assert.match(combinedYaml, /ubuntu-/i, 'CI workflows must include a Linux (ubuntu-) runner');
    assert.match(combinedYaml, /macos-/i, 'CI workflows must include a macOS (macos-) runner');
    assert.match(
      combinedYaml,
      /swift\s+(test|build)/,
      'CI workflows must execute swift test / swift build'
    );
    assert.ok(
      /npm\s+test|jest/.test(combinedYaml),
      'CI workflows must execute JS/TS unit tests (npm test / jest)'
    );
    assert.match(
      combinedYaml,
      /check-kiosk-lockfile\.mjs/,
      'CI workflows must execute check-kiosk-lockfile.mjs'
    );
    assert.ok(
      /verify-podspec\.rb|cocoapods-core/.test(combinedYaml),
      'CI workflows must verify KioskHost.podspec via Ruby cocoapods-core'
    );
    assert.ok(
      /verify-objc-syntax\.sh|clang\+\+/.test(combinedYaml),
      'CI workflows must verify ObjC++ ARC syntax via clang++'
    );
    assert.ok(
      /xcodebuild|swift\s+build/.test(combinedYaml),
      'CI workflows must build iOS/macOS targets'
    );
  }
);

test(
  'T1_FEAT16_06_MonotonicClockAndPIIFreeTelemetryContract: Sources/KioskCore uses monotonic clocks (systemUptime/continuous) and PII-free KioskLogger/onHostMetric hooks',
  () => {
    const files = listFilesRecursive('Sources/KioskCore', ['.swift']).filter(
      (f) => !f.endsWith('Anchor.swift')
    );
    assert.ok(
      files.length > 0,
      'Expected non-anchor Swift files under Sources/KioskCore'
    );

    const combined = files
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');

    assert.match(
      combined,
      /\bSystemMonotonicClock\b/,
      'Sources/KioskCore must define SystemMonotonicClock'
    );
    assert.match(
      combined,
      /systemUptime/,
      'SystemMonotonicClock must use ProcessInfo.processInfo.systemUptime'
    );
    assert.ok(
      /mach_continuous_time|CLOCK_MONOTONIC_RAW|CLOCK_BOOTTIME|ContinuousClock/.test(combined),
      'SystemMonotonicClock must support sleep-inclusive continuous monotonic time'
    );
    assert.match(
      combined,
      /\bKioskLogger\b/,
      'Sources/KioskCore must define KioskLogger'
    );
    assert.match(
      combined,
      /\bKioskTelemetrySink\b/,
      'Sources/KioskCore must define KioskTelemetrySink'
    );
    assert.match(
      combined,
      /\bonHostMetric\b/,
      'Sources/KioskCore must define onHostMetric telemetry callback'
    );
    assert.match(
      combined,
      /\bKioskMetricValue\b/,
      'Sources/KioskCore must define KioskMetricValue'
    );
  }
);
