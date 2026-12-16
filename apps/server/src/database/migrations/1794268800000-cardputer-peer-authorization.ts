import type { MigrationInterface, QueryRunner } from 'typeorm';

export class CardputerPeerAuthorization1794268800000 implements MigrationInterface {
  async up(runner: QueryRunner): Promise<void> {
    await runner.query(`CREATE TABLE peer_controller_devices (
      credential_id CHAR(36) NOT NULL PRIMARY KEY,
      public_key CHAR(44) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
      FOREIGN KEY (credential_id) REFERENCES controller_credentials(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci`);
    await runner.query(`CREATE TABLE peer_controller_grants (
      id CHAR(36) NOT NULL PRIMARY KEY,
      controller_id CHAR(36) NOT NULL,
      host_id CHAR(36) NOT NULL,
      workspace_id VARCHAR(128) NOT NULL,
      created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
      UNIQUE KEY uq_peer_controller_grant (controller_id, host_id, workspace_id),
      KEY idx_peer_controller_grant_host (host_id),
      FOREIGN KEY (controller_id) REFERENCES peer_controller_devices(credential_id) ON DELETE CASCADE,
      FOREIGN KEY (host_id) REFERENCES peer_devices(credential_id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci`);
    await runner.query(`CREATE SQL SECURITY INVOKER VIEW peer_endpoints AS
      SELECT c.id AS credential_id, c.device_id, m.name, m.public_key, m.workspaces, NULL AS device_ids,
        CAST(LOWER(TRIM(c.approved_by)) AS BINARY) AS owner, 'mac' AS kind
      FROM peer_devices m JOIN device_credentials c ON c.id = m.credential_id
      WHERE c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at > CURRENT_TIMESTAMP(3))
      UNION ALL
      SELECT c.id, c.installation_id, c.device_name, p.public_key, JSON_ARRAY(), c.device_ids,
        CAST(LOWER(TRIM(c.approved_by)) AS BINARY), 'cardputer'
      FROM peer_controller_devices p JOIN controller_credentials c ON c.id = p.credential_id
      WHERE c.revoked_at IS NULL`);
    await runner.query(peerActiveGrantsViewSql());
  }

  async down(runner: QueryRunner): Promise<void> {
    await runner.query('DROP VIEW peer_active_grants');
    await runner.query('DROP VIEW peer_endpoints');
    await runner.query('DROP TABLE peer_controller_grants');
    await runner.query('DROP TABLE peer_controller_devices');
  }
}

export function peerActiveGrantsViewSql(
  command: 'CREATE' | 'CREATE OR REPLACE' = 'CREATE',
  binaryKinds = false,
): string {
  // Device kinds are protocol tokens. A merged view can inline literals using
  // the connection collation from each view's creation session.
  const kind = (value: string) => binaryKinds ? `CAST(${value} AS BINARY)` : value;
  return `${command} SQL SECURITY INVOKER VIEW peer_active_grants AS
      SELECT g.*, c.device_id AS controller_device, c.name AS controller_name, c.public_key AS controller_key,
        c.owner AS controller_owner, h.device_id AS host_device, h.name AS host_name, h.public_key AS host_key,
        h.owner AS host_owner, h.workspaces AS host_workspaces
      FROM (
        SELECT id, controller_id, host_id, workspace_id, created_at, 'mac' AS controller_kind FROM peer_grants
        UNION ALL
        SELECT id, controller_id, host_id, workspace_id, created_at, 'cardputer' FROM peer_controller_grants
      ) g
      JOIN peer_endpoints c ON c.credential_id = g.controller_id AND ${kind('c.kind')} = ${kind('g.controller_kind')}
      JOIN peer_endpoints h ON h.credential_id = g.host_id AND ${kind('h.kind')} = ${kind("'mac'")}
      WHERE JSON_CONTAINS(JSON_EXTRACT(h.workspaces, '$[*].id'), JSON_QUOTE(g.workspace_id))
        AND (${kind('c.kind')} = ${kind("'mac'")} OR JSON_CONTAINS(c.device_ids, JSON_QUOTE(h.device_id)))`;
}
