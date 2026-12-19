'use strict';

const { getDefaultConfig } = require('@react-native/metro-config');
const { withKioskHost } = require('@internal/kiosk-host/metro');

/**
 * Example Metro configuration for a POS app adopting `@internal/kiosk-host` (PRD §7 Step 2).
 *
 * `withKioskHost` wraps `resolver.resolveRequest` to:
 * 1. Alias `@react-native-async-storage/async-storage` -> in-memory per-runtime Map shim
 * 2. Alias `react-native-mmkv` -> in-memory per-runtime Map shim (v3 + v4 compatible)
 * 3. Hard-block `react-native-webview` at bundle time
 */
const baseConfig = getDefaultConfig(__dirname);

module.exports = withKioskHost(baseConfig);
