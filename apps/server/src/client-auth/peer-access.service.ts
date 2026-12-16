import { BadRequestException, ConflictException, ForbiddenException, Injectable, Logger, NotFoundException, Optional, ServiceUnavailableException } from '@nestjs/common';
import { InjectDataSource } from '@nestjs/typeorm';
import type { PeerEnrollPayload, PeerGrant, PeerManagementSnapshot, PeerSignalPayload, PeerWorkspace } from '@termrelay/contracts';
import { createPublicKey, randomUUID, verify } from 'node:crypto';
import { DataSource } from 'typeorm';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import { ClientAuthRateLimiter } from './client-auth-rate-limiter';
import { ClientConnectionAuthorizations, type ClientConnectionAuthorization } from './client-connection-authorizations';

interface EnrollmentRow {
  credential_id: string;
  device_id: string;
  name: string;
  workspaces: PeerWorkspace[] | string;
}
interface GrantRow {
  id: string;
  workspace_id: string;
  controller_id: string;
  controller_device: string;
  controller_name: string;
  controller_key: string;
  host_id: string;
  host_device: string;
  host_name: string;
  host_key: string;
  host_workspaces: PeerWorkspace[] | string;
}

const ACTIVE_CONTROLLER = 'c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at > CURRENT_TIMESTAMP(3))';
const ACTIVE_HOST = 'h.revoked_at IS NULL AND (h.expires_at IS NULL OR h.expires_at > CURRENT_TIMESTAMP(3))';
const CONTROLLER_OWNER = 'CAST(LOWER(TRIM(c.approved_by)) AS BINARY) = CAST(? AS BINARY)';
const HOST_OWNER = 'CAST(LOWER(TRIM(h.approved_by)) AS BINARY) = CAST(? AS BINARY)';
const CURRENT_SCOPE = "JSON_CONTAINS(JSON_EXTRACT(host.workspaces, '$[*].id'), JSON_QUOTE(g.workspace_id))";
const GRANTS = `SELECT g.id, g.workspace_id, g.controller_id, g.host_id,
       c.device_id AS controller_device, ctl.name AS controller_name, ctl.public_key AS controller_key,
       h.device_id AS host_device, host.name AS host_name, host.public_key AS host_key, host.workspaces AS host_workspaces
  FROM peer_grants g JOIN peer_devices ctl ON ctl.credential_id = g.controller_id
  JOIN peer_devices host ON host.credential_id = g.host_id
  JOIN device_credentials c ON c.id = g.controller_id JOIN device_credentials h ON h.id = g.host_id
  WHERE ${ACTIVE_CONTROLLER} AND ${ACTIVE_HOST} AND ${CURRENT_SCOPE}`;
const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
const SIGNAL_LIFETIME_MS = 60_000;
const MAX_NEGOTIATIONS = 1_024;

@Injectable()
export class PeerAccessService {
  private readonly logger = new Logger(PeerAccessService.name);
  private readonly negotiations = new Map<string, { grantId: string; expiresAt: number; answered: boolean }>();
  private readonly enrolledSockets = new WeakMap<WebSocket, string>();

  constructor(
    private readonly sockets: ClientConnectionAuthorizations,
    private readonly devices: DeviceConnectionRegistry,
    private readonly rateLimiter: ClientAuthRateLimiter,
    @Optional() @InjectDataSource() private readonly dataSource?: DataSource,
  ) {}

  async enroll(
    client: WebSocket, authorization: ClientConnectionAuthorization, name: string,
    payload: PeerEnrollPayload, messageId: string,
  ): Promise<void> {
    if (!decodeBase64(payload.publicKey, 32) ||
      new Set(payload.workspaces.map(workspace => workspace.id)).size !== payload.workspaces.length) {
      throw new BadRequestException('Invalid peer key or duplicate workspaces.');
    }
    const workspaces = JSON.stringify(payload.workspaces);
    const credentialId = authorization.credentialId;
    const affected = await this.db.transaction(async manager => {
      const credentials = await manager.query<{ id: string }[]>(
        `SELECT c.id FROM device_credentials c WHERE c.id = ? AND ${ACTIVE_CONTROLLER} FOR UPDATE`, [credentialId],
      );
      if (!credentials.length) throw new ForbiddenException('Device authorization expired.');
      const [previous] = await manager.query<{ public_key: string }[]>(
        'SELECT public_key FROM peer_devices WHERE credential_id = ?', [credentialId],
      );
      if (previous && previous.public_key !== payload.publicKey) {
        throw new ConflictException('Device key has changed. Authorize this Mac again.');
      }
      await manager.query(`INSERT INTO peer_devices (credential_id, name, public_key, workspaces)
        VALUES (?, ?, ?, ?) ON DUPLICATE KEY UPDATE name = VALUES(name), workspaces = VALUES(workspaces)`,
      [credentialId, name, payload.publicKey, workspaces]);
      const removed = await manager.query<{ controller_id: string }[]>(
        `SELECT g.controller_id FROM peer_grants g WHERE g.host_id = ?
          AND NOT COALESCE(JSON_CONTAINS(JSON_EXTRACT(CAST(? AS JSON), '$[*].id'), JSON_QUOTE(g.workspace_id)), 0)`,
        [credentialId, workspaces],
      );
      if (removed.length) {
        await manager.query(
          `DELETE g FROM peer_grants g WHERE g.host_id = ?
            AND NOT COALESCE(JSON_CONTAINS(JSON_EXTRACT(CAST(? AS JSON), '$[*].id'), JSON_QUOTE(g.workspace_id)), 0)`,
          [credentialId, workspaces],
        );
      }
      return removed;
    });
    const grants = await this.grantsForCredential(credentialId);
    this.enrolledSockets.set(client, credentialId);
    this.send(client, authorization.deviceId, 'peer.authorizations', { relatedMessageId: messageId, grants });
    await this.notify(affected.map(row => row.controller_id));
  }

