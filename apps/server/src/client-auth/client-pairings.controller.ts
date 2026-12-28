import { BadRequestException, Body, Controller, Header, HttpException, Post, Req } from '@nestjs/common';
import type { FastifyRequest } from 'fastify';
import { ClientAuthRateLimiter, clientAddress } from './client-auth-rate-limiter';
import { ClientAuthService } from './client-auth.service';
import { ControllerAuthService } from './controller-auth.service';

@Controller('api/client-pairings')
export class ClientPairingsController {
  constructor(
    private readonly auth: ClientAuthService,
    private readonly rateLimiter: ClientAuthRateLimiter,
    private readonly controllers: ControllerAuthService,
  ) {}

  @Post()
  @Header('Cache-Control', 'no-store')
  create(@Body() input: unknown, @Req() request: FastifyRequest) {
    const body = object(input);
    if (body.role !== undefined && body.role !== 'device' && body.role !== 'controller') throw new BadRequestException('invalid role');
    if (body.platform !== undefined) {
      if (body.platform !== 'android' || body.role !== 'controller') throw new BadRequestException('invalid platform or role');
      const pairing = parseCreatePairing(body);
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(pairing.deviceId)) {
        throw new BadRequestException('invalid Android device identity');
      }
      this.controllerLimit(request, 'create', 10);
      return this.auth.createPairing({ ...pairing, platform: 'android' });
    }
    if (body.role === 'controller') {
      this.controllerLimit(request, 'create', 10);
      return this.controllers.create({
        installationId: text(body.installationId, 'installationId', 128),
        deviceName: text(body.deviceName, 'deviceName', 128), appVersion: text(body.appVersion, 'appVersion', 64),
      });
    }
    this.limit(request, 'create', 10);
    return this.auth.createPairing(parseCreatePairing(input));
  }

  @Post('token')
  @Header('Cache-Control', 'no-store')
  async exchange(
    @Body() input: unknown,
    @Req() request: FastifyRequest,
  ) {
    const record = object(input);
    if (record.role !== undefined && record.role !== 'device' && record.role !== 'controller') throw new BadRequestException('invalid role');
    if (record.action !== undefined && record.action !== 'cancel') throw new BadRequestException('invalid action');
    const body = parseExchangePairing(input);
    if (record.role === 'controller') this.controllerLimit(request, 'exchange', 120);
    else this.limit(request, 'exchange', 120);
    const controllerPairing = await this.controllers.ownsPairing(body.pairingId);
    if (controllerPairing && record.role === 'device') throw new BadRequestException('pairing role mismatch');
    if (controllerPairing || record.role === 'controller') {
      return this.controllers.exchange(body.pairingId, body.deviceCode, record.action === 'cancel');
    }
    if (record.action !== undefined) throw new BadRequestException('invalid action');
    return this.auth.exchangePairing(body.pairingId, body.deviceCode);
  }

  private controllerLimit(request: FastifyRequest, action: string, maximum: number) {
    const address = clientAddress(request.headers, request.ip);
    if (!this.rateLimiter.consume(`controller:${action}:${address}`, maximum, 60_000)) throw new HttpException('too many controller authentication requests', 429);
  }

  private limit(request: FastifyRequest, action: string, maximum: number): void {
    const address = clientAddress(request.headers, request.ip);
    if (!this.rateLimiter.consume(`${action}:${address}`, maximum, 60_000)) {
      throw new HttpException('too many client authentication requests', 429);
    }
  }
}

function parseCreatePairing(input: unknown): {
  deviceId: string;
  deviceName: string;
  appVersion: string;
} {
  const body = object(input);
  return {
    deviceId: text(body.deviceId, 'deviceId', 128),
    deviceName: text(body.deviceName, 'deviceName', 128),
    appVersion: text(body.appVersion, 'appVersion', 64),
  };
}

function parseExchangePairing(input: unknown): { pairingId: string; deviceCode: string } {
  const body = object(input);
  return {
    pairingId: text(body.pairingId, 'pairingId', 36),
    deviceCode: text(body.deviceCode, 'deviceCode', 128),
  };
}

function object(input: unknown): Record<string, unknown> {
  if (!input || typeof input !== 'object' || Array.isArray(input)) {
    throw new BadRequestException('request body must be an object');
  }
  return input as Record<string, unknown>;
}

function text(value: unknown, name: string, maxLength: number): string {
  if (typeof value !== 'string' || value.length === 0 || value.length > maxLength) {
    throw new BadRequestException(
      `${name} must be a non-empty string up to ${maxLength} characters`,
    );
  }
  return value;
}