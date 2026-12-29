import assert from 'node:assert/strict';
import test from 'node:test';
import { Module } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';
import { FastifyAdapter, type NestFastifyApplication } from '@nestjs/platform-fastify';
import WebSocket from 'ws';
import { once } from 'node:events';
import { generateKeyPairSync, randomUUID, sign } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn } from 'node:child_process';
import { DataSource } from 'typeorm';
import { ClientAuthService } from './client-auth.service';
import { ClientAuthWsAdapter } from './client-auth-ws.adapter';
import { ClientPairingsController } from './client-pairings.controller';
import { ClientConnectionAuthorizations } from './client-connection-authorizations';
import { ClientAuthRateLimiter } from './client-auth-rate-limiter';
import { ControllerManagementController } from './controller-management.controller';
import { ControllerConnections } from './controller-connections';
import { DevicesService } from '../devices/devices.service';
import { SessionsService } from '../sessions/sessions.service';
import { ClientGateway } from '../realtime/client.gateway';
import { PublicClientGateway } from '../realtime/public-client.gateway';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import { ProtocolValidator } from '../realtime/protocol-validator';
import { PeerAccessService, signalBytes } from './peer-access.service';
import {
  ControllerAuthService, controllerDigestEqual,
  type ControllerAuthStore, type ControllerCredential, type ControllerExchange, type ControllerPairing,
} from './controller-auth.service';

class MemoryControllerStore implements ControllerAuthStore {
  async hasPairing(id: string) { return this.pairings.has(id); }
  pairings = new Map<string, ControllerPairing>();
  credentials = new Map<string, ControllerCredential>();
  async create(record: ControllerPairing) { this.pairings.set(record.id, record); }
  async pending(now: Date) { return [...this.pairings.values()].filter(record => record.status === 'pending' && record.expiresAt > now); }
  async decide(id: string, decision: 'approved' | 'denied', approvedBy: string, deviceIds: string[], now: Date) {
    const record = this.pairings.get(id);
    if (!record || record.status !== 'pending' || record.expiresAt <= now) return false;
    Object.assign(record, { status: decision, approvedBy, deviceIds });
    return true;
  }
  async exchange(id: string, hash: string, credential: ControllerCredential, cancel: boolean, now: Date): Promise<ControllerExchange> {
    const record = this.pairings.get(id);
    if (!record || !controllerDigestEqual(record.deviceCodeHash, hash)) return { status: 'invalid_request' };
    if (record.status === 'consumed') return { status: 'invalid_request' };
    if (record.expiresAt <= now) return { status: 'expired_token' };
    if (record.status === 'denied' || record.status === 'cancelled') return { status: 'access_denied' };
    if (cancel) { record.status = 'cancelled'; return { status: 'cancelled' }; }
    if (record.status === 'pending') return { status: 'authorization_pending' };
    Object.assign(credential, { installationId: record.installationId, deviceName: record.deviceName, deviceIds: record.deviceIds, approvedBy: record.approvedBy });
    this.credentials.set(credential.id, credential);
    record.status = 'consumed';
    return { status: 'issued', record: credential };
  }
  async findCredential(id: string) { return this.credentials.get(id); }
  async listCredentials() { return [...this.credentials.values()]; }
  async touch(id: string, now: Date) { const record = this.credentials.get(id); if (record) record.lastUsedAt = now; }
  async revoke(id: string, now: Date) { const record = this.credentials.get(id); if (!record) return false; record.revokedAt ??= now; return true; }
}

function fixture() {
  const store = new MemoryControllerStore();
  let now = new Date('2026-11-05T00:00:00Z');
  const service = new ControllerAuthService(store, () => now);
  return { store, service, advance: (milliseconds: number) => { now = new Date(now.getTime() + milliseconds); } };
}

const input = { installationId: 'installation-a', deviceName: 'CardputerZero', appVersion: '0.1.0' };

