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

test('T4_SCEN09_ConsumingRNAppFullJSMetroLockfileRetrofitWorkload', async () => {
  // 1. Package Exports & PRD §6 Contract Audit across all 5 subpath exports
  const [rootPkg, memPkg, asyncStoragePkg, mmkvPkg, metroPkg] = await Promise.all([
    loadKioskHostExport('.', { fresh: true }),
    loadKioskHostExport('./memory-storage', { fresh: true }),
    loadKioskHostExport('./memory-storage/async-storage', { fresh: true }),
    loadKioskHostExport('./memory-storage/mmkv', { fresh: true }),
    loadKioskHostExport('./metro', { fresh: true }),
  ]);

  assert.ok(rootPkg.KioskAssociate, 'Root export must expose KioskAssociate');
  assert.ok(rootPkg.KioskConfig, 'Root export must expose KioskConfig');
  assert.ok(rootPkg.KioskSession, 'Root export must expose KioskSession');
  assert.equal(typeof rootPkg.installKioskErrorGuards, 'function', 'Root export must expose installKioskErrorGuards');
  assert.equal(typeof memPkg.createMemoryStorageRuntime, 'function', './memory-storage must expose createMemoryStorageRuntime');
  assert.ok(asyncStoragePkg.default || asyncStoragePkg.setItem, './memory-storage/async-storage must export AsyncStorage API');
  assert.ok(mmkvPkg.MMKV, './memory-storage/mmkv must export MMKV v3 constructor');
  assert.equal(typeof mmkvPkg.createMMKV, 'function', './memory-storage/mmkv must export createMMKV v4 factory');
  const withKioskHost = metroPkg.withKioskHost ?? metroPkg.default;
  assert.equal(typeof withKioskHost, 'function', './metro must export withKioskHost');

  // 2. Metro Retrofit Verification on a sample consuming POS app config
  const { config: appMetroConfig, upstreamCalls } = createSampleMetroConfig({ projectRoot: '/pos-kiosk-app' });
  const retrofittedMetro = withKioskHost(appMetroConfig);
  const { context } = createMockMetroContext({ originModulePath: '/pos-kiosk-app/src/CheckoutFlow.tsx' });

  for (const modName of SAMPLE_METRO_MODULES.asyncStorage) {
    const resolved = retrofittedMetro.resolver.resolveRequest(context, modName, 'ios');
    assert.ok(resolved?.filePath, `Metro must resolve ${modName}`);
    assert.match(resolved.filePath, /memory-storage\/async-storage/i, `${modName} must resolve to in-memory AsyncStorage shim`);
    assert.doesNotMatch(resolved.filePath, /@react-native-async-storage/i, `${modName} must NOT resolve to disk @react-native-async-storage`);
  }
  for (const modName of SAMPLE_METRO_MODULES.mmkv) {
    const resolved = retrofittedMetro.resolver.resolveRequest(context, modName, 'ios');
    assert.ok(resolved?.filePath, `Metro must resolve ${modName}`);
    assert.match(resolved.filePath, /memory-storage\/mmkv/i, `${modName} must resolve to in-memory MMKV shim`);
    assert.doesNotMatch(resolved.filePath, /node_modules\/react-native-mmkv/i, `${modName} must NOT resolve to disk react-native-mmkv`);
  }
  for (const forbidden of SAMPLE_METRO_MODULES.forbiddenWebView) {
    assert.throws(
      () => retrofittedMetro.resolver.resolveRequest(context, forbidden, 'ios'),
      /react-native-webview|webview|forbidden|blocked/i,
      `Metro retrofit must reject ${forbidden}`,
    );
  }
  for (const normalMod of SAMPLE_METRO_MODULES.passthrough) {
    const resolved = retrofittedMetro.resolver.resolveRequest(context, normalMod, 'ios');
    assert.equal(resolved.filePath, `/virtual-app/node_modules/${normalMod}/index.js`);
  }
  for (const normalMod of SAMPLE_METRO_MODULES.passthrough) {
    assert.ok(
      upstreamCalls.some((c) => c.moduleName === normalMod),
      `Passthrough module ${normalMod} must delegate to upstream resolver`,
    );
  }
  for (const forbidden of SAMPLE_METRO_MODULES.forbiddenWebView) {
    assert.equal(
      upstreamCalls.some((c) => c.moduleName === forbidden),
      false,
      `Forbidden module ${forbidden} must NEVER reach upstream resolver`,
    );
  }

  // 3. Multi-Customer Checkout Simulation in JS with TurboModules + Memory Storage + Error Guards
  const sessionEvents = [];
  let currentSessionId = 'cust-1';
  const prevProxy = globalThis.__turboModuleProxy;
  const prevErrorUtils = globalThis.ErrorUtils;
  let globalErrHandler = null;

  globalThis.ErrorUtils = {
    getGlobalHandler: () => globalErrHandler ?? (() => {}),
    setGlobalHandler: (h) => {
      globalErrHandler = h;
    },
  };

  globalThis.__turboModuleProxy = (name) => {
    if (name === 'KioskAssociate') {
      return {
        getAssociateProfile: () => ({
          associateId: 'assoc-10042',
          displayName: 'Alex Rivera',
          roles: ['CASHIER', 'POS_OPERATOR'],
          permissions: ['pos.checkout', 'pos.void'],
          storeId: 'STORE-0042',
        }),
        requestAssociateLogout: () => sessionEvents.push('associateLogout'),
      };
    }
    if (name === 'KioskConfig') {
      return {
        getDeviceConfig: () => ({
          storeId: 'STORE-0042',
          kioskId: 'KIOSK-07',
          terminalId: 'TERM-0042-07',
          environment: 'prod',
        }),
      };
    }
    if (name === 'KioskSession') {
      return {
        getConstants: () => ({ sessionId: currentSessionId }),
        getSessionId: () => currentSessionId,
        endSession: (reason) => sessionEvents.push(`endSession:${currentSessionId}:${reason}`),
        setHoldTeardown: (active) => sessionEvents.push(`hold:${currentSessionId}:${active}`),
        notifyActivity: () => sessionEvents.push(`activity:${currentSessionId}`),
      };
    }
    return null;
  };

  let guardHandle1 = null;
  let guardHandle2 = null;
  try {
    // Customer 1 checkout flow
    const host1 = await loadKioskHostExport('.', { fresh: true });
    guardHandle1 = host1.installKioskErrorGuards();
    assert.equal(typeof globalErrHandler, 'function', 'installKioskErrorGuards must register a global ErrorUtils handler');
    assert.equal(host1.KioskSession.sessionId, 'cust-1');
    assert.equal(host1.KioskAssociate.getAssociateProfile().associateId, 'assoc-10042');
    assert.equal(host1.KioskConfig.getDeviceConfig().terminalId, 'TERM-0042-07');

    const rt1 = memPkg.createMemoryStorageRuntime();
    await rt1.AsyncStorage.setItem('cart', JSON.stringify({ items: [{ sku: 'A1', qty: 1 }], email: 'shopper1@example.com' }));
    await rt1.AsyncStorage.mergeItem('cart', JSON.stringify({ coupon: 'SAVE10' }));
    await rt1.AsyncStorage.multiSet([['receiptPref', 'email'], ['zip', '94107']]);

    const cart1 = JSON.parse(await rt1.AsyncStorage.getItem('cart'));
    assert.equal(cart1.coupon, 'SAVE10', 'AsyncStorage mergeItem must deep-merge JSON');
    assert.equal(cart1.email, 'shopper1@example.com');

    // Exercise BOTH MMKV v3 (new MMKV) and v4 (createMMKV) unconditionally
    assert.equal(typeof rt1.MMKV, 'function', 'createMemoryStorageRuntime must expose MMKV v3 constructor');
    assert.equal(typeof rt1.createMMKV, 'function', 'createMemoryStorageRuntime must expose createMMKV v4 factory');

    const mmkvV3 = new rt1.MMKV({ id: 'pos-v3' });
    mmkvV3.set('pinAttempt', 1);
    assert.equal(mmkvV3.getNumber('pinAttempt'), 1);

    const mmkvV4 = rt1.createMMKV({ id: 'pos-v4' });
    mmkvV4.set('loyaltyTier', 'GOLD');
    assert.equal(mmkvV4.getString('loyaltyTier'), 'GOLD');

    host1.KioskSession.setHoldTeardown(true);
    host1.KioskSession.setHoldTeardown(false);
    host1.KioskSession.endSession('COMPLETED');

    assert.deepEqual(sessionEvents, [
      'hold:cust-1:true',
      'hold:cust-1:false',
      'endSession:cust-1:COMPLETED',
    ]);

    // Customer 2 fresh runtime: zero residual keys from Customer 1 across AsyncStorage, MMKV v3, and MMKV v4
    currentSessionId = 'cust-2';
    const host2 = await loadKioskHostExport('.', { fresh: true });
    assert.equal(host2.KioskSession.sessionId, 'cust-2');

    const rt2 = memPkg.createMemoryStorageRuntime();
    assert.equal(typeof rt2.MMKV, 'function', 'Customer 2 runtime must expose MMKV v3 constructor');
    assert.equal(typeof rt2.createMMKV, 'function', 'Customer 2 runtime must expose createMMKV v4 factory');
    assert.deepEqual(await rt2.AsyncStorage.getAllKeys(), [], 'Customer 2 AsyncStorage must have zero keys from Customer 1');
    assert.equal(await rt2.AsyncStorage.getItem('cart'), null);

    const mmkv2V3 = new rt2.MMKV({ id: 'pos-v3' });
    assert.deepEqual(mmkv2V3.getAllKeys(), [], 'Customer 2 MMKV v3 must have zero keys from Customer 1');
    assert.equal(mmkv2V3.getNumber('pinAttempt'), undefined);

    const mmkv2V4 = rt2.createMMKV({ id: 'pos-v4' });
    assert.deepEqual(mmkv2V4.getAllKeys(), [], 'Customer 2 MMKV v4 must have zero keys from Customer 1');
    assert.equal(mmkv2V4.getString('loyaltyTier'), undefined);

    // Invoke registered global ErrorUtils handler on Customer 2 and verify endSession('ERROR') routing
    guardHandle2 = host2.installKioskErrorGuards();
    assert.equal(typeof globalErrHandler, 'function', 'installKioskErrorGuards must keep a valid global ErrorUtils handler registered');
    globalErrHandler(new Error('Simulated fatal checkout error on cust-2'), true);
    assert.ok(
      sessionEvents.includes('endSession:cust-2:ERROR'),
      `Fatal JS error on Customer 2 must route to endSession('ERROR'); got ${JSON.stringify(sessionEvents)}`,
    );
  } finally {
    guardHandle2?.dispose?.();
    guardHandle1?.dispose?.();
    if (prevProxy === undefined) {
      delete globalThis.__turboModuleProxy;
    } else {
      globalThis.__turboModuleProxy = prevProxy;
    }
    if (prevErrorUtils === undefined) {
      delete globalThis.ErrorUtils;
    } else {
      globalThis.ErrorUtils = prevErrorUtils;
    }
  }

  // 4. CI Lockfile Check (Real Child Process) across Clean & All Poisoned Fixtures
  const lockfileScript = resolveRepoPath('scripts/check-kiosk-lockfile.mjs', { mustExist: true });

  await withTempDir(async (tmpDir) => {
    const cleanPod = path.join(tmpDir, 'Podfile.lock');
    const cleanGradle = path.join(tmpDir, 'gradle.lockfile');
    await fs.writeFile(cleanPod, loadFixtureText('lockfiles/clean-Podfile.lock'), 'utf8');
    await fs.writeFile(cleanGradle, loadFixtureText('lockfiles/clean-gradle.lockfile'), 'utf8');

    assertExitZero(
      runCommand(process.execPath, [
        lockfileScript,
        '--podfile-lock',
        cleanPod,
        '--gradle-lockfile',
        cleanGradle,
      ]),
      'Clean Podfile.lock and gradle.lockfile must pass CI lockfile check',
    );

    const allPoisoned = [
      { file: 'lockfiles/poisoned-async-storage-Podfile.lock', flag: '--podfile-lock' },
      { file: 'lockfiles/poisoned-mmkv-Podfile.lock', flag: '--podfile-lock' },
      { file: 'lockfiles/poisoned-sqlite-Podfile.lock', flag: '--podfile-lock' },
      { file: 'lockfiles/poisoned-cookies-Podfile.lock', flag: '--podfile-lock' },
      { file: 'lockfiles/poisoned-webview-Podfile.lock', flag: '--podfile-lock' },
      { file: 'lockfiles/poisoned-gradle.lockfile', flag: '--gradle-lockfile' },
    ];

    for (const { file: relFixture, flag } of allPoisoned) {
      const target = path.join(tmpDir, path.basename(relFixture));
      await fs.writeFile(target, loadFixtureText(relFixture), 'utf8');
      const result = runCommand(process.execPath, [lockfileScript, flag, target]);
      assertExitNonZero(result, `CI lockfile check must fail on ${relFixture}`);
    }
  }, 'kiosk-e2e-scen09-');
});
