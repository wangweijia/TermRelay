import { Injectable, Logger, type OnModuleDestroy, type OnModuleInit } from '@nestjs/common';
import type {
  SessionEndedPayload,
  SessionTodoPayload,
  SessionStartedPayload,
  TerminalOutputPayload,
  ToolEventPayload,
  WorkspaceRegisteredPayload,
} from '@termrelay/contracts';
import { randomUUID } from 'node:crypto';
import { DevicesService } from '../devices/devices.service';
import {
  DeviceConnectionRegistry,
  type DeviceSnapshot,
} from '../realtime/device-connection.registry';
import {
  SessionRepository,
  type SessionEventRecord,
  type SessionDeleteResult,
  type SessionRecord,
  type PendingApprovalRecord,
  type SessionWriteResult,
} from './session.repository';
import { WorkspaceRepository } from './workspace.repository';
import { timelinePage, type TimelinePage } from './timeline';

export type ClientEventResult =
  | { status: 'accepted' | 'duplicate' }
  | {
      status: 'error';
      code: 'unknown_device' | 'unknown_session' | 'unauthorized_workspace' | 'conflict';
      detail: string;
      expectedSeq?: number;
    };

export interface SessionEventNotification {
  deviceId: string;
  sessionId: string;
  event: SessionEventRecord;
}

export type SessionEventListener = (notification: SessionEventNotification) => void;
export type SessionStateListener = (session: SessionRecord) => void;

@Injectable()
export class SessionsService implements OnModuleInit, OnModuleDestroy {
  private readonly logger = new Logger(SessionsService.name);
  private readonly queues = new Map<string, Promise<void>>();
  private readonly listeners = new Set<SessionEventListener>();
  private readonly stateListeners = new Set<SessionStateListener>();
  private unsubscribeDevices?: () => void;

  constructor(
    private readonly devices: DevicesService,
    private readonly registry: DeviceConnectionRegistry,
    private readonly workspaces: WorkspaceRepository,
    private readonly sessions: SessionRepository,
  ) {}

  async onModuleInit(): Promise<void> {
    this.unsubscribeDevices = this.registry.subscribe((snapshot) => {
      if (snapshot.presence === 'offline') this.finishDisconnectedDevice(snapshot);
    });
    // No client connection survives a Server restart. Any genuinely active App
    // session will announce itself again immediately after reconnecting.
    await this.sessions.finishAllActive();
  }

  async onModuleDestroy(): Promise<void> {
    this.unsubscribeDevices?.();
    this.unsubscribeDevices = undefined;
    await this.waitForWrites();
  }

  async finishSession(sessionId: string): Promise<void> {
    const session = await this.sessions.finishById(sessionId);
    if (session && session !== 'purged') this.publishState(session);
  }

  finishReportedSession(
    deviceId: string,
    sessionId: string,
    payload: SessionEndedPayload,
  ): Promise<ClientEventResult> {
    return this.serialize(deviceId, async () => {
      const session = await this.sessions.findById(sessionId);
      if (!session || session.deviceId !== deviceId) {
        return error('unknown_session', 'Session does not exist for this device.');
      }
      const updated = await this.sessions.finishById(
        sessionId,
        new Date(payload.finishedAt),
        payload.status,
      );
      if (!updated) return error('unknown_session', 'Session no longer exists.');
      if (updated !== 'purged') this.publishState(updated);
      return { status: 'accepted' };
    });
  }

  registerWorkspace(
    deviceId: string,
    payload: WorkspaceRegisteredPayload,
  ): Promise<ClientEventResult> {
    return this.serialize(deviceId, async () => {
      if (!(await this.devices.findById(deviceId))) {
        return error('unknown_device', 'Device is not registered.');
      }
      if (!this.workspaces.enabled) {
        return error('conflict', 'Workspace persistence requires a database.');
      }
      const result = await this.workspaces.register(deviceId, payload);
      return result === 'accepted'
        ? { status: 'accepted' }
        : error('conflict', 'Workspace ID belongs to another device.');
    });
  }

  registerSession(
    deviceId: string,
    sessionId: string,
    payload: SessionStartedPayload,
  ): Promise<ClientEventResult> {
    return this.serialize(deviceId, async () => {
      const workspace = await this.workspaces.findById(payload.workspaceId);
      if (
        !workspace ||
        workspace.deviceId !== deviceId ||
        !workspace.available
      ) {
        return error(
          'unauthorized_workspace',
          'Session workspace is not registered and available for this device.',
        );
      }
      const result = await this.sessions.registerStarted(
        deviceId,
        sessionId,
        payload,
      );
      this.publishAccepted(deviceId, sessionId, result);
      return mapSessionWrite(result);
    });
  }