test('controller pairing hides secrets and exchanges once into a perpetual role-bound credential', async () => {
  const { service, store, advance } = fixture();
  const pairing = await service.create(input);
  assert.equal(pairing.role, 'controller');
  assert.equal('userCode' in pairing, false);
  assert.equal('verificationURL' in pairing, false);
  assert.notEqual(store.pairings.get(pairing.pairingId)?.deviceCodeHash, pairing.deviceCode);
  assert.equal('deviceCodeHash' in (await service.pending())[0]!, false);
  assert.equal((await service.exchange(pairing.pairingId, pairing.deviceCode)).status, 'authorization_pending');
  assert.equal(await service.decide(pairing.pairingId, 'approve', 'owner', ['mac-a', 'mac-a']), true);
  const result = await service.exchange(pairing.pairingId, pairing.deviceCode);
  assert.equal(result.status, 'issued');
  assert.ok('credential' in result);
  assert.equal(result.expiresAt, null);
  assert.equal((await service.exchange(pairing.pairingId, pairing.deviceCode)).status, 'invalid_request');
  advance(400 * 86_400_000);
  const authorization = await service.validate(`Bearer ${result.credential}`);
  assert.deepEqual(authorization?.deviceIds, ['mac-a']);
  assert.equal(authorization?.expiresAt, null);
  assert.equal(await service.validate(`Bearer ${result.credential.replace('tr_controller_', 'tr_device_')}`), undefined);
  assert.equal('secretHash' in (await service.list())[0]!, false);
  assert.ok(authorization);
  assert.equal(await service.revoke(authorization.credentialId), true);
  assert.equal(await service.validate(`Bearer ${result.credential}`), undefined);
});

test('cancelled, denied, expired and wrong-secret pairings cannot issue credentials', async () => {
  for (const action of ['cancel', 'deny', 'expire', 'wrong-secret'] as const) {
    const { service, store, advance } = fixture();
    const pairing = await service.create(input);
    if (action === 'cancel') assert.equal((await service.exchange(pairing.pairingId, pairing.deviceCode, true)).status, 'cancelled');
    if (action === 'deny') await service.decide(pairing.pairingId, 'deny', 'owner', []);
    if (action === 'expire') advance(600_001);
    if (action !== 'wrong-secret') assert.equal(await service.decide(pairing.pairingId, 'approve', 'owner', ['mac-a']), false);
    assert.notEqual((await service.exchange(pairing.pairingId, action === 'wrong-secret' ? 'invalid' : pairing.deviceCode)).status, 'issued');
    assert.equal(store.credentials.size, 0);
  }
});

async function serverFixture(macAuthorization?: { credentialId: string; deviceId: string },
  androidAuthorization?: { credentialId: string; deviceId: string; owner: string }) {
  const { service, store } = fixture();
  @Module({
    controllers: [ClientPairingsController, ControllerManagementController],
    providers: [
      { provide: ControllerAuthService, useValue: service }, ControllerConnections,
      { provide: ClientAuthService, useValue: {
        createPairing: async () => ({ deviceCode: 'legacy-private', userCode: 'ABCD-EFGH', verificationURL: 'https://example.com/client/authorize' }),
        exchangePairing: async () => ({ status: 'authorization_pending' }),
        validateCredential: async (header: string) => {
          if (header === 'Bearer test-mac' && macAuthorization) return { ok: true, ...macAuthorization, expiresAt: null };
          if (header === 'Bearer test-android' && androidAuthorization) {
            return { ok: true, ...androidAuthorization, expiresAt: null, platform: 'android', deviceName: 'Android' };
          }
          return { ok: false, reason: 'invalid' };
        },
      } },
      ClientAuthRateLimiter, ClientConnectionAuthorizations, DeviceConnectionRegistry, ProtocolValidator,
      { provide: DataSource, useValue: { query: async (_sql: string, [id]: [string]) => {
        if (id === macAuthorization?.credentialId) return [{ id, owner: 'mac-owner' }];
        if (id === androidAuthorization?.credentialId) return [{ id, owner: androidAuthorization!.owner }];
        const credential = await store.findCredential(id);
        return credential && !credential.revokedAt ? [{ id, owner: credential.approvedBy, name: credential.deviceName }] : [];
      } } },
      { provide: SessionsService, useValue: { listControllerSessions: async (deviceId: string, cursor: string | undefined, limit: number) =>
        Array.from({ length: 25 }, (_, index) => ({ id: `session-${String(index).padStart(2, '0')}`, deviceId,
          workspaceId: 'workspace', toolKey: 'codex', displayName: '原生分页测试', runtimeMode: 'acp', status: 'running' }))
          .filter(session => !cursor || session.id > cursor).slice(0, limit),
      } },
      { provide: DevicesService, useValue: { list: async () => [{ id: 'mac-a', name: 'Development Mac', status: 'connected', platform: 'macOS' }] } },
      ClientGateway, PublicClientGateway, PeerAccessService,
    ],
  })
  class Harness {}
  const app = await NestFactory.create<NestFastifyApplication>(Harness, new FastifyAdapter(), { logger: false });
  app.useWebSocketAdapter(new ClientAuthWsAdapter(app));
  await app.listen(0, '127.0.0.1');
  const origin = await app.getUrl();
  const request = async (path: string, body?: unknown, overrides?: Record<string, string>) => {
    const response = await fetch(origin + path, {
      ...(body === undefined ? {} : { method: 'POST', body: JSON.stringify(body) }),
      headers: { 'Content-Type': 'application/json', origin, 'X-TermRelay-Settings': '1', ...overrides },
    });
    return { status: response.status, body: await response.json() as any };
  };
  return { app, origin, request, service, store, registry: app.get(DeviceConnectionRegistry) };
}

