import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const live = process.argv[2] === '--copilot';
if (process.argv.length !== (live ? 3 : 2)) throw new Error('Usage: probe-workspace-mcp.mjs [--copilot]');
const bridge = fileURLToPath(new URL('./workspace-mcp.mjs', import.meta.url));
const temp = mkdtempSync('/tmp/tr-mcp-');
const host = join(temp, 'agent');
const root = join(temp, 'project');
const socketPath = join(temp, 'workspace.sock');
const trace = [];

const original = process.cwd();
mkdirSync(root);
process.chdir(root);
const { execute } = await import('./workspace-tools.mjs');

const server = createServer({ allowHalfOpen: true }, socket => {
  let input = '';
  socket.setEncoding('utf8');
  socket.on('data', chunk => {
    input += chunk;
    if (input.length > 256 * 1024) socket.destroy();
  });
  socket.on('error', error => console.error(error.message));
  socket.on('end', async () => {
    try {
      const { name, arguments: args } = JSON.parse(input);
      const result = await execute(name, args);
      trace.push({ name, exitCode: result.exitCode });
      socket.end(JSON.stringify({ result }));
    } catch (error) {
      socket.end(JSON.stringify({ error: error.message.replaceAll(temp, '<fixture>') }));
    }
  });
});

async function offline() {
  const child = spawn(process.execPath, [bridge, socketPath], { cwd: host, stdio: ['pipe', 'pipe', 'inherit'] });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  let id = 0;
  async function request(method, params) {
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }) + '\n');
    const reply = JSON.parse((await lines.next()).value);
    assert.equal(reply.id, id);
    assert.equal(reply.error, undefined);
    return reply.result;
  }
  async function call(name, args = {}, expectedError) {
    const reply = await request('tools/call', { name, arguments: args });
    const text = reply.content[0].text;
    if (expectedError) {
      assert.equal(reply.isError, true);
      assert.match(text, expectedError);
      return;
    }
    assert.ok(!reply.isError, text);
    return JSON.parse(text);
  }
  try {
    await request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'probe', version: '1' } });
    child.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');
    const { tools } = await request('tools/list');
    assert.ok(tools.some(t => t.name === 'edit_file'));
    assert.deepEqual((await call('list_files')).matches.sort(), ['config.json', 'config.test.mjs']);
    assert.deepEqual((await call('search_text', { text: '"pageSize":0' })).matches, ['config.json']);
    await call('read_file', { path: '../config.test.mjs' }, /Not a workspace path/);
    symlinkSync(host, join(root, 'outside'));
    await call('create_file', { path: 'outside/ignored', content: 'bad' }, /Links outside/);
    await call('create_file', { path: 'config.json', content: 'bad' }, /EEXIST/);
    await call('create_file', { path: 'note.txt', content: '中文'.repeat(4000) });
    const page = await call('read_file', { path: 'note.txt' });
    const tail = await call('read_file', { path: 'note.txt', offset: page.nextOffset });
    assert.equal(page.content + tail.content, '中文'.repeat(4000));
    const path = 'config.json';
    const { content, revision } = await call('read_file', { path });
    assert.equal(JSON.parse(content).pageSize, 0);
    assert.equal((await call('run_tests')).exitCode, 1);
    await call('run_tests', { command: 'pwd' }, /Invalid workspace tool/);
    const edit = { path, revision, before: '0', after: '20' };
    await call('edit_file', edit);
    await call('edit_file', edit, /File changed/);
    assert.equal((await call('run_tests')).exitCode, 0);
  } finally {
    child.stdin.end();
    assert.equal((await once(child, 'close'))[0], 0);
  }
}

async function copilot() {
  const config = { mcpServers: { termrelay: {
    type: 'local', command: process.execPath, args: [bridge, socketPath], tools: ['*'],
  } } };
  const child = spawn('copilot', [
    '--disable-builtin-mcps', '--no-custom-instructions', '--additional-mcp-config', JSON.stringify(config),
    '--excluded-tools', 'bash,view,edit,create,glob,grep,task',
    '--allow-tool=termrelay', '-p',
    'Only use termrelay MCP tools. Run the workspace tests, read config.json, fix pageSize to 20 with edit_file and rerun tests.',
  ], { cwd: host, stdio: ['ignore', 'inherit', 'inherit'] });
  assert.equal((await once(child, 'close'))[0], 0);
}

try {
  mkdirSync(host);
  writeFileSync(join(root, 'config.json'), '{"pageSize":0}\n');
  writeFileSync(join(root, 'config.test.mjs'), `
    import assert from 'node:assert/strict';
    import { readFileSync } from 'node:fs';
    assert.deepEqual(JSON.parse(readFileSync('config.json', 'utf8')), { pageSize: 20 });
  `);
  server.listen(socketPath);
  await once(server, 'listening');
  await (live ? copilot() : offline());
  const edit = trace.findIndex(t => t.name === 'edit_file');
  assert.ok(edit >= 0, 'No MCP edit recorded');
  assert.ok(trace.slice(0, edit).some(t => t.name === 'read_file'), 'Missing MCP read before edit');
  assert.ok(trace.slice(0, edit).some(t => t.exitCode === 1), 'Missing failing test before edit');
  assert.ok(trace.slice(edit + 1).some(t => t.exitCode === 0), 'Missing passing test after edit');
  assert.deepEqual(JSON.parse(readFileSync(join(root, 'config.json'), 'utf8')), { pageSize: 20 });
  assert.deepEqual(readdirSync(host), []);
  console.log('Workspace MCP OK:', trace.map(t => t.name).join(' -> '));
} finally {
  server.close();
  process.chdir(original);
  rmSync(temp, { recursive: true, force: true });
}
