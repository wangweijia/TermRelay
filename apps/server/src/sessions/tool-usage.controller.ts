import { BadRequestException, Controller, ForbiddenException, Get, Header, Headers, HttpCode, Param, Post } from '@nestjs/common';
import { ToolUsageService } from './tool-usage.service';

@Controller('api/tool-usage')
export class ToolUsageController {
  constructor(private readonly usage: ToolUsageService) {}

  @Get()
  @Header('Cache-Control', 'no-store')
  list() { return this.usage.list(); }

  @Post(':deviceId/:provider')
  @HttpCode(200)
  @Header('Cache-Control', 'no-store')
  read(
    @Param('deviceId') deviceId: string, @Param('provider') provider: string,
    @Headers('x-termrelay-usage') intent: string | undefined, @Headers('sec-fetch-site') site: string | undefined,
  ) {
    if (intent !== '1' || site === 'cross-site') throw new ForbiddenException('Usage requests must originate from TermRelay.');
    if (provider !== 'codex' && provider !== 'copilot') throw new BadRequestException('Unsupported usage provider.');
    return this.usage.read(deviceId, provider);
  }
}
