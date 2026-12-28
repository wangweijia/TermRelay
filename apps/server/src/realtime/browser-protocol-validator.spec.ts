import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import { BrowserProtocolValidator } from './browser-protocol-validator';

const validator = new BrowserProtocolValidator();

test('accepts subscribe and unsubscribe with session context', () => {
  assert.equal(
    validator.validate(envelope('session.subscribe', { afterSeq: -1 })).ok,
    true,
  );
  assert.equal(
    validator.validate(envelope('session.unsubscribe', {})).ok,
    true,
  );
});

test('accepts terminal commands only with command context', () => {
  for (const [type, payload] of [
    ['terminal.input', { encoding: 'base64', data: 'aGk=' }],
    ['terminal.resize', { columns: 120, rows: 40 }],
    ['session.interrupt', {}],
    ['session.stop', {}],
  ] as const) {
    assert.equal(
      validator.validate({ ...envelope(type, payload), commandId: randomUUID() }).ok,
      true,
    );
    assert.equal(validator.validate(envelope(type, payload)).ok, false);
  }
});

test('accepts structured turn and approval commands with command context', () => {
  const validator = new BrowserProtocolValidator();
  for (const [type, payload] of [
    ['tool.turn.start', { text: 'Inspect the failing tests' }],
    ['tool.turn.steer', { turnId: 'turn-1', text: 'Only change tests' }],
    ['tool.todo.update', { action: 'add', text: 'Inspect the failing tests' }],
    ['tool.todo.update', { action: 'remove', id: randomUUID() }],
    ['tool.config.set', { id: 'model', value: 'gpt-5.4' }],
    ['tool.turn.interrupt', {}],
    ['tool.approval.resolve', { approvalId: 'approval-1', turnId: 'turn-1', decision: 'allowOnce' }],
    ['tool.user-input.resolve', { requestId: 'input-1', turnId: 'turn-1', answers: { strategy: ['修复'] } }],
  ] as const) {
    assert.equal(validator.validate({ ...envelope(type, payload), commandId: randomUUID() }).ok, true);
  }
});

test('rejects unadvertised configuration keys and values before routing', () => {
  for (const payload of [
    { id: 'sandbox', value: 'danger' },
    { id: 'model', value: '' },
    { id: 'effort', value: 'x'.repeat(129) },
  ]) {
    assert.equal(validator.validate({ ...envelope('tool.config.set', payload), commandId: randomUUID() }).ok, false);
  }
  assert.equal(validator.validate(envelope('tool.config.set', { id: 'model', value: 'gpt-5.4' })).ok, false);
});

test('steering requires nonblank text, an exact turn and no attachments', () => {
  const validator = new BrowserProtocolValidator();
  for (const payload of [{ text: 'reply' }, { turnId: 'a', text: '  ' },
    { turnId: 'a', text: 'reply', attachments: [randomUUID()] }]) {
    assert.equal(validator.validate({ ...envelope('tool.turn.steer', payload), commandId: randomUUID() }).ok, false);
  }
});

test('rejects missing sessions, invalid payloads, and unknown messages', () => {
  const missingSession = envelope('session.subscribe', {});
  const { sessionId: _sessionId, ...withoutSession } = missingSession;
  assert.equal(validator.validate(withoutSession).ok, false);
  assert.equal(
    validator.validate(envelope('session.subscribe', { afterSeq: -2 })).ok,
    false,
  );
  assert.equal(validator.validate(envelope('session.input', {})).ok, false);
});

function envelope(type: string, payload: Record<string, unknown>) {
  return {
    type,
    protocolVersion: '2',
    messageId: randomUUID(),
    deviceId: 'device-a',
    sessionId: 'session-a',
    sentAt: new Date().toISOString(),
    payload,
  };
}

test('attachment-only turns require at least one unique ID and obey the eight-file limit', () => {
  const id = randomUUID();
  const turn = (payload: Record<string, unknown>) => ({ ...envelope('tool.turn.start', payload), commandId: randomUUID() });
  assert.equal(validator.validate(turn({ text: '', attachments: [id] })).ok, true);
  assert.equal(validator.validate(turn({ text: '', attachments: [] })).ok, false);
  assert.equal(validator.validate(turn({ text: '', attachments: [id, id] })).ok, false);
  assert.equal(validator.validate(turn({ text: 'read', attachments: Array.from({ length: 9 }, () => randomUUID()) })).ok, false);
  assert.equal(validator.validate(turn({ text: '', attachments: ['/Users/me/file.pdf'] })).ok, false);
});
