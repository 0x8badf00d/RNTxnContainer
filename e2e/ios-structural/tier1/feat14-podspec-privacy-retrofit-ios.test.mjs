import test from 'node:test';
import assert from 'node:assert/strict';

import {
  listFilesRecursive,
  parsePlistRequiredReasonAPIs,
  parsePlistXml,
  readRepoFile,
  stripCStyleComments,
  validatePodspecViaRuby,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT14_03_PrivacyManifestRequiredReasonAPIs: PrivacyInfo.xcprivacy declares 35F9.1 SystemBootTime and CA92.1 UserDefaults required reason APIs',
  () => {
    const manifests = listFilesRecursive('Sources/KioskCore', ['.xcprivacy']);
    assert.ok(
      manifests.length >= 1,
      'Expected PrivacyInfo.xcprivacy under Sources/KioskCore'
    );

    const xml = readRepoFile(manifests[0]);
    const parsed = parsePlistXml(xml);
    assert.equal(
      parsed && typeof parsed === 'object' && !Array.isArray(parsed),
      true,
      'PrivacyInfo.xcprivacy root must be a plist <dict>'
    );
    assert.equal(
      parsed.NSPrivacyTracking,
      false,
      'PrivacyInfo.xcprivacy must declare NSPrivacyTracking = false'
    );

    const apis = parsePlistRequiredReasonAPIs(xml);
    const bootTime = apis.find(
      (entry) => entry.type === 'NSPrivacyAccessedAPICategorySystemBootTime'
    );
    const userDefaults = apis.find(
      (entry) => entry.type === 'NSPrivacyAccessedAPICategoryUserDefaults'
    );

    assert.ok(
      bootTime && bootTime.reasons.includes('35F9.1'),
      `PrivacyInfo.xcprivacy must declare NSPrivacyAccessedAPICategorySystemBootTime with reason 35F9.1 (got: ${JSON.stringify(apis)})`
    );
    assert.ok(
      userDefaults && userDefaults.reasons.includes('CA92.1'),
      `PrivacyInfo.xcprivacy must declare NSPrivacyAccessedAPICategoryUserDefaults with reason CA92.1 (got: ${JSON.stringify(apis)})`
    );
  }
);

