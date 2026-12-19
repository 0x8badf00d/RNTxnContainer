import test from 'node:test';
import assert from 'node:assert/strict';
import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

function loadSanitizerSources() {
  const iosSwift = listFilesRecursive('Sources/KioskIOS', ['.swift']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), { language: 'swift' }),
  }));
  const rnFiles = listFilesRecursive('ios/KioskReactNative', ['.swift', '.h', '.m', '.mm']).map((file) => ({
    file,
    code: stripCStyleComments(readRepoFile(file), {
      language: file.endsWith('.swift') ? 'swift' : 'objc',
    }),
  }));
  const all = [...iosSwift, ...rnFiles];
  assert.ok(all.length > 0, 'Expected non-empty iOS sanitizer sources');
  return { iosSwift, rnFiles, all };
}

test('T2_FEAT10_01_NoEnabledAutocorrectionOrSmartTextInputTraits: Text input hygiene forbids enabled autocorrection/smart traits and disables all required traits', () => {
  const { all } = loadSanitizerSources();
  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchors: all required UITextInputTraits disabled
  const requiredTraits = [
    /autocorrectionType\s*=\s*(?:\.no|UITextAutocorrectionTypeNo)\b/,
    /spellCheckingType\s*=\s*(?:\.no|UITextSpellCheckingTypeNo)\b/,
    /smartQuotesType\s*=\s*(?:\.no|UITextSmartQuotesTypeNo)\b/,
    /smartDashesType\s*=\s*(?:\.no|UITextSmartDashesTypeNo)\b/,
    /smartInsertDeleteType\s*=\s*(?:\.no|UITextSmartInsertDeleteTypeNo)\b/,
    /textContentType\s*=\s*nil\b/,
    /inputAssistantItem/,
  ];
  for (const re of requiredTraits) {
    assert.match(combined, re, `Missing required text input sanitization trait: ${re}`);
  }

  // Forbidden enabled traits
  const forbiddenEnabled = [
    { name: 'autocorrectionType = .yes', re: /autocorrectionType\s*=\s*(?:\.yes|UITextAutocorrectionTypeYes)\b/ },
    { name: 'spellCheckingType = .yes', re: /spellCheckingType\s*=\s*(?:\.yes|UITextSpellCheckingTypeYes)\b/ },
    { name: 'smartQuotesType = .yes', re: /smartQuotesType\s*=\s*(?:\.yes|UITextSmartQuotesTypeYes)\b/ },
    { name: 'smartDashesType = .yes', re: /smartDashesType\s*=\s*(?:\.yes|UITextSmartDashesTypeYes)\b/ },
    { name: 'smartInsertDeleteType = .yes', re: /smartInsertDeleteType\s*=\s*(?:\.yes|UITextSmartInsertDeleteTypeYes)\b/ },
  ];

  for (const { file, code } of all) {
    for (const { name, re } of forbiddenEnabled) {
      assert.equal(re.test(code), false, `Forbidden enabled text trait "${name}" found in ${file}`);
    }
  }
});

