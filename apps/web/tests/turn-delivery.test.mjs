import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { webcrypto } from 'node:crypto';
import { createServer } from 'vite';
import { renderToString } from 'vue/server-renderer';
import { createPinia, setActivePinia } from 'pinia';
import { createRenderer, h, nextTick, reactive, ssrContextKey } from 'vue';
import { mountedRange } from '../src/timeline-window.ts';

let vite;
let useRelayStore;
let component;
const originalFetch = globalThis.fetch;
const originalWindow = globalThis.window;
const originalStorage = globalThis.localStorage;
const originalSocket = globalThis.WebSocket;
const storage = new Map();
before(async () => {
  globalThis.localStorage = { getItem: key => storage.get(key) ?? null, setItem: (key, value) => storage.set(key, value) };
  globalThis.window = { crypto: webcrypto, localStorage, confirm: () => true, location: { origin: 'http://localhost' } };
  globalThis.WebSocket = { OPEN: 1 };
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ supported: true }) });
  vite = await createServer({ root: fileURLToPath(new URL('..', import.meta.url)), server: { middlewareMode: true, hmr: false, ws: false, watch: null }, appType: 'custom' });
  ({ useRelayStore } = await vite.ssrLoadModule('/src/stores/relay.ts'));
  ({ default: component } = await vite.ssrLoadModule('/src/components/StructuredAgentView.vue'));
});
after(async () => {
  await vite?.close();
  globalThis.fetch = originalFetch;
  globalThis.window = originalWindow;
  globalThis.localStorage = originalStorage;
  globalThis.WebSocket = originalSocket;
});
function store() {
  setActivePinia(createPinia());
  const relay = useRelayStore();
  relay.selectedSessionId = 'session';
  relay.sessions = [{ id: 'session', deviceId: 'mac', status: 'running', runtimeMode: 'acp' }];
  relay.devices = [{ id: 'mac', status: 'connected' }];
  const sent = [];
  relay.socket = { readyState: 1, send: value => sent.push(JSON.parse(value).data) };
  return { relay, sent };
}
function acknowledge(relay, record, status, scope = {}) {
  relay.handleSocketMessage({ data: JSON.stringify({ data: { type: 'command.ack', protocolVersion: '2',
    commandId: record.commandId, deviceId: 'mac', sessionId: 'session', ...scope,
    payload: { commandId: record.commandId, status } } }) });
}

test('store registers before sending and resolves a lost ACK through a status query without resending', async () => {
  const { relay, sent } = store();
  const record = relay.startToolTurn('hello', ['attachment']);
  assert.equal(sent.length, 1);
  assert.equal(record.messageId, sent[0].messageId);
  assert.equal(relay.startToolTurn('double click'), undefined);
  acknowledge(relay, record, 'completed', { sessionId: 'different' });
  assert.equal(record.state, 'waiting');
  record.createdAt -= 36_000;
  globalThis.fetch = async () => ({ ok: false, status: 404 });
  await relay.reconcileTurnCommands();
  assert.equal(record.state, 'unknown');
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ commandId: record.commandId, deviceId: 'mac', sessionId: 'session', ack: { commandId: record.commandId, status: 'completed' } }) });
  await relay.reconcileTurnCommands(true);
  assert.equal(record.state, 'confirmed');
  assert.equal(relay.commandStatus, undefined);
  assert.equal(sent.length, 1);
  assert.doesNotMatch(storage.get('termrelay.turnReceipts.v1'), /hello|attachment/);
});

test('an explicit protocol error immediately unlocks the correct submission', () => {
  const { relay } = store();
  const record = relay.startToolTurn('hello');
  relay.handleSocketMessage({ data: JSON.stringify({ data: { type: 'protocol.error', protocolVersion: '2',
    payload: { relatedMessageId: record.messageId, code: 'unknown_device', message: 'offline' } } }) });
  assert.equal(record.state, 'not_sent');
});

test('a completed Mac configuration ACK unlocks Codex effort changes without a refresh', (t) => {
  const { relay, sent } = store();
  const ids = [
    'abcdef10-abcd-4abc-8abc-abcdefabcdef', 'abcdef11-abcd-4abc-8abc-abcdefabcdef',
    'abcdef12-abcd-4abc-8abc-abcdefabcdef', 'abcdef13-abcd-4abc-8abc-abcdefabcdef',
  ];
  t.mock.method(window.crypto, 'randomUUID', () => ids.shift());
  relay.setToolConfiguration('effort', 'high');
  const first = { commandId: sent[0].commandId.toUpperCase() };

  acknowledge(relay, first, 'accepted');
  acknowledge(relay, first, 'completed', { deviceId: 'other-mac' });
  acknowledge(relay, first, 'completed', { sessionId: 'other-session' });
  acknowledge(relay, first, 'completed', { commandId: 'abcdef00-abcd-4abc-8abc-abcdefabcdef' });
  assert.ok(relay.pendingConfigurations.session);
  assert.equal(sent.length, 1);

  acknowledge(relay, first, 'completed');
  assert.equal(relay.pendingConfigurations.session, undefined);
  relay.setToolConfiguration('effort', 'medium');
  assert.deepEqual(sent[1].payload, { id: 'effort', value: 'medium' });

  acknowledge(relay, first, 'completed');
  assert.equal(relay.pendingConfigurations.session.commandId, sent[1].commandId);
  acknowledge(relay, { commandId: sent[1].commandId.toUpperCase() }, 'rejected');
  assert.equal(relay.pendingConfigurations.session, undefined);
  assert.match(relay.error, /rejected/);
});