test('paired Android discovers and signals to a Mac approved by a different account without becoming a host', { timeout: 10_000 }, async () => {
  const android = { deviceId: randomUUID(), credentialId: randomUUID(), owner: 'android-owner' };
  const mac = { deviceId: randomUUID(), credentialId: randomUUID() };
  const { app, origin, registry } = await serverFixture(mac, android);
  const url = origin.replace('http:', 'ws:');
  const sockets: WebSocket[] = [];
  function connect(credential: string, deviceId: string, path = '/ws/client-public') {
    const socket = new WebSocket(url + path, { headers: { Authorization: `Bearer ${credential}` } });
    sockets.push(socket);
    const receive = async () => JSON.parse(String((await once(socket, 'message'))[0])).data;
    const send = (type: string, payload: object) => socket.send(JSON.stringify({ event: 'message', data: {
      type, payload, deviceId, protocolVersion: '2', messageId: randomUUID(), sentAt: new Date().toISOString(),
    } }));
    return { socket, send, receive, async exchange(type: string, payload: object) { const result = receive(); send(type, payload); return result; } };
  }
  const workspace = { id: 'workspace-' + randomUUID(), name: 'Project' };
  const registration = { name: 'Mac', appVersion: '1', platform: 'macOS', tools: ['codex'] };
  const keys = generateKeyPairSync('ed25519');
  const key = keys.publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64');
  try {
    const host = connect('test-mac', mac.deviceId);
    await once(host.socket, 'open');
    assert.equal((await host.exchange('device.register', registration)).type, 'device.registered');
    assert.equal((await host.exchange('peer.enroll', { publicKey: key, hostingEnabled: true, workspaces: [workspace] })).type, 'peer.authorizations');
    const privateAndroid = connect('test-android', android.deviceId, '/ws/client');
    assert.match(String((await once(privateAndroid.socket, 'error'))[0]), /401/);
    const client = connect('test-android', android.deviceId);
    await once(client.socket, 'open');
    const hostUpdate = host.receive();
    assert.equal((await client.exchange('peer.enroll', { publicKey: key, hostingEnabled: true, workspaces: [workspace] })).type, 'protocol.error');
    const [grant] = (await client.exchange('peer.enroll', { publicKey: key, workspaces: [] })).payload.grants;
    assert.equal(grant.host.id, mac.deviceId);
    assert.equal(grant.controller.id, android.deviceId);
    await hostUpdate;
    const offer = { grantId: grant.id, connectionId: randomUUID(), kind: 'offer' as const, issuedAt: Date.now(), sdp: 'v=0' };
    const forwarded = host.receive();
    client.send('peer.signal', { ...offer, signature: sign(null, signalBytes(offer), keys.privateKey).toString('base64') });
    assert.equal((await forwarded).payload.connectionId, offer.connectionId);

    const removed = client.receive();
    await host.exchange('peer.enroll', { publicKey: key, hostingEnabled: false, workspaces: [] });
    assert.deepEqual((await removed).payload.grants, []);

    const restored = client.receive();
    await host.exchange('peer.enroll', { publicKey: key, hostingEnabled: true, workspaces: [workspace] });
    assert.deepEqual((await restored).payload.grants, [grant]);
    assert.equal((await client.exchange('device.register', registration)).type, 'protocol.error');
    assert.deepEqual(registry.listDevices().map(device => device.deviceId), [mac.deviceId]);
  } finally {
    for (const socket of sockets) socket.terminate();
    await app.close();
  }
});

