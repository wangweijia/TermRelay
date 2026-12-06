import {
  BadRequestException, ConflictException, GatewayTimeoutException, HttpException, HttpStatus, Injectable, type OnModuleDestroy,
  ServiceUnavailableException,
} from '@nestjs/common';
import type { Envelope, ToolUsageProvider, ToolUsageRequestPayload, ToolUsageResultPayload } from '@termrelay/contracts';
import { randomUUID } from 'node:crypto';
import type WebSocket from 'ws';
import { DeviceConnectionRegistry } from '../realtime/device-connection.registry';

interface PendingUsage {
  client: WebSocket;
  deviceId: string;
  provider: ToolUsageProvider;
  timer: NodeJS.Timeout;
  resolve: (response: ToolUsageResponse) => void;
  reject: (error: Error) => void;
}

type ToolUsageResponse = Omit<Extract<ToolUsageResultPayload, { outcome: 'ok' }>, 'requestId'>
  | Omit<Exclude<ToolUsageResultPayload, { outcome: 'ok' }>, 'requestId'>;

@Injectable()
export class ToolUsageService implements OnModuleDestroy {
  private readonly pending = new Map<string, PendingUsage>();
  private readonly lastRequest = new WeakMap<WebSocket, number>();

  constructor(private readonly registry: DeviceConnectionRegistry) {}

  list() {
    return this.registry.listDevices()
      .filter(device => device.platform === 'macOS' && this.registry.getClient(device.deviceId))
      .map(({ deviceId, name }) => ({ deviceId, name }));
  }

  async read(deviceId: string, provider: ToolUsageProvider): Promise<ToolUsageResponse> {
    const client = this.registry.getClient(deviceId);
    if (!client) throw new ServiceUnavailableException('Mac 不在线。');
    if (this.registry.getDevice(deviceId)?.platform !== 'macOS') {
      throw new BadRequestException('仅支持查询 Mac 的工具用量。');
    }
    if (this.pending.size >= 32 || [...this.pending.values()].some(request => request.client === client)) {
      throw new ConflictException('用量查询正在进行，请稍后重试。');
    }
    const now = Date.now();
    const last = this.lastRequest.get(client);
    if (last !== undefined && now - last < 3_000) throw new HttpException('刷新过于频繁，请稍后重试。', HttpStatus.TOO_MANY_REQUESTS);
    this.lastRequest.set(client, now);
    const requestId = randomUUID();
    const envelope: Envelope<ToolUsageRequestPayload> = {
      type: 'tool.usage.request', protocolVersion: '2', messageId: randomUUID(), deviceId,
      sentAt: new Date(now).toISOString(), payload: { requestId, provider },
    };
    return new Promise((resolve, reject) => {
      const failDelivery = () => this.fail(requestId, new ServiceUnavailableException('无法联系 Mac。'));
      const timer = setTimeout(() => this.fail(requestId, new GatewayTimeoutException('Mac 未及时返回用量，请确认 Mac App 已更新。')), 40_000);
      timer.unref();
      this.pending.set(requestId, { client, deviceId, provider, timer, resolve, reject });
      try {
        client.send(JSON.stringify({ event: 'message', data: envelope }), error => { if (error) failDelivery(); });
      } catch { failDelivery(); }
    });
  }

  accept(client: WebSocket, envelope: Envelope<ToolUsageResultPayload>): boolean {
    const { requestId, ...result } = envelope.payload;
    const request = this.pending.get(requestId);
    if (!request || request.client !== client || request.deviceId !== envelope.deviceId || request.provider !== result.provider
      || !this.registry.isRegisteredClient(client, envelope.deviceId)) return false;
    this.pending.delete(requestId);
    clearTimeout(request.timer);
    request.resolve(result);
    return true;
  }

  disconnect(client: WebSocket): void {
    for (const [id, request] of this.pending) {
      if (request.client === client) this.fail(id, new ServiceUnavailableException('Mac 已断开连接。'));
    }
  }

  onModuleDestroy(): void {
    for (const id of this.pending.keys()) this.fail(id, new ServiceUnavailableException('Server 正在关闭。'));
  }

  private fail(id: string, error: Error): void {
    const request = this.pending.get(id);
    if (!request) return;
    this.pending.delete(id);
    clearTimeout(request.timer);
    request.reject(error);
  }
}
