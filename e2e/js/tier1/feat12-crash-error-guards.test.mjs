import test from 'node:test';
import assert from 'node:assert/strict';

import { loadKioskHostExport } from '../../lib/assertions.mjs';

test(
  'T1_FEAT12_04_InstallKioskErrorGuardsInterceptsFatalJS: installKioskErrorGuards wraps global ErrorUtils handler and reports fatal errors into session teardown',
  async () => {
    const prevErrorUtils = globalThis.ErrorUtils;
    const prevTurboProxy = globalThis.__turboModuleProxy;

    const endSessionCalls = [];
    const previousHandlerCalls = [];
    let installedHandler = null;
    const originalHandler = (error, isFatal) => {
      previousHandlerCalls.push({ error, isFatal });
    };

    globalThis.ErrorUtils = {
      getGlobalHandler: () => installedHandler ?? originalHandler,
      setGlobalHandler: (fn) => {
        installedHandler = fn;
      },
    };
    globalThis.__turboModuleProxy = (name) => {
      if (name === 'KioskSession') {
        return {
          getConstants: () => ({ sessionId: 'sess-crash-01' }),
          getSessionId: () => 'sess-crash-01',
          endSession: (reason) => {
            endSessionCalls.push(reason);
          },
          setHoldTeardown: () => {},
          notifyActivity: () => {},
        };
      }
      return null;
    };

    try {
      const mod = await loadKioskHostExport('.', { fresh: true });
      assert.equal(
        typeof mod.installKioskErrorGuards,
        'function',
        'Expected installKioskErrorGuards export from @internal/kiosk-host'
      );

      const cleanup = mod.installKioskErrorGuards();
      assert.equal(
        typeof installedHandler,
        'function',
        'installKioskErrorGuards must register a global ErrorUtils handler'
      );
      assert.notEqual(
        installedHandler,
        originalHandler,
        'installKioskErrorGuards must wrap the previous global handler'
      );

      const fatalErr = new Error('Simulated fatal checkout crash');
      assert.doesNotThrow(() => {
        installedHandler(fatalErr, true);
      }, 'Fatal error wrapper must not throw uncaught exceptions');

      assert.ok(
        endSessionCalls.includes('ERROR'),
        'Fatal JS error guard must trigger KioskSession.endSession("ERROR")'
      );

      if (typeof cleanup === 'function') {
        cleanup();
      } else if (typeof cleanup?.dispose === 'function') {
        cleanup.dispose();
      } else if (typeof cleanup?.uninstall === 'function') {
        cleanup.uninstall();
      }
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
  }
);
