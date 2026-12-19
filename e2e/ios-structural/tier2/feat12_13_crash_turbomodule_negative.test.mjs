import test from 'node:test';
import assert from 'node:assert/strict';
import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test('T2_FEAT12_05_StrictlyMinimalNativeScreensNoCheckoutOrCartVCs: Native shell has strictly minimal login/lane-closed VCs with zero Checkout/Cart/Attract/Payment VCs', () => {
  const iosFiles = listFilesRecursive('Sources/KioskIOS', ['.swift']);
  assert.ok(iosFiles.length > 0, 'Expected Swift files in Sources/KioskIOS');

  const combined = iosFiles
    .map((file) => stripCStyleComments(readRepoFile(file), { language: 'swift' }))
    .join('\n');

  // Positive anchors: strictly the 2 minimal native screens (Login + Lane Closed)
  assert.match(combined, /class\s+KioskLoginViewController\b/, 'KioskLoginViewController must exist');
  assert.match(combined, /class\s+KioskLaneClosedViewController\b/, 'KioskLaneClosedViewController must exist');

  // Negative check: zero Checkout, Cart, Attract, Payment, Receipt, or Catalog native ViewControllers
  const forbiddenVC = /class\s+\w*(?:Checkout|Cart|Attract|Payment|Receipt|Catalog)\w*ViewController\b/i;
  for (const file of iosFiles) {
    const code = stripCStyleComments(readRepoFile(file), { language: 'swift' });
    assert.equal(
      forbiddenVC.test(code),
      false,
      `Forbidden business-flow native ViewController found in ${file}`,
    );
  }
});

test('T2_FEAT12_06_FatalErrorBridgeHooksFatalAndExceptionWithoutProcessExit: KioskFatalErrorBridge keeps pure ObjC header, hooks fatal+exception handlers, and avoids exit/abort', () => {
  const headerPath = 'ios/KioskReactNative/KioskFatalErrorBridge.h';
  const implPath = 'ios/KioskReactNative/KioskFatalErrorBridge.mm';

  const headerCode = stripCStyleComments(readRepoFile(headerPath), { language: 'objc' });
  const implCode = stripCStyleComments(readRepoFile(implPath), { language: 'objc' });

  // Pure ObjC header
  assert.equal(
    /\bnamespace\b|\bstd::|\bfolly::|#include\s*<folly/i.test(headerCode),
    false,
    'KioskFatalErrorBridge.h must remain pure ObjC',
  );

  // Positive anchors: hooks both RCTSetFatalHandler and RCTSetFatalExceptionHandler
  assert.match(implCode, /\bRCTSetFatalHandler\b/, 'KioskFatalErrorBridge.mm must hook RCTSetFatalHandler');
  assert.match(implCode, /\bRCTSetFatalExceptionHandler\b/, 'KioskFatalErrorBridge.mm must hook RCTSetFatalExceptionHandler');

  // Forbidden abrupt process termination calls inside crash bridge
  assert.equal(/\b(?:_?exit|abort)\s*\(/.test(implCode), false, 'KioskFatalErrorBridge.mm must not call exit() or abort()');
});

test('T2_FEAT13_05_TurboModuleHeadersPureObjCAndZeroRawTokensExposed: All ios/KioskReactNative headers are pure ObjC and TurboModules expose zero raw OAuth tokens', () => {
  const headers = listFilesRecursive('ios/KioskReactNative', ['.h']);
  assert.ok(headers.length > 0, 'Expected .h headers under ios/KioskReactNative');

  for (const header of headers) {
    const code = stripCStyleComments(readRepoFile(header), { language: 'objc' });
    assert.equal(
      /\bnamespace\b|\bstd::|\bfolly::|#include\s*<(?:folly|memory|string|vector|ReactCommon)/i.test(code),
      false,
      `Header ${header} must be pure Objective-C with zero C++/Folly constructs`,
    );
  }

  const turboFiles = listFilesRecursive('ios/KioskReactNative/TurboModules', ['.h', '.mm']);
  assert.ok(turboFiles.length >= 6, 'Expected RCTKioskAssociate/Config/Session .h and .mm files');

  const combinedTurbo = turboFiles
    .map((file) => stripCStyleComments(readRepoFile(file), { language: 'objc' }))
    .join('\n');

  // Positive anchors: the 3 TurboModules must exist
  assert.match(combinedTurbo, /\bRCTKioskAssociate\b/, 'RCTKioskAssociate TurboModule must exist');
  assert.match(combinedTurbo, /\bRCTKioskConfig\b/, 'RCTKioskConfig TurboModule must exist');
  assert.match(combinedTurbo, /\bRCTKioskSession\b/, 'RCTKioskSession TurboModule must exist');

  // Zero raw OAuth token fields/methods exposed in TurboModule surface
  const forbiddenTokenExposure = /\b(?:getAccessToken|getRefreshToken|getIdToken|accessToken|refreshToken|idToken|bearerToken)\b/;
  for (const file of turboFiles) {
    const code = stripCStyleComments(readRepoFile(file), { language: 'objc' });
    assert.equal(
      forbiddenTokenExposure.test(code),
      false,
      `Forbidden raw OAuth token exposure found in TurboModule ${file}`,
    );
  }
});

test('T2_FEAT13_06_TurboModulesNeverDispatchMainSyncAndBindSessionId: TurboModules never dispatch_sync to main queue and RCTKioskSession binds immutable sessionId', () => {
  const turboFiles = listFilesRecursive('ios/KioskReactNative/TurboModules', ['.h', '.mm']);
  assert.ok(turboFiles.length >= 6, 'Expected TurboModule files under ios/KioskReactNative/TurboModules');

  for (const file of turboFiles) {
    const code = stripCStyleComments(readRepoFile(file), { language: 'objc' });
    assert.equal(
      /dispatch_sync\s*\(\s*dispatch_get_main_queue\s*\(\s*\)/.test(code),
      false,
      `Deadlock hazard: dispatch_sync(dispatch_get_main_queue()) found in ${file}`,
    );
  }

  const sessionMM = stripCStyleComments(
    readRepoFile('ios/KioskReactNative/TurboModules/RCTKioskSession.mm'),
    { language: 'objc' },
  );
  assert.match(
    sessionMM,
    /boundSessionId|_boundSessionId|_sessionId/,
    'RCTKioskSession.mm must capture immutable boundSessionId on init to fence retiring RCTHost instances',
  );
  assert.match(
    sessionMM,
    /getConstants|constantsToExport|getSessionId/,
    'RCTKioskSession.mm must expose sessionId constant/getter',
  );
});
