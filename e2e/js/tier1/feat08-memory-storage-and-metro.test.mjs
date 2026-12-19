import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

import {
  loadKioskHostExport,
  withTempDir,
} from '../../lib/assertions.mjs';
import {
  createMockMetroContext,
  createSampleMetroConfig,
  SAMPLE_METRO_MODULES,
} from '../../fixtures/metro/sample-metro-config.mjs';

test(
  'T1_FEAT08_01_AsyncStorageBasicCRUDAndCallbacks: AsyncStorage shim supports setItem/getItem/removeItem/getAllKeys/clear with callbacks and zero disk I/O',
  async () => {
    const mod = await loadKioskHostExport('./memory-storage/async-storage');
    const AsyncStorage = mod.AsyncStorage ?? mod.default;
    assert.ok(
      AsyncStorage && typeof AsyncStorage.setItem === 'function',
      'Expected AsyncStorage shim export with setItem/getItem/removeItem/getAllKeys/clear'
    );

    await withTempDir(async (tempDir) => {
      const prevCwd = process.cwd();
      process.chdir(tempDir);
      try {
        await AsyncStorage.clear();

        let setCbErr = Symbol('unset');
        await AsyncStorage.setItem('cart:item', '{"sku":"123"}', (err) => {
          setCbErr = err ?? null;
        });
        assert.equal(setCbErr, null, 'setItem callback should receive null error');

        let getCbArgs = null;
        const fetched = await AsyncStorage.getItem('cart:item', (err, val) => {
          getCbArgs = [err ?? null, val];
        });
        assert.equal(fetched, '{"sku":"123"}');
        assert.deepEqual(getCbArgs, [null, '{"sku":"123"}']);

        const keys = await AsyncStorage.getAllKeys();
        assert.ok(Array.isArray(keys), 'getAllKeys should return an array');
        assert.ok(keys.includes('cart:item'), 'getAllKeys should include stored key');

        await AsyncStorage.removeItem('cart:item');
        const afterRemove = await AsyncStorage.getItem('cart:item');
        assert.equal(afterRemove, null, 'Removed key must return null');

        const remainingEntries = fs.readdirSync(tempDir);
        assert.deepEqual(
          remainingEntries,
          [],
          'In-memory AsyncStorage shim must perform zero disk I/O'
        );
      } finally {
        process.chdir(prevCwd);
        await AsyncStorage.clear();
      }
    }, 'kiosk-e2e-feat08-01-');
  }
);

test(
  'T1_FEAT08_02_AsyncStorageBatchMergeAndHook: AsyncStorage shim supports multiSet/multiGet/mergeItem/multiMerge/multiRemove and useAsyncStorage',
  async () => {
    const mod = await loadKioskHostExport('./memory-storage/async-storage');
    const AsyncStorage = mod.AsyncStorage ?? mod.default;
    const useAsyncStorage = mod.useAsyncStorage;
    assert.ok(AsyncStorage, 'Expected AsyncStorage export');
    assert.equal(typeof useAsyncStorage, 'function', 'Expected useAsyncStorage hook export');

    await AsyncStorage.clear();
    try {
      await AsyncStorage.multiSet([
        ['k1', '{"a":1,"nested":{"x":1}}'],
        ['k2', 'v2'],
      ]);

      const multi = await AsyncStorage.multiGet(['k1', 'k2', 'missing']);
      assert.deepEqual(multi, [
        ['k1', '{"a":1,"nested":{"x":1}}'],
        ['k2', 'v2'],
        ['missing', null],
      ]);

      await AsyncStorage.mergeItem('k1', '{"b":2,"nested":{"y":2}}');
      const merged = JSON.parse(await AsyncStorage.getItem('k1'));
      assert.deepEqual(merged, { a: 1, b: 2, nested: { x: 1, y: 2 } });

      await AsyncStorage.multiMerge([
        ['k1', '{"nested":{"z":3}}'],
      ]);
      const multiMerged = JSON.parse(await AsyncStorage.getItem('k1'));
      assert.deepEqual(multiMerged, { a: 1, b: 2, nested: { x: 1, y: 2, z: 3 } });

      await AsyncStorage.multiRemove(['k2']);
      assert.equal(await AsyncStorage.getItem('k2'), null);

      const hook = useAsyncStorage('hookKey');
      assert.equal(typeof hook.getItem, 'function');
      assert.equal(typeof hook.setItem, 'function');
      assert.equal(typeof hook.mergeItem, 'function');
      assert.equal(typeof hook.removeItem, 'function');

      await hook.setItem('{"step":1}');
      assert.equal(await AsyncStorage.getItem('hookKey'), '{"step":1}');
      await hook.mergeItem('{"step":2,"done":true}');
      assert.deepEqual(JSON.parse(await hook.getItem()), { step: 2, done: true });
      await hook.removeItem();
      assert.equal(await hook.getItem(), null);
    } finally {
      await AsyncStorage.clear();
    }
  }
);

