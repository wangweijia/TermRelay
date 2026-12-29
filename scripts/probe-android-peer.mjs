import { spawn } from 'node:child_process';
import { createPublicKey, generateKeyPairSync, sign, verify } from 'node:crypto';
import { createServer } from 'node:net';
import { createInterface } from 'node:readline';

const [helper, port] = process.argv.slice(2);
if (!helper || !/^\d+$/.test(port ?? '') || Number(port) < 1024 || Number(port) > 65535) {
  throw new Error('Usage: node scripts/probe-android-peer.mjs <termrelay-peer> <port>');
}
const sessionId = '631fe1c4-5c45-4de6-a608-3c862cd381e2';
const terminalId = '4a4889d6-7d79-4308-812c-cba1b3622531';
const prompt = Buffer.from('\u001b[32m中文');
const bytes = signal => Buffer.from(['termrelay-peer-signal-v1', signal.grantId, signal.connectionId,
  signal.kind, signal.issuedAt, signal.sdp].join('\n'));

const server = createServer(socket => {
  const { privateKey, publicKey } = generateKeyPairSync('ed25519');
  const hostKey = publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64');
  const child = spawn(helper, ['stun:stun.cloudflare.com:3478'], { stdio: ['pipe', 'pipe', 'inherit'] });
  const lines = createInterface({ input: socket });
  let offer;
  let buffer = Buffer.alloc(0);
  let ran = false;
  let lastCommand;
  let terminalInput = false;
  let attachmentId;
  let pendingReply;
  const activeTurn = 'fixture-turn';
  let interrupted = false;
  const timeout = setTimeout(() => fail(new Error('Fixture timed out')), 60_000);
  const fail = err => {
    console.error(err.message);
    process.exitCode = 1;
    socket.destroy();
  };
  const send = (type, text) => {
    const data = Buffer.from(text);
    const header = Buffer.alloc(5);
    header.write(type);
    header.writeUInt32BE(data.length, 1);
    child.stdin.write(Buffer.concat([header, data]));
  };
  socket.on('error', fail);
  lines.on('error', fail);
  child.on('error', fail);
  child.stdin.on('error', fail);
  socket.on('close', () => {
    clearTimeout(timeout);
    child.stdin.end();
    server.close();
    if (!interrupted) process.exitCode = 1;
  });
  socket.write(JSON.stringify({ hostKey }) + '\n');
  lines.once('line', line => {
    try {
      const request = JSON.parse(line);
      offer = request.offer;
      const pk = createPublicKey({ format: 'der', type: 'spki', key: Buffer.concat([
        Buffer.from('302a300506032b6570032100', 'hex'), Buffer.from(request.publicKey, 'base64'),
      ]) });
      if (offer.kind !== 'offer' || !verify(null, bytes(offer), pk, Buffer.from(offer.signature, 'base64'))) {
        throw new Error('Invalid Android offer');
      }
      send('O', offer.sdp);
    } catch (error) { fail(error); }
  });
  child.stdout.on('data', chunk => {
    buffer = Buffer.concat([buffer, chunk]);
    while (buffer.length >= 5) {
      const size = buffer.readUInt32BE(1);
      if (size > 64 * 1024) return fail(new Error('Mac fixture frame too large'));
      if (buffer.length < size + 5) return;
      const type = String.fromCharCode(buffer[0]);
      const text = buffer.subarray(5, 5 + size).toString();
      buffer = buffer.subarray(5 + size);
      try {
        if (type === 'E') throw new Error(text);
        if (type === 'D') {
          const answer = { grantId: offer.grantId, connectionId: offer.connectionId, kind: 'answer', issuedAt: Date.now(), sdp: text };
          socket.write(JSON.stringify({ ...answer, signature: sign(null, bytes(answer), privateKey).toString('base64') }) + '\n');
        }
        if (type !== 'M') continue;
        if (text === `ping:${offer.connectionId}`) { send('M', `pong:${offer.connectionId}`); continue; }
        const request = JSON.parse(text);
        const reply = (data) => send('M', JSON.stringify({ type: 'peer.read.result', requestId: request.requestId, ...data }));
        const ack = () => send('M', JSON.stringify({ type: 'turn.ack', commandId: request.commandId, sessionId, status: 'completed' }));
        const chunk = (id, offset) => {
          const end = Math.min(offset + 32 * 1024, pendingReply.length);
          send('M', JSON.stringify({ type: 'workspace.reply.part', requestId: id, offset,
            isLast: end === pendingReply.length, bytes: pendingReply.subarray(offset, end).toString('base64') }));
          if (end === pendingReply.length) pendingReply = undefined;
        };
        const fragmented = (data) => {
          pendingReply = Buffer.from(JSON.stringify({ type: 'peer.read.result', requestId: request.requestId, ...data }));
          chunk(request.requestId, 0);
        };
        if (request.type === 'sessions.list' && request.supportsTerminal === true) reply({
          sessions: [{ id: sessionId, name: 'Mac fixture', runtimeMode: 'acp' },
            { id: terminalId, name: 'Fixture tty', runtimeMode: 'pty' }],
          workspaceFeatures: { launchTools: ['shell', 'codex'] },
        });
        else if (request.type === 'workspace.git' && request.sessionId === sessionId) {
          const { action, expectedRoot } = request.git;
          if (action.overview?.fetch === true) fragmented({ gitOutput: { root: 'file:///fixture', snapshot: { branch: 'main', files: [] } } });
          else if (action.diff?._0 === 'test.txt' && action.diff.staged === false && expectedRoot === 'file:///fixture') {
            fragmented({ gitOutput: { diff: 'x'.repeat(33_000) } });
          } else throw new Error('Invalid Git request');
        } else if (request.type === 'workspace.reply.next' && pendingReply && request.replyOffset === 32 * 1024) {
          chunk(request.requestId, request.replyOffset);
        } else if (request.type === 'workspace.shortcuts' && request.shortcut.action === 'list') {
          fragmented({ shortcuts: [{ name: 'Fixture task' }] });
        } else if (request.type === 'terminal.read' && request.sessionId === terminalId) {
          if (request.terminalOffset === undefined) reply({
            terminal: { start: 0, next: prompt.length, reset: true, data: prompt.toString('base64'), state: 'running' },
          });
          else if (request.terminalOffset === prompt.length && terminalInput) reply({
            terminal: { start: prompt.length, next: prompt.length, reset: false, data: '', state: 'running' },
          });
          else throw new Error('Invalid terminal offset or missing input');
        } else if (request.type === 'terminal.input' && request.sessionId === terminalId &&
            request.bytes === 'Aw==' && request.columns === 80 && request.rows === 24) {
          terminalInput = true;
        } else if (request.type === 'session.attachment' && request.sessionId === sessionId &&
            request.attachment.requestId === request.requestId && request.attachment.workspaceId === 'fixture') {
          const { operation, attachment, data, final } = request.attachment;
          if (operation === 'upload' && data === 'aGVsbG8=' && final === true && attachment.size === 5 &&
              attachment.id === request.attachment.attachmentId) attachmentId = attachment.id;
          else if (operation === 'delete' && request.attachment.attachmentId === attachmentId) attachmentId = undefined;
          else throw new Error('Invalid attachment request');
          fragmented({ attachmentResult: { requestId: request.requestId, status: 'ok' } });
        }
        else if (request.type === 'session.read' && request.sessionId === sessionId && request.supportsTimeline === true
            && (request.beforeItemID === undefined || request.beforeItemID === 'message:m1')) {
          reply({ conversation: { sessionId, ready: !ran || interrupted, ...(ran && !interrupted ? {
            activeTurnId: activeTurn, supportsSteering: true,
          } : {}), ...(request.beforeItemID ? { readingHistory: true } : { olderCursor: 'message:m1' }),
          timeline: [{ message: { _0: {
            id: request.beforeItemID ? 'm0' : 'm1',
            role: 'assistant',
            text: request.beforeItemID ? 'Older fixture message' : ran ? 'Task received' : 'Ready on Mac helper',
          } } }] } });
        } else if (request.type === 'turn.start' && request.sessionId === sessionId && request.text === 'synthetic task' && !ran
            && attachmentId && request.attachmentIDs?.length === 1 && request.attachmentIDs[0] === attachmentId) {
          ran = true;
          lastCommand = request.commandId;
          ack();
        } else if (request.type === 'turn.status' && request.sessionId === sessionId && request.commandId === lastCommand) {
          ack();
        } else if (request.type === 'turn.steer' && request.sessionId === sessionId && request.turnId === activeTurn
            && ran && !interrupted && request.text === 'synthetic follow-up') {
          ack();
        } else if (request.type === 'turn.interrupt' && request.sessionId === sessionId && request.turnId === activeTurn
            && ran && !interrupted) {
          interrupted = true;
          ack();
        } else throw new Error(`Unexpected operation: ${request.type}`);
      } catch (error) { return fail(error); }
    }
  });
});
server.maxConnections = 1;
server.listen(Number(port), '127.0.0.1', () => console.log('Mac peer fixture ready'));
