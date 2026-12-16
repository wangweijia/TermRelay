import { BadRequestException, ConflictException, ForbiddenException, Injectable, Logger, NotFoundException, Optional, ServiceUnavailableException } from '@nestjs/common';
import { InjectDataSource } from '@nestjs/typeorm';
import type { PeerEnrollPayload, PeerGrant, PeerManagementSnapshot, PeerSignalPayload, PeerWorkspace } from '@termrelay/contracts';
import { createPublicKey, randomUUID, verify } from 'node:crypto';
import { DataSource } from 'typeorm';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import type { ControllerAuthorization } from './controller-auth.service';
import { ClientAuthRateLimiter } from './client-auth-rate-limiter';
import { ClientConnectionAuthorizations, type ClientConnectionAuthorization } from './client-connection-authorizations';

type PeerKind = 'mac' | 'cardputer';
type PeerAuthorization = ClientConnectionAuthorization | ControllerAuthorization;
const GRANT_TABLES = { mac: 'peer_grants', cardputer: 'peer_controller_grants' } as const;

interface EnrollmentRow {
  credential_id: string;
  device_id: string;
  name: string;
  workspaces: PeerWorkspace[] | string;
  device_ids: string[] | string | null;
  kind: PeerKind;
}
interface GrantRow {
  id: string;
  workspace_id: string;
  controller_id: string;
  controller_kind: PeerKind;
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
const GRANTS = 'SELECT g.* FROM peer_active_grants g WHERE 1 = 1';
const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
const SIGNAL_LIFETIME_MS = 60_000;
const MAX_NEGOTIATIONS = 1_024;
const MAX_LAN_DEVICES = 128;
const MAX_LAN_GRANTS = 512;
const MAX_WORKSPACE_CATALOG_BYTES = 64 * 1024;

@Injectable()
export class PeerAccessService {
  private readonly logger = new Logger(PeerAccessService.name);
  private readonly negotiations = new Map<string, { grantId: string; expiresAt: number; answered: boolean }>();
  private readonly enrolledSockets = new WeakMap<WebSocket, string>();
  private readonly lanEnrollments = new Map<string, { id: string; socket: WebSocket; publicKey: string; workspaces: PeerWorkspace[] }>();
  private readonly lanGrants = new Map<string, { controllerId: string; hostId: string; workspaceId: string }>();
  private readonly controllers = new Map<string, { socket: WebSocket; installationId: string }>();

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
    const workspaces = validateEnrollment(payload);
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
      const affected: string[] = [];
      for (const table of Object.values(GRANT_TABLES)) {
        const outsideScope = `g.host_id = ? AND NOT COALESCE(
          JSON_CONTAINS(JSON_EXTRACT(CAST(? AS JSON), '$[*].id'), JSON_QUOTE(g.workspace_id)), 0)`;
        const args = [credentialId, workspaces];
        const removed = await manager.query<{ controller_id: string }[]>(
          `SELECT g.controller_id FROM ${table} g WHERE ${outsideScope} FOR UPDATE`, args,
        );
        if (removed.length) {
          await manager.query(`DELETE g FROM ${table} g WHERE ${outsideScope}`, args);
          affected.push(...removed.map(row => row.controller_id));
        }
      }
      return affected;
    });
    const grants = await this.grantsForCredential(credentialId);
    this.enrolledSockets.set(client, credentialId);
    this.send(client, authorization.deviceId, 'peer.authorizations', { relatedMessageId: messageId, grants });
    await this.notify(affected);
  }

  enrollLan(client: WebSocket, deviceId: string, payload: PeerEnrollPayload, messageId: string): void {
    validateEnrollment(payload);
    const previous = this.lanEnrollments.get(deviceId);
    if (previous && previous.publicKey !== payload.publicKey) throw new ConflictException('LAN device key has changed.');
    if (!previous && this.lanEnrollments.size >= MAX_LAN_DEVICES) throw new ConflictException('Too many LAN devices.');
    this.lanEnrollments.set(deviceId, {
      id: previous?.id ?? randomUUID(), socket: client, publicKey: payload.publicKey, workspaces: payload.workspaces,
    });
    const affected = new Set<string>();
    for (const [id, grant] of this.lanGrants) {
      if (grant.hostId !== deviceId && grant.controllerId !== deviceId) continue;
      if (grant.hostId === deviceId && !payload.workspaces.some(workspace => workspace.id === grant.workspaceId)) {
        this.lanGrants.delete(id);
      }
      affected.add(grant.hostId === deviceId ? grant.controllerId : grant.hostId);
    }
    this.refreshLanGrants(client, deviceId, messageId);
    for (const id of affected) this.notifyLan(id);
  }

  managementLan(): PeerManagementSnapshot {
    return {
      devices: [...this.lanEnrollments].flatMap(([deviceId, registration]) => {
        if (!this.devices.isRegisteredClient(registration.socket, deviceId)) return [];
        const device = this.devices.getDevice(deviceId);
        return device ? [{
          id: registration.id, deviceId, name: device.name, kind: 'mac' as const, workspaces: registration.workspaces,
        }] : [];
      }),
      grants: this.grantsForLan(),
    };
  }

  approveLan(controllerId: string, hostId: string, workspaceId: string): void {
    const { devices } = this.managementLan();
    const controller = devices.find(device => device.id === controllerId);
    const host = devices.find(device => device.id === hostId);
    if (!controller || !host || controller === host || !host.workspaces.some(workspace => workspace.id === workspaceId)) {
      throw new NotFoundException('LAN device or workspace is unavailable.');
    }
    const duplicate = [...this.lanGrants.values()].some(grant => grant.controllerId === controller.deviceId &&
      grant.hostId === host.deviceId && grant.workspaceId === workspaceId);
    if (!duplicate) {
      if (this.lanGrants.size >= MAX_LAN_GRANTS) throw new ConflictException('Too many LAN authorizations.');
      this.lanGrants.set(randomUUID(), { controllerId: controller.deviceId, hostId: host.deviceId, workspaceId });
    }
    this.notifyLan(controller.deviceId);
    this.notifyLan(host.deviceId);
  }

  revokeLan(id: string): void {
    const grant = this.lanGrants.get(id);
    if (!grant) throw new NotFoundException('LAN authorization not found.');
    this.lanGrants.delete(id);
    this.notifyLan(grant.controllerId);
    this.notifyLan(grant.hostId);
  }

  refreshLanGrants(client: WebSocket, deviceId: string, messageId: string): void {
    this.requireLanEnrollment(client, deviceId);
    this.send(client, deviceId, 'peer.authorizations', { relatedMessageId: messageId, grants: this.grantsForLan(deviceId) });
  }

  relayLanSignal(client: WebSocket, deviceId: string, payload: PeerSignalPayload): void {
    this.requireLanEnrollment(client, deviceId);
    const now = this.validateSignalTime('lan:' + deviceId, payload);
    const sendingOffer = payload.kind === 'offer';
    const grant = this.lanGrants.get(payload.grantId);
    if (!grant || (sendingOffer ? grant.controllerId : grant.hostId) !== deviceId) {
      throw new ForbiddenException('LAN peer authorization is no longer active.');
    }
    const targetId = sendingOffer ? grant.hostId : grant.controllerId;
    const target = this.lanEnrollments.get(targetId);
    this.forwardSignal(payload, now, this.lanEnrollments.get(deviceId)!.publicKey, targetId,
      target && this.devices.isRegisteredClient(target.socket, targetId) ? target.socket : undefined);
  }

  private requireLanEnrollment(client: WebSocket, deviceId: string): void {
    if (this.lanEnrollments.get(deviceId)?.socket !== client || !this.devices.isRegisteredClient(client, deviceId)) {
      throw new ConflictException('Register this LAN connection for peer access first.');
    }
  }

  private grantsForLan(deviceId?: string): PeerGrant[] {
    const grants: PeerGrant[] = [];
    for (const [id, grant] of this.lanGrants) {
      if (deviceId && grant.hostId !== deviceId && grant.controllerId !== deviceId) continue;
      const host = this.lanEnrollments.get(grant.hostId)!;
      const controller = this.lanEnrollments.get(grant.controllerId)!;
      const workspace = host.workspaces.find(item => item.id === grant.workspaceId);
      if (!workspace) continue;
      grants.push({
        id, workspaceId: workspace.id, workspaceName: workspace.name,
        host: { id: grant.hostId, publicKey: host.publicKey, name: this.devices.getDevice(grant.hostId)?.name ?? grant.hostId },
        controller: { id: grant.controllerId, publicKey: controller.publicKey, name: this.devices.getDevice(grant.controllerId)?.name ?? grant.controllerId },
      });
    }
    return grants;
  }

  private notifyLan(deviceId: string): void {
    const registration = this.lanEnrollments.get(deviceId);
    if (registration && this.devices.isRegisteredClient(registration.socket, deviceId)) {
      this.send(registration.socket, deviceId, 'peer.authorizations', { grants: this.grantsForLan(deviceId) });
    }
  }

  async enrollController(client: WebSocket, authorization: ControllerAuthorization,
    payload: PeerEnrollPayload, messageId: string): Promise<void> {
    if (!decodeBase64(payload.publicKey, 32) || payload.workspaces.length) {
      throw new BadRequestException('Controller enrollment accepts only a public key.');
    }
    const credentialId = authorization.credentialId;
    await this.db.transaction(async manager => {
      const credentials = await manager.query<{ id: string }[]>(
        'SELECT id FROM controller_credentials WHERE id = ? AND revoked_at IS NULL FOR UPDATE', [credentialId],
      );
      if (!credentials.length) throw new ForbiddenException('Controller authorization is revoked.');
      const [previous] = await manager.query<{ public_key: string }[]>(
        'SELECT public_key FROM peer_controller_devices WHERE credential_id = ?', [credentialId],
      );
      if (previous && previous.public_key !== payload.publicKey) {
        throw new ConflictException('Device key has changed. Authorize the Cardputer again.');
      }
      if (!previous) {
        await manager.query('INSERT INTO peer_controller_devices (credential_id, public_key) VALUES (?, ?)',
          [credentialId, payload.publicKey]);
      }
    });
    const grants = await this.grantsForCredential(credentialId, 'cardputer');
    const previous = this.controllers.get(credentialId);
    if (previous?.socket !== client) {
      if (previous) this.enrolledSockets.delete(previous.socket);
      this.controllers.set(credentialId, { socket: client, installationId: authorization.installationId });
      client.once('close', () => {
        if (this.controllers.get(credentialId)?.socket === client) this.controllers.delete(credentialId);
      });
    }
    this.enrolledSockets.set(client, credentialId);
    this.send(client, authorization.installationId, 'peer.authorizations', { relatedMessageId: messageId, grants }, 'cardputer');
  }

  async management(owner: string): Promise<PeerManagementSnapshot> {
    const [devices, grants] = await Promise.all([
      this.db.query<EnrollmentRow[]>(`SELECT credential_id, device_id, name, workspaces, kind, device_ids
        FROM peer_endpoints WHERE owner = CAST(? AS BINARY) ORDER BY name, credential_id`, [owner]),
      this.db.query<GrantRow[]>(`${GRANTS} AND g.controller_owner = CAST(? AS BINARY)
        AND g.host_owner = CAST(? AS BINARY) ORDER BY g.created_at DESC`, [owner, owner]),
    ]);
    return {
      devices: devices.map(row => ({
        id: row.credential_id, deviceId: row.device_id, name: row.name, kind: row.kind,
        workspaces: parseWorkspaces(row.workspaces),
        ...(row.device_ids === null ? {} : { allowedDeviceIds: typeof row.device_ids === 'string'
          ? JSON.parse(row.device_ids) as string[] : row.device_ids }),
      })),
      grants: grants.map(toGrant),
    };
  }

  async approve(owner: string, controllerId: string, hostId: string, workspaceId: string): Promise<void> {
    const [controller] = await this.db.query<{ kind: PeerKind }[]>(
      'SELECT kind FROM peer_endpoints WHERE credential_id = ? AND owner = CAST(? AS BINARY)', [controllerId, owner],
    );
    if (!controller) throw new NotFoundException('Device or workspace is not eligible for authorization.');
    const table = GRANT_TABLES[controller.kind];
    const result = await this.db.query<{ affectedRows: number }>(`INSERT INTO ${table} (id, controller_id, host_id, workspace_id)
      SELECT ?, c.credential_id, h.credential_id, ? FROM peer_endpoints c
        JOIN peer_endpoints h ON h.credential_id = ? AND CAST(h.kind AS BINARY) = _binary'mac'
      WHERE c.credential_id = ? AND CAST(c.kind AS BINARY) = CAST(? AS BINARY) AND c.device_id <> h.device_id
        AND c.owner = CAST(? AS BINARY) AND h.owner = CAST(? AS BINARY)
        AND (CAST(c.kind AS BINARY) = _binary'mac' OR JSON_CONTAINS(c.device_ids, JSON_QUOTE(h.device_id)))
        AND JSON_CONTAINS(JSON_EXTRACT(h.workspaces, '$[*].id'), JSON_QUOTE(?))
      ON DUPLICATE KEY UPDATE id = ${table}.id`,
    [randomUUID(), workspaceId, hostId, controllerId, controller.kind, owner, owner, workspaceId]);
    if (!result.affectedRows) {
      const active = await this.db.query<GrantRow[]>(
        `${GRANTS} AND g.controller_id = ? AND g.host_id = ? AND g.workspace_id = ?
          AND g.controller_owner = CAST(? AS BINARY) AND g.host_owner = CAST(? AS BINARY)`,
        [controllerId, hostId, workspaceId, owner, owner],
      );
      if (!active.length) throw new NotFoundException('Device or workspace is not eligible for authorization.');
    }
    await this.notify([controllerId, hostId]);
  }

  async revoke(owner: string, grantId: string): Promise<void> {
    const [grant] = await this.db.query<GrantRow[]>(
      `${GRANTS} AND g.id = ? AND g.controller_owner = CAST(? AS BINARY) AND g.host_owner = CAST(? AS BINARY)`,
      [grantId, owner, owner],
    );
    if (!grant) throw new NotFoundException('Peer authorization not found.');
    await this.db.query(`DELETE FROM ${GRANT_TABLES[grant.controller_kind]} WHERE id = ?`, [grantId]);
    await this.notify([grant.controller_id, grant.host_id]);
  }

  async controllerRevoked(credentialId: string): Promise<void> {
    try {
      const hosts = await this.db.query<{ host_id: string }[]>(
        'SELECT DISTINCT host_id FROM peer_controller_grants WHERE controller_id = ?', [credentialId],
      );
      await this.notify(hosts.map(host => host.host_id));
    } catch {
      this.logger.warn('Could not deliver controller peer revocation.');
    }
  }

  async refreshMacGrants(client: WebSocket, authorization: ClientConnectionAuthorization, messageId: string): Promise<void> {
    if (this.enrolledSockets.get(client) !== authorization.credentialId) {
      throw new ConflictException('Register this connection for peer access first.');
    }
    const grants = await this.grantsForCredential(authorization.credentialId);
    this.send(client, authorization.deviceId, 'peer.authorizations', { relatedMessageId: messageId, grants });
  }

  async relaySignal(client: WebSocket, authorization: PeerAuthorization, payload: PeerSignalPayload): Promise<void> {
    if (this.enrolledSockets.get(client) !== authorization.credentialId) {
      throw new ConflictException('Register this connection for peer access first.');
    }
    const now = this.validateSignalTime(authorization.credentialId, payload);
    const sendingOffer = payload.kind === 'offer';
    const kind = 'role' in authorization ? 'cardputer' : 'mac';
    const sender = sendingOffer
      ? 'g.controller_id = ? AND CAST(g.controller_kind AS BINARY) = CAST(? AS BINARY)'
      : "g.host_id = ? AND ? = 'mac'";
    const [grant] = await this.db.query<GrantRow[]>(`${GRANTS} AND g.id = ? AND ${sender}`,
      [payload.grantId, authorization.credentialId, kind]);
    if (!grant) throw new ForbiddenException('Peer authorization is no longer active.');
    const targetDevice = sendingOffer ? grant.host_device : grant.controller_device;
    const targetCredential = sendingOffer ? grant.host_id : grant.controller_id;
    const targetKind = sendingOffer ? 'mac' : grant.controller_kind;
    const socket = targetKind === 'mac' ? this.devices.getClient(targetDevice) : this.controllers.get(targetCredential)?.socket;
    this.forwardSignal(payload, now, sendingOffer ? grant.controller_key : grant.host_key, targetDevice,
      socket && this.enrolledSockets.get(socket) === targetCredential ? socket : undefined, targetKind);
  }

  private validateSignalTime(key: string, payload: PeerSignalPayload): number {
    if (!this.rateLimiter.consume(`peer-signal:${key}`, 40, 60_000)) {
      throw new ForbiddenException('Too many connection attempts.');
    }
    const now = Date.now();
    if (Math.abs(now - payload.issuedAt) > SIGNAL_LIFETIME_MS) {
      throw new BadRequestException('Connection signal expired.');
    }
    return now;
  }

  private forwardSignal(payload: PeerSignalPayload, now: number, key: string, targetDevice: string,
    socket: WebSocket | undefined, targetKind: PeerKind = 'mac'): void {
    const publicKey = decodeBase64(key, 32);
    const signature = decodeBase64(payload.signature, 64);
    const valid = publicKey && signature && verify(null, signalBytes(payload),
      createPublicKey({ type: 'spki', format: 'der', key: Buffer.concat([ED25519_SPKI_PREFIX, publicKey]) }), signature);
    if (!valid) throw new ForbiddenException('Connection signature is invalid.');
    const sendingOffer = payload.kind === 'offer';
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
    if (!socket || !this.send(socket, targetDevice, 'peer.signal', payload, targetKind)) {
      throw new ConflictException('Peer is offline.');
    }
    if (existing) existing.answered = true;
    else this.negotiations.set(payload.connectionId, { grantId: payload.grantId, expiresAt: now + SIGNAL_LIFETIME_MS, answered: false });
  }

  private async grantsForCredential(credentialId: string, kind: PeerKind = 'mac'): Promise<PeerGrant[]> {
    const rows = await this.db.query<GrantRow[]>(
      `${GRANTS} AND ((g.controller_id = ? AND CAST(g.controller_kind AS BINARY) = CAST(? AS BINARY))
        OR (g.host_id = ? AND ? = 'mac'))
        ORDER BY g.created_at DESC`, [credentialId, kind, credentialId, kind],
    );
    return rows.map(toGrant);
  }

  private async notify(credentialIds: string[]): Promise<void> {
    await Promise.all([...new Set(credentialIds)].map(async credentialId => {
      try {
        const controller = this.controllers.get(credentialId);
        if (controller) {
          const grants = await this.grantsForCredential(credentialId, 'cardputer');
          this.send(controller.socket, controller.installationId, 'peer.authorizations', { grants }, 'cardputer');
          return;
        }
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

  private send(socket: WebSocket, deviceId: string, type: 'peer.authorizations' | 'peer.signal', payload: object, kind: PeerKind = 'mac'): boolean {
    if (socket.readyState !== socket.OPEN || socket.bufferedAmount > 1_000_000) return false;
    const frame = { protocolVersion: '2', type, deviceId, payload, messageId: randomUUID(), sentAt: new Date().toISOString() };
    socket.send(JSON.stringify(kind === 'mac' ? { event: 'message', data: frame } : frame));
    return true;
  }

  private get db(): DataSource {
    if (!this.dataSource) throw new ServiceUnavailableException('Peer authorization requires a database.');
    return this.dataSource;
  }
}

function validateEnrollment(payload: PeerEnrollPayload): string {
  const workspaces = JSON.stringify(payload.workspaces);
  if (Buffer.byteLength(workspaces, 'utf8') > MAX_WORKSPACE_CATALOG_BYTES) {
    throw new BadRequestException('Peer workspace catalog exceeds 64 KiB.');
  }
  if (!decodeBase64(payload.publicKey, 32) ||
    new Set(payload.workspaces.map(workspace => workspace.id)).size !== payload.workspaces.length) {
    throw new BadRequestException('Invalid peer key or duplicate workspaces.');
  }
  return workspaces;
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
