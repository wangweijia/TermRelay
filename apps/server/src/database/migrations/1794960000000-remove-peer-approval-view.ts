import type { MigrationInterface, QueryRunner } from 'typeorm';
import { peerActiveGrantsViewSql } from './1794268800000-cardputer-peer-authorization';

export class RemovePeerApprovalView1794960000000 implements MigrationInterface {
  async up(runner: QueryRunner): Promise<void> {
    await runner.query('DROP VIEW IF EXISTS peer_active_grants');
  }

  async down(runner: QueryRunner): Promise<void> {
    await runner.query(peerActiveGrantsViewSql('CREATE OR REPLACE', true));
  }
}