test('T2_FEAT10_02_IOS17InlinePredictionAndIOS18WritingToolsGuardedAndDisabled: Inline prediction and Writing Tools are disabled with iOS 17/18 availability guards', () => {
  const { all } = loadSanitizerSources();
  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchors: iOS 17 inlinePredictionType = .no and iOS 18 writingToolsBehavior = .none with availability guards
  assert.match(combined, /#available\s*\(\s*iOS\s+17|@available\s*\(\s*iOS\s+17/, 'Must guard iOS 17 inlinePredictionType with availability check');
  assert.match(combined, /inlinePredictionType\s*=\s*(?:\.no|UITextInlinePredictionTypeNo)\b/, 'Must disable inlinePredictionType');
  assert.match(combined, /#available\s*\(\s*iOS\s+18|@available\s*\(\s*iOS\s+18/, 'Must guard iOS 18 writingToolsBehavior with availability check');
  assert.match(combined, /writingToolsBehavior\s*=\s*(?:\.none|UIWritingToolsBehaviorNone)\b/, 'Must disable writingToolsBehavior');

  for (const { file, code } of all) {
    assert.equal(
      /inlinePredictionType\s*=\s*(?:\.yes|UITextInlinePredictionTypeYes)\b/.test(code),
      false,
      `Forbidden enabled inlinePredictionType in ${file}`,
    );
    assert.equal(
      /writingToolsBehavior\s*=\s*(?:\.complete|\.default|UIWritingToolsBehaviorComplete|UIWritingToolsBehaviorDefault)\b/.test(code),
      false,
      `Forbidden enabled writingToolsBehavior in ${file}`,
    );
  }
});

test('T2_FEAT10_03_ThirdPartyKeyboardExtensionStrictlyBlocked: AppDelegate strictly rejects third-party keyboard extension point identifier', () => {
  const appDelegatePath = 'ios/KioskReactNative/KioskAppDelegate.swift';
  const code = stripCStyleComments(readRepoFile(appDelegatePath), { language: 'swift' });

  assert.match(
    code,
    /shouldAllowExtensionPointIdentifier/,
    'KioskAppDelegate must implement application(_:shouldAllowExtensionPointIdentifier:)',
  );
  assert.match(
    code,
    /\.keyboard\b|UIApplication\.ExtensionPointIdentifier\.keyboard/,
    'KioskAppDelegate must check for .keyboard extension point identifier',
  );
  assert.match(
    code,
    /return\s+false\b/,
    'KioskAppDelegate must return false to block third-party keyboard extensions',
  );
});

test('T2_FEAT10_04_FabricTextInputHookEnforcesTraitsOnUpdateAndRecycle: KioskFabricTextInputHook keeps pure ObjC header and enforces traits on update/recycle', () => {
  const headerPath = 'ios/KioskReactNative/KioskFabricTextInputHook.h';
  const implPath = 'ios/KioskReactNative/KioskFabricTextInputHook.mm';

  const headerCode = stripCStyleComments(readRepoFile(headerPath), { language: 'objc' });
  const implCode = stripCStyleComments(readRepoFile(implPath), { language: 'objc' });

  // Pure ObjC header: zero C++ / Folly / std:: constructs
  assert.equal(/\bnamespace\b|\bstd::|\bfolly::|#include\s*<folly/i.test(headerCode), false, 'KioskFabricTextInputHook.h must be pure ObjC with zero C++/Folly');

  // Positive anchors in .mm implementation: hooks Fabric text input updates & recycling
  assert.match(implCode, /RCTTextInputComponentView|UITextInputTraits|UITextField|UITextView/, 'KioskFabricTextInputHook.mm must target Fabric text input views');
  assert.match(implCode, /updateProps|prepareForRecycle|didMoveToWindow/, 'KioskFabricTextInputHook.mm must enforce traits on updateProps / prepareForRecycle');
  assert.match(implCode, /autocorrectionType\s*=\s*UITextAutocorrectionTypeNo/, 'KioskFabricTextInputHook.mm must disable autocorrectionType');
});

test('T2_FEAT10_05_ClipboardWipeClearsAllPasteboardItemsAndStopsTTS: Sanitizer clears all UIPasteboard.general items, stops TTS, and never writes non-empty pasteboard strings', () => {
  const { iosSwift } = loadSanitizerSources();
  const combined = iosSwift.map((entry) => entry.code).join('\n');

  // Positive anchors: clipboard wipe and TTS/VoiceOver stop
  assert.match(
    combined,
    /UIPasteboard\s*\.\s*general\s*\.\s*items\s*=\s*\[\s*\]/,
    'OSSanitizer must wipe UIPasteboard.general.items = []',
  );
  assert.match(
    combined,
    /AVSpeechSynthesizer|stopSpeaking/,
    'OSSanitizer must stop active AVSpeechSynthesizer TTS',
  );

  // Forbidden: writing non-empty strings into UIPasteboard.general
  for (const { file, code } of iosSwift) {
    assert.equal(
      /UIPasteboard\s*\.\s*general\s*\.\s*string\s*=\s*"[^"]+"/.test(code),
      false,
      `Forbidden non-empty UIPasteboard.general.string write found in ${file}`,
    );
  }
});

test('T2_FEAT10_06_PrivacyShieldOpaqueOnResignActiveWithoutTransparentLeak: Privacy shield activates on resign active with opaque cover and never transparent clear color', () => {
  const { all } = loadSanitizerSources();
  const combined = all.map((entry) => entry.code).join('\n');

  // Positive anchors: willResignActive notification/delegate & showPrivacyShield / hidePrivacyShield
  assert.match(
    combined,
    /willResignActive|applicationWillResignActive/,
    'Privacy shield must hook resign-active lifecycle event',
  );
  assert.match(
    combined,
    /showPrivacyShield/,
    'Privacy shield must implement showPrivacyShield',
  );
  assert.match(
    combined,
    /hidePrivacyShield/,
    'Privacy shield must implement hidePrivacyShield',
  );

  // Check sanitizer files do not use transparent .clear for privacy shield
  const sanitizerFiles = all.filter((entry) => /Sanitizer|PrivacyShield/i.test(entry.file));
  assert.ok(sanitizerFiles.length > 0, 'Expected dedicated Sanitizer/PrivacyShield source file');
  for (const { file, code } of sanitizerFiles) {
    assert.equal(
      /privacyShield[^\n]*backgroundColor\s*=\s*(?:UIColor)?\.clear\b/i.test(code),
      false,
      `Privacy shield in ${file} must be opaque, never .clear`,
    );
  }
});
