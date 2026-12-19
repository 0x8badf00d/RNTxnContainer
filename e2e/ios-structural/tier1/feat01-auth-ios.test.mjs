import test from 'node:test';
import assert from 'node:assert/strict';

import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

function loadStrippedSwiftSources(relDir) {
  const files = listFilesRecursive(relDir, ['.swift']).filter(
    (f) => !f.endsWith('Anchor.swift')
  );
  assert.ok(
    files.length > 0,
    `Expected at least one non-anchor Swift implementation file under ${relDir}`
  );
  const combined = files
    .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
    .join('\n');
  return { files, combined };
}

test(
  'T1_FEAT01_05_DisposableWKWebViewNonPersistentAuth: Sources/KioskIOS implements in-process WKWebView with WKWebsiteDataStore.nonPersistent() and strict navigation allowlist',
  () => {
    const { files, combined } = loadStrippedSwiftSources('Sources/KioskIOS');

    assert.match(
      combined,
      /\bimport\s+WebKit\b/,
      `Sources/KioskIOS (${files.join(', ')}) must import WebKit for in-process OAuth WKWebView`
    );
    assert.match(
      combined,
      /\bWKWebView\b/,
      'Sources/KioskIOS must instantiate in-process WKWebView'
    );
    assert.match(
      combined,
      /WKWebsiteDataStore\.nonPersistent\s*\(\s*\)/,
      'WKWebView must use WKWebsiteDataStore.nonPersistent() for zero-cookie ephemeral auth'
    );
    assert.match(
      combined,
      /\bWKNavigationDelegate\b/,
      'Auth WebView must implement WKNavigationDelegate for strict host/redirect allowlisting'
    );
    assert.match(
      combined,
      /decidePolicyFor[\s\S]*?navigationAction/,
      'WKNavigationDelegate must implement decidePolicyFor navigationAction'
    );
    assert.match(
      combined,
      /\.cancel\b/,
      'WKNavigationDelegate must cancel disallowed navigation actions'
    );
    assert.match(
      combined,
      /\.allow\b/,
      'WKNavigationDelegate must allow allowlisted auth host navigation'
    );
    assert.ok(
      /\bWKUIDelegate\b|createWebViewWith|targetFrame\s*==\s*nil/.test(combined),
      'Auth WebView must block popups via WKUIDelegate/createWebViewWith or targetFrame == nil check'
    );
    assert.ok(
      /removeFromSuperview\s*\(\s*\)|navigationDelegate\s*=\s*nil/.test(combined),
      'Auth WebView must destroy/detach itself immediately on redirect completion'
    );
    assert.match(
      combined,
      /\bOAuthWebViewPresenter\b/,
      'Sources/KioskIOS must conform to OAuthWebViewPresenter'
    );
    assert.match(
      combined,
      /func\s+authenticate\s*\(\s*authorizeURL:/,
      'OAuthWebViewPresenter conformance must implement authenticate(authorizeURL:allowedHosts:redirectScheme:)'
    );
  }
);

test(
  'T1_FEAT01_06_KeychainTokenStoreThisDeviceOnly: Sources/KioskIOS implements KeychainTokenStore with SecItem APIs, AfterFirstUnlockThisDeviceOnly, and non-synchronizable isolated namespace',
  () => {
    const { files, combined } = loadStrippedSwiftSources('Sources/KioskIOS');

    assert.match(
      combined,
      /\bimport\s+Security\b/,
      `Sources/KioskIOS (${files.join(', ')}) must import Security for KeychainTokenStore`
    );
    assert.match(
      combined,
      /\bSecureTokenStore\b/,
      'Sources/KioskIOS must conform to SecureTokenStore'
    );
    assert.match(combined, /\bSecItemAdd\b/, 'KeychainTokenStore must use SecItemAdd');
    assert.match(combined, /\bSecItemCopyMatching\b/, 'KeychainTokenStore must use SecItemCopyMatching');
    assert.match(combined, /\bSecItemDelete\b/, 'KeychainTokenStore must use SecItemDelete');
    assert.match(
      combined,
      /\bkSecClassGenericPassword\b/,
      'KeychainTokenStore must store tokens with kSecClassGenericPassword'
    );
    assert.match(
      combined,
      /\bkSecAttrAccessibleAfterFirstUnlockThisDeviceOnly\b/,
      'KeychainTokenStore must enforce kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly'
    );
    assert.match(
      combined,
      /\bkSecAttrSynchronizable\b/,
      'KeychainTokenStore must explicitly configure kSecAttrSynchronizable'
    );
    assert.ok(
      /kSecAttrSynchronizable[\s\S]{0,80}(kCFBooleanFalse|false)/.test(combined),
      'kSecAttrSynchronizable must be explicitly disabled (kCFBooleanFalse / false)'
    );
    assert.match(
      combined,
      /\bkSecAttrService\b/,
      'KeychainTokenStore must scope Keychain entries under a dedicated kSecAttrService namespace'
    );
  }
);
