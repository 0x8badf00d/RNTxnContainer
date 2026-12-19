import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';

import {
  assertExitNonZero,
  assertExitZero,
  loadFixtureText,
  loadKioskHostExport,
  resolveRepoPath,
  runCommand,
  withTempDir,
} from '../../lib/assertions.mjs';
import {
  SAMPLE_METRO_MODULES,
  createMockMetroContext,
  createSampleMetroConfig,
} from '../../fixtures/metro/sample-metro-config.mjs';

/**
 * Installs deterministic mock native TurboModule bindings for Node.js opaque-box
 * execution and returns a restore callback.
 */
function withMockTurboModules(modulesByName, fn) {
  const prevProxy = globalThis.__turboModuleProxy;
  globalThis.__turboModuleProxy = (name) => modulesByName[name] ?? null;
  return Promise.resolve()
    .then(fn)
    .finally(() => {
      if (prevProxy === undefined) {
        delete globalThis.__turboModuleProxy;
      } else {
        globalThis.__turboModuleProxy = prevProxy;
      }
    });
}

test('T3_PAIR15_FEAT08_FEAT13_MemoryStorageResetPairsWithNewKioskSessionId', async () => {
  const endedCalls = [];
  const holdCalls = [];
  let activeSessionId = 'cust-session-A-001';

  const mockAssociateProfile = Object.freeze({
    associateId: 'assoc-10042',
    displayName: 'Alex Rivera',
    roles: ['CASHIER', 'POS_OPERATOR'],
    permissions: ['pos.checkout', 'pos.void'],
    storeId: 'STORE-0042',
  });

  const mockDeviceConfig = Object.freeze({
    storeId: 'STORE-0042',
    kioskId: 'KIOSK-07',
    terminalId: 'TERM-0042-07',
    environment: 'prod',
  });

  const nativeModules = {
    KioskAssociate: {
      getAssociateProfile: () => ({ ...mockAssociateProfile }),
      requestAssociateLogout: () => {},
    },
    KioskConfig: {
      getDeviceConfig: () => ({ ...mockDeviceConfig }),
    },
    KioskSession: {
      getConstants: () => ({ sessionId: activeSessionId }),
      getSessionId: () => activeSessionId,
      endSession: (reason) => {
        endedCalls.push({ sessionId: activeSessionId, reason });
      },
      setHoldTeardown: (active) => {
        holdCalls.push({ sessionId: activeSessionId, active });
      },
      notifyActivity: () => {},
    },
  };

  await withMockTurboModules(nativeModules, async () => {
    const hostPkg = await loadKioskHostExport('.', { fresh: true });
    const memStorage = await loadKioskHostExport('./memory-storage', { fresh: true });

    assert.equal(typeof memStorage.createMemoryStorageRuntime, 'function', 'createMemoryStorageRuntime must be exported');
    assert.ok(hostPkg.KioskAssociate, 'KioskAssociate singleton must be exported');
    assert.ok(hostPkg.KioskConfig, 'KioskConfig singleton must be exported');
    assert.ok(hostPkg.KioskSession, 'KioskSession singleton must be exported');

    // Session A: write customer PII into both AsyncStorage and MMKV in runtime A
    const runtimeA = memStorage.createMemoryStorageRuntime();
    assert.ok(runtimeA.AsyncStorage, 'runtimeA.AsyncStorage must exist');
    assert.ok(runtimeA.MMKV || runtimeA.createMMKV, 'runtimeA MMKV constructor/factory must exist');

    const mmkvA = typeof runtimeA.createMMKV === 'function'
      ? runtimeA.createMMKV({ id: 'customer-loyalty' })
      : new runtimeA.MMKV({ id: 'customer-loyalty' });

    await runtimeA.AsyncStorage.setItem('cart', JSON.stringify({ items: ['SKU-991'], customerPhone: '555-0199' }));
    mmkvA.set('loyaltyId', 'LOYAL-CUST-A-7781');
    mmkvA.set('points', 420);

    assert.equal(
      JSON.parse(await runtimeA.AsyncStorage.getItem('cart')).customerPhone,
      '555-0199',
      'Session A must read back its own AsyncStorage cart data',
    );
    assert.equal(mmkvA.getString('loyaltyId'), 'LOYAL-CUST-A-7781', 'Session A must read back its own MMKV data');
    assert.equal(hostPkg.KioskSession.sessionId, 'cust-session-A-001', 'KioskSession.sessionId must reflect session A');

    // Verify synchronous token-free facades during Session A
    const profileA = hostPkg.KioskAssociate.getAssociateProfile();
    assert.equal(profileA.associateId, 'assoc-10042');
    assert.equal(profileA.storeId, 'STORE-0042');
    assert.equal('accessToken' in profileA, false, 'AssociateProfile must never expose raw accessToken');
    assert.equal('refreshToken' in profileA, false, 'AssociateProfile must never expose raw refreshToken');
    assert.equal('idToken' in profileA, false, 'AssociateProfile must never expose raw idToken');

    const deviceConfig = hostPkg.KioskConfig.getDeviceConfig();
    assert.equal(deviceConfig.kioskId, 'KIOSK-07');
    assert.equal(deviceConfig.environment, 'prod');

    // Exercise holdTeardown toggle and end Session A, then simulate fresh Hermes runtime for Session B
    hostPkg.KioskSession.setHoldTeardown(true);
    hostPkg.KioskSession.setHoldTeardown(false);
    assert.deepEqual(holdCalls, [
      { sessionId: 'cust-session-A-001', active: true },
      { sessionId: 'cust-session-A-001', active: false },
    ]);

    hostPkg.KioskSession.endSession('COMPLETED');
    assert.deepEqual(endedCalls, [{ sessionId: 'cust-session-A-001', reason: 'COMPLETED' }]);

    activeSessionId = 'cust-session-B-002';
    const hostPkgB = await loadKioskHostExport('.', { fresh: true });
    const runtimeB = memStorage.createMemoryStorageRuntime();
    const mmkvB = typeof runtimeB.createMMKV === 'function'
      ? runtimeB.createMMKV({ id: 'customer-loyalty' })
      : new runtimeB.MMKV({ id: 'customer-loyalty' });

    // Session B must have completely isolated storage and a distinct sessionId
    assert.equal(await runtimeB.AsyncStorage.getItem('cart'), null, 'Session B AsyncStorage must not see Session A cart');
    assert.deepEqual(await runtimeB.AsyncStorage.getAllKeys(), [], 'Session B AsyncStorage must start empty');
    assert.equal(mmkvB.getString('loyaltyId'), undefined, 'Session B MMKV must not see Session A loyaltyId');
    assert.equal(mmkvB.getNumber('points'), undefined, 'Session B MMKV must not see Session A points');
    assert.deepEqual(mmkvB.getAllKeys(), [], 'Session B MMKV must start empty');
    assert.equal(hostPkgB.KioskSession.sessionId, 'cust-session-B-002', 'Session B must expose new distinct sessionId');
    assert.notEqual(hostPkgB.KioskSession.sessionId, 'cust-session-A-001');

    // Associate & device facades remain intact and token-free in Session B
    const profileB = hostPkgB.KioskAssociate.getAssociateProfile();
    assert.equal(profileB.associateId, 'assoc-10042');
    assert.equal('accessToken' in profileB, false);
  });
});

