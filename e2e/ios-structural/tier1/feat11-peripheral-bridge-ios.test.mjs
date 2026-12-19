import test from 'node:test';
import assert from 'node:assert/strict';

import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT11_06_PeripheralHooksObjCSwiftBridge: ios/KioskReactNative exposes KioskHost notifyActivity, setHoldTeardown, and addTeardownListener to Objective-C and Swift peripherals',
  () => {
    const swiftFiles = listFilesRecursive('ios/KioskReactNative', ['.swift']);
    const objcFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.mm']);
    assert.ok(
      swiftFiles.length > 0 || objcFiles.length > 0,
      'Expected Swift/ObjC bridge files under ios/KioskReactNative'
    );

    const combinedSwift = swiftFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');
    const combinedObjC = objcFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'objc' }))
      .join('\n');
    const combined = `${combinedSwift}\n${combinedObjC}`;

    assert.match(
      combined,
      /@objc\b/,
      'ios/KioskReactNative must expose @objc peripheral bridge symbols for Objective-C/Swift SDKs'
    );
    assert.match(
      combined,
      /\bnotifyActivity\b/,
      'Peripheral bridge must expose notifyActivity'
    );
    assert.match(
      combined,
      /\bsetHoldTeardown\b/,
      'Peripheral bridge must expose setHoldTeardown'
    );
    assert.match(
      combined,
      /\baddTeardownListener\b/,
      'Peripheral bridge must expose addTeardownListener'
    );
    assert.match(
      combinedSwift,
      /KioskHost\.(notifyActivity|setHoldTeardown|addTeardownListener)/,
      'Peripheral bridge must delegate to KioskHost static peripheral APIs'
    );
  }
);
