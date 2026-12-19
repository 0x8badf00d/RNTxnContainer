import test from 'node:test';
import assert from 'node:assert/strict';

import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT03_06_AirshipAdapterAPNsSilentPushAndChannelCaptureDisabled: Sources/KioskIOS implements AirshipBridge with isChannelCaptureEnabled=false and APNs content-available silent push handling',
  () => {
    const files = listFilesRecursive('Sources/KioskIOS', ['.swift']).filter(
      (f) => !f.endsWith('Anchor.swift')
    );
    assert.ok(
      files.length > 0,
      'Expected non-anchor Swift implementation files under Sources/KioskIOS'
    );

    const combined = files
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');

    assert.match(
      combined,
      /\bAirshipBridge\b/,
      'Sources/KioskIOS must define a type conforming to AirshipBridge'
    );
    assert.match(
      combined,
      /\bidentifyAssociate\b/,
      'AirshipBridge conformance must implement identifyAssociate'
    );
    assert.match(
      combined,
      /\bresetAssociate\b/,
      'AirshipBridge conformance must implement resetAssociate'
    );
    assert.match(
      combined,
      /\bsetSilentPushTickleHandler\b/,
      'AirshipBridge conformance must implement setSilentPushTickleHandler'
    );
    assert.match(
      combined,
      /isChannelCaptureEnabled\s*=\s*false/,
      'Airship adapter must explicitly set isChannelCaptureEnabled = false to prevent UIPasteboard channel capture'
    );
    assert.ok(
      /content-available|didReceiveRemoteNotification|UNUserNotificationCenter|willEnterForegroundNotification/.test(
        combined
      ),
      'Airship adapter must handle APNs silent push wake-up tickles (content-available / didReceiveRemoteNotification)'
    );
  }
);
