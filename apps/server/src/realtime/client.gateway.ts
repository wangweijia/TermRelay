import { AttachmentsService } from '../sessions/attachments.service';
import { HttpException, Logger, Optional } from '@nestjs/common';
import {
  ConnectedSocket,
  MessageBody,
  OnGatewayConnection,
  OnGatewayDisconnect,
  SubscribeMessage,
  WebSocketGateway,
} from '@nestjs/websockets';
import type {
  DeviceRegisteredPayload,
  Envelope,
  ProtocolErrorCode,
  ProtocolErrorPayload,
  SessionHistoryListedPayload,
  SessionHistoryPayload,
  SessionHistoryDeletedPayload,
  SessionSyncedPayload,
} from '@termrelay/contracts';
import { randomUUID } from 'node:crypto';
import type WebSocket from 'ws';
import { ClientConnectionAuthorizations } from '../client-auth/client-connection-authorizations';
import { ControllerConnections } from '../client-auth/controller-connections';
import { lanPeerSockets } from '../client-auth/lan-peer-boundary';
import { PeerAccessService } from '../client-auth/peer-access.service';
import { SessionsService } from '../sessions/sessions.service';
import { ShortcutsService } from '../shortcuts/shortcuts.service';
import { FilePreviewService } from '../sessions/file-preview.service';
import { WorkspaceGitService } from '../sessions/workspace-git.service';
import { ToolUsageService } from '../sessions/tool-usage.service';
import { AIService } from '../ai/ai.service';
import { SessionStartService } from '../sessions/session-start.service';
import { DeviceConnectionRegistry } from './device-connection.registry';
import { CommandRelayService } from './command-relay.service';
import {
  ProtocolValidator,
  type ValidClientMessage,
} from './protocol-validator';

const HISTORY_LIST_LIMIT = 100;
const HISTORY_EVENT_LIMIT = 50;
const HISTORY_EVENT_BYTES = 2_000_000;

function encodeHistoryCursor(session: { updatedAt: string; id: string }): string {
  return `${Buffer.from(session.updatedAt).toString('base64url')}.${Buffer.from(session.id).toString('base64url')}`;
}

function parseHistoryCursor(cursor: string): { updatedAt: Date; id: string } | undefined {
  const parts = cursor.split('.');
  if (parts.length !== 2) return undefined;
  const [encodedDate, encodedId] = parts;
  if (!encodedDate || !encodedId) return undefined;
  const dateText = Buffer.from(encodedDate, 'base64url').toString('utf8');
  const id = Buffer.from(encodedId, 'base64url').toString('utf8');
  if (!id || id.length > 128 || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/u.test(dateText)
    || Buffer.from(dateText).toString('base64url') !== encodedDate
    || Buffer.from(id).toString('base64url') !== encodedId) return undefined;
  const updatedAt = new Date(dateText);
  return !Number.isNaN(updatedAt.getTime()) && updatedAt.toISOString() === dateText
    ? { updatedAt, id } : undefined;
}

@WebSocketGateway({ path: '/ws/client' })
export class ClientGateway implements OnGatewayConnection, OnGatewayDisconnect {
  protected readonly isPublicGateway: boolean = false;
  private readonly logger = new Logger(ClientGateway.name);

  constructor(
    private readonly validator: ProtocolValidator,
    private readonly registry: DeviceConnectionRegistry,
    private readonly sessions: SessionsService,
    @Optional() private readonly commands?: CommandRelayService,
    @Optional() private readonly authorizations?: ClientConnectionAuthorizations,
    @Optional() private readonly shortcuts?: ShortcutsService,
    @Optional() private readonly previews?: FilePreviewService,
    @Optional() private readonly ai?: AIService,
    @Optional() private readonly starts?: SessionStartService,
    @Optional() private readonly attachments?: AttachmentsService,
    @Optional() private readonly controllers?: ControllerConnections,
    @Optional() private readonly workspaceGit?: WorkspaceGitService,
    @Optional() private readonly toolUsage?: ToolUsageService,
    @Optional() private readonly peerAccess?: PeerAccessService,
  ) {}

