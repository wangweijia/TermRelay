<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue';
import TerminalView from '../components/TerminalView.vue';
import StructuredAgentView from '../components/StructuredAgentView.vue';
import ApprovalInbox from '../components/ApprovalInbox.vue';
import ShortcutPanel from '../components/ShortcutPanel.vue';
import SessionSourceSwitch from '../components/SessionSourceSwitch.vue';
import SessionStartPanel from '../components/SessionStartPanel.vue';
import WorkspaceGitPanel from '../components/WorkspaceGitPanel.vue';
import FinishedSessionCleanup from '../components/FinishedSessionCleanup.vue';
import SessionTodo from '../components/SessionTodo.vue';
import ToolUsagePanel from '../components/ToolUsagePanel.vue';
import { useWorkspaceSession } from '../router/useWorkspaceSession';
import type { SessionRecord } from '../types';

const { relay, openSession } = useWorkspaceSession(true);
const originFilter = ref<'local' | 'external'>('local');
type SidebarTab = 'approvals' | 'todo';
const sidebarTab = ref<SidebarTab>('approvals');
const agentView = ref<InstanceType<typeof StructuredAgentView> | null>(null);
const sessionStatuses = {
  starting: '启动中',
  busy: '任务运行中',
  idle: '空闲',
  terminal: '终端在线',
  stopping: '停止中',
  finished: '已结束',
  failed: '运行失败',
  offline: '设备未连接',
};
watch(() => relay.selectedSessionId, () => {
  if (relay.selectedSession) originFilter.value = relay.selectedSession.origin ?? 'local';
});
const listedSessions = computed(() => relay.sessions.filter(s => (s.origin ?? 'local') === originFilter.value));
type SessionRow = { session: SessionRecord; name: string; status: keyof typeof sessionStatuses };
type DeviceSessionGroup = { id: string; name: string; rows: SessionRow[]; busyCount: number };
const collapsedDevices = ref(new Set<string>());
const sessionGroups = computed(() => {
  const names = new Map(relay.devices.map(device => [device.id, device.name?.trim()]));
  const groups = new Map<string, DeviceSessionGroup>();
  for (const session of listedSessions.value) {
    const id = session.deviceId;
    let group = groups.get(id);
    if (!group) {
      group = { id, name: names.get(id) || '未知设备', rows: [], busyCount: 0 };
      groups.set(id, group);
    }
    const status = sessionRowStatus(session);
    group.rows.push({ session, name: relay.sessionDisplayName(session), status });
    if (status === 'busy') group.busyCount += 1;
  }
  return [...groups.values()].sort((a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id));
});

watch([() => relay.selectedSessionId, () => relay.selectedSession?.deviceId], ([, deviceId]) => {
  if (deviceId) collapsedDevices.value.delete(deviceId);
});

function toggleDevice(deviceId: string): void {
  if (!collapsedDevices.value.delete(deviceId)) collapsedDevices.value.add(deviceId);
}

function sessionRowStatus(session: SessionRecord): keyof typeof sessionStatuses {
  const status = relay.sessionDisplayStatus(session);
  if (status !== 'running') return status;
  if (session.runtimeMode === 'pty') return 'terminal';
  return session.turnActive ? 'busy' : 'idle';
}
const todoSession = computed(() => {
  const session = relay.selectedSession;
  return session?.runtimeMode === 'acp' && session.origin !== 'external' ? session : undefined;
});
const activeTodo = computed(() => {
  const todo = todoSession.value?.todo;
  return todo && (todo.running || todo.pending.length) ? todo : undefined;
});
const toastMessage = ref<string>();
const sessionPendingDelete = ref<SessionRecord>();
const purgeAssociatedData = ref(false);
const deletingSession = ref(false);
const shortcutsOpen = ref(false);
const sessionStartOpen = ref(false);
const gitSessionId = ref<string>();
const gitButton = ref<HTMLButtonElement>();
const gitOpen = computed(() => !!relay.selectedSession && gitSessionId.value === relay.selectedSession.id);

function toggleGit() {
  if (gitOpen.value) closeGit();
  else gitSessionId.value = relay.selectedSession?.id;
}

