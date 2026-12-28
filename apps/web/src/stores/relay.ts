import type { ToolTodoUpdatePayload } from '@termrelay/contracts';
import { applyTurnAck, applyTurnProtocolError, expireTurnWaits, restoreTurnReceipts, TURN_RECEIPTS_KEY, TURN_POLL_MS, MAX_TURN_RECEIPTS, type TurnReceipt } from '../turn-confirmation';
import { defineStore } from 'pinia';
import { markRaw } from 'vue';
import { visiblePendingApprovals } from '../approval-inbox';
import type { ApprovalDecision } from '../approval-presentation';
import { appendTimeline, MAX_ROWS, updatePending, type HistoryWindow } from '../timeline-window';
import { createUuid } from '../uuid';
import {
  deleteSessionCache,
  loadSessionCache,
  saveSessionCache,
} from '../cache/relay-cache';
import type {
  CommandAckPayload,
  DeviceRecord,
  NotificationSettings,
  PendingApprovalRecord,
  SessionEventRecord,
  SessionRecord,
  SessionSubscribedPayload,
  SessionUpdatedPayload,
  WireEnvelope,
} from '../types';

type ConnectionState = 'connecting' | 'connected' | 'disconnected';

const INITIAL_HISTORY_EVENTS = 500;
const OLDER_HISTORY_PAGE_SIZE = 250;
const MAX_HISTORY_EVENTS = 2_000;
const MAX_CACHED_EVENTS = 1_000;
const MAX_MEMORY_SESSIONS = 5;
const SESSION_REFRESH_INTERVAL_MS = 5_000;
const CACHE_WRITE_DELAY_MS = 500;
const pendingRealtimeEvents = new Map<string, Map<number, SessionEventRecord>>();
const pendingApprovalCommands = new Map<string, string>();
const dirtyCacheSessions = new Set<string>();
let realtimeFlushFrame: number | undefined;
let cacheWriteTimer: number | undefined;

let reconcilingTurns = false;

