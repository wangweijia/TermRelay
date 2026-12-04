<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref } from 'vue';
import type {
  WorkspaceGitAccessPayload, WorkspaceGitAction, WorkspaceGitResultPayload, WorkspaceGitSnapshot,
} from '@termrelay/contracts';

type Workspace = WorkspaceGitAccessPayload & { deviceId: string; deviceName: string };
const props = defineProps<{ sessionId: string; deviceId: string }>();
const emit = defineEmits<{ close: [] }>();
const body = ref<HTMLElement>();
const refreshButton = ref<HTMLButtonElement>();
const diffBack = ref<HTMLButtonElement>();
const lifetime = new AbortController();
const workspace = ref<Workspace>();
const snapshot = ref<WorkspaceGitSnapshot>();
const diff = ref<string>();
const diffTitle = ref('');
const error = ref('');
const notice = ref('');
const busy = ref(false);
const fetching = ref(false);
const fetchState = ref<WorkspaceGitSnapshot['fetchState']>();
const commitMessage = ref('');
const confirmation = ref<'pull' | 'push'>();
let listScrollTop = 0;
let diffTrigger: HTMLElement | undefined;
const target = computed(() => snapshot.value?.target);
const destination = computed(() => target.value ? `${target.value.remote}/${target.value.ref.slice('refs/heads/'.length)}` : '');
const conflicts = new Set(['DD', 'AU', 'UD', 'UA', 'DU', 'AA', 'UU']);

const supportsChanges = computed(() => workspace.value?.access === 'write' && snapshot.value?.remotes !== undefined);
const hasConflicts = computed(() => snapshot.value?.files.some(file => conflicts.has(file.code)));
const canStageAll = computed(() => !hasConflicts.value && !!(
  snapshot.value?.truncated || snapshot.value?.files.some(file => file.code[1] !== '.')
));

async function request<T>(url: string, action?: WorkspaceGitAction): Promise<T> {
  const response = await fetch(url, {
    cache: 'no-store',
    signal: AbortSignal.any([lifetime.signal, AbortSignal.timeout(60_000)]),
    ...(action && {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-TermRelay-Git': '1' },
      body: JSON.stringify(action),
    }),
  });
  if (!response.ok) {
    const body = await response.json().catch(() => undefined);
    throw new Error(typeof body?.message === 'string' ? body.message : `Git 请求失败（HTTP ${response.status}）`);
  }
  return response.json();
}

function run(action: WorkspaceGitAction) {
  return request<WorkspaceGitResultPayload>(
    `/api/workspace-git/${encodeURIComponent(props.deviceId)}/${encodeURIComponent(props.sessionId)}`, action,
  );
}

async function perform(operation: () => Promise<void>) {
  if (busy.value) return;
  busy.value = true;
  error.value = '';
  notice.value = '';
  try {
    await operation();
  } catch (issue) {
    if (lifetime.signal.aborted) return;
    if (body.value) body.value.scrollTop = 0;
    error.value = issue instanceof DOMException && issue.name === 'TimeoutError'
      ? '请求超时，请先刷新状态再重试。'
      : issue instanceof Error ? issue.message : 'Git 请求失败';
  } finally {
    busy.value = false;
  }
}

function clearStatus() {
  snapshot.value = undefined;
  diff.value = undefined;
  confirmation.value = undefined;
}

async function readStatus(fetch = false) {
  fetching.value = fetch;
  try {
    snapshot.value = (await run({ action: 'status', fetch, stageAll: true })).snapshot;
    if (fetch) fetchState.value = snapshot.value?.fetchState;
  } finally {
    fetching.value = false;
  }
}

function refresh() {
  return perform(async () => {
    clearStatus();
    fetchState.value = undefined;
    workspace.value = undefined;
    const items = await request<Workspace[]>('/api/workspace-git');
    workspace.value = items.find(item => item.workspaceId === props.sessionId && item.deviceId === props.deviceId);
    if (workspace.value) await readStatus(true);
  });
}