function closeGit() {
  gitSessionId.value = undefined;
  gitButton.value?.focus();
}

watch(() => relay.selectedSessionId, () => { gitSessionId.value = undefined; });
let toastTimer: number | undefined;

const connectionLabel = computed(() => {
  switch (relay.connectionState) {
    case 'connected':
      return '实时连接正常';
    case 'connecting':
      return '正在连接';
    case 'disconnected':
      return '连接已断开';
  }
});

function navigateSidebarTabs(event: KeyboardEvent): void {
  let next: SidebarTab;
  switch (event.key) {
    case 'Home': next = 'approvals'; break;
    case 'End': next = 'todo'; break;
    case 'ArrowLeft':
    case 'ArrowRight': next = sidebarTab.value === 'approvals' ? 'todo' : 'approvals'; break;
    default: return;
  }
  event.preventDefault();
  sidebarTab.value = next;
  (event.currentTarget as HTMLElement).querySelector<HTMLElement>(`#sidebar-tab-${next}`)?.focus();
}

function requestDelete(session: SessionRecord): void {
  sessionPendingDelete.value = session;
  purgeAssociatedData.value = false;
}

function cancelDelete(): void {
  if (deletingSession.value) return;
  sessionPendingDelete.value = undefined;
  purgeAssociatedData.value = false;
}
function isSessionInteractive(sessionId: string): boolean {
  const session = relay.sessions.find((item) => item.id === sessionId);
  return session ? relay.isSessionInteractive(session) : false;
}

async function confirmDelete(): Promise<void> {
  const session = sessionPendingDelete.value;
  if (!session || deletingSession.value) return;
  deletingSession.value = true;
  const deleted = await relay.deleteSession(
    session.id,
    purgeAssociatedData.value,
  );
  deletingSession.value = false;
  if (deleted) cancelDelete();
}

watch(
  () => relay.error,
  (error) => {
    if (!error) return;
    toastMessage.value = error;
    if (toastTimer !== undefined) window.clearTimeout(toastTimer);
    toastTimer = window.setTimeout(() => {
      toastMessage.value = undefined;
      toastTimer = undefined;
    }, 5_000);
  },
);

onBeforeUnmount(() => {
  if (toastTimer !== undefined) window.clearTimeout(toastTimer);
});
</script>