test('the private WebSocket rejects credentialless peer enrollment through a proxy', { timeout: 10_000 }, async () => {
  const deviceId = randomUUID();
  const harness = await serverFixture({ deviceId, credentialId: randomUUID() });
  const url = harness.origin.replace('http:', 'ws:') + '/ws/client';
  const sockets: WebSocket[] = [];
  const connect = (authorization?: string) => {
    const socket = new WebSocket(url, { headers: { 'X-Forwarded-For': '192.168.1.4', ...(authorization ? { Authorization: authorization } : {}) } });
    sockets.push(socket);
    return socket;
  };
  const send = async (socket: WebSocket, type: string, payload: object, id = deviceId) => {
    const response = once(socket, 'message');
    socket.send(JSON.stringify({ event: 'message', data: {
      type, payload, deviceId: id, protocolVersion: '2', messageId: randomUUID(), sentAt: new Date().toISOString(),
    } }));
    const [frame] = await response;
    return JSON.parse(String(frame)).data.type;
  };
  const registration = { name: 'Mac', appVersion: '1', platform: 'macOS', tools: ['codex'] };
  const enrollment = { publicKey: Buffer.alloc(32).toString('base64'), workspaces: [] };
  try {
    const anonymous = connect();
    await once(anonymous, 'open');
    const anonymousId = randomUUID();
    assert.equal(await send(anonymous, 'device.register', registration, anonymousId), 'device.registered');
    assert.equal(await send(anonymous, 'peer.enroll', enrollment, anonymousId), 'protocol.error');

    const [invalidCredential] = await once(connect('Bearer invalid'), 'error');
    assert.match(String(invalidCredential), /401/);
    const mismatched = connect('Bearer test-mac');
    await once(mismatched, 'open');
    assert.equal(await send(mismatched, 'device.register', registration, randomUUID()), 'protocol.error');
    const paired = connect('Bearer test-mac');
    await once(paired, 'open');
    assert.equal(await send(paired, 'device.register', registration), 'device.registered');
    assert.equal(await send(paired, 'peer.enroll', enrollment), 'peer.authorizations');
  } finally {
    for (const socket of sockets) socket.terminate();
    await harness.app.close();
  }
});

