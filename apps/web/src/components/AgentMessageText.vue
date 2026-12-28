<script setup lang="ts">
import { computed } from 'vue';
import { isAgentMarkdown, renderAgentMarkdown } from '../agent-markdown';

const props = defineProps<{ text: string; markdown: boolean; streaming?: boolean | undefined; bounded?: boolean }>();
const rendered = computed(() => {
  if (!props.markdown || (props.streaming && props.text.length >= 4096)
    || (props.bounded && props.text.length > 8192) || !isAgentMarkdown(props.text)) return;
  const html = renderAgentMarkdown(props.text, undefined, !props.streaming);
  if (props.bounded && (html.match(/<[a-z]/gi)?.length ?? 0) > 160) return;
  return html;
});
</script>

<template>
  <div v-if="rendered !== undefined" class="agent-markdown" v-html="rendered" />
  <p v-else>{{ text }}</p>
</template>
