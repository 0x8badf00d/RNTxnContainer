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

test('T4_SCEN10_CompleteNativeiOSDeliverablePodspecPrivacyManifestAndObjCARCAudit', () => {
  // 1. Complete Native iOS Deliverable Inventory
  const requiredFiles = [
    'Package.swift',
    'KioskHost.podspec',
    'react-native.config.js',
    'package.json',
    'README.md',
    'docs/RETROFIT_GUIDE.md',
    'examples/PosKioskAppDelegate.swift',
    'examples/metro.config.js',
    '.github/workflows/ci-linux.yml',
    '.github/workflows/ci-macos-ios.yml',
    'ios/KioskReactNative/KioskHostBridge.swift',
    'ios/KioskReactNative/KioskAppDelegate.swift',
    'ios/KioskReactNative/KioskRCTHostManager.swift',
    'ios/KioskReactNative/KioskRCTHostAdapter.h',
    'ios/KioskReactNative/KioskRCTHostAdapter.mm',
    'ios/KioskReactNative/KioskHTTPRequestHandler.h',
    'ios/KioskReactNative/KioskHTTPRequestHandler.mm',
    'ios/KioskReactNative/KioskNetworkHook.h',
    'ios/KioskReactNative/KioskNetworkHook.mm',
    'ios/KioskReactNative/KioskFatalErrorBridge.h',
    'ios/KioskReactNative/KioskFatalErrorBridge.mm',
    'ios/KioskReactNative/KioskFabricTextInputHook.h',
    'ios/KioskReactNative/KioskFabricTextInputHook.mm',
    'ios/KioskReactNative/TurboModules/RCTKioskAssociate.h',
    'ios/KioskReactNative/TurboModules/RCTKioskAssociate.mm',
    'ios/KioskReactNative/TurboModules/RCTKioskConfig.h',
    'ios/KioskReactNative/TurboModules/RCTKioskConfig.mm',
    'ios/KioskReactNative/TurboModules/RCTKioskSession.h',
    'ios/KioskReactNative/TurboModules/RCTKioskSession.mm',
  ];

  for (const relPath of requiredFiles) {
    const content = readRepoFile(relPath);
    assert.ok(content.trim().length > 0, `Required deliverable ${relPath} must be non-empty`);
  }

  // Verify package.json has codegenConfig for RN New Architecture TurboModules
  const pkgJson = JSON.parse(readRepoFile('package.json'));
  assert.equal(pkgJson.name, '@internal/kiosk-host');
  assert.ok(pkgJson.codegenConfig && typeof pkgJson.codegenConfig === 'object', 'package.json must declare codegenConfig');

  // 2. PrivacyInfo.xcprivacy XML Plist & Required Reason APIs (35F9.1 & CA92.1)
  const privacyFiles = listFilesRecursive('Sources/KioskCore', ['.xcprivacy']);
  assert.ok(privacyFiles.length >= 1, 'Sources/KioskCore must include PrivacyInfo.xcprivacy');
  const privacyXml = readRepoFile(privacyFiles[0]);
  const parsedPlist = parsePlistXml(privacyXml);
  assert.ok(parsedPlist && typeof parsedPlist === 'object');
  const requiredReasonApis = parsePlistRequiredReasonAPIs(privacyXml);
  const declaredCodes = new Set(requiredReasonApis.flatMap((entry) => entry.reasons));
  assert.ok(declaredCodes.has('35F9.1'), 'PrivacyInfo.xcprivacy must declare 35F9.1');
  assert.ok(declaredCodes.has('CA92.1'), 'PrivacyInfo.xcprivacy must declare CA92.1');

  // 3. Real Ruby + cocoapods-core Podspec Validation
  const podspecResult = validatePodspecViaRuby('KioskHost.podspec');
  assert.equal(
    podspecResult.ok,
    true,
    `Ruby cocoapods-core KioskHost.podspec validation failed: ${podspecResult.stderr || podspecResult.stdout}`,
  );
  assert.equal(podspecResult.specName, 'KioskHost');
  assert.ok(podspecResult.spec?.platforms?.ios, 'KioskHost.podspec must declare iOS deployment platform');
  const podspecJson = JSON.stringify(podspecResult.spec);
  assert.match(podspecJson, /PrivacyInfo\.xcprivacy/, 'KioskHost.podspec must bundle PrivacyInfo.xcprivacy');

  // 4. Real clang++ ObjC++ ARC Syntax Compilation Audit across ALL .mm files
  const allMmFiles = listFilesRecursive('ios/KioskReactNative', ['.mm']);
  assert.ok(allMmFiles.length >= 8, `Expected at least 8 ObjC++ .mm files in ios/KioskReactNative, found ${allMmFiles.length}`);
  const clangResult = checkObjCSyntaxViaClang(allMmFiles, 'Tests/ObjCStubHeaders');
  assert.equal(
    clangResult.ok,
    true,
    `clang++ ObjC++ ARC audit failed (${clangResult.error ?? 'compile error'}):\n${JSON.stringify(clangResult.results.filter((r) => !r.ok), null, 2)}`,
  );

  // Every .h file in ios/KioskReactNative must be pure Objective-C (zero C++/Folly headers)
  const allHeaders = listFilesRecursive('ios/KioskReactNative', ['.h']);
  assert.ok(allHeaders.length >= 8, 'Expected at least 8 Objective-C headers in ios/KioskReactNative');
  for (const hdr of allHeaders) {
    const code = readStripped(hdr, 'objc');
    assert.doesNotMatch(
      code,
      /#include\s*<\s*(folly|react\/|memory|string|vector|unordered_map|mutex|functional)/i,
      `Header ${hdr} must remain pure Objective-C without C++/Folly #includes`,
    );
  }

  // 5. Sources/KioskIOS Dual-Build & iOS Platform Guards + Security API Audit
  const kioskIOSFiles = listFilesRecursive('Sources/KioskIOS', ['.swift']);
  assert.ok(kioskIOSFiles.length >= 10, `Expected full KioskIOS adapter suite (>=10 files), found ${kioskIOSFiles.length}`);

  let combinedIOSSources = '';
  for (const relPath of kioskIOSFiles) {
    const stripped = readStripped(relPath, 'swift');
    combinedIOSSources += `\n// FILE: ${relPath}\n${stripped}\n`;
    if (!relPath.endsWith('Anchor.swift')) {
      assert.match(
        stripped,
        /#if\s+os\(iOS\)\s*&&\s*canImport\(UIKit\)/,
        `${relPath} must guard UIKit code with #if os(iOS) && canImport(UIKit)`,
      );
    }
  }

  let combinedRNSources = '';
  for (const relPath of listFilesRecursive('ios/KioskReactNative', ['.swift', '.h', '.mm'])) {
    const lang = relPath.endsWith('.swift') ? 'swift' : 'objc';
    combinedRNSources += `\n// FILE: ${relPath}\n${readStripped(relPath, lang)}\n`;
  }

  const allNativeSources = `${combinedIOSSources}\n${combinedRNSources}`;

  // Mandatory security APIs PRESENT (with disabling values for input hygiene)
  const mandatoryPatterns = [
    { name: 'ASWebAuthenticationSession', re: /\bASWebAuthenticationSession\b/ },
    { name: 'prefersEphemeralWebBrowserSession', re: /\bprefersEphemeralWebBrowserSession\b/ },
    { name: 'Keychain AfterFirstUnlockThisDeviceOnly', re: /kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly|afterFirstUnlockThisDeviceOnly/ },
    { name: 'Airship isChannelCaptureEnabled = false', re: /isChannelCaptureEnabled\s*=\s*false/ },
    { name: 'UITextInputTraits autocorrectionType disabled', re: /autocorrectionType\s*=\s*(?:\.no\b|UITextAutocorrectionTypeNo\b)/ },
    { name: 'UITextInputTraits spellCheckingType disabled', re: /spellCheckingType\s*=\s*(?:\.no\b|UITextSpellCheckingTypeNo\b)/ },
    { name: 'iOS 17 inlinePredictionType disabled', re: /inlinePredictionType\s*=\s*(?:\.no\b|UITextInlinePredictionTypeNo\b)/ },
    { name: 'iOS 18 writingToolsBehavior disabled', re: /writingToolsBehavior\s*=\s*(?:\.none\b|UIWritingToolsBehaviorNone\b)/ },
    { name: '3rd-party keyboard block (shouldAllowExtensionPointIdentifier)', re: /shouldAllowExtensionPointIdentifier/ },
    { name: 'Clipboard wipe (UIPasteboard)', re: /UIPasteboard/ },
    { name: 'TTS/VoiceOver stop (AVSpeechSynthesizer)', re: /AVSpeechSynthesizer/ },
    { name: 'RN custom URLSessionConfiguration provider', re: /RCTSetCustomNSURLSessionConfigurationProvider/ },
    { name: 'RN fatal error handler (RCTSetFatalHandler)', re: /RCTSetFatalHandler/ },
    { name: 'Dual-build #if canImport(KioskCore) guard', re: /#if\s+canImport\(KioskCore\)/ },
  ];

  for (const { name, re } of mandatoryPatterns) {
    assert.match(allNativeSources, re, `Mandatory native iOS security contract missing: ${name}`);
  }

  // Forbidden APIs ABSENT
  const forbiddenPatterns = [
    { name: 'WKWebView', re: /\bWKWebView\b/ },
    { name: 'SFSafariViewController', re: /\bSFSafariViewController\b/ },
    { name: 'Global URLProtocol.registerClass', re: /URLProtocol\.registerClass|\[\s*NSURLProtocol\s+registerClass/ },
    { name: 'Blocking waitForCompletion on teardown', re: /\bwaitForCompletion\b/ },
    { name: 'Shared HTTPCookieStorage', re: /HTTPCookieStorage\.shared\b|\bsharedHTTPCookieStorage\b/ },
    { name: 'Shared URLCache', re: /URLCache\.shared\b|\bsharedURLCache\b/ },
  ];

  for (const { name, re } of forbiddenPatterns) {
    assert.doesNotMatch(allNativeSources, re, `Forbidden native iOS API found in codebase: ${name}`);
  }

  // UserDefaults.standard / standardUserDefaults forbidden everywhere except UserDefaultsCrashRecordStore.swift
  for (const relPath of [...kioskIOSFiles, ...listFilesRecursive('ios/KioskReactNative', ['.swift', '.h', '.mm'])]) {
    if (relPath.endsWith('UserDefaultsCrashRecordStore.swift')) {
      continue;
    }
    const lang = relPath.endsWith('.swift') ? 'swift' : 'objc';
    assert.doesNotMatch(
      readStripped(relPath, lang),
      /UserDefaults\.standard\b|\bstandardUserDefaults\b/,
      `Forbidden UserDefaults.standard / standardUserDefaults found outside UserDefaultsCrashRecordStore.swift in ${relPath}`,
    );
  }

  // TurboModules must never call DispatchQueue.main.sync
  for (const tmFile of listFilesRecursive('ios/KioskReactNative/TurboModules', ['.mm', '.swift'])) {
    const lang = tmFile.endsWith('.swift') ? 'swift' : 'objc';
    assert.doesNotMatch(
      readStripped(tmFile, lang),
      /DispatchQueue\.main\.sync|dispatch_sync\s*\(\s*dispatch_get_main_queue/,
      `Forbidden main-queue sync deadlock hazard in ${tmFile}`,
    );
  }
});