  handleConnection(client: WebSocket): void {
    if (this.isPublicGateway && this.controllers?.get(client)) {
      void this.controllers.connected(client).catch(() => client.close(1011, 'controller unavailable'));
      return;
    }
    if (this.isPublicGateway && !this.authorizations?.get(client)) {
      client.close(1008, 'unauthorized');
      return;
    }

    const identity = this.authorizations?.get(client);
    if (identity?.platform !== 'android') {
      this.registry.connect(client);
      return;
    }
    if (identity.expiresAt) {
      const expiresAt = identity.expiresAt.getTime();
      let expiry: NodeJS.Timeout;
      const expire = () => {
        const remaining = expiresAt - Date.now();
        if (remaining <= 0) client.close(4003, 'authorization expired');
        else expiry = setTimeout(expire, Math.min(remaining, 2_147_483_647));
      };
      expire();
      client.once('close', () => clearTimeout(expiry));
    }
  }

  handleDisconnect(client: WebSocket): void {
    if (this.controllers?.get(client)) return;
    if (this.authorizations?.get(client)?.platform === 'android') {
      this.authorizations.detach(client);
      return;
    }
    const deviceId = this.registry.getDeviceId(client);
    if (deviceId && this.registry.getClient(deviceId) === client) {
      void this.shortcuts?.disconnected(deviceId);
    }
    this.registry.disconnect(client);
    this.workspaceGit?.disconnect(client);
    this.toolUsage?.disconnect(client);
    this.starts?.disconnectDirectories(client);
    this.authorizations?.detach(client);
  }