  async management(owner: string): Promise<PeerManagementSnapshot> {
    const [devices, grants] = await Promise.all([
      this.db.query<EnrollmentRow[]>(`SELECT p.credential_id, c.device_id, p.name, p.workspaces
        FROM peer_devices p JOIN device_credentials c ON c.id = p.credential_id
        WHERE ${CONTROLLER_OWNER} AND ${ACTIVE_CONTROLLER} ORDER BY p.name, p.credential_id`, [owner]),
      this.db.query<GrantRow[]>(`${GRANTS} AND ${CONTROLLER_OWNER}
        AND ${HOST_OWNER} ORDER BY g.created_at DESC`, [owner, owner]),
    ]);
    return {
      devices: devices.map(row => ({ id: row.credential_id, deviceId: row.device_id, name: row.name, workspaces: parseWorkspaces(row.workspaces) })),
      grants: grants.map(toGrant),
    };
  }

  async approve(owner: string, controllerId: string, hostId: string, workspaceId: string): Promise<void> {
    const result = await this.db.query<{ affectedRows: number }>(`INSERT INTO peer_grants (id, controller_id, host_id, workspace_id)
      SELECT ?, c.id, h.id, ? FROM peer_devices ctl
        JOIN device_credentials c ON c.id = ctl.credential_id
        JOIN peer_devices host ON host.credential_id = ?
        JOIN device_credentials h ON h.id = host.credential_id
      WHERE c.id = ? AND c.device_id <> h.device_id AND ${CONTROLLER_OWNER} AND ${HOST_OWNER}
        AND ${ACTIVE_CONTROLLER} AND ${ACTIVE_HOST}
        AND JSON_CONTAINS(JSON_EXTRACT(host.workspaces, '$[*].id'), JSON_QUOTE(?))
      ON DUPLICATE KEY UPDATE id = peer_grants.id`,
    [randomUUID(), workspaceId, hostId, controllerId, owner, owner, workspaceId]);
    if (!result.affectedRows) {
      const active = await this.db.query<GrantRow[]>(
        `${GRANTS} AND g.controller_id = ? AND g.host_id = ? AND g.workspace_id = ?
          AND ${CONTROLLER_OWNER} AND ${HOST_OWNER}`,
        [controllerId, hostId, workspaceId, owner, owner],
      );
      if (!active.length) throw new NotFoundException('Device or workspace is not eligible for authorization.');
    }
    await this.notify([controllerId, hostId]);
  }

  async revoke(owner: string, grantId: string): Promise<void> {
    const endpoints = await this.db.transaction(async manager => {
      const [grant] = await manager.query<{ controller_id: string; host_id: string }[]>(
        `SELECT g.controller_id, g.host_id FROM peer_grants g JOIN device_credentials c ON c.id = g.controller_id
          JOIN device_credentials h ON h.id = g.host_id
          WHERE g.id = ? AND ${CONTROLLER_OWNER} AND ${HOST_OWNER} FOR UPDATE`,
        [grantId, owner, owner],
      );
      if (!grant) throw new NotFoundException('Peer authorization not found.');
      await manager.query('DELETE FROM peer_grants WHERE id = ?', [grantId]);
      return [grant.controller_id, grant.host_id];
    });
    await this.notify(endpoints);
  }