test(
  'T1_FEAT08_03_MMKVv3AndV4TypedPrimitivesAndBuffers: MMKV shim supports v3 constructor, v4 createMMKV, typed values, Uint8Array buffers, and value listeners',
  async () => {
    const mod = await loadKioskHostExport('./memory-storage/mmkv');
    const MMKV = mod.MMKV;
    const createMMKV = mod.createMMKV;

    assert.equal(typeof MMKV, 'function', 'Expected MMKV v3 constructor export');
    assert.equal(typeof createMMKV, 'function', 'Expected createMMKV v4 factory export');

    const v3 = new MMKV({ id: 'pos-v3' });
    const v4 = createMMKV({ id: 'pos-v4' });

    for (const store of [v3, v4]) {
      store.clearAll();
      const changedKeys = [];
      const listener = store.addOnValueChangedListener((key) => {
        changedKeys.push(key);
      });
      assert.ok(listener && typeof listener.remove === 'function', 'Expected removable value listener');

      store.set('customerName', 'Guest');
      store.set('subtotalCents', 4299);
      store.set('taxExempt', true);
      const rawBytes = new Uint8Array([1, 2, 3, 255]);
      store.set('receiptBuf', rawBytes);

      assert.equal(store.getString('customerName'), 'Guest');
      assert.equal(store.getNumber('subtotalCents'), 4299);
      assert.equal(store.getBoolean('taxExempt'), true);
      const readBuf = store.getBuffer('receiptBuf');
      assert.ok(
        readBuf instanceof Uint8Array || readBuf instanceof ArrayBuffer,
        'getBuffer must return Uint8Array (v3) or ArrayBuffer (v4)'
      );
      const bytes = readBuf instanceof Uint8Array ? readBuf : new Uint8Array(readBuf);
      assert.deepEqual(Array.from(bytes), [1, 2, 3, 255]);

      assert.equal(store.contains('customerName'), true);
      const allKeys = store.getAllKeys();
      assert.ok(allKeys.includes('customerName'));
      assert.ok(allKeys.includes('subtotalCents'));
      assert.ok(changedKeys.includes('customerName'));

      listener.remove();
      const countAfterRemove = changedKeys.length;
      store.set('afterRemove', 'silent');
      assert.equal(changedKeys.length, countAfterRemove, 'Removed listener must not fire');

      if (typeof store.remove === 'function') {
        store.remove('afterRemove');
      } else {
        store.delete('afterRemove');
      }
      assert.equal(store.contains('afterRemove'), false);

      store.clearAll();
      assert.deepEqual(store.getAllKeys(), []);
    }
  }
);

test(
  'T1_FEAT08_04_MemoryStorageRuntimeIsolation: createMemoryStorageRuntime isolates AsyncStorage and MMKV state across consecutive customer runtimes',
  async () => {
    const mod = await loadKioskHostExport('./memory-storage');
    const createMemoryStorageRuntime = mod.createMemoryStorageRuntime;
    assert.equal(
      typeof createMemoryStorageRuntime,
      'function',
      'Expected createMemoryStorageRuntime export from ./memory-storage'
    );

    const runtimeA = createMemoryStorageRuntime();
    const runtimeB = createMemoryStorageRuntime();

    await runtimeA.AsyncStorage.setItem('customer:email', 'alice@example.com');
    const mmkvA = typeof runtimeA.createMMKV === 'function'
      ? runtimeA.createMMKV({ id: 'checkout' })
      : new runtimeA.MMKV({ id: 'checkout' });
    mmkvA.set('cartTotal', 9950);

    assert.equal(await runtimeA.AsyncStorage.getItem('customer:email'), 'alice@example.com');
    assert.equal(mmkvA.getNumber('cartTotal'), 9950);

    assert.equal(
      await runtimeB.AsyncStorage.getItem('customer:email'),
      null,
      'Runtime B AsyncStorage must not see Runtime A customer data'
    );
    assert.deepEqual(await runtimeB.AsyncStorage.getAllKeys(), []);

    const mmkvB = typeof runtimeB.createMMKV === 'function'
      ? runtimeB.createMMKV({ id: 'checkout' })
      : new runtimeB.MMKV({ id: 'checkout' });
    assert.equal(
      mmkvB.getNumber('cartTotal'),
      undefined,
      'Runtime B MMKV must not see Runtime A customer data'
    );
    assert.deepEqual(mmkvB.getAllKeys(), []);
  }
);

