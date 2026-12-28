import { BadRequestException, ConflictException, ForbiddenException, Injectable, Optional, ServiceUnavailableException } from '@nestjs/common';
import { InjectDataSource } from '@nestjs/typeorm';
import type { PeerEnrollPayload, PeerGrant, PeerSignalPayload, PeerWorkspace } from '@termrelay/contracts';
import { createHash, createPublicKey, randomUUID, verify } from 'node:crypto';
import { DataSource } from 'typeorm';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';
import type { ControllerAuthorization } from './controller-auth.service';
import { ClientAuthRateLimiter } from './client-auth-rate-limiter';
import type { ClientConnectionAuthorization } from './client-connection-authorizations';

type PeerKind = 'mac' | 'cardputer' | 'android';
type PeerIdentity = ClientConnectionAuthorization | ControllerAuthorization;
interface Endpoint {
  socket: WebSocket;
  id: string;
  name: string;
  publicKey: string;
  workspaces: PeerWorkspace[];
  kind: PeerKind;
  owner: string | null;
  deviceIds?: readonly string[];
}
interface PeerRoute {
  id: string;
  workspace: PeerWorkspace;
  controller: Endpoint;
  host: Endpoint;
}

const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
const SIGNAL_LIFETIME_MS = 60_000;
const MAX_NEGOTIATIONS = 1_024;
const MAX_ENDPOINTS = 128;
const MAX_WORKSPACE_CATALOG_BYTES = 64 * 1024;

@Injectable()
export class PeerAccessService {
  private readonly endpoints = new Map<WebSocket, Endpoint>();
  private readonly negotiations = new Map<string, { routeId: string; expiresAt: number; answered: boolean }>();

  constructor(
    private readonly devices: DeviceConnectionRegistry,
    private readonly rateLimiter: ClientAuthRateLimiter,
    @Optional() @InjectDataSource() private readonly dataSource?: DataSource,
  ) {}

  async enroll(socket: WebSocket, identity: ClientConnectionAuthorization, name: string,
    payload: PeerEnrollPayload, messageId: string): Promise<void> {
    validateEnrollment(payload);
    const record = await this.publicEndpoint(identity.credentialId, 'mac');
    if (identity.platform === 'android' && (payload.hostingEnabled || payload.workspaces.length)) {
      throw new BadRequestException('A controller cannot publish workspaces.');
    }
    this.register({ socket, id: identity.deviceId, name, kind: identity.platform ?? 'mac', owner: record.owner,
      publicKey: payload.publicKey, workspaces: payload.hostingEnabled ? payload.workspaces : [] }, messageId);
  }

  enrollLan(socket: WebSocket, deviceId: string, payload: PeerEnrollPayload, messageId: string): void {
    validateEnrollment(payload);
    const name = this.devices.getDevice(deviceId)?.name ?? deviceId;
    this.register({ socket, id: deviceId, name, kind: 'mac', owner: null,
      publicKey: payload.publicKey, workspaces: payload.hostingEnabled ? payload.workspaces : [] }, messageId);
  }

  async enrollController(socket: WebSocket, identity: ControllerAuthorization,
    payload: PeerEnrollPayload, messageId: string): Promise<void> {
    validateEnrollment(payload);
    if (payload.hostingEnabled || payload.workspaces.length) throw new BadRequestException('A controller cannot publish workspaces.');
    const record = await this.publicEndpoint(identity.credentialId, 'cardputer');
    this.register({ socket, id: identity.installationId, name: record.name ?? 'CardputerZero', kind: 'cardputer',
      owner: record.owner, deviceIds: identity.deviceIds, publicKey: payload.publicKey, workspaces: [] }, messageId);
  }

  refreshLanGrants(socket: WebSocket, deviceId: string, messageId: string): void {
    this.sendSnapshot(this.requireEndpoint(socket, deviceId), messageId);
  }

  async refreshMacGrants(socket: WebSocket, identity: ClientConnectionAuthorization, messageId: string): Promise<void> {
    this.sendSnapshot(this.requireEndpoint(socket, identity.deviceId), messageId);
  }

  relayLanSignal(socket: WebSocket, deviceId: string, payload: PeerSignalPayload): void {
    this.relay(this.requireEndpoint(socket, deviceId), payload);
  }