  @SubscribeMessage('message')
  async handleMessage(
    @ConnectedSocket() client: WebSocket,
    @MessageBody() input: unknown,
  ): Promise<void> {
    if (this.isPublicGateway && this.controllers?.get(client)) {
      try { await this.controllers.message(client, input); } catch { client.close(1011, 'controller unavailable'); }
      return;
    }
    if (this.isPublicGateway && !this.authorizations?.get(client)) {
      client.close(1008, 'unauthorized');
      return;
    }
    const result = this.validator.validate(input);
    if (!result.ok) {
      this.sendProtocolError(
        client,
        result.code,
        result.detail,
        result.relatedMessageId,
      );
      if (result.code === 'unsupported_version') {
        client.close(1002, 'unsupported protocol version');
      }
      return;
    }

    const identity = this.authorizations?.get(client);
    if (identity?.platform === 'android') {
      const { envelope, type } = result.message;
      if (identity.expiresAt && identity.expiresAt <= new Date()) {
        client.close(4003, 'authorization expired');
        return;
      }
      if (envelope.deviceId !== identity.deviceId || envelope.sessionId !== undefined ||
        envelope.commandId !== undefined || envelope.seq !== undefined || !this.peerAccess) {
        this.rejectUnregistered(client, envelope.messageId);
        return;
      }
      try {
        if (type === 'peer.enroll') {
          await this.peerAccess.enroll(client, identity, identity.deviceName ?? 'Android', result.message.envelope.payload, envelope.messageId);
        } else if (type === 'peer.grants.get') {
          await this.peerAccess.refreshMacGrants(client, identity, envelope.messageId);
        } else if (type === 'peer.signal') {
          await this.peerAccess.relaySignal(client, identity, result.message.envelope.payload);
        } else {
          this.rejectUnregistered(client, envelope.messageId);
        }
      } catch (error: unknown) {
        if (error instanceof HttpException && error.getStatus() < 500) {
          this.sendProtocolError(client, 'conflict', error.message, envelope.messageId);
        } else {
          this.logger.warn('Android peer discovery or signaling is unavailable.');
          this.sendProtocolError(client, 'internal_error', 'Peer connection service unavailable.', envelope.messageId);
        }
      }
      return;
    }
    if (result.message.type === 'device.register') {
      const { envelope } = result.message;
      const authorizedDeviceId = this.authorizations?.get(client)?.deviceId;
      if (authorizedDeviceId && authorizedDeviceId !== envelope.deviceId) {
        this.rejectUnregistered(client, envelope.messageId);
        return;
      }
      if (this.registry.getClient(envelope.deviceId) && this.registry.getClient(envelope.deviceId) !== client) {
        await this.shortcuts?.disconnected(envelope.deviceId);
        await this.starts?.disconnected(envelope.deviceId);
      }
      const device = this.registry.register(
        client,
        envelope.deviceId,
        envelope.payload,
      );
      this.sendEnvelope<DeviceRegisteredPayload>(client, {
        type: 'device.registered',
        protocolVersion: '2',
        messageId: randomUUID(),
        deviceId: device.deviceId,
        sentAt: new Date().toISOString(),
        payload: {
          registeredAt: device.registeredAt,
          heartbeatIntervalMs: this.registry.heartbeatIntervalMs,
          heartbeatTimeoutMs: this.registry.heartbeatTimeoutMs,
        },
      });
      this.logger.log(`Device registered: ${device.deviceId}`);
      return;
    }

    if (result.message.type === 'device.heartbeat') {
      const { envelope } = result.message;
      const heartbeat = this.registry.heartbeat(
        client,
        envelope.deviceId,
        envelope.payload,
      );
      if (!heartbeat) {
        this.rejectUnregistered(client, envelope.messageId);
      }
      return;
    }

    if (
      !this.registry.isRegisteredClient(
        client,
        result.message.envelope.deviceId,
      )
    ) {
      this.rejectUnregistered(client, result.message.envelope.messageId);
      return;
    }

    if (result.message.type === 'peer.enroll' || result.message.type === 'peer.grants.get' || result.message.type === 'peer.signal') {
      const { envelope } = result.message;
      const authorization = this.authorizations?.get(client);
      const device = this.registry.getDevice(envelope.deviceId);
      const lan = !this.isPublicGateway && lanPeerSockets.has(client);
      if ((!authorization && !lan) || !this.peerAccess || device?.platform !== 'macOS') {
        this.rejectUnregistered(client, envelope.messageId);
        return;
      }
      try {
        if (!authorization) {
          if (result.message.type === 'peer.enroll') {
            this.peerAccess.enrollLan(client, device.deviceId, result.message.envelope.payload, envelope.messageId);
          } else if (result.message.type === 'peer.grants.get') {
            this.peerAccess.refreshLanGrants(client, device.deviceId, envelope.messageId);
          } else {
            this.peerAccess.relayLanSignal(client, device.deviceId, result.message.envelope.payload);
          }
        } else if (result.message.type === 'peer.enroll') {
          await this.peerAccess.enroll(client, authorization, device.name, result.message.envelope.payload, envelope.messageId);
        } else if (result.message.type === 'peer.grants.get') {
          await this.peerAccess.refreshMacGrants(client, authorization, envelope.messageId);
        } else {
          await this.peerAccess.relaySignal(client, authorization, result.message.envelope.payload);
        }
      } catch (error: unknown) {
        if (error instanceof HttpException && error.getStatus() < 500) {
          this.sendProtocolError(client, 'conflict', error.message, envelope.messageId);
        } else {
          this.logger.warn('Peer discovery or signaling is unavailable.');
          this.sendProtocolError(client, 'internal_error', 'Peer connection service unavailable.', envelope.messageId);
        }
      }
      return;
    }

    if (result.message.type === 'ai.capabilities' || result.message.type === 'ai.update') {
      if (this.isPublicGateway) return;
      if (result.message.type === 'ai.capabilities') this.ai?.publishCapabilities(client,result.message.envelope.deviceId,result.message.envelope.payload);
      else await this.ai?.update(client,result.message.envelope.deviceId,result.message.envelope.payload);
      return;
    }
    if (result.message.type === 'command.ack') {
      try {
        if (await this.starts?.acknowledge(client, result.message.envelope)) return;
      } catch (error) {
        this.logger.error(`Failed to persist creation acknowledgement: ${String(error)}`);
        this.sendProtocolError(client, 'conflict', 'Creation acknowledgement could not be accepted.', result.message.envelope.messageId);
        return;
      }
      let acknowledged;
      try {
        acknowledged = await this.commands?.acknowledge(client, result.message.envelope);
      } catch (error) {
        this.logger.error(`Failed to persist command acknowledgement: ${String(error)}`);
        this.sendProtocolError(client, 'internal_error', 'Command acknowledgement could not be persisted.', result.message.envelope.messageId);
        return;
      }
      if (acknowledged === 'connection_mismatch') {
        this.sendProtocolError(
          client,
          'conflict',
          'Command acknowledgement is unknown, expired, or belongs to another connection.',
          result.message.envelope.messageId,
        );
      }

      return;
    }

    if (result.message.type === 'attachment.result') {
      this.attachments?.accept(client, result.message.envelope);
      return;
    }

    if (result.message.type === 'workspace.git.access') {
      this.workspaceGit?.publish(client, result.message.envelope);
      return;
    }

    if (result.message.type === 'workspace.git.result') {
      this.workspaceGit?.accept(client, result.message.envelope);
      return;
    }
    if (result.message.type === 'workspace.directories.result') {
      this.starts?.acceptDirectories(client, result.message.envelope);
      return;
    }
    if (result.message.type === 'tool.usage.result') {
      this.toolUsage?.accept(client, result.message.envelope);
      return;
    }

    if (result.message.type === 'file.preview.result') {
      if (!this.previews?.accept(client, result.message.envelope)) {
        this.sendProtocolError(
          client, 'conflict', 'File preview request is unknown or belongs to another connection.',
          result.message.envelope.messageId,
        );
      }
      return;
    }

    if (result.message.type === 'shortcut.run.input.ack') {
      const { envelope } = result.message;
      if (!this.shortcuts?.acknowledgeInput(client, envelope.deviceId, envelope.payload)) {
        this.sendProtocolError(
          client, 'conflict',
          'Shortcut input acknowledgement is unknown, expired, or belongs to another connection.',
          envelope.messageId,
        );
      }
      return;
    }

    if (result.message.type === 'shortcut.catalog' || result.message.type === 'shortcut.run.update') {
      const { envelope } = result.message;
      try {
        const accepted = result.message.type === 'shortcut.catalog'
          ? await this.shortcuts?.catalog(envelope.deviceId, result.message.envelope.payload)
          : await this.shortcuts?.receiveUpdate(envelope.deviceId, result.message.envelope.payload);
        if (!accepted || accepted === 'rejected') this.sendProtocolError(
          client, 'conflict',
          result.message.type === 'shortcut.catalog'
            ? 'Shortcut IDs must belong to this device.'
            : 'Shortcut run was not found for this device. Refresh the run list and check the connected device.',
          envelope.messageId,
        );
      } catch (error) {
        this.logger.error(`Failed to persist ${result.message.type}: ${String(error)}`);
        this.sendProtocolError(client, 'internal_error', 'Failed to persist shortcut event.', envelope.messageId);
      }
      return;
    }

    if (result.message.type === 'session.todo') {
      const { envelope } = result.message;
      try {
        await this.sessions.updateTodo(envelope.deviceId, envelope.sessionId!, envelope.payload);
      } catch {
        this.sendProtocolError(client, 'internal_error', 'Failed to persist session todo.', envelope.messageId);
        client.close(1011, 'session todo persistence unavailable');
      }
      return;
    }

    if (result.message.type === 'session.sync') {
      const payload = result.message.envelope.payload as Record<string, unknown>;
      const requested = payload.autoApprovePolicy ?? payload.autoApproveEnabled;
      if (typeof requested === 'boolean' || typeof requested === 'number') {
        const updated = await this.sessions.setAutoApprove(
          result.message.envelope.sessionId!,
          requested,
          result.message.envelope.deviceId,
        );
        if (!updated) {
          this.sendProtocolError(
            client,
            'unknown_session',
            'Session does not exist for this device.',
            result.message.envelope.messageId,
            result.message.envelope.sessionId,
          );
          return;
        }
      }
      await this.sendSessionWatermark(client, result.message.envelope);
      return;
    }

    if (result.message.type === 'session.history.list') {
      const { envelope } = result.message;
      const cursor = envelope.payload.cursor === undefined
        ? undefined : parseHistoryCursor(envelope.payload.cursor);
      if (envelope.payload.cursor !== undefined && !cursor) {
        this.sendProtocolError(
          client, 'invalid_message', 'Invalid session history cursor.',
          envelope.messageId,
        );
        return;
      }
      const records = await this.sessions.listCopilotHistoryForDevice(
        envelope.deviceId, cursor, HISTORY_LIST_LIMIT + 1, envelope.payload.scope,
      );
      const hasMore = records.length > HISTORY_LIST_LIMIT;
      const page = records.slice(0, HISTORY_LIST_LIMIT);
      this.sendEnvelope<SessionHistoryListedPayload>(client, {
        type: 'session.history.listed',
        protocolVersion: '2',
        messageId: randomUUID(),
        deviceId: envelope.deviceId,
        sentAt: new Date().toISOString(),
        payload: {
          sessions: page.map((session) => ({
            id: session.id,
            workspaceId: session.workspaceId,
            toolKey: session.toolKey,
            displayName: session.displayName,
            runtimeMode: 'acp',
            status: session.status,
            startedAt: session.startedAt,
            updatedAt: session.updatedAt,
            projectId: session.projectId,
          })),
          hasMore,
          relatedMessageId: envelope.messageId,
          ...(hasMore ? { nextCursor: encodeHistoryCursor(page[page.length - 1]!) } : {}),
        },
      });
      return;
    }

    if (result.message.type === 'session.history.request') {
      const { envelope } = result.message;
      const sessionId = envelope.sessionId!;
      const session = await this.sessions.findOwnedSession(envelope.deviceId, sessionId);
      if (!session || (session.toolKey !== 'copilot' && session.origin !== 'external') || session.runtimeMode !== 'acp') {
        this.sendProtocolError(
          client, 'unknown_session', 'Session does not exist for this device.',
          envelope.messageId, sessionId,
        );
        return;
      }
      const limit = envelope.payload.limit ?? HISTORY_EVENT_LIMIT;
      const records = await this.sessions.listEventsBefore(
        sessionId, envelope.payload.beforeSeq, limit + 1, envelope.payload.messagesOnly,
      );
      if (!records) {
        this.sendProtocolError(
          client, 'unknown_session', 'Session does not exist for this device.',
          envelope.messageId, sessionId,
        );
        return;
      }
      let bytes = 0;
      const events = [];
      for (const event of records.slice(-limit).reverse()) {
        const size = Buffer.byteLength(JSON.stringify(event), 'utf8');
        if (bytes + size > HISTORY_EVENT_BYTES) break;
        bytes += size;
        events.push(event);
      }
      if (events.length === 0 && records.length > 0) {
        this.sendProtocolError(
          client, 'conflict', 'History event exceeds the maximum response size.',
          envelope.messageId, sessionId,
        );
        return;
      }
      this.sendEnvelope<SessionHistoryPayload>(client, {
        type: 'session.history',
        protocolVersion: '2',
        messageId: randomUUID(),
        deviceId: envelope.deviceId,
        sessionId,
        sentAt: new Date().toISOString(),
        payload: {
          events: events.reverse(),
          hasMore: records.length > events.length,
          relatedMessageId: envelope.messageId,
        },
      });
      return;
    }

    if (result.message.type === 'session.history.delete') {
      const { envelope } = result.message;
      const sessionId = envelope.sessionId!;
      const session = await this.sessions.findOwnedSession(envelope.deviceId, sessionId);
      if (!session || (session.toolKey !== 'copilot' && session.origin !== 'external') || session.runtimeMode !== 'acp') {
        this.sendProtocolError(
          client, 'unknown_session', 'Session does not exist for this device.',
          envelope.messageId, sessionId,
        );
        return;
      }
      const outcome = await this.sessions.deleteFinished(sessionId, envelope.payload.purge);
      if (outcome !== 'deleted') {
        this.sendProtocolError(
          client, outcome === 'not_finished' ? 'conflict' : 'unknown_session',
          outcome === 'not_finished' ? 'Only ended sessions can be deleted.' : 'Session not found.',
          envelope.messageId, sessionId,
        );
        return;
      }
      this.attachments?.cleanup(session);
      this.sendEnvelope<SessionHistoryDeletedPayload>(client, {
        type: 'session.history.deleted',
        protocolVersion: '2',
        messageId: randomUUID(),
        deviceId: envelope.deviceId,
        sessionId,
        sentAt: new Date().toISOString(),
        payload: { purged: envelope.payload.purge, relatedMessageId: envelope.messageId },
      });
      return;
    }

    return this.handleSessionEvent(client, result.message);
  }

