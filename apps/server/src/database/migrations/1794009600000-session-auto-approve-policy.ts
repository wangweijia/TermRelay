import type { MigrationInterface, QueryRunner } from 'typeorm';

export class SessionAutoApprovePolicy1794009600000 implements MigrationInterface {
  name = 'SessionAutoApprovePolicy1794009600000';

  async up(runner: QueryRunner): Promise<void> {
    await runner.query('ALTER TABLE sessions ADD COLUMN auto_approve_policy TINYINT UNSIGNED NULL');
    await runner.query('UPDATE sessions SET auto_approve_policy = 8 WHERE auto_approve_enabled = 1');
  }

  async down(runner: QueryRunner): Promise<void> {
    await runner.query('UPDATE sessions SET auto_approve_enabled = (auto_approve_policy = 8) WHERE auto_approve_policy IS NOT NULL');
    await runner.query('ALTER TABLE sessions DROP COLUMN auto_approve_policy');
  }
}
