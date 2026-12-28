import { Injectable, Optional } from '@nestjs/common';
import { InjectDataSource } from '@nestjs/typeorm';
import type {
  SessionStartedPayload,
  SessionTodoPayload,
  TerminalOutputPayload,
  ToolEventPayload,
} from '@termrelay/contracts';
import { DataSource, type EntityManager, IsNull, Repository } from 'typeorm';
import { readPositiveInteger } from '../common/config';
import { canonicalJson } from '../common/json';
import { SessionEventEntity } from './session-event.entity';
import { SessionEntity, type SessionStatus } from './session.entity';

export interface SessionRecord {
  id: string;
  deviceId: string;
  workspaceId: string;
  toolKey: string;
  displayName: string | null;
  runtimeMode: SessionEntity['runtimeMode'];
  status: SessionStatus;
  stateVersion: number;
  turnActive?: boolean;
  replyTurnId?: string;
  autoApproveEnabled: boolean;
  autoApprovePolicy?: number;
  todo?: SessionTodoPayload;
  origin?: 'local' | 'external';
  projectId?: string | null;
  aiResourceId?: string | null;
  startedAt: string | null;
  finishedAt: string | null;
  createdAt: string;
  updatedAt: string;
}

export interface SessionEventRecord {
  seq: number;
  type: string;
  payload: Record<string, unknown>;
  createdAt: string;
}

export interface PendingApprovalRecord {
  sessionId: string;
  sessionName: string;
  approvalId: string;
  turnId: string;
  risk: string;
  request: Record<string, unknown>;
  expiresAt: string;
  createdAt: string;
}

export type SessionWriteResult =
  | { status: 'accepted'; event: SessionEventRecord; session?: SessionRecord }
  | { status: 'duplicate' }
  | { status: 'conflict'; detail: string; expectedSeq?: number }
  | { status: 'unknown_session' };

export type SessionDeleteResult = 'deleted' | 'not_found' | 'not_finished';

@Injectable()
export class SessionRepository {
  private readonly terminalEventTtlMs =
    readPositiveInteger('TERMINAL_EVENT_TTL_HOURS', 24) * 60 * 60 * 1_000;
  private readonly acpEventTtlMs =
    readPositiveInteger('ACP_EVENT_TTL_HOURS', 30 * 24) * 60 * 60 * 1_000;

  constructor(
    @Optional()
    @InjectDataSource()
    private readonly dataSource?: DataSource,
  ) {}

  async registerStarted(
    deviceId: string,
    sessionId: string,
    payload: SessionStartedPayload,
  ): Promise<SessionWriteResult> {
    if (!this.dataSource) {
      return { status: 'conflict', detail: 'Database is disabled.' };
    }

    return this.dataSource.transaction(async (manager) => {
      const sessions = manager.getRepository(SessionEntity);
      const existing = await sessions.findOneBy({ id: sessionId });
      if (existing) {
        const startEvent = await manager
          .getRepository(SessionEventEntity)
          .findOneBy({ sessionId, seq: '0' });
        const sameIdentity =
          existing.deviceId === deviceId &&
          existing.workspaceId === payload.workspaceId &&
          existing.toolKey === payload.toolKey &&
          existing.runtimeMode === payload.runtimeMode &&
          startEvent !== null &&
          sameEvent(startEvent, 'session.started', payload);
        if (sameIdentity) {
          await sessions.update(
            { id: sessionId },
            { status: 'running', finishedAt: null, deletedAt: null },
          );
          return { status: 'duplicate' };
        }
        return {
          status: 'conflict',
          detail: 'Session ID or sequence 0 contains different metadata.',
        };
      }

      const createdAt = new Date();
      await sessions.insert({
        id: sessionId,
        deviceId,
        workspaceId: payload.workspaceId,
        toolKey: payload.toolKey,
        displayName: payload.displayName ?? null,
        runtimeMode: payload.runtimeMode,
        status: 'running',
        stateVersion: '0',
        autoApproveEnabled: false,
        origin: payload.origin ?? 'local',
        projectId: payload.projectId ?? null,
        aiResourceId: payload.aiResourceId ?? null,
        startedAt: new Date(payload.startedAt),
        finishedAt: null,
        deletedAt: null,
      });
      await manager.getRepository(SessionEventEntity).insert({
        sessionId,
        seq: '0',
        type: 'session.started',
        payload: { ...payload },
        createdAt,
        expiresAt: null,
      });
      return {
        status: 'accepted',
        event: {
          seq: 0,
          type: 'session.started',
          payload: { ...payload },
          createdAt: createdAt.toISOString(),
        },
      };
    });
  }

