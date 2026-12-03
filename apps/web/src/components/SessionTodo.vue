<script setup lang="ts">
import type { SessionTodoPayload, ToolTodoUpdatePayload } from '@termrelay/contracts';

defineProps<{
  todo: SessionTodoPayload;
  interactive: boolean;
  turnActive: boolean;
}>();
const emit = defineEmits<{ updateTodo: [update: ToolTodoUpdatePayload] }>();
const pauseLabels = { failed: '上一轮执行失败', interrupted: '上一轮已中断', unknown: '上一轮结果待核实' };
</script>

<template>
  <section class="session-todo" aria-label="会话待办">
    <div class="session-todo-heading">
      <strong>待办 {{ todo.pending.length }}</strong>
      <template v-if="todo.pauseReason">
        <span>{{ pauseLabels[todo.pauseReason] }}</span>
        <button type="button" :disabled="!interactive || turnActive" @click="emit('updateTodo', { action: 'resume' })">
          {{ todo.pending.length ? '继续执行待办' : '清除暂停' }}
        </button>
      </template>
    </div>
    <div v-if="todo.running" class="session-todo-running">
      <span>{{ interactive ? '正在执行' : '执行状态待确认' }}</span>
      <div :title="todo.running.text">{{ todo.running.text }}</div>
    </div>
    <div v-else-if="turnActive" class="session-todo-running"><span>当前轮次进行中</span></div>
    <ol v-if="todo.pending.length" class="session-todo-items">
      <li v-for="(item, index) in todo.pending" :key="item.id">
        <div>
          <span :title="item.text">{{ item.text }}</span>
          <button type="button" :aria-label="`删除待办 ${index + 1}`" :disabled="!interactive"
            @click="emit('updateTodo', { action: 'remove', id: item.id })">删除</button>
        </div>
      </li>
    </ol>
  </section>
</template>

<style scoped>
.session-todo { display: grid; gap: 6px; min-width: 0; padding: 8px 10px; border: 1px solid #344251; border-radius: 7px; background: #121a22; color: #c8d2dc; font-size: 12px; }
.session-todo-heading, .session-todo-running, .session-todo-items li > div { display: flex; align-items: center; gap: 8px; }
.session-todo-heading, .session-todo-running { flex-wrap: wrap; }
.session-todo-heading strong { margin-inline-end: auto; }
.session-todo-heading span, .session-todo-running span { color: #9ba9b7; }
.session-todo-items { margin: 0; padding-inline-start: 20px; }
.session-todo-items li { padding-block: 4px; border-top: 1px solid #27313d; }
.session-todo-items button { flex: 0 0 auto; margin-inline-start: auto; }
.session-todo-running div, .session-todo-items li span { min-width: 0; white-space: pre-wrap; overflow-wrap: anywhere; }
.session-todo.inline-todo .session-todo-items { max-height: 110px; overflow-y: auto; }
.session-todo.inline-todo .session-todo-running div, .session-todo.inline-todo .session-todo-items li span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
</style>