function showDiff(event: MouseEvent, path: string, staged: boolean) {
  return perform(async () => {
    listScrollTop = body.value?.scrollTop ?? 0;
    diffTrigger = event.currentTarget as HTMLElement;
    diffTitle.value = `${staged ? '已暂存' : '未暂存'} · ${path}`;
    diff.value = (await run({ action: 'diff', path, staged })).diff;
    await nextTick();
    if (body.value) body.value.scrollTop = 0;
    diffBack.value?.focus();
  });
}

async function closeDiff() {
  diff.value = undefined;
  await nextTick();
  if (body.value) body.value.scrollTop = listScrollTop;
  diffTrigger?.focus({ preventScroll: true });
}

function sync() {
  const action = confirmation.value;
  const expected = target.value;
  if (!action || !expected || workspace.value?.access !== 'write') return;
  return perform(async () => {
    clearStatus();
    await run({ action, target: expected });
    notice.value = `${action === 'pull' ? 'Pull' : 'Push'} 已完成。`;
    await readStatus();
  });
}

function changeStaging(action: Extract<WorkspaceGitAction, { action: 'stage' | 'unstage' | 'stage_all' }>) {
  if (!supportsChanges.value) return;
  if (action.action === 'stage_all' && (!snapshot.value?.stageAll || !canStageAll.value)) return;
  return perform(async () => {
    await run(action);
    diff.value = undefined;
    await readStatus();
  });
}

function commit() {
  const token = snapshot.value?.commitToken;
  const message = commitMessage.value.trim();
  if (!supportsChanges.value || !token || !message || hasConflicts.value) return;
  return perform(async () => {
    await run({ action: 'commit', message, commitToken: token });
    commitMessage.value = '';
    diff.value = undefined;
    notice.value = '已提交暂存变更。';
    await readStatus();
  });
}

onMounted(() => {
  refreshButton.value?.focus();
  void refresh();
});
onBeforeUnmount(() => lifetime.abort());
</script>

