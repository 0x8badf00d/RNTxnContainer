import test from 'node:test';
import assert from 'node:assert/strict';

import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

function loadStrippedKioskIOSSwift() {
  const files = listFilesRecursive('Sources/KioskIOS', ['.swift']).filter(
    (f) => !f.endsWith('Anchor.swift')
  );
  assert.ok(
    files.length > 0,
    'Expected non-anchor Swift implementation files under Sources/KioskIOS'
  );
  return files
    .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
    .join('\n');
}

test(
  'T1_FEAT10_01_UITextInputTraitsAndIOS17_18Sanitization: Sources/KioskIOS enforces all 8 UITextInputTraits plus iOS 17 inlinePredictionType and iOS 18 writingToolsBehavior',
  () => {
    const combined = loadStrippedKioskIOSSwift();

    assert.match(combined, /autocorrectionType\s*=\s*\.no\b/, 'Must enforce autocorrectionType = .no');
    assert.match(combined, /spellCheckingType\s*=\s*\.no\b/, 'Must enforce spellCheckingType = .no');
    assert.match(combined, /smartQuotesType\s*=\s*\.no\b/, 'Must enforce smartQuotesType = .no');
    assert.match(combined, /smartDashesType\s*=\s*\.no\b/, 'Must enforce smartDashesType = .no');
    assert.match(
      combined,
      /smartInsertDeleteType\s*=\s*\.no\b/,
      'Must enforce smartInsertDeleteType = .no'
    );
    assert.match(combined, /textContentType\s*=\s*nil\b/, 'Must enforce textContentType = nil');
    assert.match(
      combined,
      /leadingBarButtonGroups\s*=\s*\[\s*\]/,
      'Must clear inputAssistantItem.leadingBarButtonGroups = []'
    );
    assert.match(
      combined,
      /trailingBarButtonGroups\s*=\s*\[\s*\]/,
      'Must clear inputAssistantItem.trailingBarButtonGroups = []'
    );
    assert.match(
      combined,
      /#available\s*\(\s*iOS\s+17(?:\.0)?\s*,\s*\*\s*\)/,
      'Must guard iOS 17 inlinePredictionType with #available(iOS 17.0, *)'
    );
    assert.match(
      combined,
      /inlinePredictionType\s*=\s*\.no\b/,
      'Must enforce inlinePredictionType = .no on iOS 17+'
    );
    assert.match(
      combined,
      /#available\s*\(\s*iOS\s+18(?:\.0)?\s*,\s*\*\s*\)/,
      'Must guard iOS 18 writingToolsBehavior with #available(iOS 18.0, *)'
    );
    assert.match(
      combined,
      /writingToolsBehavior\s*=\s*\.none\b/,
      'Must enforce writingToolsBehavior = .none on iOS 18+'
    );
  }
);

test(
  'T1_FEAT10_02_FabricTextInputHookObjCARCSyntax: ios/KioskReactNative implements RCTTextInputComponentView hygiene hook and passes clang++ ARC check',
  () => {
    const objcFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.mm']);
    const hookFiles = objcFiles.filter((f) => /FabricTextInputHook/i.test(f));
    assert.ok(
      hookFiles.length > 0,
      'Expected KioskFabricTextInputHook.{h,mm} under ios/KioskReactNative'
    );

    const combinedObjC = hookFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'objc' }))
      .join('\n');

    assert.ok(
      /RCTTextInputComponentView|UITextField|UITextView/.test(combinedObjC),
      'KioskFabricTextInputHook must target RCTTextInputComponentView / UITextField / UITextView'
    );
    assert.match(
      combinedObjC,
      /\bUITextAutocorrectionTypeNo\b/,
      'Fabric text input hook must enforce UITextAutocorrectionTypeNo'
    );
    assert.match(
      combinedObjC,
      /\bUITextSpellCheckingTypeNo\b/,
      'Fabric text input hook must enforce UITextSpellCheckingTypeNo'
    );
    assert.match(
      combinedObjC,
      /\bUITextInlinePredictionTypeNo\b/,
      'Fabric text input hook must enforce UITextInlinePredictionTypeNo (iOS 17+)'
    );
    assert.match(
      combinedObjC,
      /\bUIWritingToolsBehaviorNone\b/,
      'Fabric text input hook must enforce UIWritingToolsBehaviorNone (iOS 18+)'
    );

    const hookMmFiles = hookFiles.filter((f) => f.endsWith('.mm'));
    assert.ok(hookMmFiles.length > 0, 'Expected KioskFabricTextInputHook.mm');
    const clangRes = checkObjCSyntaxViaClang(hookMmFiles, 'Tests/ObjCStubHeaders', {
      extraIncludeRelDirs: ['ios/KioskReactNative'],
    });
    assert.equal(
      clangRes.ok,
      true,
      `clang++ ARC syntax check failed for KioskFabricTextInputHook.mm:\n${JSON.stringify(clangRes.results, null, 2)}`
    );
  }
);