  async relaySignal(socket: WebSocket, identity: PeerIdentity, payload: PeerSignalPayload): Promise<void> {
    this.relay(this.requireEndpoint(socket, 'role' in identity ? identity.installationId : identity.deviceId), payload);
  }

  private async publicEndpoint(credentialId: string, kind: PeerKind): Promise<{ owner: string; name?: string }> {
    if (!this.dataSource) throw new ServiceUnavailableException('Public peer discovery requires a database.');
    const query = kind === 'mac'
      ? 'SELECT approved_by AS owner FROM device_credentials WHERE id = ? AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at > CURRENT_TIMESTAMP(3))'
      : 'SELECT approved_by AS owner, device_name AS name FROM controller_credentials WHERE id = ? AND revoked_at IS NULL';
    const [record] = await this.dataSource.query<{ owner: string; name?: string }[]>(query, [credentialId]);
    const owner = record?.owner.trim().toLowerCase();
    if (!owner) throw new ForbiddenException('Peer connection has no active identity.');
    return { owner, ...(record?.name ? { name: record.name } : {}) };
  }

  private register(endpoint: Endpoint, messageId: string): void {
    if (!this.isLive(endpoint)) return;
    const previous = this.endpoints.get(endpoint.socket);
    if (previous && previous.publicKey !== endpoint.publicKey) throw new ConflictException('Peer key changed during connection.');
    if (!previous && this.endpoints.size >= MAX_ENDPOINTS) throw new ConflictException('Too many connected peers.');
    if (!previous) {
      endpoint.socket.once('close', () => {
        this.endpoints.delete(endpoint.socket);
        this.notify(endpoint);
      });
    }
    this.endpoints.set(endpoint.socket, endpoint);
    this.sendSnapshot(endpoint, messageId);
    this.notify(endpoint);
  }

  private isLive(endpoint: Endpoint): boolean {
    return endpoint.socket.readyState === endpoint.socket.OPEN
      && (endpoint.kind !== 'mac' || this.devices.isRegisteredClient(endpoint.socket, endpoint.id));
  }

  private requireEndpoint(socket: WebSocket, id: string): Endpoint {
    const endpoint = this.endpoints.get(socket);
    if (!endpoint || endpoint.id !== id || !this.isLive(endpoint)) throw new ConflictException('Connect to peer discovery first.');
    return endpoint;
  }

  private *routes(endpoint: Endpoint): Iterable<PeerRoute> {
    for (const other of this.endpoints.values()) {
      if (other.id === endpoint.id || !this.isLive(other)) continue;
      yield* routesFrom(endpoint, other);
      if (endpoint.kind === 'mac') yield* routesFrom(other, endpoint);
    }
  }

  private sendSnapshot(endpoint: Endpoint, relatedMessageId?: string): void {
    const grants: PeerGrant[] = Array.from(this.routes(endpoint), route => ({
      id: route.id, workspaceId: route.workspace.id, workspaceName: route.workspace.name,
      controller: peerDescriptor(route.controller), host: peerDescriptor(route.host),
      allowInternet: true, // Older Mac hosts use this field to enable STUN.
    }));
    // Keep the legacy wire frame for installed Mac and Cardputer clients.
    this.send(endpoint, 'peer.authorizations', { ...(relatedMessageId ? { relatedMessageId } : {}), grants });
  }

  private notify(changed: Endpoint): void {
    for (const endpoint of this.endpoints.values()) {
      if (endpoint.socket !== changed.socket && this.isLive(endpoint)
        && (canDiscover(endpoint, changed) || canDiscover(changed, endpoint))) this.sendSnapshot(endpoint);
    }
  }

