<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import type { SessionStartPayload } from '@termrelay/contracts';
import { createUuid } from '../uuid';
import { useRelayStore } from '../stores/relay';

interface Target {
  deviceId: string;
  workspaceId: string;
  displayName: string;
  launchOptions: { toolKey: string; runtimeMode: 'pty' | 'acp' }[];
}
interface Submission extends SessionStartPayload { requestId: string; deviceId: string }
interface Result {
  id: string;
  status: 'pending' | 'accepted' | 'completed' | 'failed' | 'unknown';
  message: string | null;
}

const emit = defineEmits<{ created: [sessionId: string] }>();
const relay = useRelayStore();
const targets = ref<Target[]>([]);
const targetId = ref('');
const optionKey = ref('');
const name = ref('');
const subdirectory = ref('');
const subdirectories = ref<string[]>([]);
const directoryLoading = ref(false);
const directoryError = ref('');
const directoryRefresh = ref(0);
const pathParts = computed(() => subdirectory.value ? subdirectory.value.split('/') : []);
const newFolder = ref('');
const busy = ref(false);
const error = ref<string>();
const result = ref<Result>();
const pending = ref<Submission>();
const storageKey = 'termrelay.session-start.pending.v1';
const target = computed(() => targets.value.find(t => `${t.deviceId}/${t.workspaceId}` === targetId.value));
const selectedOption = computed(() => target.value?.launchOptions.find(o => `${o.toolKey}/${o.runtimeMode}` === optionKey.value));
const labels: Record<Result['status'], string> = {
  pending: '等待设备创建', accepted: '设备正在启动', completed: '会话已创建', failed: '创建失败', unknown: '创建结果未知',
};
let timer: number | undefined;
let disposed = false;

watch(target, value => { optionKey.value = value?.launchOptions[0] ? `${value.launchOptions[0].toolKey}/${value.launchOptions[0].runtimeMode}` : ''; });
watch(targetId, () => {
  subdirectory.value = '';
  newFolder.value = '';
}, { flush: 'sync' });

async function request<T>(url: string, options?: RequestInit): Promise<T> {
  const response = await fetch(url, options);
  if (!response.ok) {
    const body: unknown = await response.json().catch(() => undefined);
    const message = body && typeof body === 'object' && 'message' in body ? String(body.message) : `HTTP ${response.status}`;
    throw new Error(message);
  }
  return response.json() as Promise<T>;
}

watch([targetId, subdirectory, () => !!pending.value, directoryRefresh], async ([, path, hasPending], _, onCleanup) => {
  subdirectories.value = [];
  directoryError.value = '';
  directoryLoading.value = false;
  const item = target.value;
  if (!item || hasPending) return;
  const controller = new AbortController();
  onCleanup(() => controller.abort());
  directoryLoading.value = true;
  const base = `/api/session-starts/targets/${encodeURIComponent(item.deviceId)}/${encodeURIComponent(item.workspaceId)}/directories`;
  try {
    const data = await request<{ subdirectories: string[] }>(base, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, signal: controller.signal,
      body: JSON.stringify(path ? { subdirectory: path } : {}),
    });
    if (!controller.signal.aborted) subdirectories.value = data.subdirectories;
  } catch (failure) {
    if (!controller.signal.aborted) directoryError.value = failure instanceof Error ? failure.message : String(failure);
  } finally {
    if (!controller.signal.aborted) directoryLoading.value = false;
  }
});

function canUseDirectory(): boolean {
  return !subdirectory.value || (!directoryLoading.value && !directoryError.value);
}

const canCreate = computed(() => !!selectedOption.value && !busy.value && canUseDirectory());

async function refreshTargets(): Promise<void> {
  try {
    targets.value = await request<Target[]>('/api/session-starts/targets');
    if (!targets.value.some(t => `${t.deviceId}/${t.workspaceId}` === targetId.value)) {
      const first = targets.value[0];
      targetId.value = first ? `${first.deviceId}/${first.workspaceId}` : '';
    }
    directoryRefresh.value++;
  } catch (failure) { error.value = String(failure); }
}

async function applyResult(value: Result): Promise<void> {
  result.value = value;
  if (value.status === 'completed') {
    await relay.refreshSessions();
    window.localStorage.removeItem(storageKey);
    pending.value = undefined;
    emit('created', value.id);
  } else if (value.status === 'failed') {
    error.value = `创建失败：${value.message ?? '设备未能启动会话，请检查本机配置和日志'}`;
    window.localStorage.removeItem(storageKey);
    pending.value = undefined;
  } else if (!disposed && value.status !== 'unknown') {
    timer = window.setTimeout(() => void query(), 1000);
  }
}

