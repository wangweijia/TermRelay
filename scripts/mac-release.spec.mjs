import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

async function build(t, mode, ...args) {
  const root = await mkdtemp(join(tmpdir(), 'termrelay-mac-release-test-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const bin = join(root, 'bin');
  await mkdir(bin);
  const script = join(root, 'build-mac-release.sh');
  await copyFile(new URL('./build-mac-release.sh', import.meta.url), script);
  for (const command of ['codesign', 'ditto', 'hdiutil', 'iconutil', 'plutil', 'security', 'sips', 'xattr']) {
    await writeFile(join(bin, command), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  }
  await writeFile(join(bin, 'xcode-select'), '#!/bin/sh\necho /fixture/Xcode.app/Contents/Developer\n', { mode: 0o755 });
  await writeFile(join(bin, 'xcrun'), `#!/bin/sh
if [ "$1" = --find ]; then echo "$FIXTURE/bin/metal"; fi
`, { mode: 0o755 });
  await writeFile(join(bin, 'metal'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  await writeFile(join(bin, 'swift'), `#!/bin/sh
case "$*" in *--show-bin-path*) echo show-bin-path >> "$FIXTURE/calls"; exit 42 ;; esac
echo "$1" >> "$FIXTURE/calls"
if [ "$1" = package ]; then
  [ "$4" = clean ] || exit 99
  touch "$FIXTURE/cleaned"
elif [ "$MODE" = unrelated ]; then
  echo 'error: source failed to compile' >&2
  exit 17
elif [ "$MODE" = persistent ] || [ ! -f "$FIXTURE/cleaned" ]; then
  echo "error: unable to spawn process '/old-mount/Metal.xctoolchain/usr/bin/metal' (No such file or directory)" >&2
  exit 18
fi
`, { mode: 0o755 });
  const result = spawnSync('bash', [script, '--allow-dirty', ...args], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, FIXTURE: root, MODE: mode, TERMRELAY_SIGNING_IDENTITY: '-' },
    encoding: 'utf8',
    timeout: 10_000,
  });
  return { ...result, calls: (await readFile(join(root, 'calls'), 'utf8')).trim().split('\n') };
}

test('macOS release cleans and retries a stale Metal build before packaging', async t => {
  const result = await build(t, 'stale');
  assert.equal(result.status, 42);
  assert.deepEqual(result.calls, ['build', 'package', 'build', 'show-bin-path']);
});

test('macOS release also recovers from a stale Metal path during optional tests', async t => {
  const result = await build(t, 'stale', '--run-tests');
  assert.equal(result.status, 42);
  assert.deepEqual(result.calls, ['test', 'package', 'test', 'build', 'show-bin-path']);
});

test('macOS release retries at most once and propagates a persistent failure', async t => {
  const result = await build(t, 'persistent');
  assert.equal(result.status, 18);
  assert.deepEqual(result.calls, ['build', 'package', 'build']);
});

test('macOS release does not clean after unrelated failures', async t => {
  const result = await build(t, 'unrelated');
  assert.equal(result.status, 17);
  assert.deepEqual(result.calls, ['build']);
});
