import { BadRequestException, Body, Controller, Get, Header, HttpCode, Param, Post } from '@nestjs/common';
import { SessionStartService } from './session-start.service';

@Controller('api/session-starts')
export class SessionStartController {
  constructor(private readonly starts: SessionStartService) {}

  @Get('targets')
  targets() { return this.starts.targets(); }

  @Post('targets/:deviceId/:workspaceId/directories')
  @HttpCode(200)
  @Header('Cache-Control', 'no-store')
  directories(@Param('deviceId') deviceId: string, @Param('workspaceId') workspaceId: string,
    @Body() body: unknown) {
    if (!body || typeof body !== 'object' || Array.isArray(body) || Object.keys(body).some(key => key !== 'subdirectory')) {
      throw new BadRequestException('无效的目录查询。');
    }
    return this.starts.directories(deviceId, workspaceId, (body as { subdirectory?: unknown }).subdirectory);
  }

  @Post()
  create(@Body() body: unknown) { return this.starts.create(body); }

  @Get(':id')
  get(@Param('id') id: string) { return this.starts.get(id); }
}