  async appendTerminalOutput(
    deviceId: string,
    sessionId: string,
    seq: number,
    payload: TerminalOutputPayload,
  ): Promise<SessionWriteResult> {
    return this.appendEvent(deviceId, sessionId, seq, 'terminal.output', payload);
  }

  async appendToolEvent(
    deviceId: string,
    sessionId: string,
    seq: number,
    payload: ToolEventPayload,
  ): Promise<SessionWriteResult> {
    return this.appendEvent(deviceId, sessionId, seq, 'tool.event', payload);
  }

  private async appendEvent(
    deviceId: string,
    sessionId: string,
    seq: number,
    type: 'terminal.output' | 'tool.event',
    payload: TerminalOutputPayload | ToolEventPayload,
  ): Promise<SessionWriteResult> {
    if (!this.dataSource) {
      return { status: 'conflict', detail: 'Database is disabled.' };
    }

    return this.dataSource.transaction(async (manager) => {
      const sessions = manager.getRepository(SessionEntity);
      const session = await sessions
        .createQueryBuilder('session')
        .setLock('pessimistic_write')
        .where('session.id = :sessionId', { sessionId })
        .getOne();
      if (!session || session.deviceId !== deviceId) {
        return { status: 'unknown_session' };
      }
      if (!canAppendSessionEvent(session.runtimeMode, type)) {
        return { status: 'conflict', detail: `${type} is not valid for a ${session.runtimeMode} session.` };
      }

      const events = manager.getRepository(SessionEventEntity);
      const existing = await events.findOneBy({ sessionId, seq: String(seq) });
      if (existing) {
        return sameEvent(existing, type, payload)
          ? { status: 'duplicate' }
          : {
              status: 'conflict',
              detail: `Sequence ${seq} already contains a different event.`,
            };
      }

      const expectedSeq = Number(session.stateVersion) + 1;
      if (seq !== expectedSeq) {
        return {
          status: 'conflict',
          detail: `Expected sequence ${expectedSeq}, received ${seq}.`,
          expectedSeq,
        };
      }

      const createdAt = new Date();
      await events.insert({
        sessionId,
        seq: String(seq),
        type,
        payload: { ...payload },
        createdAt,
        expiresAt: new Date(Date.now() + (session.origin === 'external' ? 86400000 : type === 'tool.event'
          ? this.acpEventTtlMs : this.terminalEventTtlMs)),
      });
      const kind = type === 'tool.event' ? (payload as ToolEventPayload).kind : undefined;
      if (type === 'tool.event') await persistApprovalProjection(manager, sessionId, payload as ToolEventPayload);
      await sessions.update(
        { id: sessionId },
        {
          stateVersion: String(seq),
          ...(kind === 'user.message' ? { hasUserMessage: true } : {}),
        },
      );
      const turnActive = kind === 'turn.started' ? true
        : kind === 'turn.completed' || kind === 'error' ? false : undefined;
      const data = (payload as ToolEventPayload).data;
      return {
        status: 'accepted',
        ...(turnActive === undefined ? {} : {
          session: {
            ...toSessionRecord(session), stateVersion: seq, updatedAt: createdAt.toISOString(), turnActive,
            ...(turnActive && data.supportsSteering === true && typeof data.turnId === 'string'
              ? { replyTurnId: data.turnId } : {}),
          },
        }),
        event: {
          seq,
          type,
          payload: { ...payload },
          createdAt: createdAt.toISOString(),
        },
      };
    });
  }

  async list(): Promise<SessionRecord[]> {
    if (!this.dataSource) return [];
    const kind = "JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind'))";
    const { entities, raw } = await this.repository.createQueryBuilder('session')
      .addSelect(subquery => subquery
        // Preserve the active turn even when its start is outside the browser's history window.
        .select(`CASE WHEN ${kind} <> 'turn.started' THEN NULL
          WHEN JSON_EXTRACT(event.payload, '$.data.supportsSteering') = true
            THEN JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.data.turnId'))
          ELSE '' END`)
        .from(SessionEventEntity, 'event')
        .where('event.sessionId = session.id')
        .andWhere("session.runtimeMode = 'acp' AND session.status = 'running'")
        .andWhere("event.type = 'tool.event'")
        .andWhere(`${kind} IN ('turn.started', 'turn.completed', 'error')`)
        .orderBy('event.seq', 'DESC')
        .limit(1), 'active_turn')
      .where('session.deletedAt IS NULL')
      .orderBy('session.updatedAt', 'DESC')
      .getRawAndEntities<{ session_id: string; active_turn: string | null }>();
    const activeTurns = new Map(raw.map(row => [row.session_id, row.active_turn]));
    return entities.map(session => {
      const turn = activeTurns.get(session.id);
      return {
        ...toSessionRecord(session),
        ...(session.runtimeMode === 'acp' ? { turnActive: turn != null } : {}),
        ...(turn ? { replyTurnId: turn } : {}),
      };
    });
  }

