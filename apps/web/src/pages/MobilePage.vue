<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import ApprovalInbox from '../components/ApprovalInbox.vue';
import StructuredAgentView from '../components/StructuredAgentView.vue';
import TerminalView from '../components/TerminalView.vue';
import ShortcutPanel from '../components/ShortcutPanel.vue';
import SessionSourceSwitch from '../components/SessionSourceSwitch.vue';
import SessionStartPanel from '../components/SessionStartPanel.vue';
import WorkspaceGitPanel from '../components/WorkspaceGitPanel.vue';
import FinishedSessionCleanup from '../components/FinishedSessionCleanup.vue';
import { useWorkspaceSession } from '../router/useWorkspaceSession';
import type { SessionRecord } from '../types';

type MobileTab = 'sessions' | 'workspace' | 'approvals' | 'shortcuts';
const { relay, openSession } = useWorkspaceSession();
const originFilter = ref<'local' | 'external'>('local');
const listedSessions = computed(() => relay.sessions.filter(s => (s.origin ?? 'local') === originFilter.value));
const activeTab = ref<MobileTab>('sessions');
watch(() => relay.selectedSessionId, () => {
  if (relay.selectedSession) {
    originFilter.value = relay.selectedSession.origin ?? 'local';
    activeTab.value = 'workspace';
  } else if (activeTab.value === 'workspace') {
    activeTab.value = 'sessions';
  }
});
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

watch([() => relay.selectedSessionId, activeTab], () => { gitSessionId.value = undefined; });
const toast = ref<string>();
let toastTimer: number | undefined;
let previousViewport: string | null = null;
const connectionText = computed(() => relay.connectionState === 'connected' ? '在线' : relay.connectionState === 'connecting' ? '连接中' : '离线');

onMounted(() => {
  const viewport = document.querySelector<HTMLMetaElement>('meta[name="viewport"]');
  if (viewport) {
    previousViewport = viewport.getAttribute('content');
    viewport.setAttribute(
      'content',
      'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover, interactive-widget=resizes-content',
    );
  }
});
onBeforeUnmount(() => {
  if (toastTimer) window.clearTimeout(toastTimer);
  const viewport = document.querySelector<HTMLMetaElement>('meta[name="viewport"]');
  if (viewport && previousViewport !== null) viewport.setAttribute('content', previousViewport);
});
watch(() => relay.error, (value) => {
  if (!value) return;
  toast.value = value;
  if (toastTimer) window.clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => { toast.value = undefined; }, 4_000);
});

function showSession(session: SessionRecord): void {
  if (relay.selectedSessionId === session.id) activeTab.value = 'workspace';
  else openSession(session.id);
}
function interactive(sessionId: string): boolean {
  const session = relay.sessions.find((item) => item.id === sessionId);
  return session ? relay.isSessionInteractive(session) : false;
}
async function removeSession(session: SessionRecord, purge: boolean): Promise<void> {
  const action = purge ? '永久删除' : '从列表隐藏';
  if (window.confirm(`确定${action}“${relay.sessionDisplayName(session)}”？`)) await relay.deleteSession(session.id, purge);
}
</script>

