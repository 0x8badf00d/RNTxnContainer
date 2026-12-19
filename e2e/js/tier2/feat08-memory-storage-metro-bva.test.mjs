import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
  loadKioskHostExport,
  withTempDir,
} from '../../lib/assertions.mjs';
import {
  createMockMetroContext,
  createSampleMetroConfig,
  SAMPLE_METRO_MODULES,
} from '../../fixtures/metro/sample-metro-config.mjs';

function resolveAsyncStorage(mod) {
  return mod.default ?? mod.AsyncStorage ?? mod;
}

function resolveMMKVExports(mod) {
  const MMKVClass = mod.MMKV ?? mod.default?.MMKV ?? mod.default;
  const createMMKV = mod.createMMKV ?? mod.default?.createMMKV;
  return { MMKVClass, createMMKV };
}

test('T2_FEAT08_01_AsyncStorageEmptyKeyOversizedValueAndInvalidJsonMerge: AsyncStorage handles empty key, 1 MiB value, missing key, and malformed JSON merge safely', async () => {
  const mod = await loadKioskHostExport('./memory-storage/async-storage', { fresh: true });
  const AsyncStorage = resolveAsyncStorage(mod);

  assert.equal(typeof AsyncStorage.setItem, 'function', 'AsyncStorage.setItem must be a function');
  assert.equal(typeof AsyncStorage.getItem, 'function', 'AsyncStorage.getItem must be a function');
  assert.equal(typeof AsyncStorage.mergeItem, 'function', 'AsyncStorage.mergeItem must be a function');
  assert.equal(typeof AsyncStorage.clear, 'function', 'AsyncStorage.clear must be a function');

  await AsyncStorage.clear();

  // Missing key returns null
  assert.equal(await AsyncStorage.getItem('nonexistent-key'), null);

  // Empty-string key and empty-string value boundary
  await AsyncStorage.setItem('', '');
  assert.equal(await AsyncStorage.getItem(''), '');

  // 1 MiB (1_048_576 bytes) value boundary
  const oneMiB = 'X'.repeat(1_048_576);
  await AsyncStorage.setItem('oversized-1mib', oneMiB);
  const retrievedLarge = await AsyncStorage.getItem('oversized-1mib');
  assert.equal(retrievedLarge.length, 1_048_576);
  assert.equal(retrievedLarge, oneMiB);

  // Valid deep mergeItem on nested object
  await AsyncStorage.setItem('cart', JSON.stringify({ item: { sku: 'A1', qty: 1 }, note: 'keep' }));
  await AsyncStorage.mergeItem('cart', JSON.stringify({ item: { qty: 2, promo: true } }));
  const merged = JSON.parse(await AsyncStorage.getItem('cart'));
  assert.deepEqual(merged, { item: { sku: 'A1', qty: 2, promo: true }, note: 'keep' });

  // Malformed JSON mergeItem must reject cleanly without corrupting existing value
  await assert.rejects(
    async () => {
      await AsyncStorage.mergeItem('cart', '{not-valid-json');
    },
    (err) => err instanceof Error,
    'mergeItem with malformed JSON must reject with an Error',
  );
  const afterBadMerge = JSON.parse(await AsyncStorage.getItem('cart'));
  assert.deepEqual(afterBadMerge, { item: { sku: 'A1', qty: 2, promo: true }, note: 'keep' });

  await AsyncStorage.clear();
  assert.deepEqual(await AsyncStorage.getAllKeys(), []);
});

