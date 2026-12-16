import type { MigrationInterface, QueryRunner } from 'typeorm';

export class PeerAuthorization1794182400000 implements MigrationInterface {
  async up(runner: QueryRunner): Promise<void> {
    await runner.query(`CREATE TABLE peer_devices (
      credential_id CHAR(36) NOT NULL,
      name VARCHAR(128) NOT NULL,
      public_key CHAR(44) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
      workspaces JSON NOT NULL,
      PRIMARY KEY (credential_id),
      FOREIGN KEY (credential_id) REFERENCES device_credentials(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci`);
    await runner.query(`CREATE TABLE peer_grants (
      id CHAR(36) NOT NULL,
      controller_id CHAR(36) NOT NULL,
      host_id CHAR(36) NOT NULL,
      workspace_id VARCHAR(128) NOT NULL,
      created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
      PRIMARY KEY (id),
      UNIQUE KEY uq_peer_grant (controller_id, host_id, workspace_id),
      KEY idx_peer_grant_host (host_id),
      FOREIGN KEY (controller_id) REFERENCES peer_devices(credential_id) ON DELETE CASCADE,
      FOREIGN KEY (host_id) REFERENCES peer_devices(credential_id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci`);
  }

  async down(runner: QueryRunner): Promise<void> {
    await runner.query('DROP TABLE peer_grants');
    await runner.query('DROP TABLE peer_devices');
  }
}
