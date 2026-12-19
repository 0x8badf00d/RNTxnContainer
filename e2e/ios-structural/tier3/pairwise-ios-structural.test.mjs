import test from 'node:test';
import assert from 'node:assert/strict';

import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  parsePlistRequiredReasonAPIs,
  parsePlistXml,
  readRepoFile,
  stripCStyleComments,
  validatePodspecViaRuby,
} from '../../lib/ios-inspector.mjs';

function readStripped(relPath, language = 'auto') {
  return stripCStyleComments(readRepoFile(relPath), { language });
}

function assertPureObjCHeader(headerRelPath) {
  const code = readStripped(headerRelPath, 'objc');
  assert.doesNotMatch(
    code,
    /#include\s*<\s*(folly|react\/|memory|string|vector|unordered_map|mutex|functional)/i,
    `Header ${headerRelPath} must remain pure Objective-C (zero C++/Folly #includes)`,
  );
  assert.doesNotMatch(
    code,
    /\bnamespace\s+[A-Za-z_]/,
    `Header ${headerRelPath} must not declare C++ namespaces`,
  );
}

test('T3_PAIR18_FEAT09_FEAT10_RCTHostTeardownIntegratesFabricTextInputAndOSSanitizer', () => {
  // 1. Verify ObjC++ ARC compilation of RCTHostAdapter & FabricTextInputHook via clang++
  const mmFiles = [
    'ios/KioskReactNative/KioskRCTHostAdapter.mm',
    'ios/KioskReactNative/KioskFabricTextInputHook.mm',
  ];
  const clangResult = checkObjCSyntaxViaClang(mmFiles, 'Tests/ObjCStubHeaders');
  assert.equal(
    clangResult.ok,
    true,
    `ObjC++ ARC syntax check failed (${clangResult.error ?? 'compile error'}):\n${JSON.stringify(clangResult.results, null, 2)}`,
  );

  // 2. Verify headers are pure Objective-C
  assertPureObjCHeader('ios/KioskReactNative/KioskRCTHostAdapter.h');
  assertPureObjCHeader('ios/KioskReactNative/KioskFabricTextInputHook.h');

  // 3. Verify Fabric TextInput hook & Swift TextInputSanitizer enforce full iOS input hygiene with disabling values
  const fabricHookCode = readStripped('ios/KioskReactNative/KioskFabricTextInputHook.mm', 'objc');
  const swiftSanitizerCode = readStripped('Sources/KioskIOS/KioskTextInputSanitizer.swift', 'swift');
  const combinedInputCode = `${fabricHookCode}\n${swiftSanitizerCode}`;

  assert.match(
    combinedInputCode,
    /autocorrectionType\s*=\s*(?:\.no\b|UITextAutocorrectionTypeNo\b)/,
    'Must disable autocorrectionType with .no / UITextAutocorrectionTypeNo',
  );
  assert.match(
    combinedInputCode,
    /spellCheckingType\s*=\s*(?:\.no\b|UITextSpellCheckingTypeNo\b)/,
    'Must disable spellCheckingType with .no / UITextSpellCheckingTypeNo',
  );
  assert.match(
    combinedInputCode,
    /inlinePredictionType\s*=\s*(?:\.no\b|UITextInlinePredictionTypeNo\b)/,
    'Must disable iOS 17+ inlinePredictionType with .no / UITextInlinePredictionTypeNo',
  );
  assert.match(
    combinedInputCode,
    /writingToolsBehavior\s*=\s*(?:\.none\b|UIWritingToolsBehaviorNone\b)/,
    'Must disable iOS 18+ writingToolsBehavior with .none / UIWritingToolsBehaviorNone',
  );

  // 4. Verify non-blocking teardown integrates OS sanitization & KioskWindow activity forwarding
  const adapterCode = readStripped('ios/KioskReactNative/KioskRCTHostAdapter.mm', 'objc');
  const hostManagerCode = readStripped('ios/KioskReactNative/KioskRCTHostManager.swift', 'swift');
  const osSanitizerCode = readStripped('Sources/KioskIOS/KioskOSSanitizer.swift', 'swift');
  const windowCode = readStripped('Sources/KioskIOS/KioskWindow.swift', 'swift');
  const appDelegateCode = readStripped('ios/KioskReactNative/KioskAppDelegate.swift', 'swift');

  assert.doesNotMatch(
    `${adapterCode}\n${hostManagerCode}`,
    /\bwaitForCompletion\b/,
    'Teardown path must NEVER call blocking waitForCompletion on UI/main thread',
  );
  assert.match(osSanitizerCode, /UIPasteboard/, 'KioskOSSanitizer must wipe UIPasteboard');
  assert.match(osSanitizerCode, /AVSpeechSynthesizer|stopSpeaking|UIAccessibility/, 'KioskOSSanitizer must stop TTS/VoiceOver speech');
  assert.match(windowCode, /sendEvent/, 'KioskWindow must intercept sendEvent for activity forwarding');
  assert.match(
    appDelegateCode,
    /shouldAllowExtensionPointIdentifier/,
    'KioskAppDelegate must block 3rd-party keyboards via shouldAllowExtensionPointIdentifier',
  );
});

