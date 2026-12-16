import type { MigrationInterface, QueryRunner } from 'typeorm';
import { peerActiveGrantsViewSql } from './1794268800000-cardputer-peer-authorization';

export class PeerGrantKindCollation1794873600000 implements MigrationInterface {
  async up(runner: QueryRunner): Promise<void> {
    await runner.query(peerActiveGrantsViewSql('CREATE OR REPLACE', true));
  }

  async down(runner: QueryRunner): Promise<void> {
    await runner.query(peerActiveGrantsViewSql('CREATE OR REPLACE'));
  }
}