<template>
  <main class="mobile-shell">
    <header class="mobile-topbar">
      <div><strong>TermRelay</strong><small>{{ activeTab === 'sessions' ? '会话' : activeTab === 'workspace' ? '工作区' : activeTab === 'approvals' ? '审批中心' : '快捷任务' }}</small></div>
      <span class="mobile-connection" :data-state="relay.connectionState">{{ connectionText }}</span>
      <RouterLink class="mobile-settings-link" to="/settings?from=mobile">配置</RouterLink>
    </header>

    <Transition name="toast"><div v-if="toast" class="mobile-toast">{{ toast }}</div></Transition>

    <section v-show="activeTab === 'sessions'" class="mobile-screen mobile-sessions">
      <div class="mobile-section-heading"><strong>{{ listedSessions.length }} 个会话</strong><button @click="sessionStartOpen = true">新建</button><button :disabled="relay.loadingSessions" @click="relay.refreshSessions">刷新</button></div>
      <SessionSourceSwitch v-model="originFilter" :manual-count="relay.sessions.filter(s => s.origin !== 'external').length" :project-count="relay.sessions.filter(s => s.origin === 'external').length" />
      <FinishedSessionCleanup :sessions="listedSessions" :scope="originFilter === 'external' ? '项目调用' : '手动会话'" />
      <div class="mobile-session-list">
        <article v-for="session in listedSessions" :key="session.id" class="mobile-session-card" :class="{ selected: session.id === relay.selectedSessionId }">
          <button class="mobile-session-main" @click="showSession(session)">
            <span><strong>{{ relay.sessionDisplayName(session) }}</strong><small :data-status="relay.sessionDisplayStatus(session)">{{ relay.sessionDisplayStatus(session) }}</small></span>
            <span v-if="session.origin === 'external'" class="session-project-meta"><span class="session-project-tag">{{ session.projectId }}</span><span>API 对话</span></span>
            <span>{{ session.runtimeMode.toUpperCase() }} · {{ session.workspaceId }}</span>
          </button>
          <div v-if="session.status === 'finished' || session.status === 'failed'" class="mobile-session-actions"><button @click="removeSession(session, false)">隐藏</button><button class="danger" @click="removeSession(session, true)">永久删除</button></div>
        </article>
        <div v-if="!listedSessions.length" class="mobile-empty">{{ originFilter === 'external' ? '暂无项目调用' : '暂无手动会话' }}</div>
      </div>
    </section>

    <section v-show="activeTab === 'workspace'" class="mobile-screen mobile-workspace">
      <template v-if="relay.selectedSession">
        <div class="mobile-workspace-bar">
          <div><strong>{{ relay.sessionDisplayName(relay.selectedSession) }}</strong><small>{{ relay.selectedSession.runtimeMode.toUpperCase() }} · {{ relay.selectedSessionInteractive ? '可交互' : '不可操作' }}</small></div>
          <div>
            <button ref="gitButton" type="button" class="session-git-button" :aria-expanded="gitOpen"
              @click="toggleGit">Git</button>
            <button v-if="relay.selectedSession.runtimeMode === 'pty'" :disabled="!relay.selectedSessionInteractive" @click="relay.interruptSession">Ctrl-C</button>
            <button type="button" class="danger" :disabled="!relay.selectedSessionInteractive" @click="relay.stopSession">停止</button>
          </div>
        </div>
        <div class="session-body">
          <div class="session-content" :inert="gitOpen">
            <div v-if="relay.loadingHistory" class="mobile-empty">加载历史中…</div>
            <TerminalView v-if="!relay.loadingHistory && relay.selectedSession.runtimeMode === 'pty'" :key="relay.selectedSession.id" :events="relay.selectedEvents" :interactive="relay.selectedSessionInteractive" :scroll-revision="relay.scrollToLatestRevision" mobile-composer @input="relay.sendTerminalInput" @resize="relay.resizeTerminal" />
            <KeepAlive :max="12">
              <StructuredAgentView v-if="!relay.loadingHistory && relay.selectedSession.runtimeMode === 'acp'" :key="relay.selectedSession.id" :session-id="relay.selectedSession.id" :events="relay.selectedEvents"
                :configuration="relay.configurationBySession[relay.selectedSession.id]"
                :configuration-updating="!!relay.pendingConfigurations[relay.selectedSession.id]"
                :session-turn-active="relay.selectedSession.turnActive"
                :interactive="relay.selectedSessionInteractive" :external="relay.selectedSession.origin === 'external'" :scroll-revision="relay.scrollToLatestRevision" :shortcut-enabled="false" :has-older="relay.hasOlderBySession[relay.selectedSession.id] ?? false" :loading-older="relay.loadingOlderHistory" :todo="relay.selectedSession.todo" @update-todo="relay.updateTodo" :auto-approve-policy="relay.selectedSession.autoApprovePolicy ?? (relay.selectedSession.autoApproveEnabled ? 8 : 0)" :auto-approve-updating="relay.updatingAutoApprove[relay.selectedSession.id] ?? false" @load-older="relay.loadOlderHistory" :turn-receipts="relay.selectedTurnReceipts" :check-turn-status="() => relay.reconcileTurnCommands(true)" :send-turn="relay.startToolTurn" @set-configuration="relay.setToolConfiguration" @interrupt="relay.interruptToolTurn" @resolve-approval="relay.resolveApproval" @resolve-user-input="relay.resolveUserInput" @set-auto-approve="(policy) => relay.setSessionAutoApprove(relay.selectedSession!.id, policy)" />
            </KeepAlive>
          </div>
          <WorkspaceGitPanel v-if="gitOpen && relay.selectedSession" :key="relay.selectedSession.id"
            :session-id="relay.selectedSession.id" :device-id="relay.selectedSession.deviceId"
            @close="closeGit" />
        </div>
      </template>
      <div v-else class="mobile-empty"><button @click="activeTab = 'sessions'">选择会话</button></div>
    </section>

    <section v-show="activeTab === 'approvals'" class="mobile-screen mobile-approvals">
      <ApprovalInbox :approvals="relay.visiblePendingApprovals" :settings="relay.notificationSettings" :is-interactive="interactive" :resolving="relay.resolvingApprovals" @resolve="relay.resolveApprovalFromInbox" @toggle-notifications="relay.setApprovalNotifications" />
    </section>

    <section v-show="activeTab === 'shortcuts'" class="mobile-screen mobile-shortcuts">
      <ShortcutPanel :active="activeTab === 'shortcuts'" />
    </section>

    <div v-if="sessionStartOpen" class="modal-backdrop" role="presentation" @click.self="sessionStartOpen = false">
      <div class="shortcut-dialog" role="dialog" aria-modal="true" aria-label="远程创建会话">
        <button type="button" class="shortcut-close" aria-label="关闭" @click="sessionStartOpen = false">×</button>
        <SessionStartPanel @created="sessionStartOpen = false; openSession($event)" />
      </div>
    </div>

    <nav class="mobile-tabs" aria-label="主要功能">
      <button :class="{ active: activeTab === 'sessions' }" @click="activeTab = 'sessions'"><span>▤</span>会话</button>
      <button :class="{ active: activeTab === 'workspace' }" @click="activeTab = 'workspace'"><span>⌘</span>工作区</button>
      <button :class="{ active: activeTab === 'approvals' }" @click="activeTab = 'approvals'"><span>✓</span>审批<i v-if="relay.visiblePendingApprovals.length">{{ relay.visiblePendingApprovals.length }}</i></button>
      <button :class="{ active: activeTab === 'shortcuts' }" @click="activeTab = 'shortcuts'"><span>▶</span>快捷</button>
    </nav>
  </main>
</template>