test('T3_PAIR19_FEAT05_FEAT07_FEAT13_HTTPRequestHandlerAndURLProtocolEnforceNoStoreAndSessionFencing', () => {
  // 1. Verify ObjC++ ARC compilation of HTTP handler, NetworkHook, and all 3 TurboModules
  const mmFiles = [
    'ios/KioskReactNative/KioskHTTPRequestHandler.mm',
    'ios/KioskReactNative/KioskNetworkHook.mm',
    'ios/KioskReactNative/TurboModules/RCTKioskAssociate.mm',
    'ios/KioskReactNative/TurboModules/RCTKioskConfig.mm',
    'ios/KioskReactNative/TurboModules/RCTKioskSession.mm',
  ];
  const clangResult = checkObjCSyntaxViaClang(mmFiles, 'Tests/ObjCStubHeaders');
  assert.equal(
    clangResult.ok,
    true,
    `ObjC++ ARC syntax check failed (${clangResult.error ?? 'compile error'}):\n${JSON.stringify(clangResult.results, null, 2)}`,
  );

  // 2. Verify all headers are pure Objective-C
  for (const hdr of [
    'ios/KioskReactNative/KioskHTTPRequestHandler.h',
    'ios/KioskReactNative/KioskNetworkHook.h',
    'ios/KioskReactNative/TurboModules/RCTKioskAssociate.h',
    'ios/KioskReactNative/TurboModules/RCTKioskConfig.h',
    'ios/KioskReactNative/TurboModules/RCTKioskSession.h',
  ]) {
    assertPureObjCHeader(hdr);
  }

  // 3. High-priority RCTURLRequestHandler & RCTSetCustomNSURLSessionConfigurationProvider
  const httpHandlerCode = readStripped('ios/KioskReactNative/KioskHTTPRequestHandler.mm', 'objc');
  const networkHookCode = readStripped('ios/KioskReactNative/KioskNetworkHook.mm', 'objc');
  const sessionProviderCode = readStripped('Sources/KioskIOS/KioskNetworkingSessionProvider.swift', 'swift');

  assert.match(
    httpHandlerCode,
    /handlerPriority[\s\S]{0,160}?return\s+[1-9]\d*(?:\.\d+)?f?\s*;/,
    'KioskHTTPRequestHandler must return a strictly positive handlerPriority (e.g., 10.0f)',
  );
  assert.match(
    networkHookCode,
    /RCTSetCustomNSURLSessionConfigurationProvider/,
    'KioskNetworkHook must install RCTSetCustomNSURLSessionConfigurationProvider',
  );
  assert.match(
    sessionProviderCode,
    /httpShouldSetCookies\s*=\s*false/,
    'KioskNetworkingSessionProvider must explicitly set httpShouldSetCookies = false',
  );
  assert.match(
    sessionProviderCode,
    /httpCookieStorage\s*=\s*nil|httpCookieAcceptPolicy\s*=\s*\.never/,
    'KioskNetworkingSessionProvider must explicitly disable cookie storage (httpCookieStorage = nil or httpCookieAcceptPolicy = .never)',
  );
  assert.match(
    sessionProviderCode,
    /URLCache/,
    'KioskNetworkingSessionProvider must isolate internal vs public CDN URLCache',
  );

  // 4. Forbidden APIs must be ABSENT across Sources/KioskIOS & ios/KioskReactNative
  const iosSwiftFiles = listFilesRecursive('Sources/KioskIOS', ['.swift']);
  const rnFiles = listFilesRecursive('ios/KioskReactNative', ['.swift', '.h', '.mm']);
  for (const relPath of [...iosSwiftFiles, ...rnFiles]) {
    const lang = relPath.endsWith('.swift') ? 'swift' : 'objc';
    const stripped = readStripped(relPath, lang);
    assert.doesNotMatch(
      stripped,
      /URLProtocol\.registerClass|\[\s*NSURLProtocol\s+registerClass/,
      `Forbidden global URLProtocol.registerClass found in ${relPath}`,
    );
    assert.doesNotMatch(
      stripped,
      /HTTPCookieStorage\.shared\b|\bsharedHTTPCookieStorage\b/,
      `Forbidden shared cookie storage (HTTPCookieStorage.shared / sharedHTTPCookieStorage) found in ${relPath}`,
    );
    assert.doesNotMatch(
      stripped,
      /URLCache\.shared\b|\bsharedURLCache\b/,
      `Forbidden shared URLCache (URLCache.shared / sharedURLCache) found in ${relPath}`,
    );
    if (!relPath.endsWith('UserDefaultsCrashRecordStore.swift')) {
      assert.doesNotMatch(
        stripped,
        /UserDefaults\.standard\b|\bstandardUserDefaults\b/,
        `Forbidden UserDefaults.standard / standardUserDefaults found outside UserDefaultsCrashRecordStore.swift in ${relPath}`,
      );
    }
  }

  // 5. TurboModules: zero DispatchQueue.main.sync & boundSessionId fencing in RCTKioskSession
  const sessionTMCode = readStripped('ios/KioskReactNative/TurboModules/RCTKioskSession.mm', 'objc');
  const assocTMCode = readStripped('ios/KioskReactNative/TurboModules/RCTKioskAssociate.mm', 'objc');
  const configTMCode = readStripped('ios/KioskReactNative/TurboModules/RCTKioskConfig.mm', 'objc');

  for (const [label, code] of [
    ['RCTKioskAssociate.mm', assocTMCode],
    ['RCTKioskConfig.mm', configTMCode],
    ['RCTKioskSession.mm', sessionTMCode],
  ]) {
    assert.doesNotMatch(
      code,
      /DispatchQueue\.main\.sync|dispatch_sync\s*\(\s*dispatch_get_main_queue/,
      `TurboModule ${label} must NEVER block on main queue sync`,
    );
  }
  assert.match(
    sessionTMCode,
    /boundSessionId|_boundSessionId/,
    'RCTKioskSession.mm must capture immutable boundSessionId to fence retiring RCTHost instances',
  );
});

test('T3_PAIR20_FEAT01_FEAT03_FEAT14_AppDelegateAssemblyWiresNonPersistentAuthAirshipPrivacyManifestAndPodspec', () => {
  // 1. Standard iOS SSO via ASWebAuthenticationSession (zero WKWebView / SFSafariViewController)
  const webAuthCode = readStripped('Sources/KioskIOS/KioskASWebAuthSessionController.swift', 'swift');
  assert.match(
    webAuthCode,
    /\bASWebAuthenticationSession\b/,
    'KioskASWebAuthSessionController must use ASWebAuthenticationSession',
  );
  assert.match(
    webAuthCode,
    /\bprefersEphemeralWebBrowserSession\b/,
    'KioskASWebAuthSessionController must configure prefersEphemeralWebBrowserSession',
  );
  assert.doesNotMatch(
    webAuthCode,
    /\bWKWebView\b|\bSFSafariViewController\b/,
    'KioskASWebAuthSessionController must never use WKWebView or SFSafariViewController',
  );

  // 2. Keychain ThisDeviceOnly persistence
  const keychainCode = readStripped('Sources/KioskIOS/KeychainTokenStore.swift', 'swift');
  assert.match(
    keychainCode,
    /kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly|afterFirstUnlockThisDeviceOnly/,
    'KeychainTokenStore must enforce AfterFirstUnlockThisDeviceOnly accessibility',
  );

  // 3. Airship adapter disables channel capture
  const airshipCode = readStripped('Sources/KioskIOS/KioskAirshipAdapter.swift', 'swift');
  assert.match(
    airshipCode,
    /isChannelCaptureEnabled\s*=\s*false/,
    'KioskAirshipAdapter must explicitly set isChannelCaptureEnabled = false',
  );

  // 4. PrivacyInfo.xcprivacy declares 35F9.1 and CA92.1
  const privacyPlistFiles = listFilesRecursive('Sources/KioskCore', ['.xcprivacy']);
  assert.ok(privacyPlistFiles.length >= 1, 'Sources/KioskCore must contain PrivacyInfo.xcprivacy');
  const privacyXml = readRepoFile(privacyPlistFiles[0]);
  const parsedPlist = parsePlistXml(privacyXml);
  assert.ok(parsedPlist && typeof parsedPlist === 'object', 'PrivacyInfo.xcprivacy must parse as valid XML plist');
  const requiredReasonApis = parsePlistRequiredReasonAPIs(privacyXml);
  const allReasons = new Set(requiredReasonApis.flatMap((entry) => entry.reasons));
  assert.ok(allReasons.has('35F9.1'), 'PrivacyInfo.xcprivacy must declare Required Reason API code 35F9.1 (System Boot Time)');
  assert.ok(allReasons.has('CA92.1'), 'PrivacyInfo.xcprivacy must declare Required Reason API code CA92.1 (User Defaults)');

  // 5. KioskHost.podspec validates cleanly via Ruby cocoapods-core
  const podspecResult = validatePodspecViaRuby('KioskHost.podspec');
  assert.equal(
    podspecResult.ok,
    true,
    `KioskHost.podspec validation failed: ${podspecResult.stderr || podspecResult.stdout}`,
  );
  assert.equal(podspecResult.specName, 'KioskHost', 'Podspec name must be KioskHost');
  assert.ok(podspecResult.version && podspecResult.version.length > 0, 'Podspec must declare a non-empty version');

  // 6. react-native.config.js exists and references KioskHost.podspec
  const rnConfig = readStripped('react-native.config.js', 'js');
  assert.match(rnConfig, /KioskHost\.podspec|podspecPath/, 'react-native.config.js must configure iOS podspec autolinking');

  // 7. KioskShellAssembly.swift and KioskAppDelegate.swift exist and wire native shell/auth/Airship components
  const shellAssemblyCode = readStripped('Sources/KioskIOS/KioskShellAssembly.swift', 'swift');
  assert.ok(shellAssemblyCode.trim().length > 0, 'Sources/KioskIOS/KioskShellAssembly.swift must be non-empty');
  assert.match(
    shellAssemblyCode,
    /KioskASWebAuthSessionController/,
    'KioskShellAssembly.swift must wire KioskASWebAuthSessionController',
  );
  assert.match(
    shellAssemblyCode,
    /KeychainTokenStore|KioskAirshipAdapter|AssociateAuthController/,
    'KioskShellAssembly.swift must wire native keychain/Airship/auth adapters',
  );

  const appDelegateCode = readStripped('ios/KioskReactNative/KioskAppDelegate.swift', 'swift');
  assert.ok(appDelegateCode.trim().length > 0, 'ios/KioskReactNative/KioskAppDelegate.swift must be non-empty');
  assert.match(
    appDelegateCode,
    /KioskShellAssembly|KioskRCTHostManager|KioskHost|shouldAllowExtensionPointIdentifier/,
    'KioskAppDelegate.swift must wire native kiosk shell/RN host lifecycle',
  );
});
