import { Column, Entity, PrimaryColumn } from 'typeorm';
import type { SessionRuntimeMode, SessionTodoPayload } from '@termrelay/contracts';

export type SessionStatus =
  | 'starting'
  | 'running'
  | 'stopping'
  | 'finished'
  | 'failed';

@Entity({ name: 'sessions' })
export class SessionEntity {
  @PrimaryColumn({ type: 'varchar', length: 128 })
  id!: string;

  @Column({ name: 'device_id', type: 'varchar', length: 128 })
  deviceId!: string;

  @Column({ name: 'workspace_id', type: 'varchar', length: 128 })
  workspaceId!: string;

  @Column({ name: 'tool_key', type: 'varchar', length: 64 })
  toolKey!: string;

  @Column({ name: 'display_name', type: 'varchar', length: 128, nullable: true })
  displayName!: string | null;

  @Column({
    name: 'runtime_mode',
    type: 'enum',
    enum: ['pty', 'acp'],
    default: 'pty',
  })
  runtimeMode!: SessionRuntimeMode;

  @Column({
    type: 'enum',
    enum: ['starting', 'running', 'stopping', 'finished', 'failed'],
  })
  status!: SessionStatus;

  @Column({ name: 'state_version', type: 'bigint', unsigned: true, default: 0 })
  stateVersion!: string;

  @Column({ name: 'auto_approve_enabled', type: 'boolean', default: false })
  autoApproveEnabled!: boolean;

  @Column({ name: 'auto_approve_policy', type: 'tinyint', unsigned: true, nullable: true })
  autoApprovePolicy!: number | null;

  @Column({ type: 'json', nullable: true })
  todo!: SessionTodoPayload | null;

  @Column({ name: 'has_user_message', type: 'boolean', default: false })
  hasUserMessage!: boolean;

  @Column({ type: 'varchar', length: 16, default: 'local' }) origin!: 'local' | 'external';
  @Column({ name: 'project_id', type: 'varchar', length: 64, nullable: true }) projectId!: string | null;
  @Column({ name: 'ai_resource_id', type: 'varchar', length: 36, nullable: true }) aiResourceId!: string | null;

  @Column({ name: 'started_at', type: 'datetime', precision: 3, nullable: true })
  startedAt!: Date | null;

  @Column({ name: 'finished_at', type: 'datetime', precision: 3, nullable: true })
  finishedAt!: Date | null;

  @Column({ name: 'deleted_at', type: 'datetime', precision: 3, nullable: true })
  deletedAt!: Date | null;

  @Column({ name: 'created_at', type: 'datetime', precision: 3 })
  createdAt!: Date;

  @Column({
    name: 'updated_at',
    type: 'datetime',
    precision: 3,
    default: () => 'CURRENT_TIMESTAMP(3)',
    onUpdate: 'CURRENT_TIMESTAMP(3)',
  })
  updatedAt!: Date;
}