// Render only setup into an in-memory Vue host: exercise the actual composer watchers
// without depending on a browser layout engine or starting a provider.
const renderer = createRenderer({ insert() {}, remove() {}, createElement: () => ({}), createText: () => ({}), createComment: () => ({}), setText() {}, setElementText() {}, parentNode: () => null, nextSibling: () => null, patchProp() {} });
function composer(relay) {
  const props = reactive({ sessionId: 'session', events: [], interactive: true, turnReceipts: relay.selectedTurnReceipts,
    sendTurn: (...args) => { const record = relay.startToolTurn(...args); props.turnReceipts = relay.selectedTurnReceipts; return record; } });
  const child = { ...component, render: () => null, ssrRender: undefined };
  const app = renderer.createApp({ render: () => h(child, props) });
  app.provide(ssrContextKey, {});
  app.mount({});
  return { app, state: app._instance.subTree.component.setupState, props };
}

test('desktop replies bind to the advertised turn, never fall back to todo and keep rejected drafts', async () => {
  const { relay, sent } = store();
  const todo = { revision: 1, pending: [] };
  Object.assign(relay.sessions[0], { todo, stateVersion: 1, turnActive: true, replyTurnId: 'current' });
  const { app, state, props } = composer(relay);
  try {
    Object.assign(props, { todo, sessionTurnActive: true, replyTurnId: 'current',
      replyToTurn: (...args) => {
        const receipt = relay.replyToTurn(...args);
        props.turnReceipts = relay.selectedTurnReceipts;
        return receipt;
      } });
    state.prompt = 'only tests';
    await nextTick();
    assert.equal(state.canReply, false);
    props.desktop = true;
    await nextTick();
    state.draftAttachments = [{ metadata: { id: 'file' }, state: 'ready' }];
    state.reply();
    assert.equal(sent.length, 0);
    state.draftAttachments = [];
    state.reply();
    state.reply();
    assert.equal(sent.length, 1);
    assert.equal(sent[0].type, 'tool.turn.steer');
    assert.deepEqual(sent[0].payload, { turnId: 'current', text: 'only tests' });
    relay.handleSocketMessage({ data: JSON.stringify({ data: { ...sent[0], type: 'command.ack',
      payload: { commandId: sent[0].commandId, status: 'rejected', errorCode: 'turn_unavailable' } } }) });
    await nextTick();
    assert.equal(state.prompt, 'only tests');
    relay.replaceSession({ ...relay.sessions[0], stateVersion: 2, replyTurnId: 'next' });
    state.reply();
    assert.equal(sent.length, 1);
    state.submitTurn();
    assert.equal(sent[1].type, 'tool.todo.update');
  } finally { app.unmount(); }
});

test('desktop pauses near the bottom, preserves reading on resubscribe and resumes only at the end', async () => {
  const { app, state, props } = composer(store().relay);
  const originalMatchMedia = window.matchMedia;
  window.matchMedia = () => ({ matches: false });
  try {
    props.desktop = true;
    await nextTick();
    state.timelineElement = { scrollTop: 570, clientHeight: 400, scrollHeight: 1000 };
    state.handleTimelineScroll();
    props.scrollRevision = 1;
    props.events = [{ type: 'tool.event', seq: 1, payload: { kind: 'turn.started', correlation: {}, data: { turnId: 'a' } } }];
    await nextTick();
    await nextTick();
    assert.equal(state.timelineElement.scrollTop, 570);
    assert.equal(state.hasNewOutput, true);
    await state.scrollToLatest(true);
    assert.equal(state.timelinePinnedToBottom, true);
    assert.equal(state.hasNewOutput, false);
  } finally {
    window.matchMedia = originalMatchMedia;
    app.unmount();
  }
});