test('T2_FEAT08_02_AsyncStorageMultiOpsEmptyArraysDuplicateKeysAndZeroDiskIO: AsyncStorage multi ops handle empty arrays, duplicate keys, callbacks, and zero disk writes', async () => {
  const mod = await loadKioskHostExport('./memory-storage/async-storage', { fresh: true });
  const AsyncStorage = resolveAsyncStorage(mod);

  await withTempDir(async (tempDir) => {
    const originalCwd = process.cwd();
    const beforeEntries = fs.readdirSync(tempDir);

    const origWriteFileSync = fs.writeFileSync;
    const origWriteFile = fs.writeFile;
    const origAppendFileSync = fs.appendFileSync;
    const origOpenSync = fs.openSync;
    const origPromisesWriteFile = fs.promises.writeFile;

    const failOnDiskIO = (methodName) => (...args) => {
      throw new Error(
        `In-memory AsyncStorage must perform zero disk I/O, but called fs.${methodName}(${String(args[0])})`,
      );
    };

    try {
      process.chdir(tempDir);
      fs.writeFileSync = failOnDiskIO('writeFileSync');
      fs.writeFile = failOnDiskIO('writeFile');
      fs.appendFileSync = failOnDiskIO('appendFileSync');
      fs.openSync = failOnDiskIO('openSync');
      fs.promises.writeFile = async (...args) => failOnDiskIO('promises.writeFile')(...args);

      await AsyncStorage.clear();

      // Empty arrays for multiSet / multiGet / multiRemove / multiMerge
      await AsyncStorage.multiSet([]);
      assert.deepEqual(await AsyncStorage.multiGet([]), []);
      await AsyncStorage.multiRemove([]);
      await AsyncStorage.multiMerge([]);

      // Duplicate keys in multiSet: last-write-wins deterministically
      await AsyncStorage.multiSet([
        ['dup', 'first'],
        ['other', 'val'],
        ['dup', 'second'],
      ]);
      assert.equal(await AsyncStorage.getItem('dup'), 'second');

      // multiGet with missing + present + duplicate keys preserves requested order
      const multiResult = await AsyncStorage.multiGet(['dup', 'missing', 'other', 'dup']);
      assert.deepEqual(multiResult, [
        ['dup', 'second'],
        ['missing', null],
        ['other', 'val'],
        ['dup', 'second'],
      ]);

      // Callback API compatibility on getItem / setItem / multiGet
      const callbackVal = await new Promise((resolve, reject) => {
        AsyncStorage.getItem('other', (err, value) => {
          if (err) reject(err);
          else resolve(value);
        });
      });
      assert.equal(callbackVal, 'val');

      await AsyncStorage.clear();
    } finally {
      fs.writeFileSync = origWriteFileSync;
      fs.writeFile = origWriteFile;
      fs.appendFileSync = origAppendFileSync;
      fs.openSync = origOpenSync;
      fs.promises.writeFile = origPromisesWriteFile;
      process.chdir(originalCwd);
    }

    // Verify zero disk files were written into tempDir (cwd during operations)
    const afterEntries = fs.readdirSync(tempDir);
    assert.deepEqual(afterEntries, beforeEntries, 'In-memory AsyncStorage must perform zero disk I/O');
  });
});

test('T2_FEAT08_03_MMKVBoundaryValuesEmptyStringZeroFalseBuffersAndMissingKeys: MMKV v3 and v4 handle empty strings, zero, false, Uint8Array boundaries, and idempotent listener removal', async () => {
  const mod = await loadKioskHostExport('./memory-storage/mmkv', { fresh: true });
  const { MMKVClass, createMMKV } = resolveMMKVExports(mod);

  assert.equal(typeof MMKVClass, 'function', 'MMKV constructor must be exported');
  const instances = [new MMKVClass({ id: 't2-v3-boundary' })];
  if (typeof createMMKV === 'function') {
    instances.push(createMMKV({ id: 't2-v4-boundary' }));
  }

  for (const store of instances) {
    store.clearAll();

    // Missing keys return undefined and contains() is false
    assert.equal(store.contains('absent'), false);
    assert.equal(store.getString('absent'), undefined);
    assert.equal(store.getNumber('absent'), undefined);
    assert.equal(store.getBoolean('absent'), undefined);
    assert.equal(store.getBuffer('absent'), undefined);

    // Boundary falsy/empty values must be preserved distinctly, not coerced to undefined
    store.set('emptyStr', '');
    store.set('zeroNum', 0);
    store.set('negZero', -0);
    store.set('falseBool', false);
    store.set('emptyBuf', new Uint8Array(0));
    store.set('binBuf', new Uint8Array([0, 1, 127, 128, 255]));

    assert.equal(store.contains('emptyStr'), true);
    assert.equal(store.getString('emptyStr'), '');
    assert.equal(store.getNumber('zeroNum'), 0);
    assert.equal(store.getNumber('negZero'), -0);
    assert.equal(store.getBoolean('falseBool'), false);

    const rawEmptyBuf = store.getBuffer('emptyBuf');
    assert.ok(
      rawEmptyBuf instanceof Uint8Array || rawEmptyBuf instanceof ArrayBuffer,
      'Empty buffer must be returned as Uint8Array (v3) or ArrayBuffer (v4)',
    );
    const emptyBuf = rawEmptyBuf instanceof ArrayBuffer ? new Uint8Array(rawEmptyBuf) : rawEmptyBuf;
    assert.equal(emptyBuf.byteLength, 0);

    const rawBinBuf = store.getBuffer('binBuf');
    assert.ok(
      rawBinBuf instanceof Uint8Array || rawBinBuf instanceof ArrayBuffer,
      'Binary buffer must be returned as Uint8Array (v3) or ArrayBuffer (v4)',
    );
    const binBuf = rawBinBuf instanceof ArrayBuffer ? new Uint8Array(rawBinBuf) : rawBinBuf;
    assert.deepEqual(Array.from(binBuf), [0, 1, 127, 128, 255]);

    // Listener registration and idempotent removal
    const observedKeys = [];
    const listener = store.addOnValueChangedListener((key) => {
      observedKeys.push(key);
    });
    store.set('watched', 'v1');
    assert.deepEqual(observedKeys, ['watched']);

    // Removing twice must be a safe no-op and prevent further callbacks
    listener.remove();
    assert.doesNotThrow(() => listener.remove());
    store.set('watched', 'v2');
    assert.deepEqual(observedKeys, ['watched']);

    // Delete/remove key
    if (typeof store.remove === 'function') {
      store.remove('emptyStr');
    } else {
      store.delete('emptyStr');
    }
    assert.equal(store.contains('emptyStr'), false);
    store.clearAll();
    assert.deepEqual(store.getAllKeys(), []);
  }
});