<template>
  <section class="git-panel" aria-label="会话 Git" @keydown.esc.stop="diff !== undefined ? closeDiff() : emit('close')">
    <header class="git-toolbar">
      <button v-if="diff !== undefined" ref="diffBack" type="button" @click="closeDiff">← 返回变更</button>
      <div v-else class="git-repository">
        <strong>{{ workspace?.displayName ?? 'Git' }}</strong>
        <small v-if="workspace">{{ workspace.deviceName }}</small>
      </div>
      <button v-if="diff === undefined" ref="refreshButton" type="button" :aria-disabled="busy" @click="refresh">刷新（Fetch）</button>
    </header>
    <div ref="body" class="git-body" tabindex="0" aria-label="Git 内容">
      <small v-if="busy" class="git-feedback" role="status">{{ fetching ? '正在刷新远端…' : '正在读取或更新 Git…' }}</small>
      <p v-if="!busy && !error && !workspace" class="git-empty">此会话的 Git 仓库不可用。请确认项目使用 Git，且会话所在的 Mac 在线并已打开此项目。</p>
      <p v-if="notice" class="git-feedback" role="status">{{ notice }}</p>
      <p v-if="error" class="git-feedback" role="alert">{{ error }}</p>
      <section v-if="diff !== undefined" class="git-diff">
        <h3>{{ diffTitle }}</h3>
        <pre>{{ diff || '没有文本差异。' }}</pre>
      </section>
      <div v-if="snapshot" v-show="diff === undefined" class="git-overview">
        <p v-if="fetchState === 'failed'" role="status">Fetch 失败，以下远端信息来自本机上次同步。</p>
        <p v-else-if="fetchState === 'no_remotes'">此仓库尚未配置远端。</p>
        <p v-else-if="snapshot.remotes === undefined">更新 Mac 客户端后即可使用自动 Fetch 和网页提交。</p>
        <div class="git-controls">
          <strong class="git-branch">{{ snapshot.branch || '未知分支' }}</strong>
          <span v-if="snapshot.upstream">→ {{ snapshot.upstream }}</span>
          <small v-if="snapshot.ahead !== undefined && snapshot.behind !== undefined">
            领先 {{ snapshot.ahead }} · 落后 {{ snapshot.behind }}
          </small>
          <template v-if="workspace?.access === 'write'">
            <button type="button" :disabled="busy || !target" @click="confirmation = 'pull'">Pull</button>
            <button type="button" :disabled="busy || !target" @click="confirmation = 'push'">Push</button>
          </template>
          <small v-else>仅查看</small>
        </div>
        <small v-if="workspace?.access === 'write' && !target">没有可用上游；请在终端配置后刷新。</small>
        <details v-if="snapshot.localBranches || snapshot.remoteBranches" class="git-branches">
          <summary>本地与远端分支</summary>
          <dl>
            <dt>远端</dt><dd>{{ snapshot.remotes?.join('、') || '无' }}</dd>
            <dt>本地分支</dt><dd>{{ snapshot.localBranches?.join('、') || '无' }}</dd>
            <dt>远端分支</dt><dd>{{ snapshot.remoteBranches?.join('、') || '无' }}</dd>
          </dl>
          <small v-if="snapshot.branchesTruncated">部分分支未显示。</small>
        </details>
        <div v-if="confirmation" class="git-controls git-confirm">
          <span>{{ confirmation === 'pull' ? `${destination} → ${snapshot.branch}（仅快进）` : `${snapshot.branch} → ${destination}（不强制推送）` }}</span>
          <button type="button" :disabled="busy" @click="sync">确认 {{ confirmation === 'pull' ? 'Pull' : 'Push' }}</button>
          <button type="button" @click="confirmation = undefined">取消</button>
        </div>
        <div class="git-status-heading">
          <h3>工作区状态</h3>
          <button v-if="supportsChanges && snapshot.stageAll" type="button" :disabled="busy || !canStageAll"
            @click="changeStaging({ action: 'stage_all' })">全部暂存</button>
        </div>
        <p v-if="!snapshot.files.length && !snapshot.truncated" class="git-empty">没有本地变更。</p>
        <ul v-if="snapshot.files.length" class="git-files">
          <li v-for="file in snapshot.files" :key="file.path">
            <code>{{ file.code }}</code>
            <span :title="file.path">{{ file.path }}</span>
            <div class="git-file-actions">
              <small v-if="file.code === '??'">未跟踪</small>
              <small v-else-if="conflicts.has(file.code)">冲突 · 请在终端处理</small>
              <template v-else>
                <button v-if="file.code[0] !== '.'" type="button" :disabled="busy" @click="showDiff($event, file.path, true)">暂存 Diff</button>
                <button v-if="file.code[1] !== '.'" type="button" :disabled="busy" @click="showDiff($event, file.path, false)">未暂存 Diff</button>
              </template>
              <template v-if="supportsChanges && !conflicts.has(file.code)">
                <button v-if="file.code === '??' || file.code[1] !== '.'" type="button" :disabled="busy"
                  @click="changeStaging({ action: 'stage', path: file.path })">暂存</button>
                <button v-if="file.code !== '??' && file.code[0] !== '.'" type="button" :disabled="busy"
                  @click="changeStaging({ action: 'unstage', path: file.path })">取消暂存</button>
              </template>
            </div>
          </li>
        </ul>
        <small v-if="snapshot.truncated">部分文件未显示。</small>
        <form v-if="supportsChanges && (snapshot.files.length || snapshot.commitToken)" class="git-commit" @submit.prevent="commit">
          <label>
            提交说明
            <textarea v-model="commitMessage" :disabled="busy" maxlength="4096" rows="2" required />
          </label>
          <button type="submit" :disabled="busy || !snapshot.commitToken || hasConflicts || !commitMessage.trim()">提交已暂存变更</button>
        </form>
      </div>
    </div>
  </section>
