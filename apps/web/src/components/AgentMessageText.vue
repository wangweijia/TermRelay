<script setup lang="ts">
import { computed } from 'vue';
import { isAgentMarkdown, renderAgentMarkdown } from '../agent-markdown';

const props = defineProps<{ text: string; markdown: boolean; streaming?: boolean | undefined }>();
const rendered = computed(() =>
  props.markdown && (!props.streaming || props.text.length < 4096) && isAgentMarkdown(props.text)
    ? renderAgentMarkdown(props.text, undefined, !props.streaming)
    : undefined,
);
</script>

<template>
  <div v-if="rendered !== undefined" class="agent-markdown" v-html="rendered" />
  <p v-else>{{ text }}</p>
</template>
