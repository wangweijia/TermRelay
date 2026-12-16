import { BadRequestException, Body, Controller, Delete, ForbiddenException, Get, Header, Headers, Param, Post, Req } from '@nestjs/common';
import type { FastifyRequest } from 'fastify';
import { requireControllerManagementOrigin } from './controller-management.controller';
import { isDirectLanRequest } from './lan-peer-boundary';
import { PeerAccessService } from './peer-access.service';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;

@Controller('api/peer-authorizations')
export class PeerAccessController {
  constructor(private readonly access: PeerAccessService) {}

  @Get()
  @Header('Cache-Control', 'no-store')
  list(@Req() request: FastifyRequest, @Headers('cf-access-authenticated-user-email') email?: string) {
    return isDirectLanRequest(request.raw) ? this.access.managementLan() : this.access.management(accessOwner(email));
  }

  @Post()
  @Header('Cache-Control', 'no-store')
  async approve(@Req() request: FastifyRequest, @Body() input: unknown,
    @Headers('cf-access-authenticated-user-email') email?: string) {
    requireControllerManagementOrigin(request);
    const lan = isDirectLanRequest(request.raw);
    const owner = lan ? undefined : accessOwner(email);
    if (!input || typeof input !== 'object' || Array.isArray(input)) throw new BadRequestException('invalid authorization');
    const { controllerId, hostId, workspaceId } = input as Record<string, unknown>;
    if (!isCredentialId(controllerId) || !isCredentialId(hostId) || controllerId === hostId ||
      typeof workspaceId !== 'string' || !workspaceId.startsWith('workspace-') || !UUID.test(workspaceId.slice(10))) {
      throw new BadRequestException('invalid device or workspace');
    }
    if (owner === undefined) this.access.approveLan(controllerId, hostId, workspaceId);
    else await this.access.approve(owner, controllerId, hostId, workspaceId);
    return { updated: true };
  }

  @Delete(':id')
  @Header('Cache-Control', 'no-store')
  async revoke(@Param('id') id: string, @Req() request: FastifyRequest,
    @Headers('cf-access-authenticated-user-email') email?: string) {
    requireControllerManagementOrigin(request);
    if (!isCredentialId(id)) throw new BadRequestException('invalid authorization ID');
    if (isDirectLanRequest(request.raw)) this.access.revokeLan(id);
    else await this.access.revoke(accessOwner(email), id);
    return { revoked: true };
  }
}

function isCredentialId(value: unknown): value is string {
  return typeof value === 'string' && UUID.test(value);
}

function accessOwner(email?: string): string {
  const owner = email?.trim().toLowerCase();
  if (!owner || owner.length > 320 || !/^[^\s@]+@[^\s@]+$/u.test(owner)) throw new ForbiddenException('Access identity required.');
  return owner;
}