  appendTerminalOutput(
    deviceId: string,
    sessionId: string,
    seq: number,
    payload: TerminalOutputPayload,
  ): Promise<ClientEventResult> {
    return this.serialize(deviceId, async () => {
      const result = await this.sessions.appendTerminalOutput(
        deviceId,
        sessionId,
        seq,
        payload,
      );
      this.publishAccepted(deviceId, sessionId, result);
      return mapSessionWrite(result);
    });
  }

  appendToolEvent(
    deviceId: string,
    sessionId: string,
    seq: number,
    payload: ToolEventPayload,
  ): Promise<ClientEventResult> {
    return this.serialize(deviceId, async () => {
      const result = await this.sessions.appendToolEvent(deviceId, sessionId, seq, payload);
      this.publishAccepted(deviceId, sessionId, result);
      return mapSessionWrite(result);
    });
  }

  async list(): Promise<SessionRecord[]> {
    await this.waitForWrites();
    return this.sessions.list();
  }

  async listControllerSessions(deviceId: string, cursor: string | undefined, limit: number): Promise<SessionRecord[]> {
    await this.waitForWrites();
    return this.sessions.listControllerSessions(deviceId, cursor, limit);
  }

  async listCopilotHistoryForDevice(
    deviceId: string,
    cursor: { updatedAt: Date; id: string } | undefined,
    limit: number,
    scope: 'copilot' | 'external' = 'copilot',
  ): Promise<SessionRecord[]> {
    await this.waitForWrites();
    return this.sessions.listCopilotHistoryForDevice(deviceId, cursor, limit, scope);
  }

  async listPendingApprovals(): Promise<PendingApprovalRecord[]> {
    await this.waitForWrites();
    return this.sessions.listPendingApprovals();
  }

  async findById(id: string): Promise<SessionRecord | undefined> {
    await this.waitForWrites();
    return this.sessions.findById(id);
  }

  async findOwnedSession(
    deviceId: string,
    sessionId: string,
  ): Promise<SessionRecord | undefined> {
    const session = await this.findById(sessionId);
    return session?.deviceId === deviceId ? session : undefined;
  }

  async setAutoApprove(
    sessionId: string,
    policy: boolean | number,
    expectedDeviceId?: string,
  ): Promise<SessionRecord | undefined> {
    const current = await this.findById(sessionId);
    if (!current || (expectedDeviceId && current.deviceId !== expectedDeviceId) ||
        (current.origin === 'external' && policy !== false) ||
        (typeof policy === 'number' && current.runtimeMode !== 'acp')) return undefined;
    const updated = await this.serialize(current.deviceId, () =>
      this.sessions.updateAutoApprove(sessionId, policy),
    );
    if (!updated) return undefined;
    this.publishState(updated);
    this.pushSessionSync(updated);
    return updated;
  }

  markUserMessageIntent(deviceId: string, sessionId: string): Promise<boolean> {
    return this.serialize(deviceId, () => this.sessions.markUserMessageIntent(deviceId, sessionId));
  }

  async updateTodo(deviceId: string, sessionId: string, todo: SessionTodoPayload): Promise<void> {
    await this.serialize(deviceId, async () => {
      const updated = await this.sessions.updateTodo(deviceId, sessionId, todo);
      if (updated) this.publishState(updated);
    });
  }

  async deleteFinished(id: string, purge: boolean): Promise<SessionDeleteResult> {
    await this.waitForWrites();
    return this.sessions.deleteFinished(id, purge);
  }

  async listEvents(
    sessionId: string,
    afterSeq: number,
    limit: number,
  ): Promise<SessionEventRecord[] | undefined> {
    await this.waitForWrites();
    if (!(await this.sessions.findById(sessionId))) return undefined;
    return this.sessions.listEvents(sessionId, afterSeq, limit);
  }

  async timeline(sessionId: string, beforeSeq: number): Promise<TimelinePage> {
    await this.waitForWrites();
    return timelinePage((before, limit) => this.sessions.listEventsBefore(sessionId, before, limit), beforeSeq);
  }

