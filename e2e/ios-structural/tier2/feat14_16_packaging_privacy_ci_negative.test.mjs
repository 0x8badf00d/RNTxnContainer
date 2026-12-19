import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { withTempDir } from '../../lib/assertions.mjs';
import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  parsePlistRequiredReasonAPIs,
  parsePlistXml,
  readRepoFile,
  stripCStyleComments,
  validatePodspecViaRuby,
} from '../../lib/ios-inspector.mjs';

function findPrivacyManifestPath() {
  const candidates = listFilesRecursive('Sources/KioskCore', ['.xcprivacy']);
  assert.ok(candidates.length > 0, 'Expected PrivacyInfo.xcprivacy under Sources/KioskCore');
  return candidates[0];
}

test('T2_FEAT14_03_PrivacyManifestNoTrackingNoCollectedDataAndStrictReasonCodes: PrivacyInfo.xcprivacy declares zero tracking/data collection and valid 35F9.1/CA92.1 reason codes', () => {
  const manifestPath = findPrivacyManifestPath();
  const xml = readRepoFile(manifestPath);
  const root = parsePlistXml(xml);

  assert.equal(root.NSPrivacyTracking, false, 'NSPrivacyTracking must be false');
  assert.ok(Array.isArray(root.NSPrivacyTrackingDomains), 'NSPrivacyTrackingDomains must be an array');
  assert.equal(root.NSPrivacyTrackingDomains.length, 0, 'NSPrivacyTrackingDomains must be empty');
  assert.ok(Array.isArray(root.NSPrivacyCollectedDataTypes), 'NSPrivacyCollectedDataTypes must be an array');
  assert.equal(root.NSPrivacyCollectedDataTypes.length, 0, 'NSPrivacyCollectedDataTypes must be empty');

  const apis = parsePlistRequiredReasonAPIs(xml);
  assert.ok(apis.length >= 2, 'PrivacyInfo.xcprivacy must declare system boot time and UserDefaults APIs');

  const bootTime = apis.find((entry) => entry.type === 'NSPrivacyAccessedAPICategorySystemBootTime');
  assert.ok(bootTime, 'Must declare NSPrivacyAccessedAPICategorySystemBootTime');
  assert.ok(bootTime.reasons.includes('35F9.1'), 'SystemBootTime must include reason code 35F9.1');

  const userDefaults = apis.find((entry) => entry.type === 'NSPrivacyAccessedAPICategoryUserDefaults');
  assert.ok(userDefaults, 'Must declare NSPrivacyAccessedAPICategoryUserDefaults');
  assert.ok(userDefaults.reasons.includes('CA92.1'), 'UserDefaults must include reason code CA92.1');
});