test('T2_FEAT08_04_MemoryStorageRuntimeIsolationAndClearBoundaries: Isolated memory storage runtimes and MMKV namespaces do not leak across resets or clears', async () => {
  const combined = await loadKioskHostExport('./memory-storage', { fresh: true });
  assert.equal(
    typeof combined.createMemoryStorageRuntime,
    'function',
    './memory-storage must export createMemoryStorageRuntime()',
  );

  const runtimeA = combined.createMemoryStorageRuntime();
  const runtimeB = combined.createMemoryStorageRuntime();

  await runtimeA.AsyncStorage.setItem('customer.email', 'alice@example.test');
  assert.equal(await runtimeB.AsyncStorage.getItem('customer.email'), null);

  const mmkvA1 = new runtimeA.MMKV({ id: 'checkout-ns' });
  const mmkvA2 = new runtimeA.MMKV({ id: 'other-ns' });
  const mmkvB1 = new runtimeB.MMKV({ id: 'checkout-ns' });

  mmkvA1.set('cartTotal', 42.5);
  mmkvA2.set('promoCode', 'SAVE10');

  // Same namespace ID across distinct runtimes must be completely isolated
  assert.equal(mmkvB1.getNumber('cartTotal'), undefined);
  assert.equal(mmkvB1.contains('cartTotal'), false);

  // Different namespace IDs within the same runtime must be isolated
  assert.equal(mmkvA1.getString('promoCode'), undefined);
  assert.equal(mmkvA2.getNumber('cartTotal'), undefined);

  // Clearing one namespace must not affect another namespace
  mmkvA1.clearAll();
  assert.equal(mmkvA1.contains('cartTotal'), false);
  assert.equal(mmkvA2.getString('promoCode'), 'SAVE10');

  // Clearing AsyncStorage in runtimeA must not affect runtimeB
  await runtimeB.AsyncStorage.setItem('customer.email', 'bob@example.test');
  await runtimeA.AsyncStorage.clear();
  assert.equal(await runtimeA.AsyncStorage.getItem('customer.email'), null);
  assert.equal(await runtimeB.AsyncStorage.getItem('customer.email'), 'bob@example.test');
});