test('desktop timeline holds a bounded reading window while incoming messages keep advancing', async () => {
  const { relay, sent } = store();
  relay.desktop = true;
  const row = seq => ({ seq, type: 'tool.event', payload: {
    kind: 'user.message', correlation: {}, data: { text: String(seq) },
  } });
  const rows = (from, count) => Array.from({ length: count }, (_, i) => row(from + i));
  await relay.selectSession('session');
  assert.deepEqual(sent.at(-1).payload, { afterSeq: -1, timeline: true });
  relay.handleSocketMessage({ data: JSON.stringify({ data: { type: 'session.subscribed', protocolVersion: '2',
    payload: { session: relay.sessions[0], events: rows(980, 20), beforeSeq: 980, latestSeq: 999 } } }) });
  assert.equal(relay.selectedEvents.length, 20);
  const previous = globalThis.fetch;
  try {
    globalThis.fetch = async url => {
      assert.match(url, /timeline\?beforeSeq=980$/);
      return { ok: true, json: async () => ({ events: rows(960, 20), beforeSeq: 960 }) };
    };
    await relay.loadOlderHistory();
    relay.appendDesktopEvents('session', rows(1000, 5000));
    assert.equal(relay.selectedEvents[0].seq, 960);
    assert.equal(relay.selectedEvents.length, 40);
    relay.showLatest();
    assert.equal(relay.selectedEvents.at(-1).seq, 5999);
    assert.equal(relay.selectedEvents.length, 40);
    assert.equal(relay.timelineBefore, 5960);
    relay.readingAway = true;
    relay.appendDesktopEvents('session', [row(6000)]);
    assert.equal(relay.selectedEvents[0].seq, 5960);
    assert.equal(relay.eventsBySession.session.at(-1).seq, 6000);
  } finally { globalThis.fetch = previous; }
});

test('large single-event details page both ways without splitting a Unicode character', async () => {
  const { default: detail } = await vite.ssrLoadModule('/src/components/TimelineDetail.vue');
  const child = { ...detail, render: () => null, ssrRender: undefined };
  const app = renderer.createApp(child, { sessionId: 'session', from: 42, to: 42, field: 'text' });
  app.provide(ssrContextKey, {});
  app.mount({});
  const state = app._instance.setupState;
  const previous = globalThis.fetch;
  const prefix = 'a'.repeat(65535);
  try {
    globalThis.fetch = async () => Response.json([{ seq: 42, payload: { data: { text: prefix + '🚀end' } } }]);
    await state.expand();
    assert.equal(state.content, prefix);
    await state.expand();
    assert.equal(state.content, '🚀end');
    await state.expand(true);
    assert.equal(state.content, prefix);
  } finally {
    app.unmount();
    globalThis.fetch = previous;
  }
});

test('virtual ranges have a hard mount ceiling including overscan', () => {
  for (const startIndex of [0, 100, 9998]) {
    const range = mountedRange({ startIndex, endIndex: Math.min(9999, startIndex + 80), count: 10000 });
    assert.ok(range.length <= 32);
    assert.ok(range.includes(startIndex));
    assert.ok(range.at(-1) < 10000);
  }
});

test('an obsolete pause snapshot does not occupy an idle composer', async () => {
  const { relay, sent } = store();
  const todo = { revision: 1, pending: [], pauseReason: 'interrupted' };
  relay.sessions[0].todo = todo;
  const { app, state, props } = composer(relay);
  try {
    props.todo = todo;
    await nextTick();
    assert.equal(state.queueOccupied, false);
    state.prompt = 'Start a new task';
    state.submitTurn();
    assert.equal(sent[0].type, 'tool.todo.update');
    assert.deepEqual(sent[0].payload, { action: 'add', text: 'Start a new task' });
  } finally { app.unmount(); }
});

test('composer clears the original text and attachments only after explicit confirmation', async () => {
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ supported: true }) });
  const { relay } = store();
  const { app, state } = composer(relay);
  try {
    state.prompt = 'hello';
    state.draftAttachments = [{ metadata: { id: 'file' }, state: 'ready' }];
    state.submitTurn();
    const record = Object.values(relay.turnReceipts)[0];
    acknowledge(relay, record, 'accepted');
    await nextTick();
    assert.equal(state.prompt, 'hello');
    assert.equal(state.draftAttachments.length, 1);
    acknowledge(relay, record, 'completed');
    await nextTick();
    assert.equal(state.prompt, '');
    assert.equal(state.draftAttachments.length, 0);
  } finally { app.unmount(); }
});

test('composer preserves a revised draft and newly added attachments when confirmation arrives late', async () => {
  globalThis.fetch = async () => ({ ok: true, json: async () => ({ supported: true }) });
  const { relay } = store();
  const { app, state } = composer(relay);
  try {
    state.prompt = 'first';
    state.draftAttachments = [{ metadata: { id: 'old-file' }, state: 'ready' }];
    state.submitTurn();
    const record = Object.values(relay.turnReceipts)[0];
    acknowledge(relay, record, 'failed');
    await nextTick();
    state.prompt = 'new draft';
    state.draftAttachments.push({ metadata: { id: 'new-file' }, state: 'ready' });
    acknowledge(relay, record, 'completed');
    await nextTick();
    assert.equal(state.prompt, 'new draft');
    assert.deepEqual(state.draftAttachments.map(item => item.metadata.id), ['old-file', 'new-file']);
  } finally { app.unmount(); }
});


