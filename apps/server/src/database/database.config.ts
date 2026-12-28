import { SessionTodo1794096000000 } from './migrations/1794096000000-session-todo';
import { PeerAuthorization1794182400000 } from './migrations/1794182400000-peer-authorization';
import { CardputerPeerAuthorization1794268800000 } from './migrations/1794268800000-cardputer-peer-authorization';
import { PeerGrantKindCollation1794873600000 } from './migrations/1794873600000-peer-grant-kind-collation';
import { RemovePeerApprovalView1794960000000 } from './migrations/1794960000000-remove-peer-approval-view';
import { SessionAutoApprovePolicy1794009600000 } from './migrations/1794009600000-session-auto-approve-policy';
import { TurnCommandConfirmation1793923200000 } from './migrations/1793923200000-turn-command-confirmation';
import type { MysqlConnectionOptions } from 'typeorm/driver/mysql/MysqlConnectionOptions';
import { ClientPairingEntity } from '../client-auth/client-pairing.entity';
import { DeviceCredentialEntity } from '../client-auth/device-credential.entity';
import { DeviceEntity } from '../devices/device.entity';
import { SessionEventEntity } from '../sessions/session-event.entity';
import { SessionEntity } from '../sessions/session.entity';
import { WorkspaceEntity } from '../sessions/workspace.entity';
import { InitialSchema1788966000000 } from './migrations/1788966000000-initial-schema';
import { SessionRuntimeMode1789056300000 } from './migrations/1789056300000-session-runtime-mode';
import { SessionSoftDelete1789178400000 } from './migrations/1789178400000-session-soft-delete';
import { SessionDisplayName1789264800000 } from './migrations/1789264800000-session-display-name';
import { StructuredApprovalIdentity1789351200000 } from './migrations/1789351200000-structured-approval-identity';
import { SessionWebDisplayMode1789437600000 } from './migrations/1789437600000-session-web-display-mode';
import { AcpRuntimeMode1789524000000 } from './migrations/1789524000000-acp-runtime-mode';
import { NotificationSettings1789610400000 } from './migrations/1789610400000-notification-settings';
import { ClientAuth1789696800000 } from './migrations/1789696800000-client-auth';
import { SessionAutoApprove1789783200000 } from './migrations/1789783200000-session-auto-approve';
import { AcpUserMessage1790553600000 } from './migrations/1790553600000-acp-user-message';
import { Shortcuts1790640000000 } from './migrations/1790640000000-shortcuts';
import { ShortcutEntity } from '../shortcuts/shortcut.entity';
import { ShortcutRunEntity } from '../shortcuts/shortcut-run.entity';
import { AIProjectKeyEntity, AIResourceEntity } from '../ai/ai.entity';
import { AIService1791590400000 } from './migrations/1791590400000-ai-service';
import { UnifiedAIConversations1791820800000 } from './migrations/1791820800000-unified-ai-conversations';
import { RemoteSessionStart1792540800000 } from './migrations/1792540800000-remote-session-start';
import { SessionStartEntity } from '../sessions/session-start.entity';
import { ControllerCredentialEntity, ControllerPairingEntity } from '../client-auth/controller-auth.entity';
import { ControllerAuth1793836800000 } from './migrations/1793836800000-controller-auth';
import { AndroidDeviceIdentity1795046400000 } from './migrations/1795046400000-android-device-identity';

export function databaseOptions(): MysqlConnectionOptions {
  return {
    type: 'mysql',
    host: process.env.DB_HOST ?? '127.0.0.1',
    port: Number.parseInt(process.env.DB_PORT ?? '3306', 10),
    database: required('DB_NAME'),
    username: required('DB_USER'),
    password: required('DB_PASSWORD'),
    charset: 'utf8mb4',
    timezone: 'Z',
    synchronize: false,
    migrationsRun: false,
    migrationsTransactionMode: 'none',
    migrationsTableName: 'typeorm_migrations',
    migrations: [
      InitialSchema1788966000000,
      SessionRuntimeMode1789056300000,
      SessionSoftDelete1789178400000,
      SessionDisplayName1789264800000,
      StructuredApprovalIdentity1789351200000,
      SessionWebDisplayMode1789437600000,
      AcpRuntimeMode1789524000000,
      NotificationSettings1789610400000,
      ClientAuth1789696800000,
      SessionAutoApprove1789783200000,
      AcpUserMessage1790553600000,
      Shortcuts1790640000000,
      AIService1791590400000,
      UnifiedAIConversations1791820800000,
      RemoteSessionStart1792540800000,
      ControllerAuth1793836800000,
      TurnCommandConfirmation1793923200000,
      SessionAutoApprovePolicy1794009600000,
      SessionTodo1794096000000,
      PeerAuthorization1794182400000,
      CardputerPeerAuthorization1794268800000,
      PeerGrantKindCollation1794873600000,
      RemovePeerApprovalView1794960000000,
      AndroidDeviceIdentity1795046400000,
    ],
    entities: [
      DeviceEntity,
      WorkspaceEntity,
      SessionEntity,
      SessionEventEntity,
      ClientPairingEntity,
      DeviceCredentialEntity,
      ShortcutEntity,
      ShortcutRunEntity,
      AIProjectKeyEntity,
      AIResourceEntity,
      SessionStartEntity,
      ControllerPairingEntity,
      ControllerCredentialEntity,
    ],
  };
}

function required(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`Missing required environment variable: ${name}`);
  return value;
}