  private async handleSessionEvent(
    client: WebSocket,
    message: Extract<
      ValidClientMessage,
      { type: 'workspace.registered' | 'session.started' | 'session.ended' | 'terminal.output' | 'tool.event' }
    >,
  ): Promise<void> {
    const { envelope } = message;
    try {
      const result =
        message.type === 'workspace.registered'
          ? await this.sessions.registerWorkspace(
              envelope.deviceId,
              message.envelope.payload,
            )
          : message.type === 'session.started'
            ? await this.sessions.registerSession(
                envelope.deviceId,
                envelope.sessionId!,
                message.envelope.payload,
              )
            : message.type === 'session.ended'
              ? await this.sessions.finishReportedSession(
                  envelope.deviceId,
                  envelope.sessionId!,
                  message.envelope.payload,
                )
            : message.type === 'terminal.output'
              ? await this.sessions.appendTerminalOutput(
                envelope.deviceId,
                envelope.sessionId!,
                envelope.seq!,
                message.envelope.payload,
              )
              : await this.sessions.appendToolEvent(
                  envelope.deviceId,
                  envelope.sessionId!,
                  envelope.seq!,
                  message.envelope.payload,
                );

      if (result.status === 'error') {
        this.sendProtocolError(
          client,
          result.code,
          result.detail,
          envelope.messageId,
          envelope.sessionId,
          result.expectedSeq,
        );
      } else if (message.type === 'session.started') {
        await this.sendSessionWatermark(client, envelope);
      }

    } catch (error: unknown) {
      const detail = error instanceof Error ? error.message : String(error);
      this.logger.error(`Failed to handle ${message.type}: ${detail}`);
      this.sendProtocolError(
        client,
        'internal_error',
        'Failed to persist client event.',
        envelope.messageId,
        envelope.sessionId,
      );
    }
  }

