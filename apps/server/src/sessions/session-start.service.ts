import {
  BadRequestException, ConflictException, GatewayTimeoutException, Injectable, Logger, NotFoundException,
  type OnModuleDestroy, type OnModuleInit, ServiceUnavailableException,
} from '@nestjs/common';
import { randomUUID } from 'node:crypto';
import Ajv2020 from 'ajv/dist/2020';
import {
  sessionStartSchema, workspaceDirectoriesRequestSchema, type CommandAckPayload, type Envelope, type SessionStartPayload,
  type WorkspaceDirectoriesRequestPayload, type WorkspaceDirectoriesResultPayload,
} from '@termrelay/contracts';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import { WorkspaceRepository } from './workspace.repository';
import { SessionStartRepository } from './session-start.repository';
import { SessionsService } from './sessions.service';
import type { SessionStartEntity } from './session-start.entity';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
const UNKNOWN = '创建结果未知；请刷新会话列表核实。相同请求不会再次启动进程。';
const ajv = new Ajv2020({ strict: true }).addFormat('uuid', UUID);
const validate = ajv.compile<SessionStartPayload>(sessionStartSchema);
const validateDirectoryRequest = ajv.compile<WorkspaceDirectoriesRequestPayload>(workspaceDirectoriesRequestSchema);

interface PendingDirectories {
  client: WebSocket;
  deviceId: string;
  workspaceId: string;
  timer: NodeJS.Timeout;
  resolve: (value: { subdirectories: string[] }) => void;
  reject: (error: Error) => void;
}

@Injectable()
export class SessionStartService implements OnModuleInit, OnModuleDestroy {
  private readonly logger = new Logger(SessionStartService.name);
  private readonly queues = new Map<string, Promise<void>>();
  private readonly pendingDirectories = new Map<string, PendingDirectories>();
  private unsubscribe?: () => void;

  constructor(
    private readonly store: SessionStartRepository,
    private readonly workspaces: WorkspaceRepository,
    private readonly registry: DeviceConnectionRegistry,
    private readonly sessions: SessionsService,
  ) {}

  async onModuleInit(): Promise<void> {
    if (this.workspaces.enabled) await this.store.markUnknown();
    this.unsubscribe = this.registry.subscribe(device => {
      if (device.presence === 'offline') void this.disconnected(device.deviceId).catch(error => this.logger.error(String(error)));
    });
  }

  onModuleDestroy(): void {
    this.unsubscribe?.();
    for (const id of this.pendingDirectories.keys()) {
      this.failDirectories(id, new ServiceUnavailableException('服务端正在关闭。'));
    }
  }

  async directories(deviceId: string, workspaceId: string, subdirectory: unknown): Promise<{ subdirectories: string[] }> {
    const requestId = randomUUID();
    const payload = { requestId, workspaceId, subdirectory };
    if (!deviceId || deviceId.length > 128 || !validateDirectoryRequest(payload)) {
      throw new BadRequestException('无效的工作区目录。');
    }
    const workspace = await this.workspaces.findById(workspaceId);
    if (!workspace?.available || !workspace.remoteStartAllowed || workspace.deviceId !== deviceId) {
      throw new NotFoundException('所选工作区已不可用。');
    }
    const client = this.registry.getClient(deviceId);
    if (!client) throw new ServiceUnavailableException('远端设备不在线。');
    if (this.pendingDirectories.size >= 64
      || [...this.pendingDirectories.values()].filter(request => request.client === client).length >= 8) {
      throw new ConflictException('目录查询繁忙，请稍后重试。');
    }
    const envelope: Envelope<WorkspaceDirectoriesRequestPayload> = {
      type: 'workspace.directories.request', protocolVersion: '2', messageId: randomUUID(), deviceId,
      sentAt: new Date().toISOString(), payload,
    };
    return new Promise((resolve, reject) => {
      const fail = () => this.failDirectories(requestId, new ServiceUnavailableException('无法联系远端设备。'));
      const timer = setTimeout(() => this.failDirectories(requestId,
        new GatewayTimeoutException('远端未及时返回目录，请重试或确认远端客户端已更新。')), 8_000);
      timer.unref();
      this.pendingDirectories.set(requestId, { client, deviceId, workspaceId, timer, resolve, reject });
      try {
        client.send(JSON.stringify({ event: 'message', data: envelope }), error => { if (error) fail(); });
      } catch { fail(); }
    });
  }