test('T2_FEAT14_04_PodspecEnforcesIOS16FloorExcludesTestsAndRejectsMalformedSpec: KioskHost.podspec enforces iOS >= 16.0, excludes test/stub dirs, includes PrivacyInfo, and Ruby rejects malformed podspecs', async () => {
  const res = validatePodspecViaRuby('KioskHost.podspec');
  assert.equal(res.ok, true, `KioskHost.podspec failed Ruby validation: ${res.stderr}`);
  assert.equal(res.specName, 'KioskHost');

  const iosMin = String(res.spec?.platforms?.ios ?? '');
  const major = Number.parseFloat(iosMin);
  assert.ok(major >= 16.0, `KioskHost.podspec iOS deployment floor must be >= 16.0, got "${iosMin}"`);

  const rawPodspec = readRepoFile('KioskHost.podspec');
  assert.match(rawPodspec, /PrivacyInfo\.xcprivacy/, 'KioskHost.podspec must bundle PrivacyInfo.xcprivacy');

  const sourceFiles = JSON.stringify(res.spec?.source_files ?? '');
  assert.equal(/ObjCStubHeaders|E2ETier|Tests\//i.test(sourceFiles), false, 'Podspec source_files must never ship test or stub headers');

  // Negative mutation check: Ruby validator genuinely rejects malformed podspec
  await withTempDir(async (tempDir) => {
    const badPath = path.join(tempDir, 'Broken.podspec');
    fs.writeFileSync(badPath, 'Pod::Spec.new do |s|\n  s.name = ""\n  syntax error here (((\nend\n', 'utf8');
    const badRes = validatePodspecViaRuby('Broken.podspec', { baseDir: tempDir });
    assert.equal(badRes.ok, false, 'Ruby podspec validator must reject malformed podspec');
  });
});

test('T2_FEAT14_05_DualBuildCanImportAndIOSPlatformGuardsEnforced: Non-core Swift modules guard Kiosk imports with canImport and KioskIOS uses os(iOS) guards', () => {
  const nonCoreDirs = [
    'Sources/KioskAuth',
    'Sources/KioskTimeclock',
    'Sources/KioskNetworking',
    'Sources/KioskLifecycle',
    'Sources/KioskVerification',
    'Sources/KioskIOS',
  ];

  let checkedImports = 0;
  for (const dir of nonCoreDirs) {
    const files = listFilesRecursive(dir, ['.swift']);
    assert.ok(files.length > 0, `Expected Swift files in ${dir}`);

    for (const file of files) {
      const code = stripCStyleComments(readRepoFile(file), { language: 'swift' });
      const lines = code.split(/\r?\n/);

      for (let i = 0; i < lines.length; i += 1) {
        const match = lines[i].match(/^\s*import\s+(Kiosk\w+)\b/);
        if (match) {
          checkedImports += 1;
          const modName = match[1];
          const prevLine = i > 0 ? lines[i - 1] : '';
          assert.match(
            prevLine,
            new RegExp(`#if\\s+canImport\\s*\\(\\s*${modName}\\s*\\)`),
            `Bare "import ${modName}" without "#if canImport(${modName})" guard in ${file}:${i + 1}`,
          );
        }
      }
    }
  }
  assert.ok(checkedImports > 0, 'Expected at least one guarded Kiosk* import across non-core Swift modules');

  // KioskIOS non-anchor files must guard UIKit/iOS code with #if os(iOS)
  const iosFiles = listFilesRecursive('Sources/KioskIOS', ['.swift']).filter(
    (f) => !f.endsWith('Anchor.swift'),
  );
  assert.ok(iosFiles.length > 0, 'Expected implementation files in Sources/KioskIOS');
  for (const file of iosFiles) {
    const code = stripCStyleComments(readRepoFile(file), { language: 'swift' });
    assert.match(code, /#if\s+os\s*\(\s*iOS\s*\)/, `KioskIOS file ${file} must guard iOS code with #if os(iOS)`);
  }
});

test('T2_FEAT14_06_RetrofitDeliverablesEnforceAppDelegateMetroAndNoLegacySecrets: Retrofit guide, react-native.config.js, and examples enforce KioskAppDelegate/withKioskHost with zero legacy secrets', () => {
  const retrofitGuide = readRepoFile('docs/RETROFIT_GUIDE.md');
  const rnConfig = readRepoFile('react-native.config.js');
  const exampleFiles = listFilesRecursive('examples', ['.swift', '.js', '.mjs', '.ts']);
  assert.ok(exampleFiles.length >= 2, 'Expected example AppDelegate and metro.config.js under examples/');

  const examplesCombined = exampleFiles.map((f) => readRepoFile(f)).join('\n');

  assert.match(retrofitGuide, /KioskAppDelegate/, 'RETROFIT_GUIDE.md must document KioskAppDelegate');
  assert.match(retrofitGuide, /withKioskHost/, 'RETROFIT_GUIDE.md must document withKioskHost');
  assert.match(rnConfig, /KioskHost\.podspec|podspecPath|ios/, 'react-native.config.js must configure iOS autolinking');
  assert.match(examplesCombined, /KioskAppDelegate/, 'examples/ must include KioskAppDelegate subclass');
  assert.match(examplesCombined, /withKioskHost/, 'examples/ must include withKioskHost Metro config');

  // Negative check: zero hardcoded real secrets or legacy Axios Bearer token injection in examples/docs
  const forbiddenSecret = /-----BEGIN (?:RSA |EC )?PRIVATE KEY-----|AKIA[0-9A-Z]{16}|client_secret\s*[:=]\s*["'][A-Za-z0-9_-]{16,}/;
  for (const [label, content] of [
    ['docs/RETROFIT_GUIDE.md', retrofitGuide],
    ['react-native.config.js', rnConfig],
    ['examples/*', examplesCombined],
  ]) {
    assert.equal(forbiddenSecret.test(content), false, `Forbidden secret material detected in ${label}`);
  }
});

test('T2_FEAT16_05_ClangARCValidatesAllShippingMMFilesAndRejectsManualRelease: Clang ARC validates all shipping .mm files and genuinely rejects manual release calls', async () => {
  const mmFiles = listFilesRecursive('ios/KioskReactNative', ['.mm']);
  assert.ok(mmFiles.length >= 8, `Expected at least 8 shipping .mm files, found ${mmFiles.length}`);

  const validRes = checkObjCSyntaxViaClang(mmFiles, 'Tests/ObjCStubHeaders', {
    extraIncludeRelDirs: ['ios/KioskReactNative'],
  });
  assert.equal(
    validRes.ok,
    true,
    `Clang ARC syntax check failed:\n${validRes.results
      .filter((r) => !r.ok)
      .map((r) => `${r.file}: ${r.stderr}`)
      .join('\n')}`,
  );

  // Negative mutation check: Clang ARC MUST reject manual [obj release]
  await withTempDir(async (tempDir) => {
    const stubDir = path.join(tempDir, 'stubs');
    fs.mkdirSync(stubDir, { recursive: true });
    fs.writeFileSync(
      path.join(stubDir, 'MiniObjC.h'),
      '@interface MiniObj\n+ (instancetype)new;\n- (oneway void)release;\n@end\n',
      'utf8',
    );
    const badMM = path.join(tempDir, 'BadARC.mm');
    fs.writeFileSync(
      badMM,
      '#import "MiniObjC.h"\nvoid badArcFunc(void) { MiniObj *o = [MiniObj new]; [o release]; }\n',
      'utf8',
    );

    const badRes = checkObjCSyntaxViaClang(['BadARC.mm'], 'stubs', { baseDir: tempDir });
    assert.equal(badRes.ok, false, 'Clang -fobjc-arc must reject manual [obj release]');
  });
});

test('T2_FEAT16_06_CIWorkflowsEnforceAllGuardrailsWithoutContinueOnErrorBypass: Linux and macOS CI workflows enforce all guardrails without continue-on-error bypasses', () => {
  const workflows = listFilesRecursive('.github/workflows', ['.yml', '.yaml']);
  assert.ok(workflows.length >= 2, 'Expected Linux and macOS CI workflows under .github/workflows');

  const combined = workflows.map((file) => readRepoFile(file)).join('\n');

  // Positive anchors: key verification gates must be wired in CI
  assert.match(combined, /swift test/, 'CI must run swift test');
  assert.match(combined, /verify-objc-syntax\.sh/, 'CI must run ObjC++ ARC syntax verification');
  assert.match(combined, /verify-podspec\.rb/, 'CI must run podspec verification');
  assert.match(combined, /check-kiosk-lockfile\.mjs/, 'CI must run lockfile guardrail check');

  // Negative check: zero continue-on-error: true bypasses in any workflow
  for (const file of workflows) {
    const content = readRepoFile(file);
    assert.equal(
      /continue-on-error\s*:\s*true/i.test(content),
      false,
      `Forbidden "continue-on-error: true" guardrail bypass found in ${file}`,
    );
  }
});