export const useRelayStore = defineStore('relay', {
  state: () => ({
    turnReceipts: {} as Record<string, TurnReceipt>,
    sessions: [] as SessionRecord[],
    devices: [] as DeviceRecord[],
    pendingApprovals: [] as PendingApprovalRecord[],
    resolvingApprovals: {} as Record<string, boolean>,
    updatingAutoApprove: {} as Record<string, boolean>,
    configurationBySession: {} as Record<string, SessionEventRecord>,
    pendingConfigurations: {} as Record<string, { commandId: string; messageId: string; deviceId: string }>,
    notificationSettings: { enabled: false, configured: false } as NotificationSettings,
    selectedSessionId: undefined as string | undefined,
    eventsBySession: {} as Record<string, SessionEventRecord[]>,
    hasOlderBySession: {} as Record<string, boolean>,
    lastSeqBySession: {} as Record<string, number>,
    historyAccessOrder: [] as string[],
    connectionState: 'disconnected' as ConnectionState,
    loadingSessions: false,
    sessionsLoaded: false,
    loadingHistory: false,
    loadingOlderHistory: false,
    desktop: false,
    historyWindow: undefined as HistoryWindow | undefined,
    timelineBefore: null as number | null,
    readingAway: false,
    pendingRequests: [] as SessionEventRecord[],
    error: undefined as string | undefined,
    socket: undefined as WebSocket | undefined,
    reconnectTimer: undefined as number | undefined,
    refreshTimer: undefined as number | undefined,
    reconnectAttempt: 0,
    selectionVersion: 0,
    scrollToLatestRevision: 0,
    stopped: false,
    commandStatus: undefined as string | undefined,
  }),

  getters: {
    compactTimeline(): boolean {
      return this.desktop && this.selectedSession?.runtimeMode === 'acp';
    },
    selectedTurnReceipts(state): TurnReceipt[] {
      return Object.values(state.turnReceipts).filter(item => item.sessionId === state.selectedSessionId);
    },
    visiblePendingApprovals(state): PendingApprovalRecord[] {
      return visiblePendingApprovals(state.pendingApprovals, state.sessions);
    },
    selectedSession(state): SessionRecord | undefined {
      return state.sessions.find((item) => item.id === state.selectedSessionId);
    },
    selectedEvents(state): SessionEventRecord[] {
      const events = state.historyWindow?.events ?? (state.selectedSessionId ? state.eventsBySession[state.selectedSessionId] : undefined) ?? [];
      if (!state.pendingRequests.length) return events;
      return mergeEvents(events, state.pendingRequests);
    },
    selectedSessionInteractive(state): boolean {
      const session = state.sessions.find((item) => item.id === state.selectedSessionId);
      if (!session || !['starting', 'running'].includes(session.status)) return false;
      return state.devices.some(
        (device) => device.id === session.deviceId && device.status === 'connected',
      );
    },
  },

  actions: {
    async initialize(desktop = false): Promise<void> {
      this.desktop = desktop;
      this.stopped = false;
      window.addEventListener('focus', this.checkForegroundTurns);
      document.addEventListener('visibilitychange', this.checkForegroundTurns);
      try { this.turnReceipts = restoreTurnReceipts(localStorage.getItem(TURN_RECEIPTS_KEY)); } catch { /* Storage is optional. */ }
      await this.refreshSessions();
      await this.loadNotificationSettings();
      this.connect();
      this.scheduleRefresh();
    },

    stop(): void {
      this.stopped = true;
      window.removeEventListener('focus', this.checkForegroundTurns);
      document.removeEventListener('visibilitychange', this.checkForegroundTurns);
      this.flushRealtimeEvents();
      void this.persistDirtyCaches();
      if (this.reconnectTimer !== undefined) window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = undefined;
      if (this.refreshTimer !== undefined) window.clearTimeout(this.refreshTimer);
      this.refreshTimer = undefined;
      this.socket?.close(1000, 'page closed');
      this.socket = undefined;
      this.connectionState = 'disconnected';
      this.pendingConfigurations = {};
      this.sessionsLoaded = false;
      this.clearSessionSelection();
    },

    async refreshSessions(): Promise<void> {
      this.loadingSessions = true;
      try {
        const [sessionsResponse, devicesResponse, approvalsResponse] = await Promise.all([
          fetch('/api/sessions'),
          fetch('/api/devices'),
          fetch('/api/sessions/approvals/pending'),
        ]);
        if (!sessionsResponse.ok) {
          throw new Error(`会话列表请求失败 (${sessionsResponse.status})`);
        }
        if (!devicesResponse.ok) {
          throw new Error(`设备列表请求失败 (${devicesResponse.status})`);
        }
        if (!approvalsResponse.ok) throw new Error(`审批列表请求失败 (${approvalsResponse.status})`);
        const [incoming, devices, approvals] = await Promise.all([
          sessionsResponse.json() as Promise<SessionRecord[]>,
          devicesResponse.json() as Promise<DeviceRecord[]>,
          approvalsResponse.json() as Promise<PendingApprovalRecord[]>,
        ]);
        const previousSessions = this.sessions;
        const previousByID = new Map(previousSessions.map(session => [session.id, session]));
        this.sessions = incoming.map(session => mergeSessionSnapshot(session, previousByID.get(session.id)));
        this.devices = devices;
        this.pendingApprovals = visiblePendingApprovals(approvals, this.sessions);
        const stillPending = new Set(this.pendingApprovals.map((item) => item.approvalId));
        for (const approvalId of Object.keys(this.resolvingApprovals)) {
          if (!stillPending.has(approvalId)) delete this.resolvingApprovals[approvalId];
        }
        const remaining = new Set(this.sessions.map((item) => item.id));
        const removed = new Set([
          ...previousSessions.map((item) => item.id),
          ...Object.keys(this.eventsBySession),
          ...(this.selectedSessionId ? [this.selectedSessionId] : []),
        ].filter((id) => !remaining.has(id)));
        if (this.selectedSessionId && removed.has(this.selectedSessionId)) {
          this.clearSessionSelection(previousByID.get(this.selectedSessionId));
        }
        for (const id of removed) {
          delete this.eventsBySession[id];
          delete this.configurationBySession[id];
          delete this.pendingConfigurations[id];
          delete this.hasOlderBySession[id];
          delete this.lastSeqBySession[id];
          pendingRealtimeEvents.delete(id);
          dirtyCacheSessions.delete(id);
          void deleteSessionCache(id).catch(() => undefined);
        }
        this.historyAccessOrder = this.historyAccessOrder.filter((id) => remaining.has(id));
        this.removeSessionTurnReceipts(new Set(Object.values(this.turnReceipts)
          .map(record => record.sessionId).filter(id => !remaining.has(id))));
        this.error = undefined;
        this.sessionsLoaded = !this.stopped;
      } catch (error: unknown) {
        this.error = describeError(error);
      } finally {
        this.loadingSessions = false;
      }
    },

    clearSessionSelection(previous?: SessionRecord): void {
      if (!this.selectedSessionId) return;
      const session = previous ?? this.selectedSession;
      if (session) this.sendSubscription('session.unsubscribe', session, {});
      this.releaseTimeline();
      this.selectedSessionId = undefined;
      this.selectionVersion += 1;
      this.loadingHistory = false;
    },

    releaseTimeline(): void {
      const id = this.selectedSessionId;
      if (id && this.desktop && this.selectedSession?.runtimeMode === 'acp') {
        delete this.eventsBySession[id];
        delete this.lastSeqBySession[id];
        pendingRealtimeEvents.delete(id);
      }
      this.historyWindow = undefined;
      this.pendingRequests = [];
      this.timelineBefore = null;
      this.readingAway = false;
      this.loadingOlderHistory = false;
    },

    async selectSession(sessionId: string): Promise<void> {
      if (
        sessionId === this.selectedSessionId &&
        Object.prototype.hasOwnProperty.call(this.eventsBySession, sessionId)
      ) {
        this.subscribeSelected();
        void this.reconcileTurnCommands(true);
        return;
      }
      const previous = this.selectedSession;
      if (previous) this.sendSubscription('session.unsubscribe', previous, {});
      this.releaseTimeline();

      const hasInMemoryHistory = Object.prototype.hasOwnProperty.call(
        this.eventsBySession,
        sessionId,
      );
      this.selectedSessionId = sessionId;
      this.touchHistory(sessionId);
      this.evictInactiveHistories();
      const version = ++this.selectionVersion;
      if (this.compactTimeline) {
        this.eventsBySession[sessionId] = [];
        this.lastSeqBySession[sessionId] = -1;
        this.hasOlderBySession[sessionId] = false;
        this.loadingHistory = false;
        this.subscribeSelected();
        return;
      }
      if (hasInMemoryHistory) {
        this.loadingHistory = false;
        this.error = undefined;
        this.subscribeSelected();
        this.scrollToLatestRevision += 1;
        return;
      }

      this.loadingHistory = true;
      try {
        const cached = await loadSessionCache(sessionId).catch(() => undefined);
        if (version !== this.selectionVersion) return;
        if (cached) {
          const cachedEvents = cached.events.slice(-MAX_HISTORY_EVENTS);
          this.eventsBySession[sessionId] = cachedEvents;
          this.rememberConfiguration(sessionId, cachedEvents);
          this.hasOlderBySession[sessionId] = (cachedEvents[0]?.seq ?? 0) > 0;
          this.lastSeqBySession[sessionId] = cached.lastSeq;
          this.error = undefined;
          this.subscribeSelected();
          return;
        }
        const history = await loadHistory(sessionId);
        if (version !== this.selectionVersion) return;
        this.eventsBySession[sessionId] = mergeEvents([], history);
        this.rememberConfiguration(sessionId, history);
        this.hasOlderBySession[sessionId] = history.length === INITIAL_HISTORY_EVENTS
          && (history[0]?.seq ?? 0) > 0;
        this.lastSeqBySession[sessionId] = history.at(-1)?.seq ?? -1;
        this.scheduleCachePersist(sessionId);
        this.error = undefined;
        this.subscribeSelected();
      } catch (error: unknown) {
        if (version === this.selectionVersion) this.error = describeError(error);
      } finally {
        if (version === this.selectionVersion) this.loadingHistory = false;
      }
    },

    showLatest(): void {
      this.readingAway = false;
      this.historyWindow = undefined;
      if (this.selectedSessionId) this.hasOlderBySession[this.selectedSessionId] = this.timelineBefore !== null;
    },

    async loadNewerHistory(): Promise<void> {
      if (!this.historyWindow || this.loadingOlderHistory) return;
      const cursors = this.historyWindow.cursors.slice(0, -1);
      if (!cursors.length) this.showLatest();
      else await this.loadTimelinePage(cursors);
    },

    async loadTimelinePage(cursors: number[]): Promise<void> {
      const id = this.selectedSessionId;
      const before = cursors.at(-1);
      if (!id || before === undefined || this.loadingOlderHistory) return;
      const version = this.selectionVersion;
      const previous = this.historyWindow;
      this.loadingOlderHistory = true;
      try {
        const response = await fetch(`/api/sessions/${encodeURIComponent(id)}/timeline?beforeSeq=${before}`);
        if (!response.ok) throw new Error(`历史消息请求失败 (${response.status})`);
        const page = await response.json() as Pick<HistoryWindow, 'events' | 'beforeSeq'>;
        if (version !== this.selectionVersion || this.historyWindow !== previous) return;
        const newer = previous?.events ?? this.eventsBySession[id] ?? [];
        const overlap = newer.filter(event => event.seq >= before).slice(0, MAX_ROWS - page.events.length);
        this.historyWindow = { cursors, beforeSeq: page.beforeSeq, events: mergeEvents(page.events, overlap).slice(0, MAX_ROWS) };
        this.hasOlderBySession[id] = page.beforeSeq !== null;
      } catch (error: unknown) {
        if (version === this.selectionVersion) this.error = describeError(error);
      } finally {
        if (version === this.selectionVersion) this.loadingOlderHistory = false;
      }
    },

    async loadOlderHistory(): Promise<void> {
      const sessionId = this.selectedSessionId;
      if (!sessionId || this.loadingOlderHistory || !this.hasOlderBySession[sessionId]) return;
      if (this.compactTimeline) {
        const before = this.historyWindow ? this.historyWindow.beforeSeq : this.timelineBefore;
        if (before !== null) await this.loadTimelinePage([...(this.historyWindow?.cursors ?? []), before]);
        return;
      }
      const current = this.eventsBySession[sessionId] ?? [];
      const beforeSeq = current[0]?.seq;
      const available = MAX_HISTORY_EVENTS - current.length;
      if (beforeSeq === undefined || available <= 0) {
        this.hasOlderBySession[sessionId] = false;
        return;
      }

      this.loadingOlderHistory = true;
      try {
        const limit = Math.min(OLDER_HISTORY_PAGE_SIZE, available);
        const response = await fetch(
          `/api/sessions/${encodeURIComponent(sessionId)}/events?beforeSeq=${beforeSeq}&limit=${limit}`,
        );
        if (!response.ok) throw new Error(`更早历史请求失败 (${response.status})`);
        const page = (await response.json()) as SessionEventRecord[];
        if (sessionId !== this.selectedSessionId) return;
        this.eventsBySession[sessionId] = mergeEvents(page, this.eventsBySession[sessionId] ?? []).slice(-MAX_HISTORY_EVENTS);
        this.rememberConfiguration(sessionId, page);
        this.hasOlderBySession[sessionId] = page.length === limit
          && (page[0]?.seq ?? 0) > 0
          && this.eventsBySession[sessionId]!.length < MAX_HISTORY_EVENTS;
        this.scheduleCachePersist(sessionId);
      } catch (error: unknown) {
        this.error = describeError(error);
      } finally {
        this.loadingOlderHistory = false;
      }
    },

    async deleteSession(sessionId: string, purge: boolean): Promise<boolean> {
      const session = this.sessions.find((item) => item.id === sessionId);
      if (!session || !['finished', 'failed'].includes(session.status)) {
        this.error = '只能删除已经结束的会话。';
        return false;
      }

      try {
        const response = await fetch(
          `/api/sessions/${encodeURIComponent(sessionId)}?purge=${purge}`,
          { method: 'DELETE' },
        );
        if (!response.ok) {
          throw new Error(await responseError(response, '删除会话失败'));
        }

        if (this.selectedSessionId === sessionId) this.clearSessionSelection(session);
        this.sessions = this.sessions.filter((item) => item.id !== sessionId);
        this.removeSessionTurnReceipts(new Set([sessionId]));
        delete this.eventsBySession[sessionId];
        delete this.configurationBySession[sessionId];
        delete this.pendingConfigurations[sessionId];
        delete this.hasOlderBySession[sessionId];
        delete this.lastSeqBySession[sessionId];
        pendingRealtimeEvents.delete(sessionId);
        this.historyAccessOrder = this.historyAccessOrder.filter((id) => id !== sessionId);
        dirtyCacheSessions.delete(sessionId);
        void deleteSessionCache(sessionId).catch(() => undefined);
        this.commandStatus = undefined;
        this.error = undefined;

        return true;
      } catch (error: unknown) {
        this.error = describeError(error);
        return false;
      }
    },

    connect(): void {
      if (
        this.stopped ||
        this.socket?.readyState === WebSocket.OPEN ||
        this.socket?.readyState === WebSocket.CONNECTING
      ) {
        return;
      }
      this.connectionState = 'connecting';
      const protocol = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
      const socket = new WebSocket(`${protocol}//${window.location.host}/ws/web`);
      this.socket = markRaw(socket);

      socket.addEventListener('open', () => {
        if (this.socket !== socket) return;
        this.connectionState = 'connected';
        this.reconnectAttempt = 0;
        this.error = undefined;
        this.subscribeSelected();
        void this.reconcileTurnCommands(true);
      });
      socket.addEventListener('message', (event) => this.handleSocketMessage(event));
      socket.addEventListener('close', () => {
        if (this.socket !== socket) return;
        this.socket = undefined;
        this.connectionState = 'disconnected';
        this.pendingConfigurations = {};
        for (const record of Object.values(this.turnReceipts)) if (record.state === 'waiting') record.state = 'unknown';
        this.persistTurnReceipts();
        this.scheduleReconnect();
      });
      socket.addEventListener('error', () => {
        if (this.socket === socket) this.error = '实时连接发生错误，正在重试。';
      });
    },

    subscribeSelected(): void {
      const session = this.selectedSession;
      if (!session) return;
      const events = this.eventsBySession[session.id] ?? [];
      const lastSeq = Math.max(
        events.at(-1)?.seq ?? -1,
        this.lastSeqBySession[session.id] ?? -1,
      );
      this.sendSubscription('session.subscribe', session, { afterSeq: lastSeq, ...(this.compactTimeline ? { timeline: true } : {}) });
    },

    sendSubscription(
      type: 'session.subscribe' | 'session.unsubscribe',
      session: SessionRecord,
      payload: Record<string, unknown>,
    ): void {
      if (this.socket?.readyState !== WebSocket.OPEN) return;
      const envelope: WireEnvelope = {
        type,
        protocolVersion: '2',
        messageId: createUuid(),
        deviceId: session.deviceId,
        sessionId: session.id,
        sentAt: new Date().toISOString(),
        payload,
      };
      this.socket.send(JSON.stringify({ event: 'message', data: envelope }));
    },

    sendCommand(
      type: 'terminal.input' | 'terminal.resize' | 'session.interrupt' | 'session.stop' | 'tool.turn.start' | 'tool.config.set' | 'tool.turn.interrupt' | 'tool.approval.resolve' | 'tool.user-input.resolve',
      payload: Record<string, unknown>,
    ): void {
      const session = this.selectedSession;
      if (!session) {
        this.error = '请先选择一个会话。';
        return;
      }
      this.sendCommandForSession(session.id, type, payload);
    },

    sendCommandForSession(
      sessionId: string,
      type: 'terminal.input' | 'terminal.resize' | 'session.interrupt' | 'session.stop' | 'tool.turn.start' | 'tool.turn.steer' | 'tool.todo.update' | 'tool.config.set' | 'tool.turn.interrupt' | 'tool.approval.resolve' | 'tool.user-input.resolve',
      payload: Record<string, unknown>,
    ): string | undefined {
      const session = this.sessions.find((item) => item.id === sessionId);
      if (!session) { this.error = '会话不存在。'; return undefined; }
      if (!this.isSessionInteractive(session)) {
        this.error = '该会话当前不可操作：Mac 已离线或会话已经结束。';
        this.commandStatus = '命令未发送';
        return undefined;
      }
      if (this.socket?.readyState !== WebSocket.OPEN) {
        this.error = 'Mac 命令无法发送：实时连接尚未建立。';
        return undefined;
      }
      const commandId = createUuid();
      const envelope: WireEnvelope = {
        type,
        protocolVersion: '2',
        messageId: createUuid(),
        deviceId: session.deviceId,
        sessionId: session.id,
        commandId,
        sentAt: new Date().toISOString(),
        payload,
      };
      if (type === 'tool.turn.start' || type === 'tool.turn.steer' || (type === 'tool.todo.update' && payload.action === 'add')) {
        const records = Object.values(this.turnReceipts);
        if (records.length >= MAX_TURN_RECEIPTS) {
          const disposable = records.find(item => item.state === 'confirmed' || item.state === 'not_sent');
          if (!disposable) { this.error = '待核实的消息过多，请先核实发送结果。'; return undefined; }
          delete this.turnReceipts[disposable.commandId];
        }
        this.turnReceipts[commandId] = { commandId, messageId: envelope.messageId, deviceId: session.deviceId,
          sessionId, createdAt: Date.now(), state: 'waiting' };
        this.persistTurnReceipts();
      }
      try { this.socket.send(JSON.stringify({ event: 'message', data: envelope })); }
      catch {
        const record = this.turnReceipts[commandId];
        if (record) { record.state = 'not_sent'; this.persistTurnReceipts(); }
        this.error = '连接已关闭，消息未发送。';
        return undefined;
      }
      if (type === 'tool.config.set') {
        this.pendingConfigurations[sessionId] = { commandId, messageId: envelope.messageId, deviceId: session.deviceId };
      }
      this.commandStatus = `命令 ${shortId(commandId)} 已发送`;
      return commandId;
    },

    sendTerminalInput(data: Uint8Array): void {
      if (!this.selectedSessionInteractive) return;
      this.sendCommand('terminal.input', {
        encoding: 'base64',
        data: encodeBase64(data),
      });
    },

    resizeTerminal(columns: number, rows: number): void {
      if (!this.selectedSessionInteractive) return;
      this.sendCommand('terminal.resize', { columns, rows });
    },

    interruptSession(): void {
      this.sendCommand('session.interrupt', {});
    },

    stopSession(): void {
      this.sendCommand('session.stop', {});
    },

    startToolTurn(text: string, attachments: string[] = [], useTodo = true): TurnReceipt | undefined {
      const trimmed = text.trim();
      const session = this.selectedSession;
      if ((!trimmed && !attachments.length) || !session) return undefined;
      if (Object.values(this.turnReceipts).some(item => item.sessionId === session.id && item.state === 'waiting')) { this.error = '请等待上一条消息的发送确认。'; return undefined; }
      const id = useTodo && session.todo && !attachments.length
        ? this.sendCommandForSession(session.id, 'tool.todo.update', { action: 'add', text: trimmed })
        : this.sendCommandForSession(session.id, 'tool.turn.start', { text: trimmed, ...(attachments.length ? { attachments } : {}) });
      return id ? this.turnReceipts[id] : undefined;
    },

    replyToTurn(sessionId: string, turnId: string, text: string): TurnReceipt | undefined {
      const session = this.selectedSession;
      if (!session || session.id !== sessionId || session.origin === 'external' ||
          !session.turnActive || !turnId || session.replyTurnId !== turnId) {
        this.error = '当前任务已结束或暂时无法接收回复。';
        return undefined;
      }
      if (!text.trim() || [...text].length > 65536) {
        this.error = '回复不能为空或超过 65536 个字符。';
        return undefined;
      }
      if (this.selectedTurnReceipts.some(item => item.state === 'waiting')) {
        this.error = '请等待上一条消息的发送确认。';
        return undefined;
      }
      const id = this.sendCommandForSession(sessionId, 'tool.turn.steer', { turnId, text });
      return id ? this.turnReceipts[id] : undefined;
    },

    updateTodo(update: ToolTodoUpdatePayload): void {
      if (this.selectedSession) this.sendCommandForSession(this.selectedSession.id, 'tool.todo.update', update);
    },

    checkForegroundTurns(): void {
      if (document.visibilityState === 'visible') void this.reconcileTurnCommands(true);
    },

    persistTurnReceipts(): void {
      try { localStorage.setItem(TURN_RECEIPTS_KEY, JSON.stringify(Object.values(this.turnReceipts))); } catch { /* Storage is optional. */ }
    },

    removeSessionTurnReceipts(sessionIds: Set<string>): void {
      let changed = false;
      for (const [id, record] of Object.entries(this.turnReceipts)) {
        if (sessionIds.has(record.sessionId)) { delete this.turnReceipts[id]; changed = true; }
      }
      if (changed) this.persistTurnReceipts();
    },

    async reconcileTurnCommands(manual = false): Promise<void> {
      if (reconcilingTurns) return;
      reconcilingTurns = true;
      try {
        const now = Date.now();
        const records = Object.values(this.turnReceipts).filter(record => record.state === 'waiting' || record.state === 'unknown');
        expireTurnWaits(records, now);
        // Poll briefly in the background; older unknown results remain manually queryable.
        const queries = records.filter(record => manual || now - record.createdAt < TURN_POLL_MS);
        for (let index = 0; index < queries.length; index += 4) {
          await Promise.all(queries.slice(index, index + 4).map(async record => {
            try {
              const response = await fetch(`/api/sessions/${encodeURIComponent(record.sessionId)}/commands/${encodeURIComponent(record.commandId)}`, { signal: AbortSignal.timeout(5_000), cache: 'no-store' });
              if (!response.ok) return; // Missing records and network errors do not prove non-delivery.
              const result = await response.json() as { commandId: string; deviceId: string; sessionId: string; ack: CommandAckPayload | null };
              if (result.commandId === record.commandId && result.ack) {
                applyTurnAck(record, result.deviceId, result.sessionId, result.ack);
                if (record.state === 'confirmed' && record.sessionId === this.selectedSessionId) {
                  this.commandStatus = undefined;
                  this.error = undefined;
                }
              }
            } catch { /* Preserve the last known state. */ }
          }));
        }
        this.persistTurnReceipts();
      } finally { reconcilingTurns = false; }
    },

    setToolConfiguration(id: string, value: string): void {
      const session = this.selectedSession;
      if (!session || this.pendingConfigurations[session.id] || session.turnActive) return;
      this.sendCommandForSession(session.id, 'tool.config.set', { id, value });
    },

    interruptToolTurn(): void {
      this.sendCommand('tool.turn.interrupt', {});
    },

    resolveApproval(approvalId: string, turnId: string, decision: ApprovalDecision): void {
      this.sendCommand('tool.approval.resolve', { approvalId, turnId, decision });
    },

    async setSessionAutoApprove(sessionId: string, autoApprovePolicy: number): Promise<void> {
      if (this.updatingAutoApprove[sessionId]) return;
      this.updatingAutoApprove[sessionId] = true;
      try {
        const response = await fetch(
          `/api/sessions/${encodeURIComponent(sessionId)}/auto-approve`,
          {
            method: 'PUT',
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ autoApprovePolicy }),
          },
        );
        if (!response.ok) throw new Error(await responseError(response, '自动审批设置失败'));
        this.replaceSession(await response.json() as SessionRecord);
        this.error = undefined;
      } catch (error: unknown) {
        this.error = describeError(error);
      } finally {
        delete this.updatingAutoApprove[sessionId];
      }
    },

    resolveApprovalFromInbox(sessionId: string, approvalId: string, turnId: string, decision: ApprovalDecision): void {
      if (this.resolvingApprovals[approvalId]) return;
      this.resolvingApprovals[approvalId] = true;
      const commandId = this.sendCommandForSession(sessionId, 'tool.approval.resolve', { approvalId, turnId, decision });
      if (commandId) pendingApprovalCommands.set(commandId, approvalId);
      else delete this.resolvingApprovals[approvalId];
    },

    async loadNotificationSettings(): Promise<void> {
      const response = await fetch('/api/notifications/settings');
      if (response.ok) this.notificationSettings = await response.json() as NotificationSettings;
    },

    async setApprovalNotifications(enabled: boolean): Promise<void> {
      const response = await fetch('/api/notifications/settings', {
        method: 'PUT', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ enabled }),
      });
      if (!response.ok) { this.error = await responseError(response, '通知设置失败'); return; }
      this.notificationSettings = await response.json() as NotificationSettings;
    },

    resolveUserInput(requestId: string, turnId: string, answers: Record<string, string[]>): void {
      this.sendCommand('tool.user-input.resolve', { requestId, turnId, answers });
    },

    handleSocketMessage(message: MessageEvent): void {
      try {
        const wire = JSON.parse(String(message.data)) as {
          event?: string;
          data?: WireEnvelope;
        };
        const envelope = wire.data;
        if (!envelope || envelope.protocolVersion !== '2') return;
        if (envelope.type === 'protocol.error') {
          const payload = envelope.payload as { message?: string; code?: string; relatedMessageId?: string };
          const configuration = Object.entries(this.pendingConfigurations)
            .find(([, pending]) => pending.messageId === payload.relatedMessageId);
          if (configuration) delete this.pendingConfigurations[configuration[0]];
          const turn = applyTurnProtocolError(Object.values(this.turnReceipts), payload);
          this.persistTurnReceipts();
          this.error = payload.message ?? '实时订阅被 Server 拒绝。';
          this.commandStatus = turn ? (turn.state === 'not_sent' ? '消息未发送' : turn.state === 'confirmed' ? undefined : '发送结果待核实') : '命令执行失败';
          return;
        }
        if (envelope.type === 'command.ack') {
          const payload = envelope.payload as unknown as CommandAckPayload;
          const commandId = payload.commandId.toLowerCase();
          const envelopeCommandId = envelope.commandId?.toLowerCase();
          const sessionId = envelope.sessionId;
          const configuration = sessionId ? this.pendingConfigurations[sessionId] : undefined;
          if (sessionId && configuration?.commandId === commandId && envelopeCommandId === commandId
            && configuration.deviceId === envelope.deviceId && payload.status !== 'accepted') {
            this.flushRealtimeEvents();
            delete this.pendingConfigurations[sessionId];
          }
          const turn = this.turnReceipts[commandId];
          if (turn && (envelopeCommandId !== turn.commandId || envelope.deviceId !== turn.deviceId || sessionId !== turn.sessionId)) return;
          this.commandStatus = `命令 ${shortId(payload.commandId)}：${payload.status}`;
          if (payload.status === 'failed' || payload.status === 'rejected') {
            this.error = payload.message ?? `命令执行失败 (${payload.errorCode ?? payload.status})`;
          }
          if (turn) {
            applyTurnAck(turn, envelope.deviceId, envelope.sessionId, payload);
            this.persistTurnReceipts();
            // Keep successful submission receipts internal; only unresolved outcomes need feedback.
            if (envelope.deviceId === turn.deviceId && envelope.sessionId === turn.sessionId) {
              this.commandStatus = turn.state === 'confirmed' ? undefined : turn.state === 'not_sent' ? '消息未发送' : '正在核实消息发送结果';
              if (turn.state === 'confirmed' || payload.errorCode === 'ack_timeout') this.error = undefined;
            }
          }
          const approvalId = pendingApprovalCommands.get(payload.commandId);
          if (approvalId && payload.status !== 'accepted') {
            pendingApprovalCommands.delete(payload.commandId);
            delete this.resolvingApprovals[approvalId];
            if (payload.status === 'completed') {
              this.pendingApprovals = this.pendingApprovals.filter((item) => item.approvalId !== approvalId);
            }
          }
          return;
        }
        if (envelope.type === 'session.subscribed') {
          const payload = envelope.payload as unknown as SessionSubscribedPayload;
          if (payload.session.id !== this.selectedSessionId) return;
          this.replaceSession(payload.session);
          if (payload.configuration) this.rememberConfiguration(payload.session.id, [payload.configuration]);
          this.rememberConfiguration(payload.session.id, payload.events);
          if (this.compactTimeline) {
            if (payload.beforeSeq !== undefined) {
              this.holdReadingPosition(payload.session.id);
              this.timelineBefore = payload.beforeSeq;
              this.eventsBySession[payload.session.id] = [];
            }
            this.pendingRequests = (payload.pending ?? []).sort((a, b) => a.seq - b.seq);
            this.appendDesktopEvents(payload.session.id, payload.events);
            this.lastSeqBySession[payload.session.id] = payload.latestSeq;
            return;
          }
          this.eventsBySession[payload.session.id] = mergeEvents(
            this.eventsBySession[payload.session.id] ?? [],
            payload.events.slice(-MAX_HISTORY_EVENTS),
          ).slice(-MAX_HISTORY_EVENTS);
          this.lastSeqBySession[payload.session.id] = payload.latestSeq;
          this.scheduleCachePersist(payload.session.id);
          if (payload.session.id === this.selectedSessionId) {
            this.scrollToLatestRevision += 1;
          }
          return;
        }
        if (envelope.type === 'session.updated') {
          const payload = envelope.payload as unknown as SessionUpdatedPayload;
          this.replaceSession(payload.session);
          return;
        }
        if (
          (envelope.type === 'terminal.output' || envelope.type === 'tool.event') &&
          envelope.sessionId &&
          envelope.seq !== undefined
        ) {
          this.queueRealtimeEvent(envelope.sessionId, {
            seq: envelope.seq,
            type: envelope.type,
            payload: envelope.payload,
            createdAt: envelope.sentAt,
          });
        }
      } catch (error: unknown) {
        this.error = `无法解析实时消息：${describeError(error)}`;
      }
    },

    queueRealtimeEvent(sessionId: string, event: SessionEventRecord): void {
      let pending = pendingRealtimeEvents.get(sessionId);
      if (!pending) {
        pending = new Map();
        pendingRealtimeEvents.set(sessionId, pending);
      }
      pending.set(event.seq, event);
      if (this.compactTimeline && pending.size >= 128) {
        this.flushRealtimeEvents();
        return;
      }
      if (realtimeFlushFrame !== undefined) return;
      realtimeFlushFrame = window.requestAnimationFrame(() => {
        realtimeFlushFrame = undefined;
        this.flushRealtimeEvents();
      });
    },

    rememberConfiguration(sessionId: string, events: SessionEventRecord[]): void {
      const currentSeq = this.configurationBySession[sessionId]?.seq ?? -1;
      for (let index = events.length - 1; index >= 0; index--) {
        const event = events[index]!;
        if (event.seq <= currentSeq) break;
        if (event.type === 'tool.event' && event.payload.kind === 'config.updated') {
          this.configurationBySession[sessionId] = event;
          break;
        }
      }
    },

    holdReadingPosition(id: string): void {
      const events = this.eventsBySession[id];
      if (this.readingAway && !this.historyWindow && events?.length) {
        this.historyWindow = { cursors: [], beforeSeq: this.timelineBefore, events };
      }
    },

    appendDesktopEvents(id: string, incoming: SessionEventRecord[]): void {
      const events = appendTimeline(this.eventsBySession[id] ?? [], incoming);
      if (events.length > MAX_ROWS) {
        this.holdReadingPosition(id);
        events.splice(0, events.length - MAX_ROWS);
        this.timelineBefore = events[0]!.seq;
      }
      this.eventsBySession[id] = events;
      if (!this.historyWindow) this.hasOlderBySession[id] = this.timelineBefore !== null;
    },

    flushRealtimeEvents(): void {
      if (realtimeFlushFrame !== undefined) {
        window.cancelAnimationFrame(realtimeFlushFrame);
        realtimeFlushFrame = undefined;
      }
      for (const [sessionId, pending] of pendingRealtimeEvents) {
        const incoming = [...pending.values()].sort((left, right) => left.seq - right.seq);
        if (!incoming.length) continue;
        if (this.desktop && sessionId !== this.selectedSessionId) continue;
        this.rememberConfiguration(sessionId, incoming);
        if (this.compactTimeline) {
          const fresh = incoming.filter(event => event.seq > (this.lastSeqBySession[sessionId] ?? -1));
          for (const event of fresh) this.pendingRequests = updatePending(this.pendingRequests, event);
          this.appendDesktopEvents(sessionId, fresh);
          if (fresh.length) this.lastSeqBySession[sessionId] = fresh.at(-1)!.seq;
          continue;
        }
        this.eventsBySession[sessionId] = mergeEvents(
          this.eventsBySession[sessionId] ?? [],
          incoming,
        ).slice(-MAX_HISTORY_EVENTS);
        if (this.eventsBySession[sessionId]!.length >= MAX_HISTORY_EVENTS) {
          this.hasOlderBySession[sessionId] = true;
        }
        const latestSeq = incoming.at(-1)!.seq;
        this.lastSeqBySession[sessionId] = Math.max(
          this.lastSeqBySession[sessionId] ?? -1,
          latestSeq,
        );
        const session = this.sessions.find((item) => item.id === sessionId);
        if (session && latestSeq > session.stateVersion) session.stateVersion = latestSeq;
        this.scheduleCachePersist(sessionId);
      }
      pendingRealtimeEvents.clear();
    },

    scheduleCachePersist(sessionId: string): void {
      dirtyCacheSessions.add(sessionId);
      if (cacheWriteTimer !== undefined) return;
      cacheWriteTimer = window.setTimeout(() => {
        cacheWriteTimer = undefined;
        void this.persistDirtyCaches();
      }, CACHE_WRITE_DELAY_MS);
    },

    async persistDirtyCaches(): Promise<void> {
      if (cacheWriteTimer !== undefined) {
        window.clearTimeout(cacheWriteTimer);
        cacheWriteTimer = undefined;
      }
      const sessionIds = [...dirtyCacheSessions];
      dirtyCacheSessions.clear();
      await Promise.all(sessionIds.map(async (sessionId) => {
        const events = this.eventsBySession[sessionId];
        if (!events) return;
        const cachedEvents = events.slice(-MAX_CACHED_EVENTS);
        const lastSeq = Math.max(
          cachedEvents.at(-1)?.seq ?? -1,
          this.lastSeqBySession[sessionId] ?? -1,
        );
        const session = this.sessions.find((item) => item.id === sessionId);
        const cachedSession = session ? { ...session, todo: undefined } : undefined;
        await saveSessionCache(sessionId, cachedSession, cachedEvents, lastSeq).catch(() => undefined);
      }));
    },

    replaceSession(session: SessionRecord): void {
      const index = this.sessions.findIndex((item) => item.id === session.id);
      if (index === -1) this.sessions.unshift(session);
      else {
        this.sessions[index] = mergeSessionSnapshot(session, this.sessions[index]);
      }
      if (session.autoApproveEnabled || session.origin === 'external') {
        this.pendingApprovals = this.pendingApprovals.filter((item) => item.sessionId !== session.id);
      }
    },

    touchHistory(sessionId: string): void {
      this.historyAccessOrder = [
        ...this.historyAccessOrder.filter((id) => id !== sessionId),
        sessionId,
      ];
    },

    evictInactiveHistories(): void {
      while (this.historyAccessOrder.length > MAX_MEMORY_SESSIONS) {
        const sessionId = this.historyAccessOrder.shift();
        if (!sessionId || sessionId === this.selectedSessionId) continue;
        delete this.eventsBySession[sessionId];
        delete this.configurationBySession[sessionId];
        delete this.hasOlderBySession[sessionId];
        dirtyCacheSessions.delete(sessionId);
      }
    },

    scheduleReconnect(): void {
      if (this.stopped || this.reconnectTimer !== undefined) return;
      const delay = Math.min(10_000, 500 * 2 ** this.reconnectAttempt);
      this.reconnectAttempt += 1;
      this.reconnectTimer = window.setTimeout(() => {
        this.reconnectTimer = undefined;
        this.connect();
      }, delay);
    },

    scheduleRefresh(): void {
      if (this.stopped || this.refreshTimer !== undefined) return;
      this.refreshTimer = window.setTimeout(async () => {
        this.refreshTimer = undefined;
        await Promise.allSettled([this.refreshSessions(), this.reconcileTurnCommands()]);
        this.scheduleRefresh();
      }, SESSION_REFRESH_INTERVAL_MS);
    },

    isSessionInteractive(session: SessionRecord): boolean {
      if (!['starting', 'running'].includes(session.status)) return false;
      return this.devices.some(
        (device) => device.id === session.deviceId && device.status === 'connected',
      );
    },

    sessionDisplayStatus(session: SessionRecord): SessionRecord['status'] | 'offline' {
      if (
        ['starting', 'running', 'stopping'].includes(session.status) &&
        !this.devices.some((device) => device.id === session.deviceId && device.status === 'connected')
      ) {
        return 'offline';
      }
      return session.status;
    },

    sessionDisplayName(session: SessionRecord): string {
      return session.displayName?.trim() || session.toolKey;
    },
  },
});