  acceptDirectories(client: WebSocket, envelope: Envelope<WorkspaceDirectoriesResultPayload>): void {
    const result = envelope.payload;
    const pending = this.pendingDirectories.get(result.requestId);
    if (!pending || pending.client !== client || pending.deviceId !== envelope.deviceId
      || pending.workspaceId !== result.workspaceId || !this.registry.isRegisteredClient(client, envelope.deviceId)) return;
    if (result.outcome === 'unavailable') {
      this.failDirectories(result.requestId, new NotFoundException('目录不存在或无法访问，请返回上一级。'));
      return;
    }
    this.pendingDirectories.delete(result.requestId);
    clearTimeout(pending.timer);
    pending.resolve({ subdirectories: result.subdirectories });
  }

  disconnectDirectories(client: WebSocket): void {
    for (const [id, pending] of this.pendingDirectories) {
      if (pending.client === client) this.failDirectories(id, new ServiceUnavailableException('远端设备已断开。'));
    }
  }

  private failDirectories(id: string, error: Error): void {
    const pending = this.pendingDirectories.get(id);
    if (!pending) return;
    this.pendingDirectories.delete(id);
    clearTimeout(pending.timer);
    pending.reject(error);
  }

  async disconnected(deviceId: string): Promise<void> {
    if (this.workspaces.enabled) await this.store.markUnknown(deviceId);
  }

  async isCreationID(id: string): Promise<boolean> {
    return this.workspaces.enabled && (await this.store.find(id.toLowerCase())) !== null;
  }

  async targets() {
    const workspaces = await this.workspaces.listRemote();
    return workspaces.flatMap(workspace => {
      if (!this.registry.getClient(workspace.deviceId) || !workspace.launchOptions?.length) return [];
      return [{
        deviceId: workspace.deviceId, workspaceId: workspace.id,
        displayName: workspace.displayName, launchOptions: workspace.launchOptions,
      }];
    });
  }

  async create(input: unknown): Promise<SessionStartEntity> {
    if (!input || typeof input !== 'object' || Array.isArray(input)) throw new BadRequestException('Invalid creation request.');
    const { requestId, deviceId, ...payload } = input as Record<string, unknown>;
    if (typeof requestId !== 'string' || !UUID.test(requestId) || typeof deviceId !== 'string'
      || !deviceId || deviceId.length > 128 || !validate(payload)) throw new BadRequestException('Invalid creation request.');
    const id = requestId.toLowerCase();
    const prior = this.queues.get(deviceId) ?? Promise.resolve();
    const task = prior.then(() => this.launch(id, deviceId, payload));
    const settled = task.then(() => undefined, () => undefined);
    this.queues.set(deviceId, settled);
    void settled.then(() => { if (this.queues.get(deviceId) === settled) this.queues.delete(deviceId); });
    return task;
  }

  async get(id: string): Promise<SessionStartEntity> {
    if (!UUID.test(id)) throw new BadRequestException('Invalid request ID.');
    let request = await this.store.find(id.toLowerCase());
    if (!request) throw new NotFoundException('Creation request not found.');
    if (['pending', 'accepted', 'unknown'].includes(request.status)) {
      const session = await this.sessions.findById(request.id);
      if (session && session.deviceId === request.deviceId && session.workspaceId === request.request.workspaceId
        && session.toolKey === request.request.toolKey && session.runtimeMode === request.request.runtimeMode
        && session.origin !== 'external') {
        await this.store.update(request.id, 'completed', null);
      } else if (request.status !== 'unknown' && Date.now() - request.createdAt.getTime() >= 60_000) {
        await this.store.update(request.id, 'unknown', UNKNOWN);
      }
      request = (await this.store.find(request.id))!;
    }
    return request;
  }