test('Macs on either listener can host a workspace and exchange signed peer signals', { timeout: 10_000 }, async () => {
  const publicMac = { deviceId: randomUUID(), credentialId: randomUUID() };
  const { app, origin, request } = await serverFixture(publicMac);
  const url = origin.replace('http:', 'ws:');
  const sockets: WebSocket[] = [];
  const workspace = { id: 'workspace-' + randomUUID(), name: 'Project' };
  const connect = async (name: string, workspaces: typeof workspace[], publicListener = false) => {
    const socket = publicListener
      ? new WebSocket(url + '/ws/client-public', { headers: { Authorization: 'Bearer test-mac' } })
      : new WebSocket(url + '/ws/client');
    sockets.push(socket);
    const { privateKey, publicKey } = generateKeyPairSync('ed25519');
    const id = publicListener ? publicMac.deviceId : randomUUID();
    const receive = async () => {
      const [frame] = await once(socket, 'message');
      return JSON.parse(String(frame)).data;
    };
    const send = (type: string, payload: object) => socket.send(JSON.stringify({ event: 'message', data: {
      type, payload, deviceId: id, protocolVersion: '2', messageId: randomUUID(), sentAt: new Date().toISOString(),
    } }));
    const exchange = async (type: string, payload: object) => {
      const reply = receive();
      send(type, payload);
      return reply;
    };
    const signal = (grantId: string, kind: 'offer' | 'answer', connectionId = randomUUID()) => {
      const payload = { grantId, connectionId, kind, issuedAt: Date.now(), sdp: 'v=0' };
      return { ...payload, signature: sign(null, signalBytes(payload), privateKey).toString('base64') };
    };
    await once(socket, 'open');
    assert.equal((await exchange('device.register', { name, appVersion: '1', platform: 'macOS', tools: ['codex'] })).type, 'device.registered');
    const enroll = (catalog: typeof workspace[], hostingEnabled: boolean) => exchange('peer.enroll', {
      publicKey: publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64'),
      workspaces: catalog, hostingEnabled,
    });
    const snapshot = await enroll(workspaces, workspaces.length > 0);
    assert.equal(snapshot.type, 'peer.authorizations');
    return { id, send, exchange, receive, signal, enroll, snapshot };
  };
  const exchangeSignals = async (controller: Awaited<ReturnType<typeof connect>>,
    host: Awaited<ReturnType<typeof connect>>, grantId: string) => {
    const offer = controller.signal(grantId, 'offer');
    const incomingOffer = host.receive();
    controller.send('peer.signal', offer);
    assert.deepEqual((await incomingOffer).payload, offer);
    const answer = host.signal(grantId, 'answer', offer.connectionId);
    const incomingAnswer = controller.receive();
    host.send('peer.signal', answer);
    assert.deepEqual((await incomingAnswer).payload, answer);
  };
  try {
    const controller = await connect('Public Mac', [], true);
    assert.deepEqual(controller.snapshot.payload.grants, []);
    assert.equal((await request('/api/peer-authorizations')).status, 404);
    const discovered = controller.receive();
    const host = await connect('LAN Mac', [workspace]);
    const [grant] = (await discovered).payload.grants;
    assert.deepEqual(host.snapshot.payload.grants, [grant]);
    assert.equal((await controller.exchange('peer.signal', controller.signal(randomUUID(), 'offer'))).type, 'protocol.error');
    assert.equal(grant.workspaceId, workspace.id);
    assert.equal(grant.allowInternet, true);
    assert.equal((await host.exchange('peer.signal', host.signal(grant.id, 'offer'))).type, 'protocol.error');

    await exchangeSignals(controller, host, grant.id);

    const removed = controller.receive();
    assert.deepEqual((await host.enroll([workspace], false)).payload.grants, []);
    assert.deepEqual((await removed).payload.grants, []);
    assert.equal((await controller.exchange('peer.signal', controller.signal(grant.id, 'offer'))).type, 'protocol.error');

    const reverseDiscovery = host.receive();
    const [reverseGrant] = (await controller.enroll([workspace], true)).payload.grants;
    assert.deepEqual((await reverseDiscovery).payload.grants, [reverseGrant]);
    assert.equal(reverseGrant.controller.id, host.id);
    assert.equal(reverseGrant.host.id, controller.id);
    await exchangeSignals(host, controller, reverseGrant.id);
  } finally {
    for (const socket of sockets) socket.terminate();
    await app.close();
  }
});