test('confirmed history never renders status lines, and multiple unknown receipts share one recovery button', async () => {
  const base = { messageId: 'message', deviceId: 'mac', sessionId: 'session', createdAt: 1_000 };
  const confirmed = [1, 2, 3].map(id => ({ ...base, commandId: `confirmed-${id}`, state: 'confirmed' }));
  const render = turnReceipts => renderToString(h(component, {
    sessionId: 'session', events: [], interactive: true, turnReceipts, sendTurn: () => undefined,
  }));
  const successHTML = await render(confirmed);
  assert.doesNotMatch(successHTML, /已交给设备处理|核实发送结果|aria-live="polite"/);
  const unknown = [1, 2, 3].map(id => ({ ...base, commandId: `unknown-${id}`, state: 'unknown' }));
  const unknownHTML = await render([...confirmed, ...unknown]);
  assert.doesNotMatch(unknownHTML, /已交给设备处理|aria-live="polite"/);
  assert.equal(unknownHTML.match(/核实发送结果/g)?.length, 1);
});

test('duplicate completed ACKs keep successful confirmations out of the global status', () => {
  const { relay } = store();
  const first = relay.startToolTurn('first');
  acknowledge(relay, first, 'completed');
  assert.equal(relay.commandStatus, undefined);
  const second = relay.startToolTurn('second');
  acknowledge(relay, second, 'completed');
  acknowledge(relay, first, 'completed');
  assert.equal(relay.commandStatus, undefined);
  assert.equal(first.state, 'confirmed');
  assert.equal(second.state, 'confirmed');
});

test('manual model switching uses the shared receipt path and retains input until confirmed', async () => {
  const { relay, sent } = store();
  const { app, state, props } = composer(relay);
  try {
    state.manualModel = 'model-id';
    state.submitManualModel();
    const record = Object.values(relay.turnReceipts)[0];
    assert.equal(sent[0].payload.text, '/model --session model-id');
    assert.equal(state.manualModel, 'model-id');
    state.submitManualModel();
    assert.equal(sent.length, 1);
    acknowledge(relay, record, 'failed');
    await nextTick();
    assert.equal(state.manualModel, 'model-id');
    acknowledge(relay, record, 'completed');
    await nextTick();
    assert.equal(state.manualModel, '');
    assert.equal(props.turnReceipts[0].state, 'confirmed');
  } finally { app.unmount(); }
});

test('a late model confirmation preserves a revised model and the unrelated message draft', async () => {
  const { relay } = store();
  const { app, state } = composer(relay);
  try {
    state.prompt = 'unsent message';
    state.manualModel = 'old-model';
    state.submitManualModel();
    const record = Object.values(relay.turnReceipts)[0];
    acknowledge(relay, record, 'failed');
    await nextTick();
    state.manualModel = 'new-model';
    acknowledge(relay, record, 'completed');
    await nextTick();
    assert.equal(state.manualModel, 'new-model');
    assert.equal(state.prompt, 'unsent message');
  } finally { app.unmount(); }
});

test('deleting finished sessions removes their persisted receipts without discarding other sessions', async () => {
  const { relay } = store();
  const record = relay.startToolTurn('hello');
  record.state = 'unknown';
  relay.turnReceipts.other = { ...record, commandId: 'other', sessionId: 'other-session' };
  relay.sessions[0].status = 'finished';
  globalThis.fetch = async () => ({ ok: true });
  assert.equal(await relay.deleteSession('session', false, false), true);
  assert.equal(relay.turnReceipts[record.commandId], undefined);
  assert.equal(relay.turnReceipts.other.sessionId, 'other-session');
  assert.deepEqual(JSON.parse(storage.get('termrelay.turnReceipts.v1')).map(item => item.sessionId), ['other-session']);
});

test('list refresh removes receipts for sessions deleted elsewhere, including receipts restored before loading sessions', async () => {
  const { relay } = store();
  const record = relay.startToolTurn('hello');
  relay.turnReceipts.other = { ...record, commandId: 'other', sessionId: 'removed-before-reload' };
  globalThis.fetch = async () => ({ ok: true, json: async () => [] });
  await relay.refreshSessions();
  assert.deepEqual(Object.keys(relay.turnReceipts), []);
  assert.deepEqual(JSON.parse(storage.get('termrelay.turnReceipts.v1')), []);
});
