<script setup lang="ts">
import { onBeforeUnmount, ref, watch } from 'vue';
import type { ToolUsageProvider, ToolUsageResultPayload, ToolUsageWindow } from '@termrelay/contracts';

interface Target { deviceId: string; name: string }
const targets = ref<Target[]>([]);
const deviceId = ref('');
const provider = ref<ToolUsageProvider>('codex');
const dialog = ref<HTMLDialogElement>();
const listing = ref(false);
const busy = ref(false);
const error = ref('');
const snapshot = ref<{ windows: ToolUsageWindow[]; fetchedAt: Date }>();
const lifetime = new AbortController();
const datetime = new Intl.DateTimeFormat(undefined, { dateStyle: 'medium', timeStyle: 'short' });
const percentage = new Intl.NumberFormat(undefined, { style: 'percent', maximumFractionDigits: 1 });

watch([deviceId, provider], () => { snapshot.value = undefined; error.value = ''; });

function open() {
  dialog.value?.showModal();
  if (!listing.value && !busy.value) void list();
}

async function request<T>(path: string, options?: RequestInit): Promise<T> {
  const response = await fetch(path, {
    ...options, cache: 'no-store', signal: AbortSignal.any([lifetime.signal, AbortSignal.timeout(45_000)]),
  });
  if (!response.ok) {
    const body: unknown = await response.json().catch(() => undefined);
    throw new Error(body && typeof body === 'object' && 'message' in body && typeof body.message === 'string'
      ? body.message : `用量请求失败（HTTP ${response.status}）`);
  }
  return response.json();
}

async function list() {
  listing.value = true;
  error.value = '';
  try {
    targets.value = await request<Target[]>('/api/tool-usage');
    if (!targets.value.some(target => target.deviceId === deviceId.value)) deviceId.value = targets.value[0]?.deviceId ?? '';
  } catch (issue) {
    if (!lifetime.signal.aborted) error.value = issue instanceof Error ? issue.message : '无法读取设备。';
  } finally { listing.value = false; }
}

async function refresh() {
  if (busy.value || listing.value || !deviceId.value) return;
  error.value = '';
  snapshot.value = undefined;
  busy.value = true;
  try {
    const result = await request<Omit<ToolUsageResultPayload, 'requestId'> & { windows?: ToolUsageWindow[] }>(
      `/api/tool-usage/${encodeURIComponent(deviceId.value)}/${provider.value}`,
      { method: 'POST', headers: { 'X-TermRelay-Usage': '1' } },
    );
    if (result.outcome === 'ok' && result.windows) {
      snapshot.value = { windows: result.windows, fetchedAt: new Date() };
    } else if (result.outcome === 'busy') {
      error.value = 'Mac 正在查询用量，请稍后重试。';
    } else if (result.outcome === 'missing_cli') {
      error.value = '此 Mac 找不到对应的 CLI，请检查工具配置。';
    } else {
      error.value = '无法读取额度，请检查 Mac 上的 CLI 登录状态和版本。';
    }
  } catch (issue) {
    if (!lifetime.signal.aborted) error.value = issue instanceof Error ? issue.message : '无法读取额度。';
  } finally { busy.value = false; }
}

onBeforeUnmount(() => lifetime.abort());
</script>

<template>
  <button type="button" aria-haspopup="dialog" @click="open">工具用量</button>
  <dialog ref="dialog" class="usage-dialog" aria-labelledby="tool-usage-title">
    <header class="usage-header">
      <div>
        <h2 id="tool-usage-title">工具用量</h2>
        <p>查看在线 Mac 上的 Codex 和 GitHub Copilot 账户额度。</p>
      </div>
      <button type="button" class="usage-close" aria-label="关闭工具用量" @click="dialog?.close()">×</button>
    </header>

    <div class="usage-body">
      <div v-if="targets.length" class="usage-controls">
        <label>
          Mac 设备
          <select v-model="deviceId" :disabled="listing || busy">
            <option v-for="target in targets" :key="target.deviceId" :value="target.deviceId">{{ target.name }}</option>
          </select>
        </label>
        <label>
          工具
          <select v-model="provider" :disabled="listing || busy">
            <option value="codex">Codex</option>
            <option value="copilot">GitHub Copilot</option>
          </select>
        </label>
      </div>

      <p v-if="error" class="usage-error" role="alert">{{ error }}</p>
      <div aria-live="polite">
        <p v-if="listing" class="usage-status">正在读取在线设备…</p>
        <p v-else-if="busy" class="usage-status">正在从 Mac 读取额度…</p>
        <p v-else-if="!targets.length && !error" class="usage-status">暂无在线 Mac。请启动 Mac App 并连接到 TermRelay。</p>
        <template v-else-if="snapshot">
          <p v-if="!snapshot.windows.length" class="usage-status">服务商没有返回可显示的额度。</p>
          <div v-else class="usage-windows">
            <div v-for="window in snapshot.windows" :key="window.id" class="usage-window">
              <div class="usage-window-heading">
                <strong>{{ window.title }}</strong>
                <span v-if="window.unlimited">不限量</span>
                <span v-else-if="window.remainingPercent !== undefined">
                  剩余 {{ percentage.format(window.remainingPercent / 100) }}
                </span>
              </div>
              <progress v-if="!window.unlimited && window.remainingPercent !== undefined"
                :value="window.remainingPercent" max="100" :aria-label="`${window.title}剩余额度`" />
              <small v-if="window.requests">已用 {{ window.requests.used.toLocaleString() }} / {{ window.requests.included.toLocaleString() }} 次请求</small>
              <small v-if="window.resetsAt">重置时间 {{ datetime.format(new Date(window.resetsAt)) }}</small>
              <small v-else-if="window.resetDay">重置日期 {{ window.resetDay }}</small>
              <small v-else-if="!window.unlimited">服务商未提供重置时间</small>
            </div>
          </div>
          <small class="usage-timestamp">查询时间 {{ datetime.format(snapshot.fetchedAt) }}</small>
        </template>
      </div>
    </div>

    <footer class="usage-actions">
      <button type="button" :disabled="listing || busy" @click="list">刷新设备</button>
      <button type="button" class="usage-primary" :disabled="listing || busy || !deviceId" @click="refresh">
        {{ busy ? '查询中…' : snapshot ? '刷新额度' : '查询额度' }}
      </button>
    </footer>
  </dialog>