async function loadHistory(sessionId: string): Promise<SessionEventRecord[]> {
  const response = await fetch(
    `/api/sessions/${encodeURIComponent(sessionId)}/events?limit=${INITIAL_HISTORY_EVENTS}`,
  );
  if (!response.ok) throw new Error(`历史事件请求失败 (${response.status})`);
  return (await response.json()) as SessionEventRecord[];
}

function mergeEvents(
  current: SessionEventRecord[],
  incoming: SessionEventRecord[],
): SessionEventRecord[] {
  if (!current.length) return deduplicateSorted(incoming);
  if (!incoming.length) return current;
  if (current.at(-1)!.seq < incoming[0]!.seq) return [...current, ...deduplicateSorted(incoming)];

  const merged: SessionEventRecord[] = [];
  let currentIndex = 0;
  let incomingIndex = 0;
  while (currentIndex < current.length || incomingIndex < incoming.length) {
    const currentEvent = current[currentIndex];
    const incomingEvent = incoming[incomingIndex];
    if (!incomingEvent || (currentEvent && currentEvent.seq < incomingEvent.seq)) {
      merged.push(currentEvent!);
      currentIndex += 1;
    } else if (!currentEvent || incomingEvent.seq < currentEvent.seq) {
      merged.push(incomingEvent);
      incomingIndex += 1;
    } else {
      merged.push(currentEvent);
      currentIndex += 1;
      incomingIndex += 1;
    }
  }
  return merged;
}