  async listHumanRequests(sessionId: string, beforeSeq?: number, limit = 20): Promise<SessionEventRecord[]> {
    await this.waitForWrites();
    return this.sessions.listHumanRequests(sessionId, beforeSeq, limit);
  }

  async latestConfiguration(sessionId: string): Promise<SessionEventRecord | undefined> {
    await this.waitForWrites();
    return this.sessions.latestConfiguration(sessionId);
  }

  async findHumanRequest(sessionId: string, request: { kind: string; id: string; turnId: string }): Promise<SessionEventRecord | undefined> {
    await this.waitForWrites();
    return (await this.sessions.listHumanRequests(sessionId, undefined, 1, request))[0];
  }

  async listEventsBefore(
    sessionId: string,
    beforeSeq: number | undefined,
    limit: number,
    messagesOnly = false,
  ): Promise<SessionEventRecord[] | undefined> {
    await this.waitForWrites();
    if (!(await this.sessions.findById(sessionId))) return undefined;
    return this.sessions.listEventsBefore(sessionId, beforeSeq, limit, messagesOnly);
  }

  subscribe(listener: SessionEventListener): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  subscribeState(listener: SessionStateListener): () => void {
    this.stateListeners.add(listener);
    return () => this.stateListeners.delete(listener);
  }

  private serialize<T>(key: string, work: () => Promise<T>): Promise<T> {
    const previous = this.queues.get(key) ?? Promise.resolve();
    const operation = previous.catch(() => undefined).then(work);
    const tracked = operation
      .then(() => undefined, () => undefined)
      .finally(() => {
        if (this.queues.get(key) === tracked) this.queues.delete(key);
      });
    this.queues.set(key, tracked);
    return operation;
  }

  private async waitForWrites(): Promise<void> {
    await Promise.all(this.queues.values());
  }

  private finishDisconnectedDevice(snapshot: DeviceSnapshot): void {
    void this.serialize(snapshot.deviceId, () =>
      this.sessions.finishActiveForDevice(
        snapshot.deviceId,
        snapshot.disconnectedAt ? new Date(snapshot.disconnectedAt) : new Date(),
      ),
    ).catch((error: unknown) => {
      const detail = error instanceof Error ? error.message : String(error);
      this.logger.error(`Failed to finish sessions for ${snapshot.deviceId}: ${detail}`);
    });
  }

  private publishAccepted(
    deviceId: string,
    sessionId: string,
    result: SessionWriteResult,
  ): void {
    if (result.status !== 'accepted') return;
    const notification: SessionEventNotification = {
      deviceId,
      sessionId,
      event: cloneEvent(result.event),
    };
    for (const listener of this.listeners) listener(notification);
    if (result.session) this.publishState(result.session);
  }

  private publishState(session: SessionRecord): void {
    for (const listener of this.stateListeners) listener({ ...session });
  }

  private pushSessionSync(session: SessionRecord): void {
    const client = this.registry.getClient(session.deviceId);
    if (!client) return;
    try {
      client.send(JSON.stringify({
        event: 'message',
        data: {
          type: 'session.synced',
          protocolVersion: '2',
          messageId: randomUUID(),
          deviceId: session.deviceId,
          sessionId: session.id,
          sentAt: new Date().toISOString(),
          payload: {
            lastAcceptedSeq: session.stateVersion,
            autoApproveEnabled: session.autoApproveEnabled,
            ...(session.autoApprovePolicy === undefined ? {} : { autoApprovePolicy: session.autoApprovePolicy }),
          },
        },
      }));
    } catch {
      this.logger.warn(`Failed to sync auto-approve state for ${session.id}.`);
    }
  }
}

function mapSessionWrite(result: SessionWriteResult): ClientEventResult {
  switch (result.status) {
    case 'accepted':
    case 'duplicate':
      return { status: result.status };
    case 'unknown_session':
      return error('unknown_session', 'Session does not exist for this device.');
    case 'conflict':
      return error('conflict', result.detail, result.expectedSeq);
  }
}

function cloneEvent(event: SessionEventRecord): SessionEventRecord {
  return {
    ...event,
    payload: structuredClone(event.payload),
  };
}

function error(
  code: Extract<ClientEventResult, { status: 'error' }>['code'],
  detail: string,
  expectedSeq?: number,
): ClientEventResult {
  return { status: 'error', code, detail, ...(expectedSeq ? { expectedSeq } : {}) };
}
