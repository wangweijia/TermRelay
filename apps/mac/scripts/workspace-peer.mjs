import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { execute } from './workspace-tools.mjs';

const [, , mode, executable] = process.argv;
const limit = 48 * 1024;
const input = createInterface({ input: process.stdin });

function send(frame) {
  const line = JSON.stringify(frame);
  if (Buffer.byteLength(line) > limit) throw new Error('消息过长，请缩小操作范围。');
  process.stdout.write(line + '\n');
}

async function project() {
  const lifetime = new AbortController();
  input.once('close', () => lifetime.abort());
  for await (const line of input) {
    if (lifetime.signal.aborted) break;
    const { type, turnId, callId, name, arguments: args } = JSON.parse(line);
    if (type !== 'copilot.tool') throw new Error('Unexpected workspace frame');
    const frame = { type: 'copilot.result', turnId, callId };
    try {
      send({ ...frame, result: await execute(name, args, lifetime.signal) });
    } catch (error) {
      send({ ...frame, error: error.message.replaceAll(process.cwd(), '<workspace>').slice(0, 512) });
    }
  }
}

async function host() {
  const temp = mkdtempSync('/tmp/tr-agent-');
  const directory = join(temp, 'empty');
  const path = join(temp, 'mcp.sock');
  const session = randomUUID();
  const bridge = fileURLToPath(new URL('./workspace-mcp.mjs', import.meta.url));
  const config = { mcpServers: { termrelay: {
    type: 'local', command: process.execPath, args: [bridge, path], tools: ['*'],
  } } };
  let child, turnId, pending;
  const server = createServer({ allowHalfOpen: true }, socket => {
    let body = '';
    socket.setEncoding('utf8');
    socket.setTimeout(95000, () => socket.destroy());
    socket.on('error', () => socket.destroy());
    socket.on('close', () => { if (pending?.socket === socket) pending = undefined; });
    socket.on('data', chunk => {
      body += chunk;
      if (body.length > limit) socket.destroy();
    });
    socket.on('end', () => {
      try {
        if (!child || pending) throw new Error('Workspace not ready');
        const { name, arguments: args } = JSON.parse(body);
        const callId = randomUUID().toUpperCase();
        send({ type: 'copilot.tool', turnId, callId, name, arguments: args });
        pending = { callId, socket };
      } catch (error) {
        socket.end(JSON.stringify({ error: error.message }));
      }
    });
  });
  function stop() {
    pending?.socket.destroy();
    if (child?.pid) {
      try { process.kill(-child.pid, 'SIGKILL'); }
      catch (error) { if (error.code !== 'ESRCH') throw error; }
    }
    server.close();
    rmSync(temp, { recursive: true, force: true });
  }
  process.on('SIGTERM', () => { stop(); process.exit(0); });
  try {
    mkdirSync(directory);
    server.listen(path);
    await once(server, 'listening');
    for await (const line of input) {
      const frame = JSON.parse(line);
      if (frame.type === 'copilot.result') {
        if (pending && frame.turnId === turnId && frame.callId === pending.callId) {
          pending.socket.end(JSON.stringify({ result: frame.result, error: frame.error }));
          pending = undefined;
        }
        continue;
      }
      if (frame.type !== 'copilot.prompt' || child) throw new Error('Unexpected prompt');
      turnId = frame.turnId;
      const prompt = 'The project is on another Mac. Use ONLY termrelay MCP tools for project operations. '
        + 'Use relative paths, read applicable AGENTS.md, and report tool failures. Do not use the host directory.\n'
        + frame.text;
      child = spawn(executable, [
        '--disable-builtin-mcps', '--no-custom-instructions', '--no-auto-update', '--sync-session=off',
        '--additional-mcp-config', JSON.stringify(config), '--excluded-tools', 'bash,view,edit,create,glob,grep,task',
        '--allow-tool=termrelay', '--session-id', session, '--silent', '--stream', 'off', '-p', prompt,
      ], { cwd: directory, detached: true, stdio: ['ignore', 'pipe', 'ignore'] });
      let output = '';
      child.stdout.setEncoding('utf8').on('data', chunk => {
        if (output.length <= 65536) output += chunk;
      });
      child.on('error', error => { console.error(error.code); });
      child.once('close', code => {
        child = undefined;
        pending?.socket.destroy();
        pending = undefined;
        if (code !== 0 || !output.trim()) {
          send({ type: 'copilot.error', turnId, text: `远端 Copilot 未完成请求（${code}），请检查登录、额度和 CLI 版本。` });
        } else {
          if (output.length > 65536) output = output.slice(0, 65536) + '\n[回复过长，已截断]';
          for (let i = 0; i < output.length;) {
            let end = i + 4096;
            if (/[\uD800-\uDBFF]/.test(output[end - 1])) end--;
            send({ type: 'copilot.output', turnId, text: output.slice(i, end) });
            i = end;
          }
          send({ type: 'copilot.done', turnId });
        }
      });
    }
  } finally {
    stop();
  }
}

if (mode === 'host') await host();
else if (mode === 'project') await project();
else throw new Error('Expected host or project');
