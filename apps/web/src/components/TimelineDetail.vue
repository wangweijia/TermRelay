<script setup lang="ts">
import { onBeforeUnmount, ref, watch } from 'vue';
import type { SessionEventRecord, ToolEventPayload } from '../types';

const props = defineProps<{ sessionId: string; from: number; to: number; field: string }>();
const content = ref('');
type Position = { seq: number; offset: number };
const pages = ref<Position[]>([]);
const cursor = ref<Position>({ seq: props.from, offset: 0 });
const loading = ref(false);
const error = ref('');
let request: AbortController | undefined;

function close(): void {
  request?.abort();
  content.value = '';
  pages.value = [];
  cursor.value = { seq: props.from, offset: 0 };
  loading.value = false;
  error.value = '';
}
watch([() => props.sessionId, () => props.from, () => props.field], close);
onBeforeUnmount(close);

async function expand(previous = false): Promise<void> {
  const start = previous ? pages.value.at(-2)! : cursor.value;
  const controller = new AbortController();
  request = controller;
  loading.value = true;
  error.value = '';
  try {
    let { seq: next, offset } = start;
    let text = '';
    const end = Math.min(next + 64, props.to + 1);
    segment: while (next < end && text.length < 65536) {
      const limit = Math.min(8, end - next);
      const response = await fetch(`/api/sessions/${encodeURIComponent(props.sessionId)}/events?afterSeq=${next - 1}&limit=${limit}`,
        { signal: controller.signal });
      if (!response.ok) throw new Error(`读取内容失败 (${response.status})`);
      const events = await response.json() as SessionEventRecord[];
      if (controller.signal.aborted) return;
      if (!events.length || events[0]?.seq !== next) throw new Error('内容已过期或不再可用。');
      for (const event of events) {
        if (event.seq !== next || next >= end) throw new Error('内容不完整，请刷新会话。');
        const payload = event.payload as unknown as ToolEventPayload;
        const value = payload.data?.[props.field];
        if (typeof value === 'string') {
          let stop = Math.min(value.length, offset + 65536 - text.length);
          if (stop < value.length && /[\uD800-\uDBFF]/.test(value.charAt(stop - 1))) stop--;
          text += value.slice(offset, stop);
          if (stop < value.length) {
            offset = stop;
            break segment;
          }
        }
        offset = 0;
        next++;
        if (text.length >= 65536) break;
      }
    }
    content.value = text;
    if (previous) pages.value.pop();
    else pages.value.push(start);
    cursor.value = { seq: next, offset };
  } catch (reason) {
    if (!controller.signal.aborted) error.value = reason instanceof Error ? reason.message : '读取内容失败';
  } finally {
    if (!controller.signal.aborted) loading.value = false;
  }
}
</script>

<template>
  <pre v-if="content">{{ content }}</pre>
  <button v-if="pages.length > 1" type="button" :disabled="loading" @click="expand(true)">上一段</button>
  <button v-if="cursor.seq <= to" type="button" :disabled="loading" @click="expand()">
    {{ loading ? '加载中…' : pages.length ? '下一段' : '展开完整内容' }}
  </button>
  <button v-if="pages.length" type="button" @click="close">收起</button>
  <p v-if="error" role="alert">{{ error }}</p>
</template>