</template>

<style scoped>
.usage-dialog {
  width: min(520px, calc(100vw - 32px));
  max-height: calc(100dvh - 32px);
  margin: auto;
  padding: 0;
  border: 1px solid #344251;
  border-radius: 14px;
  color: #dce6ef;
  background: #10171e;
  color-scheme: dark;
  box-shadow: 0 24px 72px #0009;
}
.usage-dialog::backdrop { background: #060a10b8; }
.usage-header, .usage-body, .usage-actions { padding-inline: clamp(16px, 5vw, 24px); }
.usage-header { display: flex; align-items: flex-start; justify-content: space-between; gap: 16px; padding-block: 22px 18px; }
.usage-header h2 { margin: 0 0 6px; font-size: 20px; }
.usage-header p, .usage-status, .usage-window small, .usage-timestamp { color: #a3b1bf; font-size: 13px; line-height: 1.55; }
.usage-header p, .usage-status { margin: 0; }
.usage-body { display: grid; gap: 16px; }
.usage-body > div:empty { display: none; }
.usage-controls { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); gap: 12px; }
.usage-controls label { display: grid; gap: 6px; min-width: 0; color: #b9c5d0; font-size: 13px; }
.usage-dialog button, .usage-dialog select {
  min-height: 38px;
  padding: 6px 12px;
  border: 1px solid #344251;
  border-radius: 8px;
  color: inherit;
  background: #19222c;
  font: inherit;
  font-size: 13px;
}
.usage-dialog button { cursor: pointer; }
.usage-dialog button:hover:not(:disabled) { border-color: #72e0a5; }
.usage-dialog :is(button, select):focus-visible { outline: 2px solid #72e0a5; outline-offset: 3px; }
.usage-dialog :disabled { opacity: .5; cursor: default; }
.usage-dialog .usage-close { display: grid; place-items: center; flex: 0 0 38px; padding: 0; font-size: 22px; line-height: 1; }
.usage-status, .usage-error { padding: 12px 14px; border-radius: 8px; background: #171f28; }
.usage-error { margin: 0; color: #ffb4b4; background: #2b1c24; font-size: 13px; }
.usage-windows { display: grid; gap: 10px; }
.usage-window { display: grid; gap: 6px; padding: 14px; border: 1px solid #273744; border-radius: 10px; background: #151f28; }
.usage-window-heading { display: flex; justify-content: space-between; gap: 4px 12px; flex-wrap: wrap; font-size: 14px; }
.usage-window-heading span { color: #83e5ae; font-variant-numeric: tabular-nums; }
.usage-window progress { width: 100%; height: 8px; margin: 4px 0; accent-color: #72e0a5; }
.usage-timestamp { display: block; margin-top: 10px; }
.usage-actions { display: flex; justify-content: flex-end; gap: 8px; padding-block: 16px; margin-top: 18px; border-top: 1px solid #273744; }
.usage-actions .usage-primary { background: #72e0a5; border-color: #72e0a5; color: #0b2015; font-weight: 650; }
.usage-actions .usage-primary:hover:not(:disabled) { background: #91edba; }
@media (max-width: 420px) {
  .usage-controls { grid-template-columns: minmax(0, 1fr); }
  .usage-dialog button, .usage-dialog select { min-height: 44px; }
}
</style>
