import test from 'node:test';
import assert from 'node:assert/strict';

import { loadKioskHostExport } from '../../lib/assertions.mjs';

test(
  'T1_FEAT13_01_RootExportsPRD6TurboModuleSingletons: @internal/kiosk-host exports KioskAssociate, KioskConfig, KioskSession with zero raw-token APIs',
  async () => {
    const mod = await loadKioskHostExport('.', { fresh: true });

    assert.ok(mod.KioskAssociate, 'Expected KioskAssociate singleton export');
    assert.ok(mod.KioskConfig, 'Expected KioskConfig singleton export');
    assert.ok(mod.KioskSession, 'Expected KioskSession singleton export');
    assert.equal(typeof mod.installKioskErrorGuards, 'function');

    assert.equal(typeof mod.KioskAssociate.getAssociateProfile, 'function');
    assert.equal(typeof mod.KioskAssociate.requestAssociateLogout, 'function');
    assert.equal(typeof mod.KioskConfig.getDeviceConfig, 'function');
    assert.equal(typeof mod.KioskSession.endSession, 'function');
    assert.equal(typeof mod.KioskSession.setHoldTeardown, 'function');
    assert.equal(typeof mod.KioskSession.notifyActivity, 'function');
    assert.ok(
      'sessionId' in mod.KioskSession,
      'KioskSession must expose readonly sessionId property/getter'
    );

    const forbiddenTokenApis = [
      'getAccessToken',
      'getRefreshToken',
      'getIdToken',
      'getTokens',
      'accessToken',
      'refreshToken',
      'idToken',
    ];
    for (const [facadeName, facade] of [
      ['KioskAssociate', mod.KioskAssociate],
      ['KioskConfig', mod.KioskConfig],
      ['KioskSession', mod.KioskSession],
    ]) {
      for (const forbidden of forbiddenTokenApis) {
        assert.equal(
          forbidden in facade,
          false,
          `${facadeName} must NOT expose raw OAuth token API "${forbidden}"`
        );
      }
    }
  }
);

test(
  'T1_FEAT13_02_KioskAssociateFacadeReturnsTokenFreeProfileAndLogout: KioskAssociate.getAssociateProfile returns AssociateProfile without tokens and requestAssociateLogout invokes native logout',
  async () => {
    const prevTurboProxy = globalThis.__turboModuleProxy;
    const expectedProfile = {
      associateId: 'assoc-101',
      displayName: 'Jordan Lee',
      roles: ['CASHIER'],
      permissions: ['POS_CHECKOUT'],
      storeId: 'STORE-042',
    };
    let logoutCalls = 0;

    globalThis.__turboModuleProxy = (name) => {
      if (name === 'KioskAssociate') {
        return {
          getAssociateProfile: () => ({ ...expectedProfile }),
          requestAssociateLogout: () => {
            logoutCalls += 1;
          },
        };
      }
      return null;
    };

    try {
      const { KioskAssociate } = await loadKioskHostExport('.', { fresh: true });
      const profile = KioskAssociate.getAssociateProfile();
      assert.deepEqual(profile, expectedProfile);
      assert.equal('accessToken' in profile, false);
      assert.equal('refreshToken' in profile, false);
      assert.equal('idToken' in profile, false);

      KioskAssociate.requestAssociateLogout();
      assert.equal(logoutCalls, 1, 'requestAssociateLogout must invoke native TurboModule once');
    } finally {
      if (prevTurboProxy === undefined) {
        delete globalThis.__turboModuleProxy;
      } else {
        globalThis.__turboModuleProxy = prevTurboProxy;
      }
    }
  }
);

test(
  'T1_FEAT13_03_KioskConfigFacadeReturnsDeviceConfig: KioskConfig.getDeviceConfig synchronously returns storeId, kioskId, terminalId, and environment',
  async () => {
    const prevTurboProxy = globalThis.__turboModuleProxy;
    const expectedConfig = {
      storeId: 'STORE-042',
      kioskId: 'KIOSK-07',
      terminalId: 'TERM-007',
      environment: 'prod',
    };

    globalThis.__turboModuleProxy = (name) => {
      if (name === 'KioskConfig') {
        return {
          getDeviceConfig: () => ({ ...expectedConfig }),
        };
      }
      return null;
    };

    try {
      const { KioskConfig } = await loadKioskHostExport('.', { fresh: true });
      const deviceConfig = KioskConfig.getDeviceConfig();
      assert.deepEqual(deviceConfig, expectedConfig);
      assert.ok(
        ['dev', 'stage', 'prod'].includes(deviceConfig.environment),
        `Unexpected environment value: ${deviceConfig.environment}`
      );
    } finally {
      if (prevTurboProxy === undefined) {
        delete globalThis.__turboModuleProxy;
      } else {
        globalThis.__turboModuleProxy = prevTurboProxy;
      }
    }
  }
);

test(
  'T1_FEAT13_04_KioskSessionFacadeSessionIdAndLifecycleHooks: KioskSession exposes sessionId getter and delegates endSession, setHoldTeardown, and notifyActivity',
  async () => {
    const prevTurboProxy = globalThis.__turboModuleProxy;
    const endReasons = [];
    const holdValues = [];
    let activityCalls = 0;

    globalThis.__turboModuleProxy = (name) => {
      if (name === 'KioskSession') {
        return {
          getConstants: () => ({ sessionId: 'sess-t1-001' }),
          getSessionId: () => 'sess-t1-001',
          endSession: (reason) => {
            endReasons.push(reason);
          },
          setHoldTeardown: (active) => {
            holdValues.push(active);
          },
          notifyActivity: () => {
            activityCalls += 1;
          },
        };
      }
      return null;
    };

    try {
      const { KioskSession } = await loadKioskHostExport('.', { fresh: true });
      assert.equal(KioskSession.sessionId, 'sess-t1-001');

      KioskSession.notifyActivity();
      assert.equal(activityCalls, 1);

      KioskSession.setHoldTeardown(true);
      KioskSession.setHoldTeardown(false);
      assert.deepEqual(holdValues, [true, false]);

      KioskSession.endSession('COMPLETED');
      KioskSession.endSession('CANCELED');
      KioskSession.endSession('ERROR');
      assert.deepEqual(endReasons, ['COMPLETED', 'CANCELED', 'ERROR']);
    } finally {
      if (prevTurboProxy === undefined) {
        delete globalThis.__turboModuleProxy;
      } else {
        globalThis.__turboModuleProxy = prevTurboProxy;
      }
    }
  }
);
