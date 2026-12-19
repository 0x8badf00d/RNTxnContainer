import test from 'node:test';
import assert from 'node:assert/strict';
import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

function loadNativeNetworkingSources() {
  const swiftFiles = [
    ...listFilesRecursive('Sources/KioskIOS', ['.swift']),
    ...listFilesRecursive('Sources/KioskNetworking', ['.swift']),
    ...listFilesRecursive('ios/KioskReactNative', ['.swift']),
  ].map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));

  const objcFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.m', '.mm']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'objc' }),
  }));

  const all = [...swiftFiles, ...objcFiles];
  assert.ok(all.length > 0, 'Expected non-empty native networking sources');
  return { swiftFiles, objcFiles, all };
}

test('T2_FEAT05_05_NoGlobalURLProtocolRegistrationOrSharedCookieStorage: Networking forbids global URLProtocol.registerClass and cookie acceptance while scoping protocolClasses', () => {
  const { all } = loadNativeNetworkingSources();
  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchors: scoped protocolClasses and NO_COOKIES enforcement
  assert.match(
    combined,
    /\bprotocolClasses\b/,
    'Networking must scope URLProtocol via URLSessionConfiguration.protocolClasses',
  );
  assert.match(
    combined,
    /httpShouldSetCookies\s*=\s*(?:false|NO)\b/,
    'Networking must explicitly disable httpShouldSetCookies',
  );
  assert.match(
    combined,
    /httpCookieAcceptPolicy\s*=\s*(?:\.never|NSHTTPCookieAcceptPolicyNever)\b/,
    'Networking must enforce never cookie accept policy',
  );

  const forbidden = [
    { name: 'URLProtocol.registerClass', re: /URLProtocol\s*\.\s*registerClass\s*\(/ },
    { name: '[NSURLProtocol registerClass:]', re: /\[\s*NSURLProtocol\s+registerClass\s*:/ },
    { name: 'httpShouldSetCookies = true/YES', re: /httpShouldSetCookies\s*=\s*(?:true|YES)\b/ },
    { name: 'httpCookieAcceptPolicy = .always', re: /httpCookieAcceptPolicy\s*=\s*(?:\.always|NSHTTPCookieAcceptPolicyAlways)\b/ },
  ];

  for (const { file, code } of all) {
    for (const { name, re } of forbidden) {
      assert.equal(re.test(code), false, `Forbidden networking API "${name}" found in ${file}`);
    }
  }
});

test('T2_FEAT05_06_NoURLSessionSharedInCustomerOrShellNetworking: Networking forbids URLSession.shared and enforces ephemeral session configuration', () => {
  const { all } = loadNativeNetworkingSources();
  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchor: ephemeral session configuration must be present
  assert.match(
    combined,
    /URLSessionConfiguration\s*\.\s*ephemeral|\bephemeralSessionConfiguration\b/,
    'Networking must use ephemeral URLSessionConfiguration for isolated sessions',
  );

  for (const { file, code } of all) {
    assert.equal(
      /URLSession\s*\.\s*shared\b/.test(code),
      false,
      `Forbidden URLSession.shared found in ${file}`,
    );
    assert.equal(
      /\[\s*NSURLSession\s+sharedSession\s*\]/.test(code),
      false,
      `Forbidden [NSURLSession sharedSession] found in ${file}`,
    );
  }
});

test('T2_FEAT07_06_InternalSessionDisablesURLCacheAndForbidsSharedDiskCache: Internal networking forbids URLCache.shared and enforces nil urlCache with no-store caching policy', () => {
  const { all } = loadNativeNetworkingSources();
  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchors: nil urlCache and Cache-Control no-store enforcement
  assert.match(
    combined,
    /urlCache\s*=\s*nil|URLCache\s*=\s*nil/,
    'Internal networking session must explicitly disable urlCache = nil',
  );
  assert.match(
    combined,
    /no-store/i,
    'Internal networking must enforce Cache-Control: no-store',
  );

  for (const { file, code } of all) {
    assert.equal(
      /URLCache\s*\.\s*shared\b/.test(code),
      false,
      `Forbidden URLCache.shared found in ${file}`,
    );
    assert.equal(
      /\[\s*NSURLCache\s+sharedURLCache\s*\]/.test(code),
      false,
      `Forbidden [NSURLCache sharedURLCache] found in ${file}`,
    );
  }
});