test('T3_PAIR16_FEAT08_FEAT15_MetroGuardrailAndLockfileCheckJointlyEnforceZeroDiskAndNoWebView', async () => {
  const metroMod = await loadKioskHostExport('./metro', { fresh: true });
  const withKioskHost = metroMod.withKioskHost ?? metroMod.default;
  assert.equal(typeof withKioskHost, 'function', 'withKioskHost must be exported from @internal/kiosk-host/metro');

  const { config: baseConfig, upstreamCalls } = createSampleMetroConfig();
  const wrappedConfig = withKioskHost(baseConfig);
  assert.equal(typeof wrappedConfig?.resolver?.resolveRequest, 'function', 'withKioskHost must install resolver.resolveRequest');

  const { context } = createMockMetroContext();

  // 1. Clean Metro resolution: AsyncStorage & MMKV aliased to in-memory shims; ordinary modules pass through
  for (const modName of SAMPLE_METRO_MODULES.asyncStorage) {
    const res = wrappedConfig.resolver.resolveRequest(context, modName, 'ios');
    assert.ok(res && typeof res.filePath === 'string', `Metro must resolve ${modName} to a sourceFile`);
    assert.match(res.filePath, /memory-storage\/async-storage/i, `${modName} must resolve to in-memory AsyncStorage shim`);
    assert.doesNotMatch(res.filePath, /@react-native-async-storage/i, `${modName} must NOT resolve to disk @react-native-async-storage`);
  }
  for (const modName of SAMPLE_METRO_MODULES.mmkv) {
    const res = wrappedConfig.resolver.resolveRequest(context, modName, 'ios');
    assert.ok(res && typeof res.filePath === 'string', `Metro must resolve ${modName} to a sourceFile`);
    assert.match(res.filePath, /memory-storage\/mmkv/i, `${modName} must resolve to in-memory MMKV shim`);
    assert.doesNotMatch(res.filePath, /node_modules\/react-native-mmkv/i, `${modName} must NOT resolve to disk react-native-mmkv`);
  }
  const passthroughRes = wrappedConfig.resolver.resolveRequest(context, 'zustand', 'ios');
  assert.equal(passthroughRes.filePath, '/virtual-app/node_modules/zustand/index.js');
  assert.ok(upstreamCalls.some((c) => c.moduleName === 'zustand'), 'Upstream resolver must handle ordinary packages');

  // 2. Forbidden react-native-webview blocked at Metro bundle time
  for (const forbidden of SAMPLE_METRO_MODULES.forbiddenWebView) {
    assert.throws(
      () => wrappedConfig.resolver.resolveRequest(context, forbidden, 'ios'),
      /react-native-webview|webview|forbidden|blocked/i,
      `Metro must throw explicit build error on ${forbidden}`,
    );
  }

  // 3. Coordinated CI lockfile check via real Node child process
  const lockfileScript = resolveRepoPath('scripts/check-kiosk-lockfile.mjs', { mustExist: true });

  await withTempDir(async (tmpDir) => {
    const cleanPodPath = path.join(tmpDir, 'clean-Podfile.lock');
    const cleanGradlePath = path.join(tmpDir, 'clean-gradle.lockfile');
    await fs.writeFile(cleanPodPath, loadFixtureText('lockfiles/clean-Podfile.lock'), 'utf8');
    await fs.writeFile(cleanGradlePath, loadFixtureText('lockfiles/clean-gradle.lockfile'), 'utf8');

    const cleanRes = runCommand(process.execPath, [
      lockfileScript,
      '--podfile-lock',
      cleanPodPath,
      '--gradle-lockfile',
      cleanGradlePath,
    ]);
    assertExitZero(cleanRes, 'Clean Podfile.lock + gradle.lockfile must pass lockfile check');

    const poisonedFixtures = [
      { file: 'lockfiles/poisoned-webview-Podfile.lock', flag: '--podfile-lock', token: /RNCWebView|react-native-webview/i },
      { file: 'lockfiles/poisoned-sqlite-Podfile.lock', flag: '--podfile-lock', token: /op-sqlite|OPSQLite|react-native-quick-sqlite/i },
      { file: 'lockfiles/poisoned-cookies-Podfile.lock', flag: '--podfile-lock', token: /RNCCookies|react-native-cookies/i },
      { file: 'lockfiles/poisoned-mmkv-Podfile.lock', flag: '--podfile-lock', token: /MMKV|react-native-mmkv/i },
      { file: 'lockfiles/poisoned-async-storage-Podfile.lock', flag: '--podfile-lock', token: /RNCAsyncStorage|async-storage/i },
    ];

    for (const fixture of poisonedFixtures) {
      const targetPath = path.join(tmpDir, path.basename(fixture.file));
      await fs.writeFile(targetPath, loadFixtureText(fixture.file), 'utf8');
      const res = runCommand(process.execPath, [lockfileScript, fixture.flag, targetPath]);
      assertExitNonZero(res, `Poisoned fixture ${fixture.file} must fail lockfile check`);
      const combinedOutput = `${res.stdout}\n${res.stderr}`;
      assert.match(combinedOutput, fixture.token, `Lockfile CLI output must identify forbidden pod in ${fixture.file}`);
    }
  }, 'kiosk-e2e-pair16-');
});