  async relaySignal(client: WebSocket, authorization: ClientConnectionAuthorization, payload: PeerSignalPayload): Promise<void> {
    if (this.enrolledSockets.get(client) !== authorization.credentialId) {
      throw new ConflictException('Register this connection for peer access first.');
    }
    if (!this.rateLimiter.consume(`peer-signal:${authorization.credentialId}`, 40, 60_000)) {
      throw new ForbiddenException('Too many connection attempts.');
    }
    const now = Date.now();
    if (Math.abs(now - payload.issuedAt) > SIGNAL_LIFETIME_MS) {
      throw new BadRequestException('Connection signal expired.');
    }
    const sendingOffer = payload.kind === 'offer';
    const sender = sendingOffer ? 'g.controller_id' : 'g.host_id';
    const [grant] = await this.db.query<GrantRow[]>(`${GRANTS} AND g.id = ? AND ${sender} = ?`,
      [payload.grantId, authorization.credentialId]);
    if (!grant) throw new ForbiddenException('Peer authorization is no longer active.');
    const publicKey = decodeBase64(sendingOffer ? grant.controller_key : grant.host_key, 32);
    const signature = decodeBase64(payload.signature, 64);
    const valid = publicKey && signature && verify(null, signalBytes(payload),
      createPublicKey({ type: 'spki', format: 'der', key: Buffer.concat([ED25519_SPKI_PREFIX, publicKey]) }), signature);
    if (!valid) throw new ForbiddenException('Connection signature is invalid.');
    for (const [id, negotiation] of this.negotiations) {
      if (negotiation.expiresAt <= now) this.negotiations.delete(id);
    }
    const existing = this.negotiations.get(payload.connectionId);
    if (sendingOffer ? !!existing : !existing || existing.answered || existing.grantId !== payload.grantId) {
      throw new ConflictException('Connection signal does not match a pending negotiation.');
    }
    if (sendingOffer && this.negotiations.size >= MAX_NEGOTIATIONS) {
      throw new ConflictException('Too many pending peer connections.');
    }
    const targetDevice = sendingOffer ? grant.host_device : grant.controller_device;
    const targetCredential = sendingOffer ? grant.host_id : grant.controller_id;
    const socket = this.devices.getClient(targetDevice);
    if (!socket || this.sockets.get(socket)?.credentialId !== targetCredential ||
      this.enrolledSockets.get(socket) !== targetCredential ||
      !this.send(socket, targetDevice, 'peer.signal', payload)) {
      throw new ConflictException('Peer is offline.');
    }
    if (existing) existing.answered = true;
    else this.negotiations.set(payload.connectionId, { grantId: payload.grantId, expiresAt: now + SIGNAL_LIFETIME_MS, answered: false });
  }

  private async grantsForCredential(credentialId: string): Promise<PeerGrant[]> {
    const rows = await this.db.query<GrantRow[]>(
      `${GRANTS} AND (g.controller_id = ? OR g.host_id = ?) ORDER BY g.created_at DESC`, [credentialId, credentialId],
    );
    return rows.map(toGrant);
  }

  private async notify(credentialIds: string[]): Promise<void> {
    await Promise.all([...new Set(credentialIds)].map(async credentialId => {
      try {
        const sockets = this.sockets.socketsForCredential(credentialId);
        if (!sockets.length) return;
        const grants = await this.grantsForCredential(credentialId);
        for (const socket of sockets) {
          const auth = this.sockets.get(socket);
          if (auth?.credentialId === credentialId && this.enrolledSockets.get(socket) === credentialId &&
            this.devices.isRegisteredClient(socket, auth.deviceId)) {
            this.send(socket, auth.deviceId, 'peer.authorizations', { grants });
          }
        }
      } catch {
        this.logger.warn('Could not deliver peer authorization snapshot.');
      }
    }));
  }

  private send(socket: WebSocket, deviceId: string, type: 'peer.authorizations' | 'peer.signal', payload: object): boolean {
    if (socket.readyState !== socket.OPEN || socket.bufferedAmount > 1_000_000) return false;
    socket.send(JSON.stringify({ event: 'message', data: {
      protocolVersion: '2', type, deviceId, payload, messageId: randomUUID(), sentAt: new Date().toISOString(),
    } }));
    return true;
  }

  private get db(): DataSource {
    if (!this.dataSource) throw new ServiceUnavailableException('Peer authorization requires a database.');
    return this.dataSource;
  }
}

function parseWorkspaces(value: PeerWorkspace[] | string): PeerWorkspace[] {
  return typeof value === 'string' ? JSON.parse(value) as PeerWorkspace[] : value;
}

function toGrant(row: GrantRow): PeerGrant {
  return {
    id: row.id, workspaceId: row.workspace_id,
    workspaceName: parseWorkspaces(row.host_workspaces).find(workspace => workspace.id === row.workspace_id)?.name ?? row.workspace_id,
    controller: { id: row.controller_device, name: row.controller_name, publicKey: row.controller_key },
    host: { id: row.host_device, name: row.host_name, publicKey: row.host_key },
  };
}

function decodeBase64(value: string, size: number): Buffer | undefined {
  const bytes = Buffer.from(value, 'base64');
  return bytes.length === size && bytes.toString('base64') === value ? bytes : undefined;
}

export function signalBytes(payload: Omit<PeerSignalPayload, 'signature'>): Buffer {
  return Buffer.from(['termrelay-peer-signal-v1', payload.grantId, payload.connectionId,
    payload.kind, payload.issuedAt, payload.sdp].join('\n'), 'utf8');
}