</template>

<style scoped>
.git-panel {
  position: absolute;
  inset: 0;
  z-index: 3;
  display: flex;
  flex-direction: column;
  min-width: 0;
  color: #d9e2ec;
  background: #0b1016;
  font-size: 13px;
}
.git-toolbar, .git-controls, .git-status-heading, .git-file-actions {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 8px;
}
.git-toolbar {
  flex: 0 0 auto;
  justify-content: space-between;
  padding: 9px 12px;
  border-bottom: 1px solid #27313d;
  background: #121920;
}
.git-repository { flex: 1; min-width: 0; display: grid; gap: 3px; }
.git-repository strong, .git-repository small { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.git-panel small { color: #91a0ae; }
.git-body {
  flex: 1 1 auto;
  min-height: 0;
  padding: 14px clamp(10px, 2vw, 20px) 22px;
  overflow: auto;
  overscroll-behavior: contain;
  scrollbar-color: #344454 #0c1117;
  scrollbar-gutter: stable;
  overflow-wrap: anywhere;
}
.git-panel button {
  padding: 5px 9px;
  border: 1px solid #344251;
  border-radius: 6px;
  color: #d9e2ec;
  background: #17202b;
  cursor: pointer;
}
.git-panel button:hover { border-color: #72e0a5; color: #72e0a5; }
.git-panel button:is(:disabled, [aria-disabled="true"]) { opacity: .55; cursor: default; }
.git-panel :focus-visible { outline: 2px solid #72e0a5; outline-offset: 2px; }
.git-panel .git-body:focus-visible { outline-offset: -2px; }
.git-overview { display: grid; gap: 12px; }
.git-feedback { display: block; margin-bottom: 10px; }
.git-feedback[role="alert"] { color: #fca5a5; }
.git-branch { color: #8ed9b9; font-family: ui-monospace, monospace; }
.git-branches, .git-confirm, .git-empty, .git-commit, .git-files, .git-diff pre {
  border: 1px solid #27313d;
  border-radius: 8px;
  background: #10171e;
}
.git-branches, .git-confirm, .git-empty, .git-commit { padding: 10px 12px; }
.git-branches summary { cursor: pointer; }
.git-branches dl { display: grid; grid-template-columns: auto minmax(0, 1fr); gap: 5px 12px; margin-bottom: 0; }
.git-branches dt { color: #91a0ae; }
.git-branches dd { margin: 0; }
.git-status-heading { justify-content: space-between; }
.git-panel h3 { margin: 0; font-size: 13px; }
.git-files { list-style: none; padding: 0; margin: 0; }
.git-files li { display: grid; grid-template-columns: auto minmax(0, 1fr) auto; align-items: center; gap: 8px; padding: 8px 10px; }
.git-files li + li { border-top: 1px solid #27313d; }
.git-files li > code { color: #e2bc7e; }
.git-files li > span { font: 12px/1.5 ui-monospace, monospace; white-space: pre-wrap; }
.git-file-actions { justify-content: flex-end; }
.git-file-actions:empty { display: none; }
.git-commit { display: flex; align-items: end; gap: 8px; flex-wrap: wrap; }
.git-commit label { display: grid; gap: 6px; flex: 1 1 220px; min-width: 0; }
.git-commit textarea {
  width: 100%;
  padding: 8px;
  border: 1px solid #344251;
  border-radius: 6px;
  color: #e2eaf1;
  background: #0b1016;
  font: inherit;
  font-size: 16px;
  resize: vertical;
}
.git-diff pre { margin: 10px 0 0; padding: 12px; white-space: pre-wrap; overflow-wrap: anywhere; }
@container (max-width: 540px) {
  .git-files li { grid-template-columns: auto minmax(0, 1fr); }
  .git-file-actions { grid-column: 2; justify-content: flex-start; }
  .git-panel button { min-height: 34px; }
}
</style>
