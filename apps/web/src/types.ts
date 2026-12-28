import type { SessionTodoPayload } from '@termrelay/contracts';

export interface SessionRecord {
  id: string;
  deviceId: string;
  workspaceId: string;
  toolKey: string;
  displayName: string | null;
  runtimeMode: 'pty' | 'acp';
  status: 'starting' | 'running' | 'stopping' | 'finished' | 'failed';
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

export interface DeviceRecord {
  id: string;
  name?: string;
  status: 'connected' | 'connecting' | 'offline' | 'degraded';
  activeSessionCount: number;
  disconnectedAt?: string;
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

export interface NotificationSettings {
  enabled: boolean;
  configured: boolean;
}

export interface SessionEventRecord {
  seq: number;
  type: string;
  payload: Record<string, unknown>;
  createdAt: string;
}

export type ToolEventKind =
  | 'turn.started' | 'user.message' | 'assistant.delta' | 'assistant.completed' | 'reasoning.delta'
  | 'command.started' | 'command.output' | 'command.completed'
  | 'file.changed' | 'approval.requested' | 'approval.resolved' | 'user-input.requested' | 'user-input.resolved'
  | 'plan.updated' | 'turn.completed' | 'config.updated' | 'warning' | 'error';

export interface ToolEventPayload {
  kind: ToolEventKind;
  occurredAt: string;
  correlation: { turnId?: string; itemId?: string; approvalId?: string };
  data: Record<string, unknown>;
}

export interface WireEnvelope<TPayload = Record<string, unknown>> {
  type: string;
  protocolVersion: '2';
  messageId: string;
  deviceId: string;
  sessionId?: string;
  commandId?: string;
  seq?: number;
  sentAt: string;
  payload: TPayload;
}

export interface CommandAckPayload {
  commandId: string;
  status: 'accepted' | 'completed' | 'rejected' | 'failed';
  errorCode?: string;
  message?: string;
}

export interface SessionSubscribedPayload {
  session: SessionRecord;
  events: SessionEventRecord[];
  latestSeq: number;
  configuration?: SessionEventRecord;
  beforeSeq?: number | null;
  pending?: SessionEventRecord[];
}

export interface SessionUpdatedPayload {
  session: SessionRecord;
}
