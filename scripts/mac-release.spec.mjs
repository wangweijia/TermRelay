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
  const script = join(root, 'scripts', 'build-mac-release.sh');
  await mkdir(join(root, 'scripts'));
  await copyFile(new URL('./build-mac-release.sh', import.meta.url), script);
  for (const command of ['codesign', 'ditto', 'hdiutil', 'iconutil', 'ninja', 'plutil', 'security', 'sips', 'xattr']) {
    await writeFile(join(bin, command), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  }
  await writeFile(join(bin, 'cmake'), `#!/bin/sh
if [ "$1" = --build ]; then
  mkdir -p "$2"
  printf '#!/bin/sh\\nexit 0\\n' > "$2/termrelay-peer"
  chmod 755 "$2/termrelay-peer"
fi
`, { mode: 0o755 });
  await writeFile(join(bin, 'xcode-select'), '#!/bin/sh\necho /fixture/Xcode.app/Contents/Developer\n', { mode: 0o755 });
  await writeFile(join(bin, 'xcrun'), `#!/bin/sh
if [ "$1" = --find ]; then echo "$FIXTURE/bin/metal"; fi
`, { mode: 0o755 });
  await writeFile(join(bin, 'metal'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  await writeFile(join(bin, 'swift'), `#!/bin/sh
case "$*" in
  *--show-bin-path*)
    echo show-bin-path >> "$FIXTURE/calls"
    [ "$MODE" = mismatch ] || exit 42
    echo "$FIXTURE/bin"
    exit 0
    ;;
esac
echo "$1" >> "$FIXTURE/calls"
if [ "$MODE" = mismatch ]; then
  exit 0
elif [ "$1" = package ]; then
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
  await writeFile(join(root, 'scripts', 'setup-mac-local-signing.sh'), `#!/bin/sh
echo setup-signing >> "$FIXTURE/calls"
`, { mode: 0o755 });
  await writeFile(join(bin, 'security'), `#!/bin/sh
if [ "$MODE" != bootstrap ] && [ "$MODE" != missing ]; then
  echo '1) AABB "TermRelay Local Code Signing"'
fi
`, { mode: 0o755 });
  await writeFile(join(bin, 'plutil'), `#!/bin/sh
if [ "$1" = -extract ]; then
  case "$4" in "$FIXTURE/"*) echo com.termrelay.mac ;; *) echo com.fixture.other ;; esac
fi
`, { mode: 0o755 });
  await writeFile(join(bin, 'codesign'), `#!/bin/sh
case "$1" in
  -dv) echo Signature=local >&2 ;;
  -dr-) echo 'designated => identifier "com.termrelay.mac" and anchor H"AABB"' >&2 ;;
  --force)
    for target do :; done
    [ -x "$target/Contents/Helpers/termrelay-peer" ] || exit 19
    echo "sign $6" >> "$FIXTURE/calls"
    ;;
  --verify)
    if [ "$2" = --test-requirement ]; then
      echo "$3" >> "$FIXTURE/calls"
      exit 1
    fi
    ;;
esac
`, { mode: 0o755 });
  if (mode === 'missing' || mode === 'mismatch') {
    const installed = join(root, 'Applications', 'TermRelay.app', 'Contents');
    await mkdir(installed, { recursive: true });
    await writeFile(join(installed, 'Info.plist'), '');
  }
  if (mode === 'mismatch') {
    const iconDir = join(root, 'apps', 'mac', 'packaging', 'AppIcon');
    await mkdir(iconDir, { recursive: true });
    await writeFile(join(iconDir, 'TermRelay-AppIcon-1024.png'), '');
    await writeFile(join(bin, 'TermRelay'), '', { mode: 0o755 });
  }
  await writeFile(join(root, 'calls'), '');
  const result = spawnSync('bash', [script, '--allow-dirty', ...args], {
    env: { ...process.env, HOME: root, PATH: `${bin}:${process.env.PATH}`, FIXTURE: root, MODE: mode, TERMRELAY_SIGNING_IDENTITY: '' },
    encoding: 'utf8',
    timeout: 10_000,
  });
  const calls = (await readFile(join(root, 'calls'), 'utf8')).trim();
  return { ...result, calls: calls ? calls.split('\n') : [] };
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

test('macOS release bootstraps local signing when no prior signed app exists', async t => {
  const result = await build(t, 'bootstrap');
  assert.equal(result.status, 42);
  assert.deepEqual(result.calls, ['setup-signing', 'build', 'package', 'build', 'show-bin-path']);
});

test('macOS release does not generate a replacement identity for an installed signed app', async t => {
  const result = await build(t, 'missing');
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Restore the original identity/);
  assert.deepEqual(result.calls, []);
});

test('macOS release rejects ad-hoc signing', async t => {
  const result = await build(t, 'stale', '--signing-identity', '-');
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Ad-hoc signing is not supported/);
  assert.deepEqual(result.calls, []);
});

test('macOS release rejects a signature that would lose the installed app identity', async t => {
  const result = await build(t, 'mismatch');
  assert.equal(result.status, 1);
  assert.match(result.stderr, /does not match the installed app's signing requirement/);
  assert.deepEqual(result.calls, [
    'build',
    'show-bin-path',
    'sign TermRelay Local Code Signing',
    '=identifier "com.termrelay.mac" and anchor H"AABB"',
  ]);
});