test('T3_PAIR17_FEAT12_FEAT13_ErrorGuardsRouteUncaughtJSFailureToKioskSessionEndError', async () => {
  const endSessionCalls = [];
  const priorHandlerCalls = [];
  let installedHandler = null;

  const prevErrorUtils = globalThis.ErrorUtils;
  const mockPriorHandler = (error, isFatal) => {
    priorHandlerCalls.push({ message: error?.message, isFatal });
  };

  globalThis.ErrorUtils = {
    getGlobalHandler: () => installedHandler ?? mockPriorHandler,
    setGlobalHandler: (handler) => {
      installedHandler = handler;
    },
  };

  const nativeModules = {
    KioskAssociate: {
      getAssociateProfile: () => ({
        associateId: 'assoc-10042',
        displayName: 'Alex Rivera',
        roles: ['CASHIER'],
        permissions: ['pos.checkout'],
        storeId: 'STORE-0042',
      }),
      requestAssociateLogout: () => {},
    },
    KioskConfig: {
      getDeviceConfig: () => ({
        storeId: 'STORE-0042',
        kioskId: 'KIOSK-07',
        terminalId: 'TERM-0042-07',
        environment: 'prod',
      }),
    },
    KioskSession: {
      getConstants: () => ({ sessionId: 'cust-crash-session-1' }),
      getSessionId: () => 'cust-crash-session-1',
      endSession: (reason) => {
        endSessionCalls.push(reason);
      },
      setHoldTeardown: () => {},
      notifyActivity: () => {},
    },
  };

  let guardHandle = null;
  try {
    await withMockTurboModules(nativeModules, async () => {
      const hostPkg = await loadKioskHostExport('.', { fresh: true });
      assert.equal(typeof hostPkg.installKioskErrorGuards, 'function', 'installKioskErrorGuards must be exported');

      guardHandle = hostPkg.installKioskErrorGuards();
      assert.equal(typeof installedHandler, 'function', 'installKioskErrorGuards must register a global ErrorUtils handler');

      // Trigger fatal uncaught JS error
      const boom = new Error('Simulated POS render crash');
      installedHandler(boom, true);

      assert.ok(
        endSessionCalls.includes('ERROR'),
        `Fatal JS error must invoke KioskSession.endSession('ERROR'); got ${JSON.stringify(endSessionCalls)}`,
      );
      assert.ok(
        priorHandlerCalls.length <= 1,
        `Prior ErrorUtils handler must never enter a recursive loop; got ${priorHandlerCalls.length} calls`,
      );
      if (priorHandlerCalls.length === 1) {
        assert.equal(priorHandlerCalls[0].message, 'Simulated POS render crash');
        assert.equal(priorHandlerCalls[0].isFatal, true);
      }

      // Synchronous KioskAssociate / KioskConfig facades must remain intact after error guard activation
      assert.equal(hostPkg.KioskAssociate.getAssociateProfile().associateId, 'assoc-10042');
      assert.equal(hostPkg.KioskConfig.getDeviceConfig().kioskId, 'KIOSK-07');
    });
  } finally {
    guardHandle?.dispose?.();
    if (prevErrorUtils === undefined) {
      delete globalThis.ErrorUtils;
    } else {
      globalThis.ErrorUtils = prevErrorUtils;
    }
  }
});
