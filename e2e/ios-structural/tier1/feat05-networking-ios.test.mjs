import test from 'node:test';
import assert from 'node:assert/strict';

import {
  checkObjCSyntaxViaClang,
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT05_05_SplitURLSessionsAndDefenseInDepthURLProtocol: Sources/KioskIOS implements 3-way split URLSessions with NO_COOKIES and KioskURLProtocol without global registration',
  () => {
    const files = listFilesRecursive('Sources/KioskIOS', ['.swift']).filter(
      (f) => !f.endsWith('Anchor.swift')
    );
    assert.ok(
      files.length > 0,
      'Expected non-anchor Swift implementation files under Sources/KioskIOS'
    );

    const combined = files
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'swift' }))
      .join('\n');

    assert.match(
      combined,
      /URLSessionConfiguration\.ephemeral\b/,
      'Sources/KioskIOS must use URLSessionConfiguration.ephemeral for control-plane & internal customer sessions'
    );
    assert.ok(
      /httpShouldSetCookies\s*=\s*false/.test(combined) ||
        /httpCookieAcceptPolicy\s*=\s*\.never/.test(combined),
      'Split URLSessionConfiguration must disable cookies (httpShouldSetCookies = false / httpCookieAcceptPolicy = .never)'
    );
    assert.match(
      combined,
      /:\s*URLProtocol\b/,
      'Sources/KioskIOS must define a defense-in-depth URLProtocol subclass (KioskURLProtocol)'
    );
    assert.match(
      combined,
      /\bprotocolClasses\b/,
      'KioskURLProtocol must be attached per-session via URLSessionConfiguration.protocolClasses'
    );
    assert.doesNotMatch(
      combined,
      /URLProtocol\.registerClass\s*\(/,
      'KioskURLProtocol must NEVER call global URLProtocol.registerClass(...)'
    );
    assert.ok(
      /\bDomainAllowlistPolicy\b|\bCustomerNetworkPolicyEngine\b|\bReplayableBodyClassifier\b/.test(
        combined
      ),
      'iOS networking layer must integrate DomainAllowlistPolicy / CustomerNetworkPolicyEngine / ReplayableBodyClassifier'
    );
  }
);

test(
  'T1_FEAT05_06_RNHTTPRequestHandlerAndNetworkHook: ios/KioskReactNative implements high-priority RCTURLRequestHandler and custom URLSessionConfiguration provider',
  () => {
    const headerAndMmFiles = listFilesRecursive('ios/KioskReactNative', ['.h', '.mm']);
    assert.ok(
      headerAndMmFiles.length > 0,
      'Expected Objective-C++ (.h/.mm) files under ios/KioskReactNative'
    );

    const combinedObjC = headerAndMmFiles
      .map((f) => stripCStyleComments(readRepoFile(f), { language: 'objc' }))
      .join('\n');

    assert.match(
      combinedObjC,
      /\bRCTURLRequestHandler\b/,
      'ios/KioskReactNative must implement RCTURLRequestHandler'
    );
    assert.match(
      combinedObjC,
      /\bhandlerPriority\b/,
      'RCTURLRequestHandler must implement handlerPriority'
    );
    assert.match(
      combinedObjC,
      /\bcanHandleRequest:/,
      'RCTURLRequestHandler must implement canHandleRequest:'
    );
    assert.match(
      combinedObjC,
      /\bsendRequest:/,
      'RCTURLRequestHandler must implement sendRequest:withDelegate:'
    );
    assert.match(
      combinedObjC,
      /\bcancelRequest:/,
      'RCTURLRequestHandler must implement cancelRequest:'
    );
    assert.match(
      combinedObjC,
      /\bRCTSetCustomNSURLSessionConfigurationProvider\b/,
      'ios/KioskReactNative must install RCTSetCustomNSURLSessionConfigurationProvider'
    );

    const netMmFiles = headerAndMmFiles.filter(
      (f) => f.endsWith('.mm') && /(HTTPRequestHandler|NetworkHook)/i.test(f)
    );
    assert.ok(
      netMmFiles.length > 0,
      'Expected KioskHTTPRequestHandler.mm / KioskNetworkHook.mm under ios/KioskReactNative'
    );

    const clangRes = checkObjCSyntaxViaClang(netMmFiles, 'Tests/ObjCStubHeaders', {
      extraIncludeRelDirs: ['ios/KioskReactNative'],
    });
    assert.equal(
      clangRes.ok,
      true,
      `clang++ ARC syntax check failed for network .mm files:\n${JSON.stringify(clangRes.results, null, 2)}`
    );
  }
);