  async listCopilotHistoryForDevice(
    deviceId: string,
    cursor: { updatedAt: Date; id: string } | undefined,
    limit: number,
    scope: 'copilot' | 'external' = 'copilot',
  ): Promise<SessionRecord[]> {
    if (!this.dataSource) return [];
    const query = this.repository
      .createQueryBuilder('session')
      .where('session.deviceId = :deviceId', { deviceId })
      .andWhere('session.deletedAt IS NULL')
      .andWhere(scope === 'external' ? 'session.origin = :origin' : 'session.toolKey = :toolKey',
        scope === 'external' ? { origin: 'external' } : { toolKey: 'copilot' })
      .andWhere('session.runtimeMode = :runtimeMode', { runtimeMode: 'acp' });
    if (cursor) {
      query.andWhere(
        '(session.updatedAt < :updatedAt OR (session.updatedAt = :updatedAt AND session.id < :cursorId))',
        { updatedAt: cursor.updatedAt, cursorId: cursor.id },
      );
    }
    const sessions = await query
      .orderBy('session.updatedAt', 'DESC')
      .addOrderBy('session.id', 'DESC')
      .limit(limit)
      .getMany();
    return sessions.map(toSessionRecord);
  }

  async listControllerSessions(deviceId: string, cursor: string | undefined, limit: number): Promise<SessionRecord[]> {
    if (!this.dataSource) return [];
    const query = this.repository.createQueryBuilder('session')
      .where('session.deviceId = :deviceId', { deviceId })
      .andWhere('session.deletedAt IS NULL');
    if (cursor) query.andWhere('session.id > :cursor', { cursor });
    // IDs are immutable; status/name updates cannot move a row across pages.
    return (await query.orderBy('session.id', 'ASC').limit(limit).getMany()).map(toSessionRecord);
  }

  async findById(id: string): Promise<SessionRecord | undefined> {
    if (!this.dataSource) return undefined;
    const session = await this.repository.findOneBy({ id, deletedAt: IsNull() });
    return session ? toSessionRecord(session) : undefined;
  }

  async updateAutoApprove(
    id: string,
    policy: boolean | number,
  ): Promise<SessionRecord | undefined> {
    if (!this.dataSource) return undefined;
    const result = await this.repository.update(
      { id, deletedAt: IsNull() },
      { autoApproveEnabled: policy === true, autoApprovePolicy: typeof policy === 'number' ? policy : null },
    );
    if (result.affected !== 1) return undefined;
    return this.findById(id);
  }

  async markUserMessageIntent(deviceId: string, id: string): Promise<boolean> {
    if (!this.dataSource) return false;
    return this.dataSource.transaction(async (manager) => {
      const sessions = manager.getRepository(SessionEntity);
      const session = await sessions
        .createQueryBuilder('session')
        .setLock('pessimistic_write')
        .where('session.id = :id', { id })
        .getOne();
      if (!session || session.deviceId !== deviceId || session.runtimeMode !== 'acp'
        || session.deletedAt !== null || !['starting', 'running'].includes(session.status)) {
        return false;
      }
      await sessions.update({ id }, { hasUserMessage: true });
      return true;
    });
  }

  async updateTodo(deviceId: string, id: string, todo: SessionTodoPayload): Promise<SessionRecord | undefined> {
    if (!this.dataSource) return undefined;
    const result = await this.repository.createQueryBuilder().update()
      .set({ todo: projectSessionTodo(todo) })
      .where('id = :id AND device_id = :deviceId AND deleted_at IS NULL', { id, deviceId })
      .andWhere("runtime_mode = 'acp' AND origin = 'local' AND status IN ('starting', 'running')")
      .andWhere("(todo IS NULL OR CAST(JSON_UNQUOTE(JSON_EXTRACT(todo, '$.revision')) AS UNSIGNED) < :revision)", { revision: todo.revision })
      .execute();
    return result.affected === 1 ? this.findById(id) : undefined;
  }