test('T2_FEAT08_05_MetroGuardrailBlocksWebViewAndDeepSubpathsAcrossPlatforms: withKioskHost blocks react-native-webview and deep subpaths on ios and android while aliasing deep storage subpaths', async () => {
  const metroMod = await loadKioskHostExport('./metro', { fresh: true });
  const withKioskHost = metroMod.withKioskHost ?? metroMod.default?.withKioskHost ?? metroMod.default;
  assert.equal(typeof withKioskHost, 'function', './metro must export withKioskHost');

  const { config, upstreamCalls } = createSampleMetroConfig();
  const wrapped = withKioskHost(config);
  const resolveRequest = wrapped.resolver?.resolveRequest;
  assert.equal(typeof resolveRequest, 'function', 'withKioskHost must configure resolver.resolveRequest');

  const { context } = createMockMetroContext();

  // Block react-native-webview root and deep subpaths on both ios and android
  const blockedTargets = [
    ...SAMPLE_METRO_MODULES.forbiddenWebView,
    'react-native-webview/src/WebView.ios',
    'react-native-webview/lib/WebViewTypes',
  ];
  for (const platform of ['ios', 'android']) {
    for (const modName of blockedTargets) {
      assert.throws(
        () => resolveRequest(context, modName, platform),
        /webview/i,
        `withKioskHost must block "${modName}" on platform "${platform}"`,
      );
    }
  }
  assert.equal(upstreamCalls.length, 0, 'Blocked WebView imports must never reach upstream resolver');

  // Alias both root and deep subpaths for AsyncStorage and MMKV
  for (const asyncMod of SAMPLE_METRO_MODULES.asyncStorage) {
    const res = resolveRequest(context, asyncMod, 'ios');
    assert.ok(res && typeof res === 'object', `Expected resolution object for ${asyncMod}`);
    const targetPath = String(res.filePath ?? '');
    assert.ok(
      targetPath.toLowerCase().includes('async') || targetPath.toLowerCase().includes('memory'),
      `Expected ${asyncMod} to alias to in-memory async-storage shim, got ${targetPath}`,
    );
  }

  for (const mmkvMod of SAMPLE_METRO_MODULES.mmkv) {
    const res = resolveRequest(context, mmkvMod, 'ios');
    assert.ok(res && typeof res === 'object', `Expected resolution object for ${mmkvMod}`);
    const targetPath = String(res.filePath ?? '');
    assert.ok(
      targetPath.toLowerCase().includes('mmkv') || targetPath.toLowerCase().includes('memory'),
      `Expected ${mmkvMod} to alias to in-memory mmkv shim, got ${targetPath}`,
    );
  }
});

test('T2_FEAT08_06_MetroGuardrailPreservesCustomAndFallbackResolversUnderEdgeConfigs: withKioskHost preserves custom resolvers, extensions, and context fallback on minimal configs', async () => {
  const metroMod = await loadKioskHostExport('./metro', { fresh: true });
  const withKioskHost = metroMod.withKioskHost ?? metroMod.default?.withKioskHost ?? metroMod.default;
  assert.equal(typeof withKioskHost, 'function');

  // 1. Minimal config with no resolver property falls back to context.resolveRequest
  const minimalWrapped = withKioskHost({});
  assert.equal(typeof minimalWrapped.resolver?.resolveRequest, 'function');
  const { context, contextCalls } = createMockMetroContext();
  const fallbackRes = minimalWrapped.resolver.resolveRequest(context, 'zustand', 'ios');
  assert.equal(fallbackRes.type, 'sourceFile');
  assert.equal(contextCalls.length, 1);
  assert.equal(contextCalls[0].moduleName, 'zustand');

  // 2. Preserves custom sourceExts/assetExts and chains custom upstream resolver
  const { config, upstreamCalls } = createSampleMetroConfig({
    resolverOpts: {
      overrides: {
        '@internal/pos-cart': { type: 'sourceFile', filePath: '/custom/pos-cart.ts' },
      },
    },
  });
  const originalSourceExts = [...config.resolver.sourceExts];
  const originalAssetExts = [...config.resolver.assetExts];

  const wrapped = withKioskHost(config);
  assert.deepEqual(wrapped.resolver.sourceExts, originalSourceExts);
  assert.deepEqual(wrapped.resolver.assetExts, originalAssetExts);

  const customRes = wrapped.resolver.resolveRequest(context, '@internal/pos-cart', 'ios');
  assert.equal(customRes.filePath, '/custom/pos-cart.ts');
  assert.equal(upstreamCalls.length, 1);

  // Prefix lookalike package names must NOT be falsely blocked or aliased
  const lookalikeRes = wrapped.resolver.resolveRequest(context, 'react-native-webview-mock-helper', 'ios');
  assert.equal(
    lookalikeRes.filePath,
    path.posix.join('/virtual-app/node_modules', 'react-native-webview-mock-helper', 'index.js'),
  );
});
