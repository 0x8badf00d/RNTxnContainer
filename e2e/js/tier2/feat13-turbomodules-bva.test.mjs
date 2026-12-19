import test from 'node:test';
import assert from 'node:assert/strict';
import { loadKioskHostExport } from '../../lib/assertions.mjs';

function withTurboProxy(proxyFn, fn) {
  const prevProxy = globalThis.__turboModuleProxy;
  const prevNativeModules = globalThis.nativeModuleProxy;
  try {
    if (proxyFn === undefined) {
      delete globalThis.__turboModuleProxy;
    } else {
      globalThis.__turboModuleProxy = proxyFn;
    }
    delete globalThis.nativeModuleProxy;
    return fn();
  } finally {
    if (prevProxy === undefined) {
      delete globalThis.__turboModuleProxy;
    } else {
      globalThis.__turboModuleProxy = prevProxy;
    }
    if (prevNativeModules === undefined) {
      delete globalThis.nativeModuleProxy;
    } else {
      globalThis.nativeModuleProxy = prevNativeModules;
    }
  }
}

test('T2_FEAT13_01_TurboModulesFailFastWhenNativeBindingMissing: KioskAssociate, KioskConfig, and KioskSession fail fast when native TurboModule bindings are absent', async () => {
  const mod = await loadKioskHostExport('.', { fresh: true });
  const { KioskAssociate, KioskConfig, KioskSession } = mod;

  assert.ok(KioskAssociate, 'KioskAssociate must be exported');
  assert.ok(KioskConfig, 'KioskConfig must be exported');
  assert.ok(KioskSession, 'KioskSession must be exported');

  withTurboProxy(undefined, () => {
    assert.throws(
      () => KioskAssociate.getAssociateProfile(),
      /KioskAssociate|TurboModule|native/i,
      'KioskAssociate.getAssociateProfile must fail fast when native module is absent',
    );
    assert.throws(
      () => KioskAssociate.requestAssociateLogout(),
      /KioskAssociate|TurboModule|native/i,
      'KioskAssociate.requestAssociateLogout must fail fast when native module is absent',
    );
    assert.throws(
      () => KioskConfig.getDeviceConfig(),
      /KioskConfig|TurboModule|native/i,
      'KioskConfig.getDeviceConfig must fail fast when native module is absent',
    );
    assert.throws(
      () => {
        void KioskSession.sessionId;
      },
      /KioskSession|TurboModule|native/i,
      'KioskSession.sessionId must fail fast when native module is absent',
    );
    assert.throws(
      () => KioskSession.endSession('COMPLETED'),
      /KioskSession|TurboModule|native/i,
      'KioskSession.endSession must fail fast when native module is absent',
    );
    assert.throws(
      () => KioskSession.setHoldTeardown(true),
      /KioskSession|TurboModule|native/i,
      'KioskSession.setHoldTeardown must fail fast when native module is absent',
    );
    assert.throws(
      () => KioskSession.notifyActivity(),
      /KioskSession|TurboModule|native/i,
      'KioskSession.notifyActivity must fail fast when native module is absent',
    );
  });
});

test('T2_FEAT13_02_AssociateProfileAndDeviceConfigZeroTokenExposureAndImmutability: KioskAssociate and KioskConfig expose zero raw token methods and enforce token-free facades', async () => {
  const mod = await loadKioskHostExport('.', { fresh: true });
  const { KioskAssociate, KioskConfig } = mod;

  const forbiddenTokenPattern = /token|bearer|secret|jwt|authheader|credential/i;
  for (const key of Object.keys(KioskAssociate)) {
    assert.equal(
      forbiddenTokenPattern.test(key),
      false,
      `KioskAssociate must not expose raw token property/method: ${key}`,
    );
  }
  for (const key of Object.keys(KioskConfig)) {
    assert.equal(
      forbiddenTokenPattern.test(key),
      false,
      `KioskConfig must not expose raw token property/method: ${key}`,
    );
  }

  const fakeProfile = {
    associateId: 'assoc-10042',
    displayName: 'Alex Rivera',
    roles: ['cashier'],
    permissions: ['pos.checkout'],
    storeId: 'store-0421',
  };
  const fakeDevice = {
    storeId: 'store-0421',
    kioskId: 'kiosk-07',
    terminalId: 'term-0421-07',
    environment: 'prod',
  };

  withTurboProxy(
    (name) => {
      if (name === 'KioskAssociate') {
        return {
          getAssociateProfile: () => ({ ...fakeProfile, roles: [...fakeProfile.roles], permissions: [...fakeProfile.permissions] }),
          requestAssociateLogout: () => {},
        };
      }
      if (name === 'KioskConfig') {
        return {
          getDeviceConfig: () => ({ ...fakeDevice }),
        };
      }
      return null;
    },
    () => {
      const profile = KioskAssociate.getAssociateProfile();
      assert.deepEqual(profile, fakeProfile);
      assert.equal(Object.isFrozen(profile), true, 'AssociateProfile returned to JS must be frozen');
      assert.equal(Object.isFrozen(profile.roles), true, 'AssociateProfile.roles must be frozen');
      assert.equal(Object.isFrozen(profile.permissions), true, 'AssociateProfile.permissions must be frozen');
      assert.throws(() => {
        profile.associateId = 'tampered';
      }, TypeError);

      const device = KioskConfig.getDeviceConfig();
      assert.deepEqual(device, fakeDevice);
      assert.equal(Object.isFrozen(device), true, 'KioskDeviceConfig returned to JS must be frozen');
      assert.throws(() => {
        device.storeId = 'tampered';
      }, TypeError);
    },
  );
});