  private async sendSessionWatermark(
    client: WebSocket,
    envelope: Pick<Envelope<unknown>, 'deviceId' | 'sessionId' | 'messageId'>,
  ): Promise<void> {
    const sessionId = envelope.sessionId!;
    const session = await this.sessions.findOwnedSession(envelope.deviceId, sessionId);
    if (!session) {
      this.sendProtocolError(
        client,
        'unknown_session',
        'Session does not exist for this device.',
        envelope.messageId,
        sessionId,
      );
      return;
    }
    this.sendEnvelope<SessionSyncedPayload & { autoApproveEnabled: boolean; autoApprovePolicy?: number }>(client, {
      type: 'session.synced',
      protocolVersion: '2',
      messageId: randomUUID(),
      deviceId: envelope.deviceId,
      sessionId,
      sentAt: new Date().toISOString(),
      payload: {
        lastAcceptedSeq: session.stateVersion,
        autoApproveEnabled: session.autoApproveEnabled,
        ...(session.autoApprovePolicy === undefined ? {} : { autoApprovePolicy: session.autoApprovePolicy }),
      },
    });
  }

  private rejectUnregistered(client: WebSocket, messageId: string): void {
    this.sendProtocolError(
      client,
      'unknown_device',
      'Register this connection before sending device events.',
      messageId,
    );
    client.close(1008, 'unregistered or mismatched device');
  }

  private sendProtocolError(
    client: WebSocket,
    code: ProtocolErrorCode,
    message: string,
    relatedMessageId?: string,
    sessionId?: string,
    expectedSeq?: number,
  ): void {
    const deviceId = this.registry.getDeviceId(client) ?? 'unregistered';
    this.sendEnvelope<ProtocolErrorPayload>(client, {
      type: 'protocol.error',
      protocolVersion: '2',
      messageId: randomUUID(),
      deviceId,
      ...(sessionId ? { sessionId } : {}),
      sentAt: new Date().toISOString(),
      payload: {
        code,
        message: message.slice(0, 2_048),
        ...(relatedMessageId ? { relatedMessageId } : {}),
        ...(expectedSeq ? { expectedSeq } : {}),
      },
    });
  }

  private sendEnvelope<TPayload>(
    client: WebSocket,
    envelope: Envelope<TPayload>,
  ): void {
    try {
      client.send(JSON.stringify({ event: 'message', data: envelope }));
    } catch {
      this.logger.warn(`Failed to send ${envelope.type} to ${envelope.deviceId}`);
    }
  }
}