test(
  'T1_FEAT14_04_KioskHostPodspecValidViaCocoapodsCore: KioskHost.podspec parses cleanly via Ruby cocoapods-core with iOS 16.0+ target and PrivacyInfo resource',
  () => {
    const result = validatePodspecViaRuby('KioskHost.podspec');
    assert.equal(
      result.ok,
      true,
      `KioskHost.podspec failed Ruby cocoapods-core validation:\nstdout: ${result.stdout}\nstderr: ${result.stderr}`
    );
    assert.equal(result.specName, 'KioskHost');
    assert.match(
      String(result.version ?? ''),
      /^\d+\.\d+\.\d+/,
      `Expected valid semver podspec version, got: ${result.version}`
    );
    assert.ok(result.spec && typeof result.spec === 'object', 'Expected parsed podspec hash');

    const iosPlatform = result.spec.platforms?.ios;
    assert.ok(iosPlatform, 'KioskHost.podspec must declare platforms.ios');
    const major = Number.parseFloat(String(iosPlatform));
    assert.ok(
      Number.isFinite(major) && major >= 16.0,
      `KioskHost.podspec iOS deployment target must be >= 16.0 (got: ${iosPlatform})`
    );

    const rawPodspec = readRepoFile('KioskHost.podspec');
    assert.match(rawPodspec, /Sources\//, 'Podspec must include Sources/ in source_files');
    assert.match(
      rawPodspec,
      /ios\/KioskReactNative\//,
      'Podspec must include ios/KioskReactNative/ in source_files'
    );
    assert.match(
      rawPodspec,
      /PrivacyInfo\.xcprivacy/,
      'Podspec must bundle PrivacyInfo.xcprivacy in resource_bundles / resources'
    );
    assert.ok(
      /React-Core|install_modules_dependencies/.test(rawPodspec),
      'Podspec must declare React Native dependency (React-Core or install_modules_dependencies)'
    );
  }
);

test(
  'T1_FEAT14_05_ReactNativeConfigAndKioskAppDelegateRetrofitEntry: react-native.config.js autolinks KioskHost.podspec and KioskAppDelegate provides subclassable iOS entry',
  () => {
    const rnConfigRaw = readRepoFile('react-native.config.js');
    const rnConfigStripped = stripCStyleComments(rnConfigRaw, { language: 'js' });
    assert.match(
      rnConfigStripped,
      /KioskHost\.podspec|podspecPath/,
      'react-native.config.js must configure KioskHost.podspec autolinking for iOS'
    );
    assert.match(
      rnConfigStripped,
      /\bios\b/,
      'react-native.config.js must configure platforms.ios'
    );

    const swiftFiles = listFilesRecursive('ios/KioskReactNative', ['.swift']);
    assert.ok(swiftFiles.length > 0, 'Expected Swift files under ios/KioskReactNative');
    const combinedSwift = swiftFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');

    assert.match(
      combinedSwift,
      /open\s+class\s+KioskAppDelegate\b/,
      'ios/KioskReactNative must define an open class KioskAppDelegate subclassable entry point'
    );
    assert.match(
      combinedSwift,
      /\bKioskHostConfig\b/,
      'KioskAppDelegate must accept or provide KioskHostConfig'
    );
    assert.ok(
      /\bKioskShellAssembly\b|\bKioskWindow\b/.test(combinedSwift),
      'KioskAppDelegate must wire KioskShellAssembly / KioskWindow'
    );
  }
);

test(
  'T1_FEAT14_06_RetrofitGuideAndExampleDeliverables: docs/RETROFIT_GUIDE.md and examples/ cover all 4 PRD §7 retrofit steps',
  () => {
    const guide = readRepoFile('docs/RETROFIT_GUIDE.md');

    assert.match(guide, /\bKioskAppDelegate\b/, 'RETROFIT_GUIDE.md must document KioskAppDelegate');
    assert.match(guide, /\bKioskHostConfig\b/, 'RETROFIT_GUIDE.md must document KioskHostConfig');
    assert.ok(
      /\bwithKioskHost\b|\bresolveRequest\b/.test(guide),
      'RETROFIT_GUIDE.md must document Metro withKioskHost / resolveRequest memory-storage alias'
    );
    assert.match(
      guide,
      /KioskAssociate\.getAssociateProfile/,
      'RETROFIT_GUIDE.md must document KioskAssociate.getAssociateProfile'
    );
    assert.match(
      guide,
      /KioskConfig\.getDeviceConfig/,
      'RETROFIT_GUIDE.md must document KioskConfig.getDeviceConfig'
    );
    assert.match(guide, /\bsetHoldTeardown\b/, 'RETROFIT_GUIDE.md must document setHoldTeardown');
    assert.match(
      guide,
      /\baddTeardownListener\b/,
      'RETROFIT_GUIDE.md must document addTeardownListener'
    );
    assert.match(guide, /\bendSession\b/, 'RETROFIT_GUIDE.md must document endSession');

    const exampleFiles = listFilesRecursive('examples', []);
    const swiftExamples = exampleFiles.filter((f) => f.endsWith('.swift'));
    const metroExamples = exampleFiles.filter((f) => /metro\.config\.(?:m?js|cjs|ts)$/i.test(f));

    assert.ok(
      swiftExamples.length >= 1,
      'examples/ must contain at least one Swift AppDelegate example'
    );
    assert.ok(
      metroExamples.length >= 1,
      'examples/ must contain at least one metro.config.js example'
    );

    const swiftExampleContent = swiftExamples
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');
    assert.match(
      swiftExampleContent,
      /:\s*KioskAppDelegate\b/,
      'Swift example must subclass KioskAppDelegate'
    );

    const metroExampleContent = metroExamples
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'js' }))
      .join('\n');
    assert.match(
      metroExampleContent,
      /\bwithKioskHost\b/,
      'Metro config example must import and call withKioskHost'
    );
  }
);