test('T2_FEAT13_03_KioskSessionEndSessionInvalidReasonBoundary: KioskSession.endSession rejects invalid, lowercase, empty, and non-string reasons', async () => {
  const mod = await loadKioskHostExport('.', { fresh: true });
  const { KioskSession } = mod;

  const recordedReasons = [];

  withTurboProxy(
    (name) => {
      if (name === 'KioskSession') {
        return {
          getConstants: () => ({ sessionId: 'sess-reason-bva' }),
          getSessionId: () => 'sess-reason-bva',
          endSession: (reason) => recordedReasons.push(reason),
          setHoldTeardown: () => {},
          notifyActivity: () => {},
        };
      }
      return null;
    },
    () => {
      const invalidReasons = [
        '',
        'completed',
        'canceled',
        'error',
        'CANCELLED',
        'TIMEOUT',
        ' COMPLETED ',
        null,
        undefined,
        123,
        {},
      ];

      for (const bad of invalidReasons) {
        assert.throws(
          () => KioskSession.endSession(bad),
          Error,
          `endSession must reject invalid reason: ${JSON.stringify(bad)}`,
        );
      }
      assert.equal(recordedReasons.length, 0, 'Invalid endSession reasons must never reach native TurboModule');

      // Valid PRD §6 SessionEndReason values succeed
      KioskSession.endSession('COMPLETED');
      KioskSession.endSession('CANCELED');
      KioskSession.endSession('ERROR');
      assert.deepEqual(recordedReasons, ['COMPLETED', 'CANCELED', 'ERROR']);
    },
  );
});

test('T2_FEAT13_04_KioskSessionReadonlySessionIdGetterAndHoldBooleanBoundary: KioskSession.sessionId is a read-only getter and setHoldTeardown rejects non-boolean inputs', async () => {
  const mod = await loadKioskHostExport('.', { fresh: true });
  const { KioskSession } = mod;

  const descriptor = Object.getOwnPropertyDescriptor(KioskSession, 'sessionId');
  assert.ok(descriptor, 'KioskSession must define own property sessionId');
  assert.equal(typeof descriptor.get, 'function', 'KioskSession.sessionId must be a getter');
  assert.equal(descriptor.set, undefined, 'KioskSession.sessionId must be read-only (no setter)');

  const holdCalls = [];
  withTurboProxy(
    (name) => {
      if (name === 'KioskSession') {
        return {
          getConstants: () => ({ sessionId: 'sess-ro-001' }),
          getSessionId: () => 'sess-ro-001',
          endSession: () => {},
          setHoldTeardown: (active) => holdCalls.push(active),
          notifyActivity: () => {},
        };
      }
      return null;
    },
    () => {
      assert.equal(KioskSession.sessionId, 'sess-ro-001');

      // Attempting to overwrite read-only getter throws TypeError in strict mode
      assert.throws(() => {
        KioskSession.sessionId = 'mutated-id';
      }, TypeError);

      // setHoldTeardown rejects non-boolean boundary values
      for (const nonBool of [1, 0, 'true', 'false', null, undefined, {}, []]) {
        assert.throws(
          () => KioskSession.setHoldTeardown(nonBool),
          TypeError,
          `setHoldTeardown must reject non-boolean input: ${JSON.stringify(nonBool)}`,
        );
      }
      assert.equal(holdCalls.length, 0, 'Non-boolean setHoldTeardown inputs must never reach native TurboModule');

      KioskSession.setHoldTeardown(true);
      KioskSession.setHoldTeardown(false);
      assert.deepEqual(holdCalls, [true, false]);
    },
  );
});