test('shared HTTP and WSS authorize controllers without registering execution devices and revoke live sockets', { timeout: 15_000 }, async () => {
  const harness = await serverFixture();
  const { request, origin, registry } = harness;
  let socket: WebSocket | undefined;
  try {
    const legacy = await request('/api/client-pairings', { deviceId: 'legacy-mac', deviceName: 'Mac', appVersion: '1' });
    assert.equal(legacy.body.userCode, 'ABCD-EFGH');
    assert.equal((await request('/api/client-pairings', { ...input, role: 'unknown' })).status, 400);
    const created = await request('/api/client-pairings', { ...input, role: 'controller' });
    assert.equal(created.status, 201);
    const pairing = created.body as { pairingId: string; deviceCode: string };
    const pending = await request('/api/controller-approvals');
    assert.equal(pending.body.length, 1);
    assert.equal('deviceCodeHash' in pending.body[0], false);
    const decision = { pairingId: pairing.pairingId, decision: 'approve', deviceIds: ['mac-a'] };
    assert.equal((await request('/api/controller-approvals', decision, { origin: 'https://attacker.example' })).status, 403);
    assert.equal((await request('/api/controller-approvals', { ...decision, deviceIds: [] })).status, 400);
    assert.equal((await request('/api/controller-approvals', { ...decision, deviceIds: ['unknown'] })).status, 400);
    assert.equal((await request('/api/controller-approvals', decision)).status, 201);
    assert.equal((await request('/api/client-pairings/token', { ...pairing, role: 'device' })).status, 400);
    const exchange = await request('/api/client-pairings/token', pairing);
    assert.equal(exchange.body.status, 'issued');
    assert.equal(exchange.body.expiresAt, null);
    socket = new WebSocket(origin.replace('http:', 'ws:') + '/ws/client-public', { headers: { Authorization: `Bearer ${exchange.body.credential}` } });
    const ready = once(socket, 'message');
    const [frame] = await ready;
    const connected = JSON.parse(String(frame));
    assert.equal(connected.type, 'controller.connected');
    assert.equal(connected.payload.role, 'controller');
    assert.deepEqual(connected.payload.deviceIds, ['mac-a']);
    assert.deepEqual(registry.listDevices(), []);
    const rejected = once(socket, 'message');
    socket.send(JSON.stringify({ event: 'message', data: {
      type: 'device.register', protocolVersion: '2', messageId: randomUUID(), deviceId: input.installationId,
      sentAt: new Date().toISOString(), payload: { name: 'forged executor', appVersion: '1', platform: 'linux', tools: ['shell'] },
    } }));
    assert.equal(JSON.parse(String((await rejected)[0])).type, 'protocol.error');
    assert.deepEqual(registry.listDevices(), []);
    const me = once(socket, 'message');
    socket.send(JSON.stringify({ event: 'message', data: { type: 'controller.me.get', protocolVersion: '2', messageId: randomUUID(), deviceId: input.installationId, sentAt: new Date().toISOString(), payload: {} } }));
    assert.equal(JSON.parse(String((await me)[0])).type, 'controller.connected');
    const credential = (await request('/api/controller-credentials')).body[0];
    assert.equal('secretHash' in credential, false);
    const revoked = once(socket, 'message');
    const closed = once(socket, 'close');
    assert.equal((await request(`/api/controller-credentials/${credential.id}/revoke`, {})).status, 201);
    assert.equal(JSON.parse(String((await revoked)[0])).type, 'controller.authorization-revoked');
    assert.equal((await closed)[0], 4003);
    await harness.app.get(PublicClientGateway).handleMessage(socket, {
      type: 'device.register', protocolVersion: '2', messageId: randomUUID(), deviceId: 'late-forged-device',
      sentAt: new Date().toISOString(), payload: { name: 'late executor', appVersion: '1', platform: 'linux', tools: ['shell'] },
    });
    assert.deepEqual(registry.listDevices(), []);
    const rejectedSocket = new WebSocket(origin.replace('http:', 'ws:') + '/ws/client-public', { headers: { Authorization: `Bearer ${exchange.body.credential}` } });
    const error = once(rejectedSocket, 'error');
    assert.match(String((await error)[0]), /401/);
  } finally { socket?.terminate(); await harness.app.close(); }
});

