<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref, watch } from 'vue';
import type { ToolUsageProvider, ToolUsageResultPayload, ToolUsageWindow } from '@termrelay/contracts';

interface Target { deviceId: string; name: string }
const targets = ref<Target[]>([]);
const deviceId = ref('');
const provider = ref<ToolUsageProvider>('codex');
const listing = ref(true);
const busy = ref(false);
const error = ref('');
const snapshot = ref<{ windows: ToolUsageWindow[]; fetchedAt: Date }>();
const lifetime = new AbortController();
const datetime = new Intl.DateTimeFormat(undefined, { dateStyle: 'medium', timeStyle: 'short' });
const percentage = new Intl.NumberFormat(undefined, { style: 'percent', maximumFractionDigits: 1 });

watch([deviceId, provider], () => { snapshot.value = undefined; error.value = ''; });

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

onMounted(() => void list());
onBeforeUnmount(() => lifetime.abort());
</script>

<template>
  <section class="settings-card tool-usage-settings">
    <div class="settings-heading">
      <div><h2>工具用量</h2><p>查询 Mac 本机 CLI 的账户额度，不发送提示词。</p></div>
      <button type="button" :disabled="listing || busy" @click="list">刷新设备</button>
    </div>
    <p v-if="error" class="settings-error" role="alert">{{ error }}</p>
    <p v-if="listing" class="settings-empty" role="status">正在读取在线设备…</p>
    <p v-else-if="!targets.length && !error" class="settings-empty">暂无在线 Mac。请启动 Mac App，并确认它已连接到此 TermRelay Server。</p>
    <template v-else-if="targets.length">
      <div class="usage-controls">
        <label>设备
          <select v-model="deviceId" :disabled="busy">
            <option v-for="target in targets" :key="target.deviceId" :value="target.deviceId">{{ target.name }}</option>
          </select>
        </label>
        <label>工具
          <select v-model="provider" :disabled="busy">
            <option value="codex">Codex</option>
            <option value="copilot">GitHub Copilot</option>
          </select>
        </label>
        <button type="button" :disabled="busy" @click="refresh">{{ busy ? '查询中…' : '刷新额度' }}</button>
      </div>
      <template v-if="snapshot">
        <p v-if="!snapshot.windows.length" class="settings-empty">服务商没有返回可显示的额度。</p>
        <div v-for="window in snapshot.windows" :key="window.id" class="usage-window">
          <strong>{{ window.title }}</strong>
          <span v-if="window.unlimited">不限量</span>
          <template v-else-if="window.remainingPercent !== undefined">
            <span>剩余 {{ percentage.format(window.remainingPercent / 100) }}</span>
            <progress :value="window.remainingPercent" max="100" :aria-label="`${window.title}剩余百分比`" />
          </template>
          <small v-if="window.requests">已用 {{ window.requests.used.toLocaleString() }} / {{ window.requests.included.toLocaleString() }} 次请求</small>
          <small v-if="window.resetsAt">重置：{{ datetime.format(new Date(window.resetsAt)) }}</small>
          <small v-else-if="window.resetDay">重置日期：{{ window.resetDay }}</small>
          <small v-else-if="!window.unlimited">服务商未提供重置时间</small>
        </div>
        <small>查询时间：{{ datetime.format(snapshot.fetchedAt) }}</small>
      </template>
    </template>
  </section>
</template>

<style scoped>
.settings-heading { display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; margin-bottom: 18px; }
.settings-heading h2 { font-size: 15px; }
.settings-heading p, .settings-empty, small { color: #91a0ae; font-size: 13px; }
.settings-error { color: #ffb4b4; margin-bottom: 12px; }
.usage-controls { display: flex; align-items: end; gap: 10px; flex-wrap: wrap; }
.usage-controls label, .usage-window { display: grid; gap: 5px; min-width: 0; }
button, select { min-height: 40px; padding: 6px 12px; border: 1px solid #344251; border-radius: 7px; color: inherit; background: #19222c; }
button:disabled, select:disabled { opacity: .5; }
select { max-width: 100%; }
.usage-window { margin-block: 12px; }
.usage-window progress { width: 100%; }
</style>
