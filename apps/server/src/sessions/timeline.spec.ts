import assert from 'node:assert/strict';
import test from 'node:test';
import { timelinePage } from './timeline';
import type { SessionEventRecord } from './session.repository';

function event(seq: number, kind = 'user.message', text = `message ${seq}`): SessionEventRecord {
  return { seq, type: 'tool.event', createdAt: '2026-01-01T00:00:00Z',
    payload: { kind, correlation: { turnId: 'turn', itemId: 'item' }, data: { text } } };
}

test('snapshot pages count logical replies, collapse delta streams and advance without gaps', async () => {
  const history = Array.from({ length: 70 }, (_, i) => event(i));
  for (let seq = 70; seq < 170; seq++) history.push(event(seq, 'assistant.delta', 'a'));
  history.push(event(170, 'assistant.completed', 'final answer'), event(171, 'turn.completed'));
  const read = async (end: number, limit: number) => history.slice(Math.max(0, end - limit), end);
  const latest = await timelinePage(read, history.length);
  assert.equal(latest.events.length, 21);
  assert.deepEqual(latest.events.at(-2)?.payload.data, { text: 'final answer' });
  assert.equal(latest.beforeSeq, 51);
  const prior = await timelinePage(read, latest.beforeSeq);
  assert.deepEqual(prior.events.map(e => e.seq), Array.from({ length: 20 }, (_, i) => i + 31));
  assert.equal((await timelinePage(read, 10)).beforeSeq, null);
});

test('large output is deferred, the cursor covers the raw range, and work is independent of session age', async () => {
  let reads = 0;
  const page = await timelinePage(async (before, limit) => {
    reads++;
    return Array.from({ length: limit }, (_, i) => event(before - limit + i, 'command.output', '中'.repeat(1024)));
  }, 100_000);
  assert.equal(reads, 8);
  assert.equal(page.beforeSeq, 99_744);
  assert.equal(page.events.length, 1);
  assert.deepEqual(page.events[0]?.payload.data, { text: '', preview: { from: 99_744, to: 99_999, field: 'text', bytes: 256 * 3072 } });
  assert.ok(Buffer.byteLength(JSON.stringify(page)) < 128 * 1024);
});
