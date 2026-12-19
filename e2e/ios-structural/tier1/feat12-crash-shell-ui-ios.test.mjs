import test from 'node:test';
import assert from 'node:assert/strict';

import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT12_05_NativeFatalErrorBridgeObjCARCSyntax: ios/KioskReactNative hooks RCTSetFatalHandler and RCTSetFatalExceptionHandler and passes clang++ ARC check',
  () => {
    const objcFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.mm']);
    const fatalFiles = objcFiles.filter((f) => /FatalErrorBridge/i.test(f));
    assert.ok(
      fatalFiles.length > 0,
      'Expected KioskFatalErrorBridge.{h,mm} under ios/KioskReactNative'
    );

    const combinedObjC = fatalFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'objc' }))
      .join('\n');

    assert.match(
      combinedObjC,
      /\bRCTSetFatalHandler\b/,
      'KioskFatalErrorBridge must register RCTSetFatalHandler'
    );
    assert.match(
      combinedObjC,
      /\bRCTSetFatalExceptionHandler\b/,
      'KioskFatalErrorBridge must register RCTSetFatalExceptionHandler'
    );

    const fatalMmFiles = fatalFiles.filter((f) => f.endsWith('.mm'));
    assert.ok(fatalMmFiles.length > 0, 'Expected KioskFatalErrorBridge.mm');
    const clangRes = checkObjCSyntaxViaClang(fatalMmFiles, 'Tests/ObjCStubHeaders', {
      extraIncludeRelDirs: ['ios/KioskReactNative'],
    });
    assert.equal(
      clangRes.ok,
      true,
      `clang++ ARC syntax check failed for KioskFatalErrorBridge.mm:\n${JSON.stringify(clangRes.results, null, 2)}`
    );
  }
);

test(
  'T1_FEAT12_06_MinimalTwoScreenNativeUIAndRebootSafeCrashStore: Sources/KioskIOS implements LoginVC, LaneClosedVC with associate recovery, and UserDefaultsCrashRecordStore',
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
      /class\s+KioskLoginViewController\s*:\s*UIViewController\b/,
      'Sources/KioskIOS must implement KioskLoginViewController: UIViewController'
    );
    assert.match(
      combined,
      /class\s+KioskLaneClosedViewController\s*:\s*UIViewController\b/,
      'Sources/KioskIOS must implement KioskLaneClosedViewController: UIViewController'
    );
    assert.match(
      combined,
      /Lane Closed/i,
      'KioskLaneClosedViewController must display persistent "Lane Closed" recovery messaging'
    );
    assert.match(
      combined,
      /\bCrashRecordStore\b/,
      'Sources/KioskIOS must define a CrashRecordStore conformance (UserDefaultsCrashRecordStore)'
    );
    assert.match(
      combined,
      /\bUserDefaults\b/,
      'CrashRecordStore implementation must persist CrashRecords in UserDefaults across OS process relaunches'
    );
    assert.match(combined, /func\s+loadCrashRecords\s*\(/, 'Must implement loadCrashRecords()');
    assert.match(combined, /func\s+saveCrashRecords\s*\(/, 'Must implement saveCrashRecords(_:)');
    assert.match(combined, /func\s+clearCrashRecords\s*\(/, 'Must implement clearCrashRecords()');
  }
);
