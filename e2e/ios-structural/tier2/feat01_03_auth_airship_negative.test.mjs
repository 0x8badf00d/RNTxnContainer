import test from 'node:test';
import assert from 'node:assert/strict';
import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

function readStrippedSwiftDir(relDir) {
  const files = listFilesRecursive(relDir, ['.swift']);
  assert.ok(files.length > 0, `Expected at least one Swift file in ${relDir}`);
  return files.map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));
}

test('T2_FEAT01_05_StandardIOSAuthForbidsWKWebViewAndSafariVC: Native iOS shell uses ASWebAuthenticationSession and forbids WKWebView, SFSafariViewController, and WKWebsiteDataStore.default()', () => {
  const iosFiles = readStrippedSwiftDir('Sources/KioskIOS');
  const rnSwiftFiles = listFilesRecursive('ios/KioskReactNative', ['.swift']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));
  const allSwift = [...iosFiles, ...rnSwiftFiles];
  const combined = allSwift.map((entry) => entry.code).join('\n');

  // Positive anchor: standard iOS SSO via ASWebAuthenticationSession must exist
  assert.match(
    combined,
    /\bASWebAuthenticationSession\b/,
    'Sources/KioskIOS must implement ASWebAuthenticationSession associate auth',
  );
  assert.match(
    combined,
    /\bprefersEphemeralWebBrowserSession\b/,
    'Sources/KioskIOS must configure prefersEphemeralWebBrowserSession',
  );

  // Forbidden embedded WebView & SFSafariViewController auth APIs
  const forbiddenPatterns = [
    { name: 'WKWebView', re: /\bWKWebView\b/ },
    { name: 'SFSafariViewController', re: /\bSFSafariViewController\b/ },
    { name: 'WKWebsiteDataStore.default()', re: /WKWebsiteDataStore\s*\.\s*default\s*\(\s*\)/ },
  ];

  for (const { file, code } of allSwift) {
    for (const { name, re } of forbiddenPatterns) {
      assert.equal(
        re.test(code),
        false,
        `Forbidden auth API ${name} found in ${file}`,
      );
    }
  }
});

test('T2_FEAT01_06_NoInsecureKeychainAccessibilityOrCloudSyncAttributes: Keychain storage forbids Always/non-ThisDeviceOnly/synchronizable attributes and requires AfterFirstUnlockThisDeviceOnly', () => {
  const iosFiles = readStrippedSwiftDir('Sources/KioskIOS');
  const combined = iosFiles.map((entry) => entry.code).join('\n');

  // Positive security anchor: Keychain must use SecItem APIs and AfterFirstUnlockThisDeviceOnly
  assert.match(
    combined,
    /\bSecItemAdd\b|\bSecItemCopyMatching\b/,
    'Sources/KioskIOS must contain Keychain SecItem implementation',
  );
  assert.match(
    combined,
    /\bkSecAttrAccessibleAfterFirstUnlockThisDeviceOnly\b/,
    'Keychain storage must explicitly require kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly',
  );

  const forbiddenKeychainPatterns = [
    { name: 'kSecAttrAccessibleAlways', re: /\bkSecAttrAccessibleAlways\b/ },
    { name: 'kSecAttrAccessibleAlwaysThisDeviceOnly', re: /\bkSecAttrAccessibleAlwaysThisDeviceOnly\b/ },
    { name: 'kSecAttrAccessibleAfterFirstUnlock (non-ThisDeviceOnly)', re: /\bkSecAttrAccessibleAfterFirstUnlock\b(?!ThisDeviceOnly)/ },
    { name: 'kSecAttrAccessibleWhenUnlocked (non-ThisDeviceOnly)', re: /\bkSecAttrAccessibleWhenUnlocked\b(?!ThisDeviceOnly)/ },
    { name: 'kSecAttrSynchronizable = true', re: /kSecAttrSynchronizable[^,\n]*:\s*(?:true|kCFBooleanTrue)\b/ },
  ];

  for (const { file, code } of iosFiles) {
    for (const { name, re } of forbiddenKeychainPatterns) {
      assert.equal(
        re.test(code),
        false,
        `Insecure Keychain attribute ${name} found in ${file}`,
      );
    }
  }
});

test('T2_FEAT03_06_AirshipChannelCaptureNotEnabledAndNoPasteboardChannelLeak: Airship configuration explicitly disables channel capture and never enables it', () => {
  const iosFiles = readStrippedSwiftDir('Sources/KioskIOS');
  const rnSwiftFiles = listFilesRecursive('ios/KioskReactNative', ['.swift']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));
  const allSwift = [...iosFiles, ...rnSwiftFiles];
  const combined = allSwift.map((entry) => entry.code).join('\n');

  // Positive anchor: Airship adapter must explicitly disable channel capture
  assert.match(
    combined,
    /isChannelCaptureEnabled\s*=\s*false/,
    'Airship configuration must explicitly set isChannelCaptureEnabled = false to prevent UIPasteboard channel leaks',
  );

  for (const { file, code } of allSwift) {
    assert.equal(
      /isChannelCaptureEnabled\s*=\s*true/.test(code),
      false,
      `Forbidden isChannelCaptureEnabled = true found in ${file}`,
    );
  }
});
