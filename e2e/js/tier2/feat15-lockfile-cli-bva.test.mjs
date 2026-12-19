import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
  FIXTURES_DIR,
  assertExitNonZero,
  assertExitZero,
  loadFixtureText,
  resolveRepoPath,
  runCommand,
  withTempDir,
} from '../../lib/assertions.mjs';

function getLockfileCliPath() {
  return resolveRepoPath('scripts/check-kiosk-lockfile.mjs', { mustExist: true });
}

test('T2_FEAT15_04_LockfileCliRejectsPoisonedPodfileLockDirectAndTransitivePods: check-kiosk-lockfile rejects direct and transitive forbidden pods in Podfile.lock while accepting clean baseline', async () => {
  const cliPath = getLockfileCliPath();
  const cleanPod = path.join(FIXTURES_DIR, 'lockfiles', 'clean-Podfile.lock');

  const cleanRes = runCommand(process.execPath, [cliPath, '--podfile-lock', cleanPod]);
  assertExitZero(cleanRes, 'Clean Podfile.lock baseline');

  const poisonedFixtures = [
    'poisoned-async-storage-Podfile.lock',
    'poisoned-mmkv-Podfile.lock',
    'poisoned-cookies-Podfile.lock',
    'poisoned-sqlite-Podfile.lock',
    'poisoned-webview-Podfile.lock',
  ];

  for (const name of poisonedFixtures) {
    const filePath = path.join(FIXTURES_DIR, 'lockfiles', name);
    const res = runCommand(process.execPath, [cliPath, '--podfile-lock', filePath]);
    assertExitNonZero(res, `Poisoned Podfile.lock (${name})`);
  }

  // Transitive pod only appearing nested under another pod in PODS section
  await withTempDir(async (tempDir) => {
    const cleanText = loadFixtureText('lockfiles/clean-Podfile.lock');
    const transitiveText = cleanText.replace(
      '  - Yoga (0.0.0)',
      '  - ThirdPartyWrapper (1.0.0):\n    - RNCAsyncStorage (= 2.0.0)\n  - Yoga (0.0.0)',
    );
    const transitivePath = path.join(tempDir, 'Podfile.lock');
    fs.writeFileSync(transitivePath, transitiveText, 'utf8');

    const res = runCommand(process.execPath, [cliPath, '--podfile-lock', transitivePath]);
    assertExitNonZero(res, 'Transitive forbidden pod RNCAsyncStorage');
  });
});

test('T2_FEAT15_05_LockfileCliRejectsPoisonedGradleLockfileAndSingleArtifactVariants: check-kiosk-lockfile rejects poisoned-gradle.lockfile and single forbidden Gradle artifacts while accepting clean baseline', async () => {
  const cliPath = getLockfileCliPath();
  const cleanGradle = path.join(FIXTURES_DIR, 'lockfiles', 'clean-gradle.lockfile');
  const poisonedGradle = path.join(FIXTURES_DIR, 'lockfiles', 'poisoned-gradle.lockfile');

  assertExitZero(
    runCommand(process.execPath, [cliPath, '--gradle-lockfile', cleanGradle]),
    'Clean gradle.lockfile baseline',
  );
  assertExitNonZero(
    runCommand(process.execPath, [cliPath, '--gradle-lockfile', poisonedGradle]),
    'Poisoned gradle.lockfile',
  );

  // Single-artifact isolation checks for each forbidden Gradle module family
  const singleForbiddenLines = [
    'com.opengineering:op-sqlite:9.0.0=releaseRuntimeClasspath',
    'com.margelo:react-native-quick-sqlite:8.2.0=releaseRuntimeClasspath',
    'com.reactnativecommunity.cookies:react-native-cookies:6.2.1=releaseRuntimeClasspath',
    'io.github.react-native-async-storage:async-storage:2.1.0=releaseRuntimeClasspath',
    'com.tencent:mmkv:1.3.9=releaseRuntimeClasspath',
    'com.reactnativecommunity:react-native-webview:13.12.2=releaseRuntimeClasspath',
  ];

  const baseGradle = loadFixtureText('lockfiles/clean-gradle.lockfile');
  await withTempDir(async (tempDir) => {
    for (let i = 0; i < singleForbiddenLines.length; i += 1) {
      const candidate = path.join(tempDir, `single-${i}.lockfile`);
      fs.writeFileSync(candidate, `${baseGradle}\n${singleForbiddenLines[i]}\n`, 'utf8');
      const res = runCommand(process.execPath, [cliPath, '--gradle-lockfile', candidate]);
      assertExitNonZero(res, `Single forbidden Gradle artifact: ${singleForbiddenLines[i]}`);
    }
  });
});

test('T2_FEAT15_06_LockfileCliMissingFileEmptyFileAndInvalidArgsBoundaries: check-kiosk-lockfile fails cleanly on missing files and unknown flags and handles empty/comment-only lockfiles without crashing', async () => {
  const cliPath = getLockfileCliPath();

  await withTempDir(async (tempDir) => {
    // Missing Podfile.lock fails non-zero cleanly
    const missingPath = path.join(tempDir, 'does-not-exist-Podfile.lock');
    const missingRes = runCommand(process.execPath, [cliPath, '--podfile-lock', missingPath]);
    assertExitNonZero(missingRes, 'Missing Podfile.lock');

    // Unknown flag fails non-zero cleanly
    const unknownFlagRes = runCommand(process.execPath, [cliPath, '--totally-unknown-flag']);
    assertExitNonZero(unknownFlagRes, 'Unknown CLI flag');

    // Empty and comment-only gradle.lockfile must handle gracefully without crashing
    const emptyGradle = path.join(tempDir, 'empty-gradle.lockfile');
    fs.writeFileSync(emptyGradle, '', 'utf8');
    const emptyRes = runCommand(process.execPath, [cliPath, '--gradle-lockfile', emptyGradle]);
    assert.equal(emptyRes.error, null, 'Empty gradle.lockfile must not fail to spawn');
    assert.equal(emptyRes.signal, null, 'Empty gradle.lockfile must not crash with signal');
    assert.ok(
      emptyRes.status === 0 || emptyRes.status === 2,
      `Empty gradle.lockfile must exit 0 (clean) or 2 (invalid/empty lockfile), got ${emptyRes.status}`,
    );

    const commentsOnlyGradle = path.join(tempDir, 'comments-gradle.lockfile');
    fs.writeFileSync(
      commentsOnlyGradle,
      '# Comment-only Gradle lockfile\n# No dependencies present\n',
      'utf8',
    );
    const commentRes = runCommand(process.execPath, [cliPath, '--gradle-lockfile', commentsOnlyGradle]);
    assert.equal(commentRes.error, null, 'Comment-only gradle.lockfile must not fail to spawn');
    assert.equal(commentRes.signal, null, 'Comment-only gradle.lockfile must not crash with signal');
    assert.ok(
      commentRes.status === 0 || commentRes.status === 2,
      `Comment-only gradle.lockfile must exit 0 (clean) or 2 (invalid/empty lockfile), got ${commentRes.status}`,
    );
  });
});