  private relay(endpoint: Endpoint, payload: PeerSignalPayload): void {
    const offer = payload.kind === 'offer';
    let target: Endpoint | undefined;
    for (const route of this.routes(endpoint)) {
      if (route.id !== payload.grantId || (offer ? route.controller : route.host) !== endpoint) continue;
      target = offer ? route.host : route.controller;
      break;
    }
    if (!target) throw new ForbiddenException('Peer route is unavailable.');

    const now = Date.now();
    if (!this.rateLimiter.consume('peer-signal:' + endpoint.id, 40, SIGNAL_LIFETIME_MS)) {
      throw new ForbiddenException('Too many connection attempts.');
    }
    if (Math.abs(now - payload.issuedAt) > SIGNAL_LIFETIME_MS) throw new ForbiddenException('Connection signal expired.');
    const key = decodeBase64(endpoint.publicKey, 32);
    const signature = decodeBase64(payload.signature, 64);
    if (!key || !signature || !verify(null, signalBytes(payload),
      createPublicKey({ key: Buffer.concat([ED25519_SPKI_PREFIX, key]), type: 'spki', format: 'der' }), signature)) {
      throw new ForbiddenException('Connection signature is invalid.');
    }
    for (const [id, negotiation] of this.negotiations) {
      if (negotiation.expiresAt <= now) this.negotiations.delete(id);
    }
    const existing = this.negotiations.get(payload.connectionId);
    if (offer ? !!existing : !existing || existing.routeId !== payload.grantId || existing.answered) {
      throw new ConflictException('Connection signal does not match a pending negotiation.');
    }
    if (offer && this.negotiations.size >= MAX_NEGOTIATIONS) throw new ConflictException('Too many pending peer connections.');
    if (!this.send(target, 'peer.signal', payload)) throw new ConflictException('Peer is offline.');
    this.negotiations.set(payload.connectionId, { routeId: payload.grantId, expiresAt: existing?.expiresAt ?? now + SIGNAL_LIFETIME_MS,
      answered: !offer });
  }

  private send(endpoint: Endpoint, type: 'peer.authorizations' | 'peer.signal', payload: object): boolean {
    const { socket } = endpoint;
    if (socket.readyState !== socket.OPEN || socket.bufferedAmount > 1_000_000) return false;
    const frame = { protocolVersion: '2', type, deviceId: endpoint.id, payload, messageId: randomUUID(), sentAt: new Date().toISOString() };
    socket.send(JSON.stringify(endpoint.kind === 'cardputer' ? frame : { event: 'message', data: frame }));
    return true;
  }
}

function* routesFrom(controller: Endpoint, host: Endpoint): Iterable<PeerRoute> {
  if (!canDiscover(controller, host)) return;
  for (const workspace of host.workspaces) {
    const digest = createHash('sha256').update(JSON.stringify([controller.id, controller.publicKey, host.id, host.publicKey, workspace.id])).digest('hex');
    const id = `${digest.slice(0, 8)}-${digest.slice(8, 12)}-4${digest.slice(13, 16)}-8${digest.slice(17, 20)}-${digest.slice(20, 32)}`;
    yield { id, workspace, controller, host };
  }
}

function canDiscover(controller: Endpoint, host: Endpoint): boolean {
  if (host.kind !== 'mac' || controller.id === host.id) return false;
  // A Cardputer can already reach its paired Macs through this server, even
  // when those Macs use its local listener. P2P is another transport for them.
  if (controller.kind === 'cardputer') {
    return (host.owner === null || host.owner === controller.owner) && controller.deviceIds?.includes(host.id) === true;
  }
  if (controller.kind === 'android') return host.owner === null || host.owner === controller.owner;
  return true;
}

function peerDescriptor({ id, name, publicKey }: Endpoint) {
  return { id, name, publicKey };
}

function validateEnrollment(payload: PeerEnrollPayload): void {
  if (Buffer.byteLength(JSON.stringify(payload.workspaces), 'utf8') > MAX_WORKSPACE_CATALOG_BYTES) {
    throw new BadRequestException('Peer workspace catalog exceeds 64 KiB.');
  }
  if (!decodeBase64(payload.publicKey, 32)
    || new Set(payload.workspaces.map(workspace => workspace.id)).size !== payload.workspaces.length) {
    throw new BadRequestException('Invalid peer key or duplicate workspaces.');
  }
}

function decodeBase64(value: string, size: number): Buffer | undefined {
  const bytes = Buffer.from(value, 'base64');
  return bytes.length === size && bytes.toString('base64') === value ? bytes : undefined;
}

export function signalBytes(payload: Omit<PeerSignalPayload, 'signature'>): Buffer {
  return Buffer.from(['termrelay-peer-signal-v1', payload.grantId, payload.connectionId,
    payload.kind, payload.issuedAt, payload.sdp].join('\n'), 'utf8');
}