test('a paired Cardputer discovers a Mac using the local listener as soon as hosting is enabled', { timeout: 10_000 }, async () => {
  const { app, request, origin } = await serverFixture();
  const sockets: WebSocket[] = [];
  const url = origin.replace('http:', 'ws:');
  const publicKey = generateKeyPairSync('ed25519').publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64');
  const send = (socket: WebSocket, deviceId: string, type: string, payload: object) => {
    socket.send(JSON.stringify({ event: 'message', data: { type, payload, deviceId,
      protocolVersion: '2', messageId: randomUUID(), sentAt: new Date().toISOString() } }));
  };
  const receive = async (socket: WebSocket) => {
    const [frame] = await once(socket, 'message');
    const response = JSON.parse(String(frame));
    return response.data ?? response;
  };
  try {
    const { body: pairing } = await request('/api/client-pairings', { ...input, role: 'controller' });
    assert.equal((await request('/api/controller-approvals', { pairingId: pairing.pairingId, decision: 'approve', deviceIds: ['mac-a'] })).status, 201);
    const { body: credential } = await request('/api/client-pairings/token', { pairingId: pairing.pairingId, deviceCode: pairing.deviceCode });
    const controller = new WebSocket(url + '/ws/client-public', { headers: { Authorization: `Bearer ${credential.credential}` } });
    sockets.push(controller);
    assert.equal((await receive(controller)).type, 'controller.connected');
    const initial = receive(controller);
    send(controller, input.installationId, 'peer.enroll', { publicKey, workspaces: [] });
    assert.deepEqual((await initial).payload.grants, []);

    const host = new WebSocket(url + '/ws/client');
    sockets.push(host);
    await once(host, 'open');
    const registered = receive(host);
    send(host, 'mac-a', 'device.register', { name: 'Mac', appVersion: '1', platform: 'macOS', tools: ['codex'] });
    assert.equal((await registered).type, 'device.registered');
    const workspace = { id: 'workspace-' + randomUUID(), name: 'Project' };
    const discovered = receive(controller);
    const hosted = receive(host);
    send(host, 'mac-a', 'peer.enroll', { publicKey, workspaces: [workspace], hostingEnabled: true });
    const [route] = (await discovered).payload.grants;
    assert.equal(route.host.id, 'mac-a');
    assert.equal(route.workspaceId, workspace.id);
    assert.equal(route.allowInternet, true);
    assert.deepEqual((await hosted).payload.grants, [route]);

    const removed = receive(controller);
    send(host, 'mac-a', 'peer.enroll', { publicKey, workspaces: [], hostingEnabled: false });
    assert.deepEqual((await removed).payload.grants, []);
  } finally {
    for (const socket of sockets) socket.terminate();
    await app.close();
  }
});

test('native probe pairs, restores a permanent credential and observes live revocation', { skip: !process.env.TERMRELAY_NATIVE_PROBE, timeout: 50_000 }, async () => {
  const harness = await serverFixture();
  const directory = await mkdtemp(join(tmpdir(), 'termrelay-native-'));
  const children: ReturnType<typeof spawn>[] = [];
  const start = (mode: string) => {
    const child = spawn(process.env.TERMRELAY_NATIVE_PROBE!, [harness.origin, directory, mode], { env: { ...process.env, NO_PROXY: '127.0.0.1', no_proxy: '127.0.0.1' } });
    children.push(child);
    let stdout = ''; let stderr = '';
    child.stdout?.on('data', data => { stdout += String(data); });
    child.stderr?.on('data', data => { stderr += String(data); });
    const completion = once(child, 'exit');
    const line = (expected: string) => new Promise<void>((resolve, reject) => {
      if (stdout.includes(expected)) { resolve(); return; }
      const onData = () => { if (stdout.includes(expected)) { child.stdout?.off('data', onData); resolve(); } };
      child.stdout?.on('data', onData);
      void completion.then(() => { child.stdout?.off('data', onData); if (!stdout.includes(expected)) reject(new Error(`Native probe did not reach ${expected}: ${stderr}`)); });
    });
    return { completion, line, stderr: () => stderr };
  };
  try {
    const initial = start('connect');
    await initial.line('WAITING');
    const pending = await harness.request('/api/controller-approvals');
    assert.equal(pending.body.length, 1);
    assert.equal((await harness.request('/api/controller-approvals', { pairingId: pending.body[0].id, decision: 'approve', deviceIds: ['mac-a'] })).status, 201);
    await initial.line('CONNECTED 1');
    assert.equal((await initial.completion)[0], 0, initial.stderr());
    const saved = JSON.parse(await readFile(join(directory, 'authorization.json'), 'utf8'));
    assert.match(saved.credential, /^tr_controller_/);
    const browsing = start('browse');
    await browsing.line('LISTED 25');
    assert.equal((await browsing.completion)[0], 0, browsing.stderr());
    const restored = start('browse-revoke');
    await restored.line('CONNECTED 1');
    await restored.line('LISTED 25');
    assert.equal((await harness.request('/api/controller-approvals')).body.length, 0);
    const credential = (await harness.request('/api/controller-credentials')).body[0];
    await harness.request(`/api/controller-credentials/${credential.id}/revoke`, {});
    await restored.line('REVOKED');
    assert.equal((await restored.completion)[0], 0, restored.stderr());
    assert.equal(JSON.parse(await readFile(join(directory, 'authorization.json'), 'utf8')).credential, '');
    assert.deepEqual(harness.registry.listDevices(), []);
  } finally {
    for (const child of children) if (child.exitCode === null) child.kill();
    await harness.app.close(); await rm(directory, { recursive: true, force: true });
  }
});

