import test from 'node:test';
import assert from 'node:assert/strict';

import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT13_05_TurboModulesPureObjCHeadersAndClangARCSyntax: ios/KioskReactNative/TurboModules implements RCTKioskAssociate, RCTKioskConfig, and RCTKioskSession passing clang++ ARC check',
  () => {
    const turboDir = 'ios/KioskReactNative/TurboModules';
    const headerFiles = listFilesRecursive(turboDir, ['.h']);
    const mmFiles = listFilesRecursive(turboDir, ['.mm']);

    const requiredBases = ['RCTKioskAssociate', 'RCTKioskConfig', 'RCTKioskSession'];
    for (const base of requiredBases) {
      assert.ok(
        headerFiles.some((f) => f.endsWith(`/${base}.h`)),
        `Missing pure Objective-C header ${base}.h in ${turboDir}`
      );
      assert.ok(
        mmFiles.some((f) => f.endsWith(`/${base}.mm`)),
        `Missing Objective-C++ implementation ${base}.mm in ${turboDir}`
      );
    }

    for (const hFile of headerFiles) {
      const stripped = stripCStyleComments(readRepoFile(hFile), { language: 'objc' });
      assert.match(
        stripped,
        /@interface\b/,
        `Header ${hFile} must declare an Objective-C @interface`
      );
      assert.doesNotMatch(
        stripped,
        /#include\s*<folly\/|\bnamespace\s+\w+|\bstd::/,
        `Header ${hFile} must be pure Objective-C with zero C++/Folly constructs`
      );
    }

    const clangRes = checkObjCSyntaxViaClang(mmFiles, 'Tests/ObjCStubHeaders', {
      extraIncludeRelDirs: ['ios/KioskReactNative', turboDir],
    });
    assert.equal(
      clangRes.ok,
      true,
      `clang++ ARC syntax check failed for TurboModule .mm files:\n${JSON.stringify(clangRes.results, null, 2)}`
    );
  }
);

test(
  'T1_FEAT13_06_TurboModulesZeroDeadlockAndBoundSessionIdFencing: TurboModule implementations expose PRD §6 methods without main-queue dispatch_sync and fence retiring runtimes via boundSessionId',
  () => {
    const turboDir = 'ios/KioskReactNative/TurboModules';
    const mmFiles = listFilesRecursive(turboDir, ['.mm']);
    assert.ok(mmFiles.length >= 3, `Expected >= 3 TurboModule .mm files in ${turboDir}`);

    const byFile = mmFiles.map((f) => ({
      file: f,
      source: stripCStyleComments(readRepoFile(f), { language: 'objc' }),
    }));
    const combined = byFile.map((entry) => entry.source).join('\n');

    const requiredMethods = [
      'getAssociateProfile',
      'requestAssociateLogout',
      'getDeviceConfig',
      'endSession',
      'setHoldTeardown',
      'notifyActivity',
    ];
    for (const method of requiredMethods) {
      assert.match(
        combined,
        new RegExp(`\\b${method}\\b`),
        `TurboModule .mm files must expose PRD §6 method ${method}`
      );
    }
    assert.ok(
      /\bgetConstants\b|\bgetSessionId\b|\bsessionId\b/.test(combined),
      'RCTKioskSession.mm must expose sessionId via getConstants / getSessionId'
    );

    const sessionEntry = byFile.find((entry) => entry.file.endsWith('/RCTKioskSession.mm'));
    assert.ok(sessionEntry, 'Expected RCTKioskSession.mm');
    assert.match(
      sessionEntry.source,
      /\bboundSessionId\b/,
      'RCTKioskSession.mm must capture immutable boundSessionId to fence retiring RCTHost instances'
    );

    for (const entry of byFile) {
      assert.doesNotMatch(
        entry.source,
        /dispatch_sync\s*\(\s*dispatch_get_main_queue\s*\(\s*\)/,
        `${entry.file} must NEVER call dispatch_sync(dispatch_get_main_queue(), ...) to prevent Main<->JS deadlocks`
      );
    }
  }
);
