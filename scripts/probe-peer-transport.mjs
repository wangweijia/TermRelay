import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';

const executable = process.argv[2];
if (!executable) throw new Error('Usage: node scripts/probe-peer-transport.mjs /path/to/termrelay-peer');

function start() {
  const child = spawn(executable, { stdio: ['pipe', 'pipe', 'inherit'] });
  const events = [];
  let buffer = Buffer.alloc(0);
  let wake = () => {};
  child.stdout.on('data', data => {
    buffer = Buffer.concat([buffer, data]);
    while (buffer.length >= 5) {
      const length = buffer.readUInt32BE(1);
      assert.ok(length <= 64 * 1024);
      if (buffer.length < length + 5) break;
      events.push([String.fromCharCode(buffer[0]), buffer.subarray(5, length + 5).toString()]);
      buffer = buffer.subarray(5 + length);
    }
    wake();
  });
  child.on('exit', code => {
    events.push(['X', String(code)]);
    wake();
  });
  return {
    send(type, data = '') {
      const bytes = Buffer.from(data);
      const header = Buffer.alloc(5);
      header[0] = type.charCodeAt(0);
      header.writeUInt32BE(bytes.length, 1);
      child.stdin.write(Buffer.concat([header, bytes]));
    },
    async read(expected) {
      const timeout = setTimeout(() => child.kill(), 10_000);
      try {
        while (!events.length) await new Promise(resolve => { wake = resolve; });
        const [type, text] = events.shift();
        assert.equal(type, expected, text);
        return text;
      } finally { clearTimeout(timeout); }
    },
    close() { child.stdin.end(); },
  };
}

const controller = start();
const host = start();
try {
  controller.send('S');
  const offer = await controller.read('D');
  assert.match(offer, /a=fingerprint:/u);
  host.send('O', offer);
  const answer = await host.read('D');
  assert.match(answer, /a=fingerprint:/u);
  controller.send('A', answer);
  await Promise.all([controller.read('C'), host.read('C')]);
  controller.send('M', 'ping');
  assert.equal(await host.read('M'), 'ping');
  host.send('M', 'pong');
  assert.equal(await controller.read('M'), 'pong');
  console.log('Two native WebRTC peers negotiated and exchanged ping/pong over the Data Channel.');
} finally {
  controller.close();
  host.close();
}
