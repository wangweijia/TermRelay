<script setup lang="ts">
import { computed, onMounted, ref } from 'vue';
import type {
  WorkspaceGitAccessPayload, WorkspaceGitAction, WorkspaceGitResultPayload, WorkspaceGitSnapshot,
} from '@termrelay/contracts';

type Workspace = WorkspaceGitAccessPayload & { deviceId: string; deviceName: string };
const props = defineProps<{ workspaceId?: string; deviceId?: string }>();
const emit = defineEmits<{ close: [] }>();
const dialog = ref<HTMLDialogElement>();
const workspaces = ref<Workspace[]>([]);
const selection = ref('');
const snapshot = ref<WorkspaceGitSnapshot>();
const diff = ref<string>();
const diffTitle = ref('');
const error = ref('');
const notice = ref('');
const busy = ref(false);
const confirmation = ref<'pull' | 'push'>();
const workspace = computed(() => workspaces.value.find(item => key(item) === selection.value));
const target = computed(() => snapshot.value?.target);
const destination = computed(() => target.value ? `${target.value.remote}/${target.value.ref.slice('refs/heads/'.length)}` : '');
const conflicts = new Set(['DD', 'AU', 'UD', 'UA', 'DU', 'AA', 'UU']);

const key = (item: Workspace) => JSON.stringify([item.deviceId, item.workspaceId]);

async function request<T>(url: string, action?: WorkspaceGitAction): Promise<T> {
  const response = await fetch(url, {
    cache: 'no-store',
    signal: AbortSignal.timeout(60_000),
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
  const item = workspace.value;
  if (!item) throw new Error('请选择项目');
  return request<WorkspaceGitResultPayload>(
    `/api/workspace-git/${encodeURIComponent(item.deviceId)}/${encodeURIComponent(item.workspaceId)}`, action,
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

async function readStatus() {
  snapshot.value = (await run({ action: 'status' })).snapshot;
}

function refresh() {
  return perform(async () => {
    clearStatus();
    const items = await request<Workspace[]>('/api/workspace-git');
    const active = workspace.value;
    workspaces.value = items;
    const next = items.find(item => active && key(item) === key(active))
      ?? items.find(item => item.workspaceId === props.workspaceId && item.deviceId === props.deviceId)
      ?? items[0];
    selection.value = next ? key(next) : '';
    if (next) await readStatus();
  });
}

function selectWorkspace() {
  return perform(async () => {
    clearStatus();
    if (workspace.value) await readStatus();
  });
}

function showDiff(path: string, staged: boolean) {
  return perform(async () => {
    diff.value = undefined;
    diffTitle.value = `${staged ? '已暂存' : '未暂存'} · ${path}`;
    diff.value = (await run({ action: 'diff', path, staged })).diff;
  });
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

onMounted(() => {
  dialog.value?.showModal();
  void refresh();
});
</script>

<template>
  <dialog ref="dialog" class="git-dialog" aria-label="项目 Git" @cancel.prevent="!busy && emit('close')">
    <header>
      <strong>项目 Git</strong>
      <button type="button" :disabled="busy" @click="emit('close')">关闭</button>
    </header>
    <div class="git-controls">
      <label v-if="workspaces.length">项目
        <select v-model="selection" :disabled="busy" @change="selectWorkspace">
          <option v-for="item in workspaces" :key="key(item)" :value="key(item)">
            {{ item.displayName }} · {{ item.deviceName }}
          </option>
        </select>
      </label>
      <button type="button" :disabled="busy" @click="refresh">刷新</button>
      <small v-if="busy" role="status">正在 Mac 上运行…</small>
    </div>
    <p v-if="!busy && !error && !workspaces.length">没有在线的已授权 Git 项目。请在 Mac 的「设置 → 工作区」授权 Git 仓库根目录。</p>
    <p v-if="notice" role="status">{{ notice }}</p>
    <p v-if="error" role="alert">{{ error }}</p>
    <template v-if="snapshot">
      <div class="git-controls">
        <strong>{{ snapshot.branch || '未知分支' }}</strong>
        <span v-if="snapshot.upstream">→ {{ snapshot.upstream }}</span>
        <small v-if="snapshot.ahead !== undefined && snapshot.behind !== undefined">
          领先 {{ snapshot.ahead }} · 落后 {{ snapshot.behind }}（上次 Fetch）
        </small>
        <template v-if="workspace?.access === 'write'">
          <button type="button" :disabled="busy || !target" @click="confirmation = 'pull'">Pull</button>
          <button type="button" :disabled="busy || !target" @click="confirmation = 'push'">Push</button>
        </template>
        <small v-else>仅查看</small>
      </div>
      <small v-if="workspace?.access === 'write' && !target">没有可用上游；请在终端配置后刷新。</small>
      <div v-if="confirmation" class="git-controls git-confirm">
        <span>{{ confirmation === 'pull' ? `${destination} → ${snapshot.branch}（仅快进）` : `${snapshot.branch} → ${destination}（不强制推送）` }}</span>
        <button type="button" :disabled="busy" @click="sync">确认 {{ confirmation === 'pull' ? 'Pull' : 'Push' }}</button>
        <button type="button" @click="confirmation = undefined">取消</button>
      </div>
      <p v-if="!snapshot.files.length && !snapshot.truncated">没有本地变更。</p>
      <ul v-if="snapshot.files.length" class="git-files">
        <li v-for="file in snapshot.files" :key="file.path">
          <code>{{ file.code }}</code>
          <span :title="file.path">{{ file.path }}</span>
          <small v-if="file.code === '??'">未跟踪</small>
          <small v-else-if="conflicts.has(file.code)">冲突 · 请在终端处理</small>
          <template v-else>
            <button v-if="file.code[0] !== '.'" type="button" :disabled="busy" @click="showDiff(file.path, true)">已暂存</button>
            <button v-if="file.code[1] !== '.'" type="button" :disabled="busy" @click="showDiff(file.path, false)">未暂存</button>
          </template>
        </li>
      </ul>
      <small v-if="snapshot.truncated">部分文件未显示。</small>
    </template>
    <section v-if="diff !== undefined">
      <strong>{{ diffTitle }}</strong>
      <pre>{{ diff || '没有文本差异。' }}</pre>
    </section>
  </dialog>
</template>

<style scoped>
.git-dialog { width: min(760px, calc(100vw - 24px)); max-height: 85dvh; padding: 16px; border: 1px solid; border-radius: 12px; color: CanvasText; background: Canvas; }
.git-dialog::backdrop { background: rgb(0 0 0 / 55%); }
header, .git-controls, li { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
header { justify-content: space-between; margin-bottom: 12px; }
.git-controls { margin: 8px 0; }
.git-controls label, select { max-width: 100%; }
.git-confirm { padding: 8px; border: 1px solid; border-radius: 6px; }
.git-files { padding: 0; margin: 8px 0; max-height: 30dvh; overflow: auto; }
li { padding: 5px 0; }
li span { flex: 1 1 140px; min-width: 0; overflow-wrap: anywhere; white-space: pre-wrap; }
section strong { overflow-wrap: anywhere; }
pre { overflow: auto; max-height: 40dvh; margin-bottom: 0; }
[role="alert"] { color: #d33; }
</style>
