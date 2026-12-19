import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

import {
  assertExitNonZero,
  assertExitZero,
  loadFixtureText,
  resolveRepoPath,
  runCommand,
  withTempDir,
} from '../../lib/assertions.mjs';

test(
  'T1_FEAT15_04_LockfileGuardAcceptsCleanPodfileLock: check-kiosk-lockfile.mjs exits 0 on clean iOS Podfile.lock',
  async () => {
    const scriptPath = resolveRepoPath('scripts/check-kiosk-lockfile.mjs', { mustExist: true });
    const cleanPodfile = loadFixtureText('lockfiles/clean-Podfile.lock');

    await withTempDir(async (dir) => {
      const podfilePath = path.join(dir, 'Podfile.lock');
      fs.writeFileSync(podfilePath, cleanPodfile, 'utf8');

      const res = runCommand('node', [scriptPath, '--podfile-lock', podfilePath]);
      assertExitZero(res, 'check-kiosk-lockfile.mjs on clean Podfile.lock');
      const output = `${res.stdout}\n${res.stderr}`;
      assert.ok(
        !/violation|forbidden|failed/i.test(output) || /0\s+violation|pass|clean|ok/i.test(output),
        `Expected clean lockfile validation output, got:\n${output}`
      );
    }, 'kiosk-e2e-feat15-04-');
  }
);

test(
  'T1_FEAT15_05_LockfileGuardAcceptsCleanGradleLockfile: check-kiosk-lockfile.mjs exits 0 on clean Android gradle.lockfile',
  async () => {
    const scriptPath = resolveRepoPath('scripts/check-kiosk-lockfile.mjs', { mustExist: true });
    const cleanGradle = loadFixtureText('lockfiles/clean-gradle.lockfile');

    await withTempDir(async (dir) => {
      const gradlePath = path.join(dir, 'gradle.lockfile');
      fs.writeFileSync(gradlePath, cleanGradle, 'utf8');

      const res = runCommand('node', [scriptPath, '--gradle-lockfile', gradlePath]);
      assertExitZero(res, 'check-kiosk-lockfile.mjs on clean gradle.lockfile');
      const output = `${res.stdout}\n${res.stderr}`;
      assert.ok(
        !/violation|forbidden|failed/i.test(output) || /0\s+violation|pass|clean|ok/i.test(output),
        `Expected clean gradle.lockfile validation output, got:\n${output}`
      );
    }, 'kiosk-e2e-feat15-05-');
  }
);

test(
  'T1_FEAT15_06_LockfileGuardValidatesMultiFileAndFlagsForbiddenPod: check-kiosk-lockfile.mjs passes clean iOS+Android pair and exits non-zero when native MMKV pod is present',
  async () => {
    const scriptPath = resolveRepoPath('scripts/check-kiosk-lockfile.mjs', { mustExist: true });
    const cleanPodfile = loadFixtureText('lockfiles/clean-Podfile.lock');
    const cleanGradle = loadFixtureText('lockfiles/clean-gradle.lockfile');
    const poisonedMmkv = loadFixtureText('lockfiles/poisoned-mmkv-Podfile.lock');

    await withTempDir(async (dir) => {
      const podfilePath = path.join(dir, 'Podfile.lock');
      const gradlePath = path.join(dir, 'gradle.lockfile');
      const poisonedPath = path.join(dir, 'poisoned-Podfile.lock');

      fs.writeFileSync(podfilePath, cleanPodfile, 'utf8');
      fs.writeFileSync(gradlePath, cleanGradle, 'utf8');
      fs.writeFileSync(poisonedPath, poisonedMmkv, 'utf8');

      const cleanRes = runCommand('node', [
        scriptPath,
        '--podfile-lock',
        podfilePath,
        '--gradle-lockfile',
        gradlePath,
      ]);
      assertExitZero(cleanRes, 'check-kiosk-lockfile.mjs on clean Podfile.lock + gradle.lockfile');

      const poisonedRes = runCommand('node', [scriptPath, '--podfile-lock', poisonedPath]);
      assertExitNonZero(poisonedRes, 'check-kiosk-lockfile.mjs on poisoned MMKV Podfile.lock');
      const combined = `${poisonedRes.stdout}\n${poisonedRes.stderr}`;
      assert.match(
        combined,
        /MMKV|react-native-mmkv/i,
        `Expected CLI failure output to identify forbidden MMKV pod, got:\n${combined}`
      );
    }, 'kiosk-e2e-feat15-06-');
  }
);