  async listPendingApprovals(): Promise<PendingApprovalRecord[]> {
    if (!this.dataSource) return [];
    const rows = await this.dataSource.query<Array<Record<string, unknown>>>(
      `SELECT a.session_id, COALESCE(s.display_name, s.tool_key) AS session_name, s.project_id,
              a.approval_key, a.turn_ref, a.risk, a.request, a.expires_at, a.created_at
       FROM approvals a JOIN sessions s ON s.id = a.session_id
       WHERE a.decision = 'pending' AND a.expires_at > CURRENT_TIMESTAMP(3)
         AND s.deleted_at IS NULL AND s.auto_approve_enabled = 0 AND s.origin = 'local'
       ORDER BY a.created_at DESC`,
    );
    return rows.map((row) => ({
      sessionId: String(row.session_id), sessionName: row.project_id ? `[${String(row.project_id)}] ${String(row.session_name)}` : String(row.session_name),
      approvalId: String(row.approval_key), turnId: String(row.turn_ref), risk: String(row.risk),
      request: typeof row.request === 'string' ? JSON.parse(row.request) as Record<string, unknown> : row.request as Record<string, unknown>,
      expiresAt: new Date(row.expires_at as string | Date).toISOString(),
      createdAt: new Date(row.created_at as string | Date).toISOString(),
    }));
  }

  async deleteFinished(id: string, purge: boolean): Promise<SessionDeleteResult> {
    if (!this.dataSource) return 'not_found';

    return this.dataSource.transaction(async (manager) => {
      const sessions = manager.getRepository(SessionEntity);
      const session = await sessions
        .createQueryBuilder('session')
        .setLock('pessimistic_write')
        .where('session.id = :id', { id })
        .getOne();
      if (!session || (!purge && session.deletedAt !== null)) return 'not_found';
      if (session.status !== 'finished' && session.status !== 'failed') return 'not_finished';

      if (!purge) {
        await sessions.update({ id }, { deletedAt: new Date() });
        return 'deleted';
      }

      await purgeSession(manager, id);
      return 'deleted';
    });
  }

  async finishActiveForDevice(deviceId: string, finishedAt = new Date()): Promise<void> {
    if (!this.dataSource) return;
    await this.dataSource.transaction(async (manager) => {
      await manager.getRepository(SessionEntity)
        .createQueryBuilder()
        .update(SessionEntity)
        .set({ status: 'finished', finishedAt })
        .where('device_id = :deviceId', { deviceId })
        .andWhere('status IN (:...statuses)', {
          statuses: ['starting', 'running', 'stopping'],
        })
        .execute();
      await purgeUnusedFinishedAcp(manager, deviceId);
    });
  }

  async finishAllActive(finishedAt = new Date()): Promise<void> {
    if (!this.dataSource) return;
    await this.dataSource.transaction(async (manager) => {
      await manager.getRepository(SessionEntity)
        .createQueryBuilder()
        .update(SessionEntity)
        .set({ status: 'finished', finishedAt })
        .where('status IN (:...statuses)', {
          statuses: ['starting', 'running', 'stopping'],
        })
        .execute();
      await purgeUnusedFinishedAcp(manager);
    });
  }

  async finishById(
    id: string,
    finishedAt = new Date(),
    status: Extract<SessionStatus, 'finished' | 'failed'> = 'finished',
  ): Promise<SessionRecord | 'purged' | undefined> {
    if (!this.dataSource) return undefined;
    const purged = await this.dataSource.transaction(async (manager) => {
      await manager.getRepository(SessionEntity)
        .createQueryBuilder()
        .update(SessionEntity)
        .set({ status, finishedAt })
        .where('id = :id', { id })
        .andWhere('status IN (:...statuses)', {
          statuses: ['starting', 'running', 'stopping'],
        })
        .execute();
      if (status === 'finished') return (await purgeUnusedFinishedAcp(manager, undefined, id)).includes(id);
      return false;
    });
    return purged ? 'purged' : this.findById(id);
  }

  async listEvents(
    sessionId: string,
    afterSeq: number,
    limit: number,
  ): Promise<SessionEventRecord[]> {
    if (!this.dataSource) return [];
    const events = await this.dataSource
      .getRepository(SessionEventEntity)
      .createQueryBuilder('event')
      .where('event.sessionId = :sessionId', { sessionId })
      .andWhere('event.seq > :afterSeq', { afterSeq })
      .andWhere('(event.expiresAt IS NULL OR event.expiresAt > CURRENT_TIMESTAMP(3))')
      .orderBy('event.seq', 'ASC')
      .limit(limit)
      .getMany();
    return events.map(toEventRecord);
  }

