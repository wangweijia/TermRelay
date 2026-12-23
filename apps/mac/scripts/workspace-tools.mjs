import { execFile } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { constants, closeSync, fstatSync, lstatSync, openSync, readFileSync, readdirSync, realpathSync,
  renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const root = process.cwd();
const ignored = new Set(['node_modules', 'dist', 'build', 'target', 'vendor', 'Pods', '__pycache__']);
const visible = name => name && !name.startsWith('.') && !ignored.has(name)
  && !/\.(pem|key|p12|pfx|jks)$/i.test(name);

function resolve(path, create = false) {
  if (typeof path !== 'string' || !path || path.includes('\0')) throw new Error('Invalid project path');
  const parts = path.split('/');
  let file = root;
  for (const [i, part] of parts.entries()) {
    if (!visible(part)) throw new Error('Not a workspace path');
    file = join(file, part);
    if (create && i === parts.length - 1) break;
    if (lstatSync(file).isSymbolicLink() || !realpathSync(file).startsWith(root + '/')) {
      throw new Error('Links outside the workspace are not supported');
    }
  }
  return file;
}

function read(file) {
  const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1 || stat.size > 1024 * 1024) throw new Error('Not a single text file under 1 MiB');
    const bytes = readFileSync(fd);
    if (bytes.includes(0)) throw new Error('Binary file');
    const content = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
    return { content, mode: stat.mode & 0o777, revision: createHash('sha256').update(bytes).digest('hex') };
  } finally {
    closeSync(fd);
  }
}

function* files(directory) {
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    if (!visible(entry.name)) continue;
    const file = join(directory, entry.name);
    if (entry.isDirectory()) yield* files(file);
    else if (entry.isFile()) yield file;
  }
}

function search(args, text) {
  const matches = [];
  let index = 0, size = 0;
  for (const file of files(args.path && args.path !== '.' ? resolve(args.path) : root)) {
    if (index++ < args.offset) continue;
    if (index > args.offset + 2000 || matches.length >= 150 || size >= 12000) {
      return { matches, nextOffset: String(index - 1) };
    }
    const path = file.slice(root.length + 1);
    if (text) {
      const stat = lstatSync(file);
      if (stat.size > 1024 * 1024 || stat.nlink !== 1) continue;
      let content;
      try { content = read(file).content; }
      catch (error) {
        if (error.message === 'Binary file' || error.code === 'ERR_ENCODING_INVALID_ENCODED_DATA') continue;
        throw error;
      }
      if (!content.includes(text)) continue;
    }
    size += Buffer.byteLength(path);
    matches.push(path);
  }
  return { matches };
}

function runTests(signal) {
  // Project tests are untrusted. Never fall back to an unrestricted command.
  const profile = `(version 1)
    (deny default)
    (import "system.sb")
    (allow file-read-metadata)
    (allow file-read* (subpath (param "ROOT")) (literal (param "NODE"))
      (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share") (subpath "/dev"))
    (allow sysctl-read mach-lookup process-info* signal (target self))
    (allow process-exec (literal (param "NODE")))`;
  const node = realpathSync(process.execPath);
  const command = [
    '-D', `ROOT=${root}`, '-D', `NODE=${node}`, '-p', profile,
    node, '--experimental-permission', `--allow-fs-read=${root}`, '--experimental-test-isolation=none', '--test',
  ];
  return new Promise((resolve, reject) => {
    execFile('/usr/bin/sandbox-exec', command, {
      env: {}, timeout: 45000, killSignal: 'SIGKILL', maxBuffer: 512 * 1024, signal,
    }, (error, stdout, stderr) => {
      if (error && !Number.isInteger(error.code)) {
        reject(new Error(`Tests terminated: ${error.signal ?? error.code ?? 'unknown'}`));
        return;
      }
      resolve({ exitCode: error?.code ?? 0, output: (stdout + stderr).replaceAll(root, '<workspace>').slice(-6000) });
    });
  });
}

export function execute(name, args, signal) {
  const offset = Number(args.offset ?? 0);
  if (!Number.isSafeInteger(offset) || offset < 0) throw new Error('Invalid offset');
  switch (name) {
    case 'list_files': return search({ ...args, offset });
    case 'search_text':
      if (!args.text) throw new Error('Missing search text');
      return search({ ...args, offset }, args.text);
    case 'read_file': {
      const { revision, content } = read(resolve(args.path));
      let end = offset + 7000;
      if (/[\uD800-\uDBFF]/.test(content[end - 1])) end--;
      return { revision, content: content.slice(offset, end), nextOffset: end < content.length ? String(end) : undefined };
    }
    case 'create_file':
      writeFileSync(resolve(args.path, true), args.content, { flag: 'wx', mode: 0o600 });
      return { created: args.path };
    case 'edit_file': {
      const file = resolve(args.path);
      const { content, revision, mode } = read(file);
      if (args.revision !== revision) throw new Error('File changed; read it again');
      const index = content.indexOf(args.before);
      if (!args.before || index < 0 || index !== content.lastIndexOf(args.before)) throw new Error('Expected one match');
      const updated = content.replace(args.before, () => args.after);
      if (Buffer.byteLength(updated) > 1024 * 1024) throw new Error('File too large');
      const temporary = join(root, `.termrelay-${randomUUID()}`);
      writeFileSync(temporary, updated, { flag: 'wx', mode });
      try {
        if (read(file).revision !== revision) throw new Error('File changed; read it again');
        renameSync(temporary, file);
      } catch (error) {
        unlinkSync(temporary);
        throw error;
      }
      return { edited: args.path };
    }
    case 'run_tests': return runTests(signal);
    default: throw new Error('Unsupported workspace tool');
  }
}