async function query(): Promise<void> {
  if (!pending.value || busy.value || disposed) return;
  if (timer !== undefined) window.clearTimeout(timer);
  busy.value = true;
  error.value = undefined;
  try {
    await applyResult(await request<Result>(`/api/session-starts/${pending.value.requestId}`));
  } catch (failure) {
    error.value = `无法确认创建结果：${String(failure)}。保留原请求 ID，请查询或重新提交同一请求，不要重复新建。`;
  } finally { busy.value = false; }
}

async function submit(): Promise<void> {
  if (busy.value) return;
  busy.value = true;
  error.value = undefined;
  try {
    if (!pending.value) {
      const selected = selectedOption.value;
      if (!target.value || !selected) throw new Error('请选择已授权的在线设备、工作区和工具');
      if (!canUseDirectory()) throw new Error('请先确认所选目录可打开。');
      const relative = subdirectory.value;
      const folder = newFolder.value.trim();
      if (folder && (/[\/\\\0]/u.test(folder) || folder === '.' || folder === '..')) {
        throw new Error('请输入单个有效的文件夹名称，不能包含 /、\\ 或使用 .、..。');
      }
      const submission: Submission = {
        requestId: createUuid(), deviceId: target.value.deviceId, workspaceId: target.value.workspaceId,
        ...selected, ...(selected.runtimeMode === 'pty' ? { rows: 24, columns: 80 } : {}),
        ...(name.value.trim() ? { displayName: name.value.trim() } : {}),
        ...(relative ? { subdirectory: relative } : {}),
        ...(folder ? { newFolder: folder } : {}),
      };
      window.localStorage.setItem(storageKey, JSON.stringify(submission));
      pending.value = submission;
    }
    await applyResult(await request<Result>('/api/session-starts', {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(pending.value),
    }));
  } catch (failure) {
    error.value = String(failure);
  } finally { busy.value = false; }
}

function acknowledgeUnknown(): void {
  if (!window.confirm('请先核实会话列表。放下此请求不会取消设备上的启动或进程，继续新建可能产生另一个会话。')) return;
  try {
    window.localStorage.removeItem(storageKey);
    pending.value = undefined;
    result.value = undefined;
    error.value = undefined;
  } catch (failure) { error.value = String(failure); }
}

onMounted(async () => {
  try {
    const saved = window.localStorage.getItem(storageKey);
    if (saved) {
      const value: unknown = JSON.parse(saved);
      if (!value || typeof value !== 'object' || !('requestId' in value) || typeof value.requestId !== 'string'
        || !/^[0-9a-f-]{36}$/iu.test(value.requestId) || !('deviceId' in value) || typeof value.deviceId !== 'string'
        || !('workspaceId' in value) || typeof value.workspaceId !== 'string'
        || !('toolKey' in value) || typeof value.toolKey !== 'string'
        || ('subdirectory' in value && typeof value.subdirectory !== 'string')
        || ('newFolder' in value && typeof value.newFolder !== 'string')
        || !('runtimeMode' in value) || !['pty', 'acp'].includes(String(value.runtimeMode))
        || (value.runtimeMode === 'pty' && (!('rows' in value) || typeof value.rows !== 'number'
          || !('columns' in value) || typeof value.columns !== 'number'))) throw new Error('本地创建请求无法读取；请先核实会话列表并清理浏览器中的待处理请求');
      pending.value = value as Submission;
      await query();
    }
  } catch (failure) { error.value = String(failure); busy.value = true; }
  await refreshTargets();
});
onBeforeUnmount(() => { disposed = true; if (timer !== undefined) window.clearTimeout(timer); });
</script>