function deduplicateSorted(events: SessionEventRecord[]): SessionEventRecord[] {
  if (events.length < 2) return events;
  const sorted = [...events].sort((left, right) => left.seq - right.seq);
  return sorted.filter((event, index) => index === 0 || event.seq !== sorted[index - 1]!.seq);
}

function describeError(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

async function responseError(
  response: Response,
  fallback: string,
): Promise<string> {
  try {
    const body = (await response.json()) as { message?: string | string[] };
    if (Array.isArray(body.message)) return body.message.join('；');
    if (body.message) return body.message;
  } catch {
    // The fallback includes the HTTP status when the response is not JSON.
  }
  return `${fallback} (${response.status})`;
}

function encodeBase64(data: Uint8Array): string {
  let binary = '';
  for (const byte of data) binary += String.fromCharCode(byte);
  return window.btoa(binary);
}

function mergeSessionSnapshot(incoming: SessionRecord, existing?: SessionRecord): SessionRecord {
  if (!existing) return incoming;
  const { todo } = existing;
  return {
    ...incoming,
    stateVersion: Math.max(incoming.stateVersion, existing.stateVersion),
    turnActive: incoming.stateVersion >= existing.stateVersion
      ? incoming.turnActive ?? existing.turnActive
      : existing.turnActive,
    replyTurnId: incoming.stateVersion >= existing.stateVersion && incoming.turnActive !== undefined
      ? incoming.replyTurnId : existing.replyTurnId,
    todo: todo && (!incoming.todo || todo.revision > incoming.todo.revision) ? todo : incoming.todo,
  };
}

function shortId(value: string): string {
  return value.slice(0, 8);
}