test('native controller heartbeats distinguish healthy idle sockets from missing application replies', {
  skip: !process.env.TERMRELAY_NATIVE_PROBE, timeout: 150_000, concurrency: true,
}, async context => {
  const run = async (respond: boolean) => {
    const harness = await serverFixture();
    const directory = await mkdtemp(join(tmpdir(), 'termrelay-native-heartbeat-'));
    let child: ReturnType<typeof spawn> | undefined;
    let timer: NodeJS.Timeout | undefined;
    try {
      const pairing = await harness.service.create(input);
      await harness.service.decide(pairing.pairingId, 'approve', 'owner', ['mac-a']);
      const issued = await harness.service.exchange(pairing.pairingId, pairing.deviceCode);
      assert.ok('credential' in issued);
      await writeFile(join(directory, 'authorization.json'), JSON.stringify({
        version: 1, installationId: input.installationId, origin: harness.origin, credential: issued.credential,
      }), { mode: 0o600 });

      // Retain the real server's Ping/Pong heartbeat in both cases. Only the
      // application response is suppressed to simulate an unresponsive handler.
      const connections = harness.app.get(ControllerConnections);
      const message = connections.message.bind(connections);
      let queries = 0;
      connections.message = async (socket, envelope) => {
        if ((envelope as { type?: string })?.type === 'controller.me.get') queries++;
        if (respond) await message(socket, envelope);
      };
      child = spawn(process.env.TERMRELAY_NATIVE_PROBE!, [harness.origin, directory, respond ? 'idle' : 'timeout'], {
        env: { ...process.env, NO_PROXY: '127.0.0.1', no_proxy: '127.0.0.1' },
      });
      const completion = once(child, 'exit');
      let stdout = '', stderr = '';
      child.stdout?.on('data', data => { stdout += String(data); });
      child.stderr?.on('data', data => { stderr += String(data); });
      timer = setTimeout(() => child?.kill(), 140_000);
      assert.equal((await completion)[0], 0, stderr);
      assert.match(stdout, respond ? /IDLE_OK/ : /HEARTBEAT_TIMEOUT/);
      assert.equal((stdout.match(/CONNECTED /g) ?? []).length, 1);
      assert.ok(queries >= (respond ? 3 : 2), `Expected application heartbeats, received ${queries}`);
      assert.deepEqual(harness.registry.listDevices(), []);
    } finally {
      if (timer) clearTimeout(timer);
      if (child && child.exitCode === null) child.kill();
      await harness.app.close();
      await rm(directory, { recursive: true, force: true });
    }
  };
  await Promise.all([
    context.test('stays connected for 90 seconds while idle', () => run(true)),
    context.test('retries when application replies stop despite server Ping/Pong', () => run(false)),
  ]);
});