  async latestConfiguration(sessionId: string): Promise<SessionEventRecord | undefined> {
    if (!this.dataSource) return undefined;
    // Configuration is current session state even after its transcript event expires.
    const event = await this.dataSource.getRepository(SessionEventEntity).createQueryBuilder('event')
      .where('event.sessionId = :sessionId', { sessionId })
      .andWhere("event.type = 'tool.event'")
      .andWhere("JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind')) = 'config.updated'")
      .orderBy('event.seq', 'DESC')
      .limit(1)
      .getOne();
    return event ? toEventRecord(event) : undefined;
  }

  async listHumanRequests(sessionId: string, beforeSeq: number | undefined, limit: number,
    request?: { kind: string; id: string; turnId: string }): Promise<SessionEventRecord[]> {
    if (!this.dataSource) return [];
    const query = this.dataSource.getRepository(SessionEventEntity).createQueryBuilder('event')
      .where('event.sessionId = :sessionId', { sessionId })
      .andWhere("event.type = 'tool.event'")
      .andWhere("JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind')) IN ('approval.requested','user-input.requested')")
      .andWhere('(event.expiresAt IS NULL OR event.expiresAt > CURRENT_TIMESTAMP(3))')
      .andWhere(`NOT EXISTS (SELECT 1 FROM events resolved WHERE resolved.session_id = event.session_id AND resolved.seq > event.seq
        AND resolved.type = 'tool.event' AND (
          (JSON_UNQUOTE(JSON_EXTRACT(resolved.payload, '$.kind')) = 'turn.completed'
            AND JSON_EXTRACT(resolved.payload, '$.data.turnId') = JSON_EXTRACT(event.payload, '$.data.turnId'))
          OR (JSON_UNQUOTE(JSON_EXTRACT(resolved.payload, '$.kind')) = 'approval.resolved'
            AND JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind')) = 'approval.requested'
            AND JSON_EXTRACT(resolved.payload, '$.data.approvalId') = JSON_EXTRACT(event.payload, '$.data.approvalId'))
          OR (JSON_UNQUOTE(JSON_EXTRACT(resolved.payload, '$.kind')) = 'user-input.resolved'
            AND JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind')) = 'user-input.requested'
            AND JSON_EXTRACT(resolved.payload, '$.data.requestId') = JSON_EXTRACT(event.payload, '$.data.requestId'))))`);
    if (beforeSeq !== undefined) query.andWhere('event.seq < :beforeSeq', { beforeSeq });
    if (request) query.andWhere(`JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind')) = :kind
      AND JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.data.${request.kind === 'approval.requested' ? 'approvalId' : 'requestId'}')) = :requestId
      AND JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.data.turnId')) = :turnId`,
    { kind: request.kind, requestId: request.id, turnId: request.turnId });
    return (await query.orderBy('event.seq', 'DESC').limit(limit).getMany()).map(toEventRecord);
  }

  async listEventsBefore(
    sessionId: string,
    beforeSeq: number | undefined,
    limit: number,
    messagesOnly = false,
  ): Promise<SessionEventRecord[]> {
    if (!this.dataSource) return [];
    const query = this.dataSource
      .getRepository(SessionEventEntity)
      .createQueryBuilder('event')
      .where('event.sessionId = :sessionId', { sessionId })
      .andWhere('(event.expiresAt IS NULL OR event.expiresAt > CURRENT_TIMESTAMP(3))');
    if (messagesOnly) {
      query.andWhere("event.type = 'tool.event'")
        .andWhere("JSON_UNQUOTE(JSON_EXTRACT(event.payload, '$.kind')) IN ('user.message','assistant.completed')");
    }
    if (beforeSeq !== undefined) {
      query.andWhere('event.seq < :beforeSeq', { beforeSeq });
    }
    const events = await query
      .orderBy('event.seq', 'DESC')
      .limit(limit)
      .getMany();
    return events.reverse().map(toEventRecord);
  }

  private get repository(): Repository<SessionEntity> {
    if (!this.dataSource) throw new Error('Database is disabled.');
    return this.dataSource.getRepository(SessionEntity);
  }
}