<template>
  <section class="session-start-panel">
    <h2>远程创建会话</h2>
    <p v-if="error" role="alert">{{ error }}</p>
    <div v-if="!pending" class="creation-layout">
      <section class="directory-pane" aria-label="工作目录">
        <label>设备 / 工作区
          <select v-model="targetId" :disabled="busy">
            <option v-for="item in targets" :key="`${item.deviceId}/${item.workspaceId}`" :value="`${item.deviceId}/${item.workspaceId}`">
              {{ relay.devices.find(d => d.id === item.deviceId)?.name ?? item.deviceId }} · {{ item.displayName }}
            </option>
          </select>
        </label>
        <template v-if="target">
          <nav class="directory-path" aria-label="当前目录">
            <button type="button" :disabled="busy || !subdirectory" @click="subdirectory = ''" :aria-current="subdirectory ? undefined : 'location'">
              {{ target.displayName }}
            </button>
            <template v-for="(part, index) in pathParts" :key="index">
              <span aria-hidden="true">/</span>
              <button type="button" :disabled="busy || index === pathParts.length - 1"
                :aria-current="index === pathParts.length - 1 ? 'location' : undefined"
                @click="subdirectory = pathParts.slice(0, index + 1).join('/')">{{ part }}</button>
            </template>
          </nav>
          <div :key="subdirectory" class="directory-list" :aria-busy="directoryLoading">
            <button v-if="subdirectory" type="button" class="directory-row" :disabled="busy"
              @click="subdirectory = pathParts.slice(0, -1).join('/')">↑ 上一级</button>
            <p v-if="directoryLoading" role="status">正在读取目录…</p>
            <template v-else-if="directoryError">
              <p role="alert">{{ directoryError }}</p>
              <button type="button" :disabled="busy" @click="directoryRefresh++">重试</button>
            </template>
            <p v-else-if="!subdirectories.length">当前目录没有可选子目录。</p>
            <ul v-else>
              <li v-for="directory in subdirectories" :key="directory">
                <button type="button" class="directory-row" :disabled="busy"
                  @click="subdirectory = [...pathParts, directory].join('/')">
                  <span>{{ directory }}</span><span aria-hidden="true">›</span>
                </button>
              </li>
            </ul>
          </div>
        </template>
        <p v-else>没有已授权的在线工作区。</p>
        <button type="button" :disabled="busy" @click="refreshTargets">刷新可用工作区</button>
      </section>
      <div class="creation-form">
        <p v-if="target" class="selected-directory"><strong>启动目录</strong> {{ [target.displayName, ...pathParts, newFolder.trim()].filter(Boolean).join(' / ') }}</p>
        <label>新建文件夹（可选）
          <input v-model="newFolder" maxlength="255" placeholder="例如 my-app" :disabled="busy">
        </label>
        <p>留空直接使用所选目录。填写后会在所选目录下新建文件夹。</p>
        <label>工具 / 模式
          <select v-model="optionKey" :disabled="busy">
            <option v-for="option in target?.launchOptions ?? []" :key="`${option.toolKey}/${option.runtimeMode}`" :value="`${option.toolKey}/${option.runtimeMode}`">
              {{ option.toolKey }} · {{ option.runtimeMode.toUpperCase() }}
            </option>
          </select>
        </label>
        <label>会话名称（可选）<input v-model="name" maxlength="128" :disabled="busy"></label>
        <button type="button" :disabled="!canCreate" @click="submit">{{ busy ? '提交中…' : '在此创建会话' }}</button>
      </div>
    </div>
    <template v-else>
      <strong>{{ result ? labels[result.status] : '请求已保存，等待确认' }}</strong>
      <p>{{ result?.message }}</p>
      <p v-if="pending.subdirectory">子目录：{{ pending.subdirectory }}</p>
      <p v-if="pending.newFolder">新建文件夹：{{ pending.newFolder }}</p>
      <code>{{ pending.requestId }}</code>
      <p>相同请求只创建一次。超时、断线不代表进程停止，也不会自动重新执行。</p>
      <button type="button" :disabled="busy" @click="query">查询原请求</button>
      <button type="button" :disabled="busy" @click="submit">重新提交同一请求</button>
      <button type="button" :disabled="busy" @click="acknowledgeUnknown">已核实，放下此请求</button>
    </template>
  </section>
</template>

<style scoped>
.session-start-panel { display: grid; gap: 14px; padding: 18px; overflow-wrap: anywhere; max-height: 100%; overflow-y: auto; }
.session-start-panel h2, .session-start-panel p { margin: 0; }
.session-start-panel label { display: grid; gap: 6px; }
.session-start-panel select, .session-start-panel input { width: 100%; min-width: 0; padding: 10px; color: inherit; background: var(--panel-bg, #171b24); border: 1px solid #495162; border-radius: 6px; }
.session-start-panel [role="alert"] { color: #f59e9e; }
.creation-layout { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1.16fr); gap: 18px; }
.directory-pane, .creation-form { display: grid; align-content: start; gap: 10px; min-width: 0; }
.directory-path { display: flex; align-items: center; flex-wrap: wrap; gap: 4px; }
.directory-path button { min-width: 0; max-width: 100%; text-align: left; overflow-wrap: anywhere; }
.directory-path [aria-current] { opacity: 1; color: inherit; border-color: transparent; }
.directory-list { min-height: 120px; max-height: min(40dvh, 320px); overflow-y: auto; display: grid; align-content: start;
  background: var(--panel-bg, #171b24); border: 1px solid #495162; border-radius: 8px; }
.directory-list p, .directory-list > button:not(.directory-row) { margin: 8px; }
.directory-list ul { margin: 0; padding: 0; list-style: none; }
.directory-row { display: flex; justify-content: space-between; gap: 8px; text-align: left; min-height: 40px; width: 100%;
  min-width: 0; border: 0; border-radius: 0; background: transparent; }
.directory-row span { overflow-wrap: anywhere; min-width: 0; }
.directory-row:hover { background: rgb(140 166 192 / 16%); }
.selected-directory { padding: 8px 10px; border-radius: 6px; background: var(--panel-bg, #171b24); }
.selected-directory strong { display: block; }
@media (max-width: 560px) {
  .creation-layout { grid-template-columns: minmax(0, 1fr); }
  .directory-list { min-height: 72px; max-height: 28dvh; }
}
</style>
