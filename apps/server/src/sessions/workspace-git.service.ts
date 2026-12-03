import {
  BadGatewayException, BadRequestException, ConflictException, ForbiddenException,
  GatewayTimeoutException, Injectable, NotFoundException, OnModuleDestroy,
  ServiceUnavailableException,
} from '@nestjs/common';
import {
  workspaceGitRequestSchema, type Envelope, type WorkspaceGitAccessPayload,
  type WorkspaceGitRequestPayload, type WorkspaceGitResultPayload,
} from '@termrelay/contracts';
import { randomUUID } from 'node:crypto';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import { ProtocolSchemaValidator } from '../realtime/protocol-schema-validator';

type GitWorkspace = WorkspaceGitAccessPayload & { deviceId: string; deviceName: string };
type GitResponse = Omit<WorkspaceGitResultPayload, 'requestId' | 'workspaceId'>;
interface PendingGit {
  client: WebSocket;
  deviceId: string;
  workspaceId: string;
  action: WorkspaceGitRequestPayload['action'];
  resolve: (result: WorkspaceGitResultPayload) => void;
  reject: (error: Error) => void;
  timer: NodeJS.Timeout;
}

@Injectable()
export class WorkspaceGitService implements OnModuleDestroy {
  private readonly access = new WeakMap<WebSocket, Map<string, WorkspaceGitAccessPayload>>();
  private readonly pending = new Map<string, PendingGit>();
  private readonly validator = new ProtocolSchemaValidator<{
    type: 'workspace.git.request'; envelope: Envelope<WorkspaceGitRequestPayload>;
  }>('browser', { 'workspace.git.request': workspaceGitRequestSchema });

  constructor(private readonly registry: DeviceConnectionRegistry) {}

  list(): GitWorkspace[] {
    return this.registry.listDevices().flatMap(device => {
      const client = this.registry.getClient(device.deviceId);
      const items = client && this.access.get(client);
      return items ? [...items.values()].map(item => ({
        ...item, deviceId: device.deviceId, deviceName: device.name,
      })) : [];
    });
  }

  publish(client: WebSocket, envelope: Envelope<WorkspaceGitAccessPayload>): void {
    if (!this.registry.isRegisteredClient(client, envelope.deviceId)
      || this.registry.getDevice(envelope.deviceId)?.platform !== 'macOS') return;
    const item = envelope.payload;
    let items = this.access.get(client);
    if (!items) this.access.set(client, items = new Map());
    if (item.access === 'off') items.delete(item.workspaceId);
    else if (items.has(item.workspaceId) || items.size < 128) items.set(item.workspaceId, item);
  }

  async run(deviceId: string, workspaceId: string, body: unknown): Promise<GitResponse> {
    if (!body || typeof body !== 'object' || Array.isArray(body) || 'requestId' in body || 'workspaceId' in body) {
      throw new BadRequestException('Invalid Git request');
    }
    const requestId = randomUUID();
    const envelope = {
      type: 'workspace.git.request', protocolVersion: '2', messageId: randomUUID(), deviceId,
      sentAt: new Date().toISOString(), payload: { ...body, requestId, workspaceId },
    };
    const validated = this.validator.validate(envelope);
    if (!validated.ok) throw new BadRequestException(validated.detail);
    const payload = validated.message.envelope.payload;
    const { action } = payload;
    const client = this.registry.getClient(deviceId);
    if (!client) throw new ServiceUnavailableException('Mac is offline');
    const access = this.access.get(client)?.get(workspaceId)?.access;
    const writes = action !== 'status' && action !== 'diff';
    const longerOperation = writes || (payload.action === 'status' && payload.fetch);
    if (!access) throw new ForbiddenException('Git project is not open on this Mac');
    // Older Mac clients can still advertise read-only projects.
    if (writes && access === 'read') throw new ForbiddenException('This Mac client only supports viewing this Git project');
    if (this.pending.size >= 32) throw new ServiceUnavailableException('Too many Git requests');

    const result = await new Promise<WorkspaceGitResultPayload>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(requestId);
        reject(new GatewayTimeoutException(writes
          ? 'Mac did not confirm the Git operation; refresh before retrying'
          : 'Mac did not respond to the Git request'));
      }, longerOperation ? 55_000 : 35_000);
      timer.unref();
      this.pending.set(requestId, { client, deviceId, workspaceId, action, resolve, reject, timer });
      try {
        client.send(JSON.stringify({ event: 'message', data: validated.message.envelope }), error => {
          if (error) this.fail(requestId, new ServiceUnavailableException('Unable to contact Mac'));
        });
      } catch {
        this.fail(requestId, new ServiceUnavailableException('Unable to contact Mac'));
      }
    });
    switch (result.outcome) {
      case 'ok': return { outcome: 'ok', snapshot: result.snapshot, diff: result.diff };
      case 'forbidden': throw new ForbiddenException('The requested Git project or path is unavailable on this Mac');
      case 'not_repository': throw new NotFoundException('Git worktree root is no longer available on this Mac');
      case 'busy': throw new ConflictException('Another Git operation is running in this repository');
      case 'target_changed': throw new ConflictException('Branch or upstream changed; refresh before retrying');
      case 'staged_changes_changed': throw new ConflictException('Branch or staged changes changed; refresh before retrying');
      case 'too_large': throw new BadRequestException('Git output exceeds the display limit');
      case 'timeout': throw new GatewayTimeoutException('Git timed out; refresh before retrying');
      case 'failed': throw new BadGatewayException(writes
        ? 'Git failed on the Mac. Check the index, Git configuration or authentication in the terminal.'
        : 'Git failed on the Mac. Check the repository and Git installation.');
    }
  }

  accept(client: WebSocket, envelope: Envelope<WorkspaceGitResultPayload>): boolean {
    const result = envelope.payload;
    const request = this.pending.get(result.requestId);
    if (!request || request.client !== client || request.deviceId !== envelope.deviceId
      || request.workspaceId !== result.workspaceId
      || !this.registry.isRegisteredClient(client, envelope.deviceId)) return false;
    if ((request.action === 'status' || request.action === 'diff') && !this.access.get(client)?.has(request.workspaceId)) {
      this.fail(result.requestId, new ForbiddenException('Git project is no longer open on this Mac'));
      return true;
    }
    if (result.outcome === 'ok' && (
      (request.action === 'status') !== (result.snapshot !== undefined)
      || (request.action === 'diff') !== (result.diff !== undefined)
      || (result.diff !== undefined && Buffer.byteLength(result.diff) > 128 * 1024)
    )) {
      this.fail(result.requestId, new BadGatewayException('Mac returned an invalid Git response'));
    } else {
      clearTimeout(request.timer);
      this.pending.delete(result.requestId);
      request.resolve(result);
    }
    return true;
  }

  disconnect(client: WebSocket): void {
    this.access.delete(client);
    for (const [id, request] of this.pending) {
      if (request.client === client) this.fail(id, new ServiceUnavailableException(
        'Mac disconnected before confirming the Git operation; refresh before retrying',
      ));
    }
  }

  onModuleDestroy(): void {
    for (const id of this.pending.keys()) this.fail(id, new ServiceUnavailableException('Server is shutting down'));
  }

  private fail(id: string, error: Error): void {
    const request = this.pending.get(id);
    if (!request) return;
    clearTimeout(request.timer);
    this.pending.delete(id);
    request.reject(error);
  }
}