async function purgeSession(manager: EntityManager, id: string): Promise<void> {
  for (const table of ['commands', 'approvals', 'events']) {
    await manager
      .createQueryBuilder()
      .delete()
      .from(table)
      .where('session_id = :id', { id })
      .execute();
  }
  await manager.getRepository(SessionEntity).delete({ id });
}

async function purgeUnusedFinishedAcp(
  manager: EntityManager,
  deviceId?: string,
  sessionId?: string,
): Promise<string[]> {
  const query = manager.getRepository(SessionEntity)
    .createQueryBuilder('session')
    .setLock('pessimistic_write')
    .where('session.runtimeMode = :mode', { mode: 'acp' })
    .andWhere('session.status = :status', { status: 'finished' })
    .andWhere('session.hasUserMessage = :hasUserMessage', { hasUserMessage: false })
    .andWhere("session.origin = 'local'")
    .andWhere('session.deletedAt IS NULL');
  if (deviceId) query.andWhere('session.deviceId = :deviceId', { deviceId });
  if (sessionId) query.andWhere('session.id = :sessionId', { sessionId });
  const unused = await query.getMany();
  for (const session of unused) await purgeSession(manager, session.id);
  return unused.map((session) => session.id);
}

export function canAppendSessionEvent(
  runtimeMode: SessionEntity['runtimeMode'],
  type: 'terminal.output' | 'tool.event',
): boolean {
  return type === 'terminal.output' ? runtimeMode === 'pty' : runtimeMode === 'acp';
}

async function persistApprovalProjection(
  manager: EntityManager,
  sessionId: string,
  payload: ToolEventPayload,
): Promise<void> {
  const data = payload.data;
  if (payload.kind === 'approval.requested') {
    await manager.query(
      `INSERT INTO approvals
        (session_id, approval_key, turn_ref, item_ref, risk, request, decision, expires_at)
       VALUES (?, ?, ?, ?, ?, CAST(? AS JSON), 'pending', ?)
       ON DUPLICATE KEY UPDATE
        turn_ref = VALUES(turn_ref), item_ref = VALUES(item_ref), risk = VALUES(risk),
        request = VALUES(request), expires_at = VALUES(expires_at)`,
      [
        sessionId,
        data.approvalId,
        data.turnId,
        data.itemId ?? null,
        data.risk,
        JSON.stringify(data),
        new Date(String(data.expiresAt)),
      ],
    );
    return;
  }
  if (payload.kind === 'approval.resolved') {
    const decision = ['allowOnce', 'allowSession', 'allowPolicy'].includes(String(data.decision))
      ? 'approved' : 'denied';
    await manager.query(
      `UPDATE approvals SET decision = ?, decided_by = 'remote-user', decided_at = CURRENT_TIMESTAMP(3)
       WHERE session_id = ? AND approval_key = ? AND decision = 'pending'`,
      [decision, sessionId, data.approvalId],
    );
  }
}

function sameEvent(
  event: SessionEventEntity,
  type: string,
  payload: unknown,
): boolean {
  return event.type === type && canonicalJson(event.payload) === canonicalJson(payload);
}

function projectSessionTodo({ revision, pending, running }: SessionTodoPayload): SessionTodoPayload {
  return { revision, pending, ...(running === undefined ? {} : { running }) };
}

function toSessionRecord(session: SessionEntity): SessionRecord {
  return {
    id: session.id,
    deviceId: session.deviceId,
    workspaceId: session.workspaceId,
    toolKey: session.toolKey,
    displayName: session.displayName,
    runtimeMode: session.runtimeMode,
    status: session.status,
    stateVersion: Number(session.stateVersion),
    autoApproveEnabled: session.autoApprovePolicy == null && session.autoApproveEnabled,
    ...(session.autoApprovePolicy == null ? {} : { autoApprovePolicy: session.autoApprovePolicy }),
    ...(session.todo == null ? {} : { todo: projectSessionTodo(session.todo) }),
    origin: session.origin ?? 'local',
    projectId: session.projectId ?? null,
    aiResourceId: session.aiResourceId ?? null,
    startedAt: session.startedAt?.toISOString() ?? null,
    finishedAt: session.finishedAt?.toISOString() ?? null,
    createdAt: session.createdAt.toISOString(),
    updatedAt: session.updatedAt.toISOString(),
  };
}

function toEventRecord(event: SessionEventEntity): SessionEventRecord {
  return {
    seq: Number(event.seq),
    type: event.type,
    payload: event.payload,
    createdAt: event.createdAt.toISOString(),
  };
}
