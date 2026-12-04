import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import type { Envelope, WorkspaceGitAccessPayload, WorkspaceGitRequestPayload, WorkspaceGitResultPayload } from '@termrelay/contracts';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import { WorkspaceGitService } from './workspace-git.service';

function envelope<T>(type: string, payload: T): Envelope<T> {
  return { type, payload, protocolVersion: '2', messageId: randomUUID(), deviceId: 'mac', sentAt: new Date().toISOString() };
}

function setup() {
  const registry = new DeviceConnectionRegistry();
  const service = new WorkspaceGitService(registry);
  const sent: Envelope<WorkspaceGitRequestPayload>[] = [];
  function connect() {
    const client = {
      send: (text: string) => sent.push(JSON.parse(text).data),
      close: () => undefined,
    } as unknown as WebSocket;
    registry.connect(client);
    registry.register(client, 'mac', { name: 'Mac', appVersion: '1', platform: 'macOS', tools: [] });
    return client;
  }
  const client = connect();
  function publish(access: WorkspaceGitAccessPayload['access']) {
    service.publish(client, envelope('workspace.git.access', { workspaceId: 'project', displayName: 'Project', access }));
  }
  return { service, sent, client, connect, publish };
}

test('requires workspace Git grants, separates reads from writes and revokes outstanding reads', async () => {
  const { service, publish, sent, client } = setup();
  await assert.rejects(service.run('mac', 'project', { action: 'status' }), { status: 403 });
  publish('read');
  assert.equal(service.list()[0]?.access, 'read');
  await assert.rejects(service.run('mac', 'project', {
    action: 'push', target: { branch: 'refs/heads/main', remote: 'origin', ref: 'refs/heads/main' },
  }), { status: 403 });
  await assert.rejects(service.run('mac', 'project', { action: 'diff', path: '../secret', staged: false }), { status: 400 });
  await assert.rejects(service.run('mac', 'project', { action: 'status', command: 'git status' }), { status: 400 });
  assert.equal(sent.length, 0);
  const pending = service.run('mac', 'project', { action: 'diff', path: 'a.txt', staged: false });
  publish('off');
  assert.equal(service.accept(client, envelope('workspace.git.result', {
    requestId: sent[0]!.payload.requestId, workspaceId: 'project', outcome: 'ok', diff: '+file',
  })), true);
  await assert.rejects(pending, { status: 403 });
  assert.deepEqual(service.list(), []);
  await assert.rejects(service.run('mac', 'project', { action: 'status' }), { status: 403 });
});

test('matches responses to the original connection and workspace without a session', async () => {
  const { service, client, sent, publish, connect } = setup();
  publish('read');
  const result = service.run('mac', 'project', { action: 'diff', path: 'a.txt', staged: true });
  const request = sent[0]!;
  assert.equal(request.sessionId, undefined);
  const response = envelope<WorkspaceGitResultPayload>('workspace.git.result', {
    requestId: request.payload.requestId, workspaceId: 'project', outcome: 'ok', diff: '+file',
  });
  assert.equal(service.accept(client, { ...response, payload: { ...response.payload, workspaceId: 'other' } }), false);
  assert.equal(service.accept(client, response), true);
  assert.equal((await result).diff, '+file');
  assert.equal(service.accept(client, response), false);
  const pending = service.run('mac', 'project', { action: 'status' });
  const replacement = connect();
  assert.deepEqual(service.list(), []);
  const snapshot = envelope<WorkspaceGitResultPayload>('workspace.git.result', {
    requestId: sent[1]!.payload.requestId, workspaceId: 'project', outcome: 'ok',
    snapshot: { branch: 'main', files: [], truncated: false },
  });
  assert.equal(service.accept(replacement, snapshot), false);
  assert.equal(service.accept(client, snapshot), false);
  service.disconnect(client);
  await assert.rejects(pending, { status: 503 });
});

test('a Mac can publish an open project for Git sync and remove it when closed', async () => {
  const { service, client, sent, publish } = setup();
  const push = { action: 'push', target: { branch: 'refs/heads/main', remote: 'origin', ref: 'refs/heads/main' } };
  publish('write');
  const result = service.run('mac', 'project', push);
  assert.equal(sent[0]?.payload.action, 'push');
  assert.equal(service.accept(client, envelope('workspace.git.result', {
    requestId: sent[0]!.payload.requestId, workspaceId: 'project', outcome: 'ok',
  })), true);
  assert.equal((await result).outcome, 'ok');

  publish('off');
  assert.deepEqual(service.list(), []);
  await assert.rejects(service.run('mac', 'project', push), { status: 403 });
});

test('forwards fetch status and staged commits using typed actions', async () => {
  const { service, client, sent, publish } = setup();
  publish('write');
  const token = 'a'.repeat(64);
  const status = service.run('mac', 'project', { action: 'status', fetch: true });
  assert.equal(sent[0]?.payload.action === 'status' && sent[0].payload.fetch, true);
  const snapshot = {
    branch: 'main', files: [], truncated: false, fetchState: 'updated' as const,
    remotes: ['origin'], localBranches: ['main'], remoteBranches: ['origin/main'], commitToken: token,
  };
  assert.equal(service.accept(client, envelope('workspace.git.result', {
    requestId: sent[0]!.payload.requestId, workspaceId: 'project', outcome: 'ok', snapshot,
  })), true);
  assert.deepEqual((await status).snapshot, snapshot);

  await assert.rejects(service.run('mac', 'project', { action: 'commit', message: '  ', commitToken: token }), { status: 400 });
  await assert.rejects(service.run('mac', 'project', { action: 'stage', path: '../other' }), { status: 400 });
  const commit = service.run('mac', 'project', { action: 'commit', message: 'Commit staged changes', commitToken: token });
  assert.equal(sent[1]?.payload.action, 'commit');
  assert.equal(service.accept(client, envelope('workspace.git.result', {
    requestId: sent[1]!.payload.requestId, workspaceId: 'project', outcome: 'staged_changes_changed',
  })), true);
  await assert.rejects(commit, { status: 409 });
});

test('relays bulk staging as a single workspace write', async () => {
  const { service, client, sent, publish } = setup();
  publish('read');
  await assert.rejects(service.run('mac', 'project', { action: 'stage_all' }), { status: 403 });
  publish('write');
  await assert.rejects(service.run('mac', 'project', { action: 'stage_all', path: 'file.txt' }), { status: 400 });
  const staged = service.run('mac', 'project', { action: 'stage_all' });
  assert.equal(sent.length, 1);
  assert.equal(sent[0]?.payload.action, 'stage_all');
  assert.equal(service.accept(client, envelope('workspace.git.result', {
    requestId: sent[0]!.payload.requestId, workspaceId: 'project', outcome: 'ok',
  })), true);
  assert.equal((await staged).outcome, 'ok');
});
