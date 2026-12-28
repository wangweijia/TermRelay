import { TurnCommandRepository } from './turn-command.repository';
import { Injectable, Logger, Optional, type OnModuleDestroy } from '@nestjs/common';
import type { CommandAckPayload, Envelope } from '@termrelay/contracts';
import { randomUUID } from 'node:crypto';
import type WebSocket from 'ws';
import { readPositiveInteger } from '../common/config';
import { SessionsService } from '../sessions/sessions.service';
import { SessionStartService } from '../sessions/session-start.service';
import { DeviceConnectionRegistry } from './device-connection.registry';

export interface CommandRouteError {
  ok: false;
  code: 'unknown_device' | 'unknown_session' | 'conflict' | 'internal_error';
  detail: string;
}

export type CommandAcknowledgementResult =
  | 'acknowledged'
  | 'ignored'
  | 'connection_mismatch';

interface PendingCommand {
  browser: WebSocket;
  deviceId: string;
  sessionId: string;
  isSessionStop: boolean;
  timer: NodeJS.Timeout;
}

@Injectable()
export class CommandRelayService implements OnModuleDestroy {
  private readonly logger = new Logger(CommandRelayService.name);
  private readonly pending = new Map<string, PendingCommand>();
  private readonly timeoutMs = readPositiveInteger('COMMAND_ACK_TIMEOUT_MS', 15_000);

  constructor(
    private readonly registry: DeviceConnectionRegistry,
    private readonly sessions: SessionsService,
    @Optional() private readonly starts?: SessionStartService,
    @Optional() private readonly turns: TurnCommandRepository = new TurnCommandRepository(),
  ) {}

  onModuleDestroy(): void {
    for (const item of this.pending.values()) clearTimeout(item.timer);
    this.pending.clear();
  }

  async route(
    browser: WebSocket,
    envelope: Envelope<unknown>,
    policy?: { authorize: () => Promise<boolean>; persist: boolean },
  ): Promise<{ ok: true } | CommandRouteError> {
    const sessionId = envelope.sessionId!;
    const commandId = normalizeCommandId(envelope.commandId!);
    const session = await this.sessions.findById(sessionId);
    if (!session || session.deviceId !== envelope.deviceId) {
      return {
        ok: false,
        code: 'unknown_session',
        detail: 'Session does not exist for the requested device.',
      };
    }
    // IDs are global on the device; never forward a tracked command a second time.
    try {
      if (await this.turns.find(commandId)) return { ok: false, code: 'conflict', detail: 'Command ID was already submitted; query its result instead of sending it again.' };
    } catch {
      return { ok: false, code: 'internal_error', detail: 'Unable to verify command identity; command was not forwarded.' };
    }
    if (commandId === sessionId.toLowerCase() && await this.starts?.isCreationID(sessionId)) {
      return { ok: false, code: 'conflict', detail: 'Creation command ID is reserved; use a new command ID for session interaction.' };
    }
    if (!['starting', 'running'].includes(session.status)) {
      return {
        ok: false,
        code: 'conflict',
        detail: `Session is ${session.status} and cannot accept commands.`,
      };
    }
    const turnInput = envelope.type === 'tool.turn.start' || envelope.type === 'tool.turn.steer';
    if (session.origin === 'external' && (turnInput || ['tool.config.set', 'tool.todo.update'].includes(envelope.type))) {
      return {ok:false,code:'conflict',detail:'External turns and configuration are controlled by the project AI API.'};
    }
    if (envelope.type === 'tool.todo.update' && !session.todo) {
      return { ok: false, code: 'conflict', detail: 'This device does not support the session todo list.' };
    }
    const sessionRuntime = session.runtimeMode;
    const commandRuntime = envelope.type === 'session.stop'
      ? undefined
      : envelope.type.startsWith('tool.') ? 'acp' : 'pty';
    if (commandRuntime && commandRuntime !== sessionRuntime) {
      return {
        ok: false,
        code: 'conflict',
        detail: `${envelope.type} is not valid for a ${sessionRuntime} session.`,
      };
    }
    if (this.pending.has(commandId)) {
      return {
        ok: false,
        code: 'conflict',
        detail: 'Command ID is already pending.',
      };
    }

    const client = this.registry.getClient(envelope.deviceId);
    if (!client) {
      return {
        ok: false,
        code: 'unknown_device',
        detail: 'The target Mac is offline.',
      };
    }

    const addingTodo = envelope.type === 'tool.todo.update' && (envelope.payload as { action: string }).action === 'add';
    if (turnInput || addingTodo) {
      try {
        if (!(await this.sessions.markUserMessageIntent(envelope.deviceId, sessionId))) {
          return {
            ok: false,
            code: 'conflict',
            detail: 'The ACP session is no longer available for input.',
          };
        }
      } catch (error: unknown) {
        this.logger.error(`Failed to record ACP input for ${sessionId}: ${error instanceof Error ? error.message : String(error)}`);
        return { ok: false, code: 'internal_error', detail: 'Failed to record ACP input.' };
      }
    }

    if (turnInput || envelope.type === 'tool.todo.update' || policy?.persist) {
      try {
        if (!(await this.turns.reserve(envelope))) return { ok: false, code: 'conflict', detail: 'Command ID was already submitted.' };
      } catch {
        return { ok: false, code: 'internal_error', detail: 'Unable to persist command; command was not forwarded.' };
      }
    }

    if (policy && (!await policy.authorize() || this.registry.getClient(envelope.deviceId) !== client)) {
      return { ok: false, code: 'unknown_session', detail: 'Resource is unavailable; command was not forwarded.' };
    }

    const timer = setTimeout(() => this.timeout(commandId), this.timeoutMs);
    timer.unref();
    this.pending.set(commandId, {
      browser,
      deviceId: envelope.deviceId,
      sessionId,
      isSessionStop: envelope.type === 'session.stop',
      timer,
    });

    try {
      client.send(JSON.stringify({ event: 'message', data: envelope }));
      return { ok: true };
    } catch {
      clearTimeout(timer);
      this.pending.delete(commandId);
      return {
        ok: false,
        code: 'internal_error',
        detail: 'Failed to send the command to the target Mac.',
      };
    }
  }

