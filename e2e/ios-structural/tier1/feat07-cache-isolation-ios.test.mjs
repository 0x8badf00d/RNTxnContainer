import test from 'node:test';
import assert from 'node:assert/strict';

import {
  listFilesRecursive,
  readRepoFile,
  stripCStyleComments,
} from '../../lib/ios-inspector.mjs';

test(
  'T1_FEAT07_06_InternalNoStoreAndPublicCDNDiskURLCacheIsolation: Sources/KioskIOS suppresses URLCache for internal domains and isolates disk URLCache for public asset CDNs',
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

    assert.ok(
      /urlCache\s*=\s*nil/.test(combined) ||
        /URLCache\s*\(\s*memoryCapacity:\s*0\s*,\s*diskCapacity:\s*0/.test(combined),
      'Internal customer URLSessionConfiguration must disable URLCache (urlCache = nil or 0/0 capacity)'
    );
    assert.ok(
      /requestCachePolicy\s*=\s*\.reloadIgnoringLocal(?:AndRemote)?CacheData/.test(combined),
      'Internal customer URLSessionConfiguration must set requestCachePolicy = .reloadIgnoringLocalCacheData (or LocalAndRemote)'
    );
    assert.ok(
      /willCacheResponse|no-store/i.test(combined),
      'Sources/KioskIOS must suppress URLCache storage (willCacheResponse -> nil) or enforce Cache-Control: no-store on internal domains'
    );
    assert.match(
      combined,
      /\bURLCache\s*\(/,
      'Sources/KioskIOS must configure a dedicated disk URLCache instance for unauthenticated public CDN assets'
    );
    assert.ok(
      /httpShouldSetCookies\s*=\s*false/.test(combined),
      'Public CDN URLSessionConfiguration must also disable cookies (httpShouldSetCookies = false)'
    );
  }
);
