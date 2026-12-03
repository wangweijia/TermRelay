import { Body, Controller, ForbiddenException, Get, Header, Headers, HttpCode, Param, Post } from '@nestjs/common';
import { WorkspaceGitService } from './workspace-git.service';

@Controller('api/workspace-git')
export class WorkspaceGitController {
  constructor(private readonly git: WorkspaceGitService) {}

  @Get()
  @Header('Cache-Control', 'no-store')
  list() { return this.git.list(); }

  @Post(':deviceId/:workspaceId')
  @HttpCode(200)
  @Header('Cache-Control', 'no-store')
  run(
    @Param('deviceId') deviceId: string, @Param('workspaceId') workspaceId: string,
    @Headers('x-termrelay-git') intent: string | undefined,
    @Headers('sec-fetch-site') fetchSite: string | undefined, @Body() body: unknown,
  ) {
    if (intent !== '1' || fetchSite === 'cross-site') {
      throw new ForbiddenException('Git requests must originate from TermRelay');
    }
    return this.git.run(deviceId, workspaceId, body);
  }
}