  async acknowledge(
    client: WebSocket,
    envelope: Envelope<CommandAckPayload>,
  ): Promise<CommandAcknowledgementResult> {
    const commandId = normalizeCommandId(envelope.commandId!);
    const pending = this.pending.get(commandId);
    const record = await this.turns.find(commandId);
    let confirmedEnvelope = envelope;
    if (record) {
      if (record.deviceId !== envelope.deviceId || record.sessionId !== envelope.sessionId ||
        envelope.payload.commandId.toLowerCase() !== commandId ||
        !this.registry.isRegisteredClient(client, envelope.deviceId)) return 'connection_mismatch';
      // Commit before notifying the browser, including after timeout/restart.
      const ack = await this.turns.acknowledge(commandId, envelope.payload);
      if (!ack) throw new Error('Persisted command acknowledgement is unavailable.');
      // Concurrent or delayed ACKs must report the same winning result as HTTP queries.
      confirmedEnvelope = { ...envelope, payload: ack };
    }
    if (!pending) return record ? 'acknowledged' : 'ignored';
    if (
      pending.deviceId !== envelope.deviceId ||
      pending.sessionId !== envelope.sessionId ||
      !this.registry.isRegisteredClient(client, envelope.deviceId)
    ) {
      return 'connection_mismatch';
    }

    send(pending.browser, confirmedEnvelope);
    if (confirmedEnvelope.payload.status !== 'accepted') {
      clearTimeout(pending.timer);
      this.pending.delete(commandId);
      if (pending.isSessionStop && confirmedEnvelope.payload.status === 'completed') {
        await this.sessions.finishSession(pending.sessionId);
      }
    }
    return 'acknowledged';
  }

  private timeout(commandId: string): void {
    const pending = this.pending.get(commandId);
    if (!pending) return;
    this.pending.delete(commandId);
    const payload: CommandAckPayload = {
      commandId,
      status: 'failed',
      errorCode: 'ack_timeout',
      message: `Mac did not acknowledge the command within ${this.timeoutMs} ms.`,
    };
    send(pending.browser, {
      type: 'command.ack',
      protocolVersion: '2',
      messageId: randomUUID(),
      deviceId: pending.deviceId,
      sessionId: pending.sessionId,
      commandId,
      sentAt: new Date().toISOString(),
      payload,
    });
  }
}

function send(client: WebSocket, envelope: Envelope<CommandAckPayload>): void {
  try {
    client.send(JSON.stringify({ event: 'message', data: envelope }));
  } catch {
    // The browser may have disconnected while the command was in flight.
  }
}

function normalizeCommandId(commandId: string): string {
  return commandId.toLowerCase();
}