test(
  'T1_FEAT10_03_ThirdPartyKeyboardExtensionBlocked: iOS AppDelegate blocks third-party keyboards via shouldAllowExtensionPointIdentifier',
  () => {
    const rnSwiftFiles = listFilesRecursive('ios/KioskReactNative', ['.swift']);
    const iosSwiftFiles = listFilesRecursive('Sources/KioskIOS', ['.swift']).filter(
      (f) => !f.endsWith('Anchor.swift')
    );
    const allFiles = [...rnSwiftFiles, ...iosSwiftFiles];
    assert.ok(
      allFiles.length > 0,
      'Expected Swift files under ios/KioskReactNative and Sources/KioskIOS'
    );

    const combined = allFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');

    assert.match(
      combined,
      /shouldAllowExtensionPointIdentifier\b[^}]*\.keyboard\b[^}]*return\s+false\b/,
      'application(_:shouldAllowExtensionPointIdentifier:) must check .keyboard and return false within the method body to block 3rd-party keyboard extensions'
    );
  }
);

test(
  'T1_FEAT10_04_OpaqueBackgroundPrivacyShield: Sources/KioskIOS implements opaque privacy shield on willResignActive to prevent app-switcher PII snapshots',
  () => {
    const combined = loadStrippedKioskIOSSwift();

    assert.match(combined, /\bOSSanitizer\b/, 'Sources/KioskIOS must conform to OSSanitizer');
    assert.match(combined, /func\s+showPrivacyShield\s*\(/, 'Must implement showPrivacyShield()');
    assert.match(combined, /func\s+hidePrivacyShield\s*\(/, 'Must implement hidePrivacyShield()');
    assert.ok(
      /isOpaque\s*=\s*true|backgroundColor|UIVisualEffectView/.test(combined),
      'Privacy shield must present an opaque UIView/UIWindow overlay'
    );
    assert.ok(
      /willResignActiveNotification|applicationWillResignActive/.test(combined),
      'Privacy shield must be triggered on willResignActive'
    );
    assert.ok(
      /didBecomeActiveNotification|applicationDidBecomeActive/.test(combined),
      'Privacy shield must be dismissed on didBecomeActive'
    );
  }
);

test(
  'T1_FEAT10_05_UIPasteboardClearOnReset: Sources/KioskIOS clears UIPasteboard.general on customer reset and associate logout',
  () => {
    const combined = loadStrippedKioskIOSSwift();

    assert.match(combined, /func\s+clearClipboard\s*\(/, 'OSSanitizer must implement clearClipboard()');
    assert.match(combined, /UIPasteboard\.general/, 'clearClipboard() must reference UIPasteboard.general');
    assert.ok(
      /UIPasteboard\.general\.items\s*=\s*\[\s*\]|UIPasteboard\.general\.string\s*=\s*""|UIPasteboard\.general\.setItems\s*\(\s*\[\s*\]/.test(
        combined
      ),
      'clearClipboard() must explicitly wipe UIPasteboard.general contents'
    );
    assert.match(
      combined,
      /func\s+captureClipboardHasContent\s*\(/,
      'KioskFilesystemSandboxInspector must implement captureClipboardHasContent()'
    );
  }
);

test(
  'T1_FEAT10_06_TTSSpeechAndVoiceOverHygiene: Sources/KioskIOS stops AVSpeechSynthesizer and observes UIAccessibility.isVoiceOverRunning',
  () => {
    const combined = loadStrippedKioskIOSSwift();

    assert.ok(
      /\bimport\s+AVFoundation\b|\bimport\s+AVFAudio\b/.test(combined),
      'Sources/KioskIOS must import AVFoundation or AVFAudio for TTS sanitization'
    );
    assert.match(
      combined,
      /func\s+stopSpeechSynthesis\s*\(/,
      'OSSanitizer must implement stopSpeechSynthesis()'
    );
    assert.ok(
      /stopSpeaking\s*\(\s*at:\s*\.immediate\s*\)|UIAccessibility\.post\s*\(\s*notification:\s*\.announcement/.test(
        combined
      ),
      'stopSpeechSynthesis() must stop AVSpeechSynthesizer immediately and/or silence VoiceOver announcements'
    );
    assert.match(
      combined,
      /UIAccessibility\.isVoiceOverRunning/,
      'OSSanitizer.isScreenReaderActive must read UIAccessibility.isVoiceOverRunning'
    );
    assert.match(
      combined,
      /UIAccessibility\.voiceOverStatusDidChangeNotification/,
      'OSSanitizer.observeScreenReaderChanges must observe UIAccessibility.voiceOverStatusDidChangeNotification'
    );
  }
);