  async acknowledge(client: WebSocket, envelope: Envelope<CommandAckPayload>): Promise<boolean> {
    if (envelope.commandId?.toLowerCase() !== envelope.sessionId?.toLowerCase()) return false;
    const request = await this.store.find(envelope.commandId!.toLowerCase());
    if (!request) return false;
    if (request.deviceId !== envelope.deviceId || !this.registry.isRegisteredClient(client, envelope.deviceId)) {
      throw new ConflictException('Creation acknowledgement belongs to another device connection.');
    }
    const status = envelope.payload.status;
    if (status === 'accepted') await this.store.update(request.id, 'accepted', null);
    else if (status === 'completed') {
      const result = await this.get(request.id);
      if (result.status !== 'completed') await this.store.update(request.id, 'unknown', UNKNOWN);
    } else {
      await this.store.update(request.id, 'failed', envelope.payload.message?.slice(0, 2048) ?? 'Device rejected session creation.');
    }
    return true;
  }

  private async launch(id: string, deviceId: string, payload: SessionStartPayload): Promise<SessionStartEntity> {
    const existing = await this.store.find(id);
    if (existing) {
      if (existing.deviceId !== deviceId || !sameRequest(existing.request, payload)) throw new ConflictException('Request ID is already bound to another creation request.');
      return this.get(id);
    }
    const workspace = await this.workspaces.findById(payload.workspaceId);
    if (!workspace || workspace.deviceId !== deviceId || !workspace.available || !workspace.remoteStartAllowed
      || !workspace.launchOptions?.some(option => option.toolKey === payload.toolKey && option.runtimeMode === payload.runtimeMode)) {
      throw new ConflictException('Workspace or tool/mode is not authorized for remote creation.');
    }
    const client = this.registry.getClient(deviceId);
    if (!client) throw new ServiceUnavailableException('Target device is offline.');
    if (await this.sessions.findById(id)) throw new ConflictException('Session ID already exists.');
    const active = (await this.sessions.list()).filter(s => s.deviceId === deviceId && ['starting', 'running', 'stopping'].includes(s.status)).length;
    if (active + await this.store.countPending(deviceId) >= 8) throw new ConflictException('Device has reached the eight-session creation limit.');
    if (!(await this.store.reserve(id, deviceId, payload))) {
      const reserved = await this.store.find(id);
      if (!reserved || reserved.deviceId !== deviceId || !sameRequest(reserved.request, payload)) throw new ConflictException('Request ID conflict.');
      return this.get(id);
    }
    try {
      if (this.registry.getClient(deviceId) !== client) throw new Error('Device connection changed before delivery.');
      client.send(JSON.stringify({ event: 'message', data: {
        type: 'session.start', protocolVersion: '2', messageId: randomUUID(), deviceId,
        sessionId: id, commandId: id, sentAt: new Date().toISOString(), payload,
      } }), error => {
        if (error) void this.store.update(id, 'unknown', UNKNOWN).catch(failure => this.logger.error(String(failure)));
      });
    } catch (error) {
      this.logger.warn(`Remote session delivery failed: ${String(error)}`);
      await this.store.update(id, 'unknown', UNKNOWN);
    }
    return this.get(id);
  }
}

function sameRequest(a: SessionStartPayload, b: SessionStartPayload): boolean {
  return a.workspaceId === b.workspaceId && a.toolKey === b.toolKey && a.runtimeMode === b.runtimeMode
    && a.rows === b.rows && a.columns === b.columns && a.displayName === b.displayName
    && a.subdirectory === b.subdirectory && a.newFolder === b.newFolder;
}
