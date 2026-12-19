import test from 'node:test';
import assert from 'node:assert/strict';
import { loadKioskHostExport } from '../../lib/assertions.mjs';

test('T2_FEAT12_04_ErrorGuardsIdempotencyNonErrorPayloadsAndPriorHandlerEdgeCases: installKioskErrorGuards is idempotent and handles non-Error payloads and throwing prior handlers', async () => {
  const mod = await loadKioskHostExport('.', { fresh: true });
  const installKioskErrorGuards = mod.installKioskErrorGuards;
  assert.equal(
    typeof installKioskErrorGuards,
    'function',
    '@internal/kiosk-host root export must expose installKioskErrorGuards',
  );

  const prevErrorUtils = globalThis.ErrorUtils;
  const prevTurboProxy = globalThis.__turboModuleProxy;

  const endSessionCalls = [];
  let activeHandler = null;
  let setHandlerCount = 0;

  const throwingPriorHandler = () => {
    throw new Error('prior handler exploded');
  };
  activeHandler = throwingPriorHandler;

  try {
    globalThis.__turboModuleProxy = (name) => {
      if (name === 'KioskSession') {
        return {
          getConstants: () => ({ sessionId: 'sess-guard-bva-1' }),
          getSessionId: () => 'sess-guard-bva-1',
          endSession: (reason) => endSessionCalls.push(reason),
          setHoldTeardown: () => {},
          notifyActivity: () => {},
        };
      }
      return null;
    };

    globalThis.ErrorUtils = {
      getGlobalHandler: () => activeHandler,
      setGlobalHandler: (fn) => {
        setHandlerCount += 1;
        activeHandler = fn;
      },
    };

    // First install wires global handler
    installKioskErrorGuards();
    assert.equal(setHandlerCount, 1, 'First installKioskErrorGuards call must register global handler');
    const installedHandler = activeHandler;
    assert.notEqual(installedHandler, throwingPriorHandler);

    // Second install must be idempotent (must not double-wrap or re-register)
    installKioskErrorGuards();
    assert.equal(activeHandler, installedHandler, 'Repeated installKioskErrorGuards must be idempotent');

    // Non-Error fatal payloads (string, null, plain object) must still trigger endSession('ERROR')
    // and must not crash even when the prior handler throws.
    for (const payload of ['raw-string-crash', null, { code: 'E_NATIVE' }]) {
      assert.doesNotThrow(() => {
        installedHandler(payload, true);
      }, 'Fatal error guard must swallow throwing prior handler without crashing');
    }

    assert.ok(
      endSessionCalls.length >= 3,
      `Expected endSession('ERROR') to be called for each fatal non-Error payload, got ${endSessionCalls.length}`,
    );
    for (const reason of endSessionCalls) {
      assert.equal(reason, 'ERROR', 'Fatal crash guard must end customer session with reason ERROR');
    }

    // Non-fatal error (isFatal === false) must NOT trigger endSession
    const countBeforeNonFatal = endSessionCalls.length;
    assert.doesNotThrow(() => {
      installedHandler(new Error('non-fatal warning'), false);
    });
    assert.equal(
      endSessionCalls.length,
      countBeforeNonFatal,
      'Non-fatal errors must not terminate the active customer session',
    );
  } finally {
    if (prevErrorUtils === undefined) {
      delete globalThis.ErrorUtils;
    } else {
      globalThis.ErrorUtils = prevErrorUtils;
    }
    if (prevTurboProxy === undefined) {
      delete globalThis.__turboModuleProxy;
    } else {
      globalThis.__turboModuleProxy = prevTurboProxy;
    }
  }
});
