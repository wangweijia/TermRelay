import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import type { Envelope, ToolUsageRequestPayload, ToolUsageResultPayload } from '@termrelay/contracts';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import { ToolUsageService } from './tool-usage.service';

function envelope<T>(type: string, payload: T): Envelope<T> {
  return { type, payload, protocolVersion: '2', messageId: randomUUID(), deviceId: 'mac', sentAt: new Date().toISOString() };
}

function setup() {
  const registry = new DeviceConnectionRegistry();
  const service = new ToolUsageService(registry);
  const sent: Envelope<ToolUsageRequestPayload>[] = [];
  const mac = { send: (text: string) => sent.push(JSON.parse(text).data) } as unknown as WebSocket;
  registry.connect(mac);
  registry.register(mac, 'mac', { name: 'Mac', appVersion: '1', platform: 'macOS', tools: [] });
  return { registry, service, sent, mac };
}

test('queries online Macs directly and accepts only a matching quota result', async () => {
  const { registry, service, sent, mac } = setup();
  const linux = {} as WebSocket;
  registry.connect(linux);
  registry.register(linux, 'linux', { name: 'Linux', appVersion: '1', platform: 'linux', tools: [] });
  assert.deepEqual(service.list(), [{ deviceId: 'mac', name: 'Mac' }]);
  await assert.rejects(service.read('linux', 'codex'), { status: 400 });
  const pending = service.read('mac', 'codex');
  await assert.rejects(service.read('mac', 'copilot'), { status: 409 });
  assert.equal(sent.length, 1);
  const windows = [{ id: 'primary', title: '5 小时额度', unlimited: false, remainingPercent: 42 }];
  const response = envelope<ToolUsageResultPayload>('tool.usage.result', {
    requestId: sent[0]!.payload.requestId, provider: 'codex', outcome: 'ok',
    windows,
  });
  assert.equal(service.accept(linux, response), false);
  assert.equal(service.accept(mac, { ...response, payload: { ...response.payload, provider: 'copilot' } }), false);
  assert.equal(service.accept(mac, response), true);
  assert.deepEqual(await pending, { provider: 'codex', outcome: 'ok', windows });
  assert.equal(service.accept(mac, response), false);
});

test('disconnecting a Mac removes it from the list and rejects an in-flight query', async () => {
  const { registry, service, mac, sent } = setup();
  const pending = service.read('mac', 'copilot');
  registry.disconnect(mac);
  service.disconnect(mac);
  await assert.rejects(pending, { status: 503 });
  assert.deepEqual(service.list(), []);
  await assert.rejects(service.read('mac', 'codex'), { status: 503 });
  assert.equal(service.accept(mac, envelope('tool.usage.result', {
    requestId: sent[0]!.payload.requestId, provider: 'copilot', outcome: 'ok', windows: [],
  })), false);
});