test(
  'T1_FEAT08_05_MetroGuardrailAliasesStorageAndPassthrough: withKioskHost redirects AsyncStorage and MMKV to in-memory shims while delegating normal modules',
  async () => {
    const mod = await loadKioskHostExport('./metro');
    const withKioskHost = mod.withKioskHost ?? mod.default;
    assert.equal(typeof withKioskHost, 'function', 'Expected withKioskHost export from ./metro');

    const { config, upstreamCalls, resetUpstreamCalls } = createSampleMetroConfig();
    const wrapped = withKioskHost(config);
    assert.equal(
      typeof wrapped?.resolver?.resolveRequest,
      'function',
      'withKioskHost must install resolver.resolveRequest'
    );

    const { context } = createMockMetroContext();

    for (const moduleName of SAMPLE_METRO_MODULES.asyncStorage) {
      resetUpstreamCalls();
      const resolved = wrapped.resolver.resolveRequest(context, moduleName, 'ios');
      assert.equal(resolved?.type, 'sourceFile', `Expected sourceFile resolution for ${moduleName}`);
      assert.equal(typeof resolved?.filePath, 'string');
      assert.match(
        resolved.filePath,
        /(?:memory-storage\/async-storage|asyncStorageShim)/i,
        `Expected ${moduleName} to resolve to @internal/kiosk-host memory-storage async-storage shim, got: ${resolved.filePath}`
      );
      assert.ok(
        !resolved.filePath.includes('@react-native-async-storage/async-storage'),
        `Module ${moduleName} must not resolve to native @react-native-async-storage/async-storage`
      );
    }

    for (const moduleName of SAMPLE_METRO_MODULES.mmkv) {
      resetUpstreamCalls();
      const resolved = wrapped.resolver.resolveRequest(context, moduleName, 'ios');
      assert.equal(resolved?.type, 'sourceFile', `Expected sourceFile resolution for ${moduleName}`);
      assert.equal(typeof resolved?.filePath, 'string');
      assert.match(
        resolved.filePath,
        /(?:memory-storage\/mmkv|mmkvShim)/i,
        `Expected ${moduleName} to resolve to @internal/kiosk-host memory-storage mmkv shim, got: ${resolved.filePath}`
      );
      assert.ok(
        !resolved.filePath.includes('react-native-mmkv'),
        `Module ${moduleName} must not resolve to native react-native-mmkv`
      );
    }

    for (const moduleName of SAMPLE_METRO_MODULES.passthrough) {
      resetUpstreamCalls();
      const resolved = wrapped.resolver.resolveRequest(context, moduleName, 'ios');
      assert.equal(upstreamCalls.length, 1, `Expected upstream delegation for ${moduleName}`);
      assert.equal(upstreamCalls[0].moduleName, moduleName);
      assert.equal(upstreamCalls[0].platform, 'ios');
      assert.equal(resolved?.type, 'sourceFile');
    }
  }
);

test(
  'T1_FEAT08_06_MetroGuardrailBlocksWebView: withKioskHost throws a build error when react-native-webview is imported',
  async () => {
    const mod = await loadKioskHostExport('./metro');
    const withKioskHost = mod.withKioskHost ?? mod.default;
    assert.equal(typeof withKioskHost, 'function', 'Expected withKioskHost export from ./metro');

    const { config, upstreamCalls, resetUpstreamCalls } = createSampleMetroConfig();
    const wrapped = withKioskHost(config);
    const { context } = createMockMetroContext();

    for (const forbiddenModule of SAMPLE_METRO_MODULES.forbiddenWebView) {
      resetUpstreamCalls();
      assert.throws(
        () => wrapped.resolver.resolveRequest(context, forbiddenModule, 'ios'),
        (err) => {
          assert.ok(err instanceof Error, 'Build block must throw an Error instance');
          assert.match(
            err.message,
            /react-native-webview/i,
            `Error message should identify react-native-webview: ${err.message}`
          );
          return true;
        },
        `withKioskHost must throw a build error for ${forbiddenModule}`
      );
      assert.equal(
        upstreamCalls.length,
        0,
        `Upstream resolver must never be called for forbidden module ${forbiddenModule}`
      );
    }
  }
);
