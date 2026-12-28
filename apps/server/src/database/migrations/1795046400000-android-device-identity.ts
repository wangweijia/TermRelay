import type { MigrationInterface, QueryRunner } from 'typeorm';

export class AndroidDeviceIdentity1795046400000 implements MigrationInterface {
  async up(runner: QueryRunner): Promise<void> {
    await runner.query('ALTER TABLE client_pairings ADD COLUMN platform VARCHAR(16) NULL');
    await runner.query('ALTER TABLE device_credentials ADD COLUMN platform VARCHAR(16) NULL, ADD COLUMN device_name VARCHAR(128) NULL');
  }

  async down(runner: QueryRunner): Promise<void> {
    await runner.query("DELETE FROM client_pairings WHERE platform = 'android'");
    await runner.query("DELETE FROM device_credentials WHERE platform = 'android'");
    await runner.query('ALTER TABLE device_credentials DROP COLUMN device_name, DROP COLUMN platform');
    await runner.query('ALTER TABLE client_pairings DROP COLUMN platform');
  }
}
