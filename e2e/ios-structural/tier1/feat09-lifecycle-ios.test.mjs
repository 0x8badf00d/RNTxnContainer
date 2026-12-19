import test from 'node:test';
import assert from 'node:assert/strict';

import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT09_05_KioskWindowTouchKeyTextAndVoiceOverActivityInterception: Sources/KioskIOS implements UIWindow sendEvent and text/VoiceOver activity hooks',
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
      /:\s*UIWindow\b/,
      'Sources/KioskIOS must subclass UIWindow (KioskWindow)'
    );
    assert.match(
      combined,
      /override\s+func\s+sendEvent\s*\(\s*_\s+\w+\s*:\s*UIEvent\s*\)/,
      'KioskWindow must override sendEvent(_ event: UIEvent)'
    );
    assert.ok(
      /\.touches\b|\.presses\b|allTouches/.test(combined),
      'KioskWindow must intercept touch/key events to notify activity'
    );
    assert.match(
      combined,
      /UITextField\.textDidChangeNotification|UITextView\.textDidChangeNotification/,
      'KioskWindow must observe text input change notifications for non-touch activity resets'
    );
    assert.match(
      combined,
      /UIAccessibility\.elementFocusedNotification/,
      'KioskWindow must observe UIAccessibility.elementFocusedNotification for VoiceOver activity resets'
    );
  }
);

test(
  'T1_FEAT09_06_BridgelessRCTHostPrebootAndNonBlockingTeardown: ios/KioskReactNative implements RCTHost/RCTFabricSurface pre-boot and main-thread surface stop before non-blocking teardown',
  () => {
    const swiftFiles = listFilesRecursive('ios/KioskReactNative', ['.swift']);
    const objcFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.mm']);

    assert.ok(
      swiftFiles.length > 0 && objcFiles.length > 0,
      'Expected Swift and Objective-C++ files under ios/KioskReactNative'
    );

    const combinedSwift = swiftFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');
    const combinedObjC = objcFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'objc' }))
      .join('\n');
    const combinedAll = `${combinedSwift}\n${combinedObjC}`;

    assert.match(
      combinedSwift,
      /\bCustomerRuntimeHost\b/,
      'ios/KioskReactNative must implement CustomerRuntimeHost'
    );
    assert.match(
      combinedAll,
      /\bRCTHost\b/,
      'ios/KioskReactNative must use Bridgeless RCTHost'
    );
    assert.match(
      combinedAll,
      /\bRCTFabricSurface\b/,
      'ios/KioskReactNative must use RCTFabricSurface'
    );
    assert.match(
      combinedObjC,
      /\bstop\b/,
      'KioskRCTHostAdapter must stop RCTFabricSurface on teardown prior to releasing RCTHost'
    );

    const hostMmFiles = objcFiles.filter(
      (f) => f.endsWith('.mm') && /RCTHostAdapter/i.test(f)
    );
    assert.ok(
      hostMmFiles.length > 0,
      'Expected KioskRCTHostAdapter.mm under ios/KioskReactNative'
    );

    const clangRes = checkObjCSyntaxViaClang(hostMmFiles, 'Tests/ObjCStubHeaders', {
      extraIncludeRelDirs: ['ios/KioskReactNative'],
    });
    assert.equal(
      clangRes.ok,
      true,
      `clang++ ARC syntax check failed for KioskRCTHostAdapter.mm:\n${JSON.stringify(clangRes.results, null, 2)}`
    );
  }
);