<template>
  <main class="console-page">
    <Teleport to="#app-header-actions" defer>
      <button type="button" @click="sessionStartOpen = true">新建会话</button>
      <button type="button" @click="shortcutsOpen = true">快捷任务</button>
      <ToolUsagePanel />
      <div class="connection-pill" :data-state="relay.connectionState" role="status">
        <span />{{ connectionLabel }}
      </div>
    </Teleport>

    <Transition name="toast">
      <div v-if="toastMessage" class="error-toast" role="alert">
        <span>{{ toastMessage }}</span>
        <button type="button" aria-label="关闭提示" @click="toastMessage = undefined">×</button>
      </div>
    </Transition>

    <section class="relay-layout">
      <aside class="session-panel">
        <div class="panel-heading">
          <div>
            <small>SESSIONS</small>
            <strong>{{ listedSessions.length }} 个会话</strong>
          </div>
          <button type="button" :disabled="relay.loadingSessions" @click="relay.refreshSessions">
            {{ relay.loadingSessions ? '刷新中' : '刷新' }}
          </button>
        </div>

        <SessionSourceSwitch v-model="originFilter" :manual-count="relay.sessions.filter(s => s.origin !== 'external').length" :project-count="relay.sessions.filter(s => s.origin === 'external').length" />
        <FinishedSessionCleanup :sessions="listedSessions" :scope="originFilter === 'external' ? '项目调用' : '手动会话'" />
        <div v-if="sessionGroups.length" class="session-list">
          <div v-for="group in sessionGroups" :key="group.id" class="session-device-group">
            <button
              type="button"
              class="session-device-toggle"
              :aria-expanded="!collapsedDevices.has(group.id)"
              :aria-controls="`session-device-${encodeURIComponent(group.id)}`"
              :aria-label="`${group.name}，${group.rows.length} 个会话${collapsedDevices.has(group.id) && group.busyCount ? `，${group.busyCount} 个任务运行中` : ''}`"
              @click="toggleDevice(group.id)"
            >
              <svg class="session-device-chevron" viewBox="0 0 16 16" aria-hidden="true"><path d="m6 4 4 4-4 4" /></svg>
              <svg viewBox="0 0 16 16" aria-hidden="true"><rect x="2.5" y="3" width="11" height="8" rx="1" /><path d="M8 11v3m-2.5 0h5" /></svg>
              <span class="session-device-name" :title="group.name">{{ group.name }}</span>
              <span v-if="collapsedDevices.has(group.id) && group.busyCount" class="session-device-busy"
                :title="`${group.busyCount} 个任务运行中`">
                <svg viewBox="0 0 16 16" aria-hidden="true"><path d="m6 4 6 4-6 4z" fill="currentColor" /></svg>
                {{ group.busyCount }}
              </span>
              <span class="session-device-count">{{ group.rows.length }}</span>
            </button>
            <div :id="`session-device-${encodeURIComponent(group.id)}`" v-show="!collapsedDevices.has(group.id)" class="session-device-sessions">
              <div
                v-for="{ session, name, status } in group.rows"
                :key="session.id"
                class="session-row"
              >
                <button
                  type="button"
                  class="session-item"
                  :class="{ active: session.id === relay.selectedSessionId }"
                  :aria-current="session.id === relay.selectedSessionId ? 'true' : undefined"
                  @click="openSession(session.id)"
                >
                  <span class="session-title">
                    <strong :title="name">{{ name }}</strong>
                    <span class="session-status" :data-status="status">
                      <svg viewBox="0 0 16 16" aria-hidden="true">
                        <path v-if="status === 'busy'" d="m6 4 6 4-6 4z" fill="currentColor" />
                        <circle v-else-if="status === 'idle'" cx="8" cy="8" r="4" />
                        <path v-else-if="status === 'terminal'" d="m4 5 3 3-3 3m5 0h3" />
                        <path v-else-if="status === 'starting' || status === 'stopping'" d="M8 3v5l3 2" />
                        <path v-else-if="status === 'finished'" d="m4 8 3 3 5-6" />
                        <path v-else-if="status === 'failed'" d="m5 5 6 6m0-6-6 6" />
                        <path v-else d="M4 8h8" />
                      </svg>
                      {{ sessionStatuses[status] }}
                    </span>
                  </span>
                  <span v-if="session.origin === 'external'" class="session-project-meta"><span class="session-project-tag">{{ session.projectId }}</span><span>API 对话</span></span>
                </button>
                <button
                  v-if="session.status === 'finished' || session.status === 'failed'"
                  type="button"
                  class="session-delete"
                  :aria-label="`删除会话 ${name}`"
                  title="删除此会话"
                  @click="requestDelete(session)"
                >删除</button>
              </div>
            </div>
          </div>
        </div>
        <div v-else class="empty-state">
          <strong>{{ originFilter === 'external' ? '暂无项目调用' : '暂无手动会话' }}</strong>
          <span>{{ originFilter === 'external' ? '项目通过 AI API 创建的会话会显示在这里。' : '点击“新建会话”选择已授权的在线 Mac / Linux 工作区。' }}</span>
        </div>
      </aside>

      <section class="terminal-panel">
        <div v-if="relay.selectedSession" class="terminal-heading">
          <div>
            <small>{{ relay.selectedSession.deviceId }}</small>
            <strong>
              {{ relay.sessionDisplayName(relay.selectedSession) }}
              <small>· {{ relay.selectedSession.workspaceId }}</small>
            </strong>
          </div>
          <div class="terminal-meta">
            <span>{{ relay.selectedSession.runtimeMode }}</span>
            <span>seq {{ relay.selectedSession.stateVersion }}</span>
            <span>{{ relay.selectedSessionInteractive ? '可交互' : '不可操作' }}</span>
          </div>
          <div class="terminal-actions">
            <button ref="gitButton" type="button" class="session-git-button" :aria-expanded="gitOpen"
              @click="toggleGit">Git</button>
            <button
              v-if="relay.selectedSession.runtimeMode === 'pty'"
              type="button"
              :disabled="!relay.selectedSessionInteractive"
              title="向当前 Shell 的前台程序发送 Ctrl-C，不关闭 Shell"
              @click="relay.interruptSession"
            >Ctrl-C</button>
            <button
              type="button"
              class="danger"
              :disabled="!relay.selectedSessionInteractive"
              title="终止整个 Shell 会话及其 PTY"
              @click="relay.stopSession"
            >停止</button>
          </div>
        </div>

        <div class="session-body">
          <div class="session-content" :inert="gitOpen">
            <div v-if="relay.loadingHistory" class="terminal-placeholder">正在加载会话历史…</div>
            <TerminalView
              v-if="!relay.loadingHistory && relay.selectedSession?.runtimeMode === 'pty'"
              :key="relay.selectedSession.id"
              :events="relay.selectedEvents"
              :interactive="relay.selectedSessionInteractive"
              :scroll-revision="relay.scrollToLatestRevision"
              @input="relay.sendTerminalInput"
              @resize="relay.resizeTerminal"
            />
            <KeepAlive :max="12">
              <StructuredAgentView
                v-if="!relay.loadingHistory && relay.selectedSession?.runtimeMode === 'acp'"
                ref="agentView"
                :key="relay.selectedSession.id"
                :session-id="relay.selectedSession.id"
                :events="relay.selectedEvents"
                :configuration="relay.configurationBySession[relay.selectedSession.id]"
                :configuration-updating="!!relay.pendingConfigurations[relay.selectedSession.id]"
                :session-turn-active="relay.selectedSession.turnActive"
                desktop
                :reading-history="!!relay.historyWindow"
                :pending-requests="relay.pendingRequests"
                :latest-seq="relay.lastSeqBySession[relay.selectedSession.id]"
                @load-newer="relay.loadNewerHistory"
                @jump-latest="relay.showLatest"
                @reading-away="relay.readingAway = $event"
                :reply-turn-id="relay.selectedSession.replyTurnId"
                :reply-to-turn="relay.replyToTurn"
                :interactive="relay.selectedSessionInteractive"
                :external="relay.selectedSession.origin === 'external'"
                :scroll-revision="relay.scrollToLatestRevision"
                :has-older="relay.hasOlderBySession[relay.selectedSession.id] ?? false"
                :loading-older="relay.loadingOlderHistory"
                :todo="relay.selectedSession.todo"
                todo-in-sidebar
                :auto-approve-policy="relay.selectedSession.autoApprovePolicy ?? (relay.selectedSession.autoApproveEnabled ? 8 : 0)"
                :auto-approve-updating="relay.updatingAutoApprove[relay.selectedSession.id] ?? false"
                :turn-receipts="relay.selectedTurnReceipts" :check-turn-status="() => relay.reconcileTurnCommands(true)" :send-turn="relay.startToolTurn"
                @set-configuration="relay.setToolConfiguration"
                @interrupt="relay.interruptToolTurn"
                @load-older="relay.loadOlderHistory"
                @resolve-approval="relay.resolveApproval"
                @resolve-user-input="relay.resolveUserInput"
                @set-auto-approve="(policy) => relay.setSessionAutoApprove(relay.selectedSession!.id, policy)"
              />
            </KeepAlive>
            <div v-if="!relay.loadingHistory && !relay.selectedSession" class="terminal-placeholder">选择一个会话查看内容</div>
            <small v-if="relay.commandStatus" class="command-status">{{ relay.commandStatus }}</small>
          </div>
          <WorkspaceGitPanel v-if="gitOpen && relay.selectedSession" :key="relay.selectedSession.id"
            :session-id="relay.selectedSession.id" :device-id="relay.selectedSession.deviceId"
            @close="closeGit" />
        </div>
      </section>
      <aside class="workbench-sidebar" aria-label="任务面板">
        <div class="workbench-tabs" role="tablist" aria-label="任务面板" @keydown="navigateSidebarTabs">
          <button id="sidebar-tab-approvals" type="button" role="tab" aria-controls="sidebar-approvals"
            :aria-selected="sidebarTab === 'approvals'" :tabindex="sidebarTab === 'approvals' ? 0 : -1"
            @click="sidebarTab = 'approvals'">待审批 <span>{{ relay.visiblePendingApprovals.length }}</span></button>
          <button id="sidebar-tab-todo" type="button" role="tab" aria-controls="sidebar-todo"
            :aria-selected="sidebarTab === 'todo'" :tabindex="sidebarTab === 'todo' ? 0 : -1"
            @click="sidebarTab = 'todo'">待办 <span>{{ activeTodo?.pending.length ?? 0 }}</span></button>
        </div>
        <div v-show="sidebarTab === 'approvals'" id="sidebar-approvals" class="workbench-tab-panel"
          role="tabpanel" aria-labelledby="sidebar-tab-approvals" tabindex="0">
          <ApprovalInbox
            show-in-tab
            :approvals="relay.visiblePendingApprovals"
            :settings="relay.notificationSettings"
            :is-interactive="isSessionInteractive"
            :resolving="relay.resolvingApprovals"
            @resolve="relay.resolveApprovalFromInbox"
            @toggle-notifications="relay.setApprovalNotifications"
          />
        </div>
        <div v-show="sidebarTab === 'todo'" id="sidebar-todo" class="workbench-tab-panel workbench-todo"
          role="tabpanel" aria-labelledby="sidebar-tab-todo" tabindex="0">
          <div v-if="todoSession" class="workbench-todo-title">
            <small>当前会话</small>
            <strong>{{ relay.sessionDisplayName(todoSession) }}</strong>
          </div>
          <SessionTodo v-if="activeTodo" :todo="activeTodo" :interactive="relay.selectedSessionInteractive && agentView !== null"
            :turn-active="agentView?.turnActive ?? false" @update-todo="relay.updateTodo" />
          <div v-else class="inbox-empty">
            {{ !relay.selectedSession ? '选择会话查看待办' : todoSession?.todo ? '当前没有待办任务' : '此会话不支持待办' }}
          </div>
        </div>
      </aside>
    </section>

    <div v-if="sessionStartOpen" class="modal-backdrop" role="presentation" @click.self="sessionStartOpen = false">
      <div class="shortcut-dialog" role="dialog" aria-modal="true" aria-label="远程创建会话">
        <button type="button" class="shortcut-close" aria-label="关闭" @click="sessionStartOpen = false">×</button>
        <SessionStartPanel @created="sessionStartOpen = false; openSession($event)" />
      </div>
    </div>

    <div v-if="shortcutsOpen" class="modal-backdrop" role="presentation" @click.self="shortcutsOpen = false">
      <div class="shortcut-dialog" role="dialog" aria-modal="true" aria-label="快捷任务">
        <button type="button" class="shortcut-close" aria-label="关闭快捷任务" @click="shortcutsOpen = false">×</button>
        <ShortcutPanel :active="shortcutsOpen" />
      </div>
    </div>

    <div
      v-if="sessionPendingDelete"
      class="modal-backdrop"
      role="presentation"
      @click.self="cancelDelete"
    >
      <section class="confirm-dialog" role="dialog" aria-modal="true" aria-labelledby="delete-title">
        <small>DELETE SESSION</small>
        <h2 id="delete-title">确定删除这个会话？</h2>
        <p>
          {{ relay.sessionDisplayName(sessionPendingDelete) }} · {{ sessionPendingDelete.workspaceId }}
        </p>
        <code>{{ sessionPendingDelete.id }}</code>
        <label class="purge-option">
          <input v-model="purgeAssociatedData" type="checkbox" :disabled="deletingSession">
          <span>
            <strong>同时永久删除数据库关联数据</strong>
            <small>会话、终端事件、命令和审批记录将无法恢复。</small>
          </span>
        </label>
        <p v-if="!purgeAssociatedData" class="soft-delete-note">
          不勾选时仅从 Web 列表隐藏，数据库历史数据仍然保留。
        </p>
        <div class="dialog-actions">
          <button type="button" :disabled="deletingSession" @click="cancelDelete">取消</button>
          <button
            type="button"
            class="danger"
            :disabled="deletingSession"
            @click="confirmDelete"
          >{{ deletingSession ? '删除中…' : '确认删除' }}</button>
        </div>
      </section>
    </div>
  </main>
</template>
