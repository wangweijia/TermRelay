<script setup lang="ts">
import type { TurnReceipt } from '../turn-confirmation';
import { useVirtualizer } from '@tanstack/vue-virtual';
import { computed, nextTick, onActivated, onDeactivated, onMounted, onBeforeUnmount, reactive, ref, shallowRef, watch } from 'vue';
import { mountedRange } from '../timeline-window';
import TimelineDetail from './TimelineDetail.vue';
import type { SessionEventRecord, ToolEventPayload } from '../types';
import { localPreviewPath } from '../agent-markdown';
import AgentMessageText from './AgentMessageText.vue';
import { approvalPresentation, decisionLabels, type ApprovalDecision as Decision } from '../approval-presentation';
import FilePreview from './FilePreview.vue';
import ChatAttachmentCard from './ChatAttachmentCard.vue';
import SessionTodo from './SessionTodo.vue';
import { attachmentAccept, attachmentMetadata, transferAttachment, uploadAttachment } from '../attachments';
import type { AttachmentMetadata, SessionTodoPayload, ToolTodoUpdatePayload } from '@termrelay/contracts';

type TimelineItem = { id: string; kind: string; data: Record<string, unknown>; text?: string; resolved?: boolean; decision?: unknown; sourceId?: string; turnId?: string; isStreaming?: boolean };
type ConfigOption = { id: string; name: string; currentValue: string; choices: { value: string; name: string }[] };
type SendShortcut = 'commandEnter' | 'controlEnter' | 'optionEnter' | 'shiftEnter';

const sendShortcutStorageKey = 'termrelay.acpSendShortcut';
const MAX_COMMAND_TEXT = 200_000;
const MAX_STREAMING_TEXT = 1_000_000;
const HISTORY_TRIGGER_MOUSE_PX = 72;
const HISTORY_TRIGGER_TOUCH_PX = 112;
const shortcutOptions: { value: SendShortcut; label: string }[] = [
  { value: 'commandEnter', label: '⌘ + 回车' },
  { value: 'controlEnter', label: '⌃ + 回车' },
  { value: 'optionEnter', label: '⌥ + 回车' },
  { value: 'shiftEnter', label: '⇧ + 回车' },
];

const props = withDefaults(defineProps<{
  sessionId: string;
  events: SessionEventRecord[];
  configuration?: SessionEventRecord;
  configurationUpdating?: boolean;
  sessionTurnActive?: boolean;
  desktop?: boolean;
  readingHistory?: boolean;
  latestSeq?: number;
  pendingRequests?: SessionEventRecord[];
  replyTurnId?: string;
  replyToTurn?: (sessionId: string, turnId: string, text: string) => TurnReceipt | undefined;
  interactive: boolean;
  sendTurn: (text: string, attachments?: string[], useTodo?: boolean) => TurnReceipt | undefined;
  turnReceipts?: TurnReceipt[];
  checkTurnStatus?: () => Promise<void>;
  external?: boolean;
  shortcutEnabled?: boolean;
  scrollRevision?: number;
  hasOlder?: boolean;
  loadingOlder?: boolean;
  autoApprovePolicy?: number;
  autoApproveUpdating?: boolean;
  todo?: SessionTodoPayload;
  todoInSidebar?: boolean;
}>(), {
  turnReceipts: () => [],
  shortcutEnabled: true,
  scrollRevision: 0,
  hasOlder: false,
  loadingOlder: false,
  autoApprovePolicy: 0,
  autoApproveUpdating: false,
});
const emit = defineEmits<{
  interrupt: [];
  loadOlder: [];
  loadNewer: [];
  jumpLatest: [];
  readingAway: [away: boolean];
  resolveApproval: [approvalId: string, turnId: string, decision: Decision];
  resolveUserInput: [requestId: string, turnId: string, answers: Record<string, string[]>];
  setAutoApprove: [policy: number];
  setConfiguration: [id: string, value: string];
  updateTodo: [update: ToolTodoUpdatePayload];
}>();
const prompt = ref('');
type DraftAttachment = { metadata: AttachmentMetadata; file: File; progress: number; state: 'uploading' | 'ready' | 'failed'; preview?: string };
const draftAttachments = ref<DraftAttachment[]>([]);
const attachmentError = ref('');
const attachmentsSupported = ref(false);
watch(() => [props.sessionId, props.interactive] as const, async ([sessionId]) => {
  try {
    const response = await fetch(`/api/sessions/${encodeURIComponent(sessionId)}/attachments`);
    if (response.ok) attachmentsSupported.value = (await response.json() as { supported?: boolean }).supported === true;
  } catch { /* Text chat remains available when capability lookup fails. */ }
}, { immediate: true });
let draftRevision = 0;
const submittedAttachmentIds = new Set<string>();
const submission = shallowRef<{ commandId: string; revision: number }>();
const modelSubmission = shallowRef<{ commandId: string; value: string }>();
watch([prompt, () => draftAttachments.value.map(item => item.metadata.id).join(',')], () => { draftRevision += 1; }, { flush: 'sync' });
const sending = computed(() => props.turnReceipts.some(item => item.sessionId === props.sessionId && item.state === 'waiting'));
watch(() => props.turnReceipts.map(item => `${item.commandId}:${item.state}`).join(','), () => {
  const model = modelSubmission.value;
  if (model && props.turnReceipts.some(item => item.commandId === model.commandId && item.state === 'confirmed')) {
    modelSubmission.value = undefined;
    if (manualModel.value === model.value) manualModel.value = '';
  }
  const sent = submission.value;
  if (!sent || !props.turnReceipts.some(item => item.commandId === sent.commandId && item.state === 'confirmed')) return;
  submission.value = undefined;
  if (draftRevision !== sent.revision) return;
  prompt.value = '';
  for (const item of draftAttachments.value) if (item.preview) URL.revokeObjectURL(item.preview);
  draftAttachments.value = [];
  attachmentError.value = '';
});
const hasUnconfirmedTurn = computed(() => props.turnReceipts.some(item => item.sessionId === props.sessionId && item.state === 'unknown'));
const fileInput = ref<HTMLInputElement>();
const uploadController = new AbortController();
const uploading = computed(() => draftAttachments.value.some(item => item.state === 'uploading'));
onBeforeUnmount(() => {
  uploadController.abort();
  for (const item of draftAttachments.value) if (item.preview) URL.revokeObjectURL(item.preview);
});
async function addFiles(files: File[]): Promise<void> {
  if (!props.interactive || props.external || sending.value || !attachmentsSupported.value) return;
  attachmentError.value = '';
  for (const file of files) {
    if (draftAttachments.value.length >= 8) { attachmentError.value = '每条消息最多 8 个附件'; break; }
    try {
      const metadata = attachmentMetadata(file);
      const item: DraftAttachment = { metadata, file, progress: 0, state: 'uploading',
        ...(metadata.mimeType.startsWith('image/') ? { preview: URL.createObjectURL(file) } : {}) };
      draftAttachments.value.push(item);
      void runUpload(metadata.id);
    } catch (error) { attachmentError.value = error instanceof Error ? error.message : '无法添加附件'; }
  }
}
async function runUpload(id: string): Promise<void> {
  const item = draftAttachments.value.find(entry => entry.metadata.id === id);
  if (!item) return;
  item.state = 'uploading';
  try {
    await uploadAttachment(props.sessionId, item.file, item.metadata, value => { item.progress = value; }, uploadController.signal);
    item.state = 'ready';
  } catch (error) {
    item.state = 'failed';
    attachmentError.value = error instanceof Error ? error.message : '上传失败';
  }
}
function removeAttachment(id: string): void {
  const item = draftAttachments.value.find(entry => entry.metadata.id === id);
  if (!item || item.state === 'uploading' || sending.value) return;
  if (item.preview) URL.revokeObjectURL(item.preview);
  draftAttachments.value = draftAttachments.value.filter(entry => entry.metadata.id !== id);
  // A timed-out command may still be reading these attachments on the device.
  if (!submittedAttachmentIds.has(id)) void transferAttachment(props.sessionId, { operation: 'delete', attachmentId: id, offset: 0 }).catch(() => {});
}
function chooseFiles(event: Event): void {
  const input = event.target as HTMLInputElement;
  void addFiles(Array.from(input.files ?? [])); input.value = '';
}
function pasteFiles(event: ClipboardEvent): void {
  const files = Array.from(event.clipboardData?.files ?? []);
  if (files.length) { event.preventDefault(); void addFiles(files); }
}
function dropFiles(event: DragEvent): void {
  if (event.dataTransfer?.files.length) { event.preventDefault(); void addFiles(Array.from(event.dataTransfer.files)); }
}
function messageAttachments(data: Record<string, unknown>): AttachmentMetadata[] {
  return records(data.attachments).filter(item => typeof item.id === 'string' && typeof item.name === 'string' && typeof item.size === 'number' && typeof item.mimeType === 'string') as unknown as AttachmentMetadata[];
}
const previewPath = ref<string>();
onDeactivated(() => { previewPath.value = undefined; });
function openFileLink(event: MouseEvent): void {
  if (!(event.target instanceof Element)) return;
  const link = event.target.closest<HTMLAnchorElement>('a[data-termrelay-file-link]');
  if (!link) return;
  const path = localPreviewPath(link.href, window.location.origin);
  if (!path) return;
  event.preventDefault();
  previewPath.value = path;
}
const manualModel = ref('');
const configOptions = computed<ConfigOption[]>(() => {
  const data = props.configuration?.payload.data as Record<string, unknown> | undefined;
  if (!data) return [];
  return records(data.options).filter((option) => ['model', 'effort'].includes(text(option, 'id'))).map((option) => ({
    id: text(option, 'id'), name: text(option, 'name'), currentValue: text(option, 'currentValue'),
    choices: records(option.choices).map((choice) => ({ value: text(choice, 'value'), name: text(choice, 'name') })),
  }));
});
const timelineElement = ref<HTMLElement>();
const sendShortcut = ref<SendShortcut>(loadSendShortcut());
const answers = reactive<Record<string, string>>({});
const customAnswers = reactive<Record<string, string>>({});
const answerErrors = reactive<Record<string, string>>({});
const timeline = shallowRef<TimelineItem[]>([]);
const timelineById = new Map<string, TimelineItem>();
const turnActive = ref(false);
const configurationDisabled = computed(() => !props.interactive || props.configurationUpdating || sending.value
  || (props.sessionTurnActive ?? turnActive.value) || !!props.todo?.running);
defineExpose({ turnActive });
const awaitingHuman = ref(false);
const turnCompleted = ref(false);
const turnCompletedWithAnswer = ref(false);
const showTurnLoading = computed(() => !props.readingHistory && turnActive.value && !awaitingHuman.value);
let processedEventCount = 0;
let processedLastSeq: number | undefined;
let loadingOlderRequested = false;
let previousTimelineScrollTop = 0;
const timelinePinnedToBottom = ref(true);
watch(timelinePinnedToBottom, pinned => { if (props.desktop) emit('readingAway', !pinned); });
const hasNewOutput = ref(false);
const activeView = ref(true);
onDeactivated(() => { if (props.desktop) activeView.value = false; });
onActivated(() => {
  if (!activeView.value) {
    activeView.value = true;
    void scrollToLatest(true);
  }
});

const virtualizer = useVirtualizer(computed(() => {
  const items = timeline.value;
  return {
    count: activeView.value ? items.length : 0,
    ...(props.desktop ? { rangeExtractor: mountedRange } : {}),
    getScrollElement: () => timelineElement.value ?? null,
    getItemKey: (index: number) => items[index]!.id,
    estimateSize: () => 112,
    overscan: 10,
    anchorTo: 'end',
    followOnAppend: !props.desktop,
    scrollEndThreshold: props.desktop ? (timelinePinnedToBottom.value ? 1 : -1) : 80,
  };
}));

function measureVirtualElement(value: unknown): void {
  if (value instanceof Element) virtualizer.value.measureElement(value);
}

function syncTimeline(): void {
  const prefixChanged = props.desktop || processedEventCount > props.events.length || (
    processedEventCount > 0 && props.events[processedEventCount - 1]?.seq !== processedLastSeq
  );
  if (prefixChanged) {
    timeline.value = [];
    timelineById.clear();
    processedEventCount = 0;
    processedLastSeq = undefined;
    turnActive.value = false;
    awaitingHuman.value = false;
    turnCompleted.value = false;
    turnCompletedWithAnswer.value = false;
  }
  let changed = false;
  for (let index = processedEventCount; index < props.events.length; index += 1) {
    const event = props.events[index]!;
    if (event.type !== 'tool.event') continue;
    applyToolEvent({ ...event, payload: event.payload as unknown as ToolEventPayload });
    changed = true;
  }
  processedEventCount = props.events.length;
  processedLastSeq = props.events.at(-1)?.seq;
  if (props.desktop && props.sessionTurnActive !== undefined) turnActive.value = props.sessionTurnActive;
  if (props.desktop && props.pendingRequests) {
    awaitingHuman.value = props.pendingRequests.length > 0;
    const pending = new Set(props.pendingRequests.map(event => event.seq));
    for (const event of props.events) {
      const { kind, data } = event.payload as unknown as ToolEventPayload;
      if (pending.has(event.seq) || (kind !== 'approval.requested' && kind !== 'user-input.requested')) continue;
      const key = kind === 'approval.requested' ? `approval:${data.approvalId}` : `input:${data.requestId}`;
      const item = timelineById.get(key);
      if (item && !item.resolved) {
        if (kind === 'user-input.requested') item.kind = 'user-input.closed';
        else item.resolved = true;
      }
    }
  }
  if (changed) timeline.value = [...timeline.value];
}

function applyToolEvent(event: { seq: number; payload: ToolEventPayload }): void {
    const { kind, data, correlation } = event.payload;
    if (kind === 'turn.started') {
      turnActive.value = true;
      awaitingHuman.value = false;
      turnCompleted.value = false;
      turnCompletedWithAnswer.value = false;
      return;
    }
    if (kind === 'turn.completed') {
      turnActive.value = false;
      awaitingHuman.value = false;
      for (const item of timeline.value) {
        if (item.kind !== 'user-input.requested' || item.resolved || item.turnId !== text(data, 'turnId')) continue;
        clearAnswerDraft(item);
        item.kind = 'user-input.closed';
      }
      turnCompleted.value = text(data, 'status') === 'completed';
      const lastAnswer = [...timeline.value].reverse().find((item) =>
        item.kind === 'assistant' && item.turnId === text(data, 'turnId') && !item.isStreaming);
      if (turnCompleted.value && lastAnswer) moveToEnd(lastAnswer);
      turnCompletedWithAnswer.value = turnCompleted.value && !!lastAnswer;
      return;
    }
    if (kind === 'approval.requested' || kind === 'user-input.requested') awaitingHuman.value = true;
    if (kind === 'approval.resolved' || kind === 'user-input.resolved') {
      const prefix = kind === 'approval.resolved' ? 'approval' : 'input';
      const key = kind === 'approval.resolved' ? 'approvalId' : 'requestId';
      const prior = timelineById.get(`${prefix}:${text(data, key)}`);
      if (prior) {
        prior.resolved = true;
        if (kind === 'approval.resolved') prior.decision = data.decision;
        else clearAnswerDraft(prior);
      }
      awaitingHuman.value = timeline.value.some((item) => item.turnId === (correlation.turnId ?? text(data, 'turnId'))
        && !item.resolved && (item.kind === 'approval.requested' || item.kind === 'user-input.requested'));
      return;
    }
    const identity = correlation.itemId || correlation.turnId || String(event.seq);
    if (['command.started', 'command.output', 'command.completed'].includes(kind)) {
      const id = `command:${text(data, 'commandId') || identity}`;
      const prior = timelineById.get(id);
      if (prior) {
        prior.data = { ...prior.data, ...data };
        if (kind === 'command.output') {
          prior.text = appendBounded(prior.text ?? '', text(data, 'text'), MAX_COMMAND_TEXT);
        }
      } else {
        const item = { id, kind: 'command', data, text: kind === 'command.output' ? text(data, 'text') : '', resolved: kind === 'command.completed' };
        timeline.value.push(item); timelineById.set(id, item);
      }
      return;
    }
    if (kind === 'assistant.delta' || kind === 'assistant.completed') {
      updateAssistant(kind, identity, correlation.turnId, text(data, 'text'), event.seq, data);
      return;
    }
    if (kind === 'file.changed') {
      const id = data.preview && props.desktop ? `file:${identity}:${event.seq}` : `file:${identity}`;
      const prior = timelineById.get(id);
      if (prior) prior.text = (prior.text ?? '') + text(data, 'summary');
      else { const item = { id, kind, data, text: text(data, 'summary') }; timeline.value.push(item); timelineById.set(id, item); }
      return;
    }
    const mergeKind = ['reasoning.delta', 'plan.updated'].includes(kind);
    const id = kind === 'approval.requested' ? `approval:${text(data, 'approvalId')}`
      : kind === 'user-input.requested' ? `input:${text(data, 'requestId')}` : `${kind}:${mergeKind || !props.desktop ? identity : event.seq}`;
    if (mergeKind && timelineById.has(id)) {
      const prior = timelineById.get(id)!;
      prior.text = appendBounded(prior.text ?? '', text(data, 'text'), MAX_COMMAND_TEXT);
      return;
    }
    const item = { id, kind, data, turnId: correlation.turnId ?? text(data, 'turnId'), text: text(data, 'text'), resolved: false };
    timeline.value.push(item); timelineById.set(id, item);
}
function moveToEnd(item: TimelineItem): void {
  const index = timeline.value.indexOf(item);
  if (index >= 0 && index !== timeline.value.length - 1) {
    timeline.value.splice(index, 1);
    timeline.value.push(item);
  }
}
function updateAssistant(
  kind: 'assistant.delta' | 'assistant.completed',
  sourceId: string,
  turnId: string | undefined,
  content: string,
  seq: number,
  data: Record<string, unknown>,
): void {
  const segments = timeline.value.filter((item) =>
    item.kind === 'assistant' && item.sourceId === sourceId && item.turnId === turnId);
  const last = segments.at(-1);
  if (kind === 'assistant.delta') {
    if (last?.isStreaming && timeline.value.at(-1) === last) {
      last.text = appendBounded(last.text ?? '', content, MAX_STREAMING_TEXT);
      last.isStreaming = true;
    } else {
      const id = segments.length ? `assistant:${sourceId}:segment-${seq}` : `assistant:${sourceId}`;
      const item: TimelineItem = { id, kind: 'assistant', data, text: content, sourceId, turnId, isStreaming: true };
      timeline.value.push(item);
      timelineById.set(id, item);
    }
    return;
  }
  const completeText = content.slice(-MAX_STREAMING_TEXT);
  const streamedText = segments.map((item) => item.text ?? '').join('');
  if (!last || preview(data) || segments.some(segment => preview(segment.data)) || !content.startsWith(streamedText)) {
    for (const segment of segments) {
      timeline.value.splice(timeline.value.indexOf(segment), 1);
      timelineById.delete(segment.id);
    }
    const id = `assistant:${sourceId}`;
    const item: TimelineItem = { id, kind: 'assistant', data, text: completeText, sourceId, turnId, isStreaming: false };
    timeline.value.push(item);
    timelineById.set(id, item);
    return;
  }
  const precedingLength = streamedText.length - (last.text?.length ?? 0);
  last.text = content.slice(precedingLength).slice(-MAX_STREAMING_TEXT);
  last.isStreaming = false;
  moveToEnd(last);
}
function text(data: Record<string, unknown>, field: string): string { return typeof data[field] === 'string' ? data[field] : ''; }
function preview(data: Record<string, unknown>) {
  const value = data.preview;
  if (!props.desktop || !value || typeof value !== 'object') return;
  const { from, to, field } = value as Record<string, unknown>;
  if (typeof from === 'number' && typeof to === 'number' && from >= 0 && to >= from
      && (field === 'text' || field === 'summary')) return { from, to, field };
}
function appendBounded(current: string, addition: string, maximum: number): string {
  const combined = current + addition;
  if (combined.length <= maximum) return combined;
  return `[更早内容已省略]\n${combined.slice(-maximum)}`;
}
function strings(data: Record<string, unknown>, field: string): string[] { return Array.isArray(data[field]) ? (data[field] as unknown[]).filter((value): value is string => typeof value === 'string') : []; }
function records(value: unknown): Record<string, unknown>[] { return Array.isArray(value) ? value.filter((item): item is Record<string, unknown> => !!item && typeof item === 'object') : []; }
function answerKey(requestId: string, questionId: string): string { return `${requestId}:${questionId}`; }
function clearAnswerDraft(item: TimelineItem): void {
  const requestId = text(item.data, 'requestId');
  for (const question of records(item.data.questions)) {
    const key = answerKey(requestId, text(question, 'id'));
    delete answers[key];
    delete customAnswers[key];
  }
  delete answerErrors[requestId];
}
function itemLabel(kind: string): string {
  if (kind === 'user.message') return '你';
  if (kind === 'assistant') return 'Agent';
  if (kind === 'user-input.requested' || kind === 'user-input.closed') return '问答';
  if (kind === 'reasoning.delta') return '思考过程';
  if (kind === 'plan.updated') return '执行计划';
  return kind;
}
const queueOccupied = computed(() => turnActive.value || (props.desktop && props.sessionTurnActive) || !!(
  props.todo?.running || props.todo?.pending.length));
const canSubmit = computed(() => props.interactive && !sending.value && !uploading.value
  && !props.configurationUpdating
  && (!queueOccupied.value || (!!props.todo && !draftAttachments.value.length))
  && draftAttachments.value.every(item => item.state === 'ready')
  && (!!prompt.value.trim() || !!draftAttachments.value.length));
const replyTarget = computed(() => props.desktop && props.replyToTurn && props.sessionTurnActive
  && !props.external && !awaitingHuman.value ? props.replyTurnId : undefined);
const canReply = computed(() => !!replyTarget.value && props.interactive && !sending.value
  && !props.configurationUpdating && !draftAttachments.value.length && !!prompt.value.trim());
function submitTurn(): void {
  if (canSubmit.value) submitMessage();
}
function reply(): void {
  const turnId = replyTarget.value;
  if (canReply.value && turnId) submitMessage(turnId);
}
function submitMessage(turnId?: string): void {
  const value = prompt.value.trim();
  if (props.turnReceipts.some(item => item.state === 'unknown') &&
    !window.confirm('此会话有发送结果尚未确认的消息，设备可能已开始执行。仍要发送一条新消息吗？')) return;
  attachmentError.value = '';
  const receipt = turnId
    ? props.replyToTurn?.(props.sessionId, turnId, value)
    : props.sendTurn(value, draftAttachments.value.map(item => item.metadata.id));
  if (receipt) {
    submission.value = { commandId: receipt.commandId, revision: draftRevision };
    for (const item of draftAttachments.value) submittedAttachmentIds.add(item.metadata.id);
  }
  else attachmentError.value = '消息未发送，已保留文字和附件。';
}
function setOption(option: ConfigOption, event: Event): void {
  const select = event.target as HTMLSelectElement;
  const value = select.value;
  select.value = option.currentValue;
  if (!configurationDisabled.value && value !== option.currentValue) emit('setConfiguration', option.id, value);
}
function submitManualModel(): void {
  const value = manualModel.value.trim();
  if (configurationDisabled.value || props.external || queueOccupied.value || !/^[\w.\-]{1,128}$/.test(value)) return;
  if (hasUnconfirmedTurn.value && !window.confirm('此会话有发送结果尚未确认的消息，设备可能已开始执行。仍要发送一条新消息吗？')) return;
  const receipt = props.sendTurn(`/model --session ${value}`, [], false);
  if (receipt) modelSubmission.value = { commandId: receipt.commandId, value: manualModel.value };
  else attachmentError.value = '模型切换消息未发送，已保留模型 ID。';
}
function loadSendShortcut(): SendShortcut {
  const stored = window.localStorage.getItem(sendShortcutStorageKey);
  return shortcutOptions.some((option) => option.value === stored)
    ? stored as SendShortcut
    : 'commandEnter';
}
function matchesSendShortcut(event: KeyboardEvent): boolean {
  switch (sendShortcut.value) {
    case 'commandEnter': return event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
    case 'controlEnter': return !event.metaKey && event.ctrlKey && !event.altKey && !event.shiftKey;
    case 'optionEnter': return !event.metaKey && !event.ctrlKey && event.altKey && !event.shiftKey;
    case 'shiftEnter': return !event.metaKey && !event.ctrlKey && !event.altKey && event.shiftKey;
  }
}
function handlePromptKeydown(event: KeyboardEvent): void {
  if (!props.shortcutEnabled || event.key !== 'Enter' || event.isComposing || !matchesSendShortcut(event)) return;
  event.preventDefault();
  if (props.interactive && (prompt.value.trim() || draftAttachments.value.length)) void submitTurn();
}
function requestOlderHistory(): void {
  if (!props.hasOlder || props.loadingOlder || loadingOlderRequested) return;
  loadingOlderRequested = true;
  emit('loadOlder');
}
function handleTimelineScroll(): void {
  const element = timelineElement.value;
  if (!element) return;
  const currentScrollTop = Math.max(0, element.scrollTop);
  const scrollingUp = currentScrollTop < previousTimelineScrollTop;
  const historyThreshold = window.matchMedia('(pointer: coarse)').matches
    ? HISTORY_TRIGGER_TOUCH_PX
    : HISTORY_TRIGGER_MOUSE_PX;
  timelinePinnedToBottom.value = !props.readingHistory && element.scrollHeight - currentScrollTop - element.clientHeight <= (props.desktop ? 1 : 80);
  if (timelinePinnedToBottom.value) hasNewOutput.value = false;
  if (
    scrollingUp
    && currentScrollTop <= historyThreshold
    && props.hasOlder
    && !props.loadingOlder
    && !loadingOlderRequested
  ) {
    requestOlderHistory();
  }
  previousTimelineScrollTop = currentScrollTop;
}
async function scrollToLatest(force: boolean): Promise<void> {
  if (force && props.readingHistory) emit('jumpLatest');
  await nextTick();
  if (!activeView.value || (!force && (props.readingHistory || !timelinePinnedToBottom.value))) return;
  const element = timelineElement.value;
  if (!element) return;
  element.scrollTop = element.scrollHeight;
  previousTimelineScrollTop = element.scrollTop;
  timelinePinnedToBottom.value = true;
  hasNewOutput.value = false;
}
const virtualList = ref<HTMLElement>();
let timelineResize: ResizeObserver | undefined;
onMounted(() => {
  void scrollToLatest(true);
  if (!props.desktop || !timelineElement.value) return;
  timelineResize = new ResizeObserver(() => void scrollToLatest(false));
  timelineResize.observe(timelineElement.value);
  if (virtualList.value) timelineResize.observe(virtualList.value);
});
watch(virtualList, (list, previous) => {
  if (previous) timelineResize?.unobserve(previous);
  if (list) timelineResize?.observe(list);
});
onBeforeUnmount(() => timelineResize?.disconnect());
watch([() => props.events, () => props.events.length, () => props.events.at(-1)?.seq,
  () => props.sessionTurnActive, () => props.pendingRequests], syncTimeline, { immediate: true });
watch(() => props.readingHistory, (reading, previous) => {
  if (reading) timelinePinnedToBottom.value = false;
  else if (previous) void scrollToLatest(true);
});
watch(() => props.scrollRevision, () => void scrollToLatest(!props.desktop));
watch(() => props.latestSeq ?? props.events.at(-1)?.seq, (seq, previous) => {
  if (props.desktop && !timelinePinnedToBottom.value && seq !== undefined && seq > (previous ?? 0)) {
    hasNewOutput.value = true;
  }
  void scrollToLatest(false);
});
watch(showTurnLoading, () => void scrollToLatest(false));
watch(turnCompleted, () => void scrollToLatest(false));
watch(() => props.loadingOlder, (loading, wasLoading) => {
  if (loading || !wasLoading || !loadingOlderRequested) return;
  loadingOlderRequested = false;
});
watch(() => props.hasOlder, (hasOlder) => {
  if (!hasOlder && !props.loadingOlder) loadingOlderRequested = false;
});
watch(sendShortcut, (value) => window.localStorage.setItem(sendShortcutStorageKey, value));
const approvalCategories = [
  { bit: 1, label: '命令执行' },
  { bit: 2, label: '文件变更' },
  { bit: 4, label: '额外权限' },
];
const approvalPresets = [
  { policy: 0, label: '关闭' },
  { policy: 4, label: '仅额外权限' },
  { policy: 8, label: '全部审批' },
];
const selectedApprovalCategories = computed(() => props.autoApprovePolicy === 8 ? 7 : props.autoApprovePolicy);
const approvalPolicyLabel = computed(() =>
  approvalPresets.find(preset => preset.policy === props.autoApprovePolicy)?.label ?? '自定义');
const approvalSettings = ref<HTMLDetailsElement>();
function dismissApprovalOnOutsideClick(event: MouseEvent): void {
  const details = approvalSettings.value;
  if (details?.open && !event.composedPath().includes(details)) details.open = false;
}
function syncApprovalDismissal(): void {
  const details = approvalSettings.value;
  if (details?.open && details.isConnected) {
    details.ownerDocument.addEventListener('click', dismissApprovalOnOutsideClick, true);
  } else {
    removeApprovalDismissal();
  }
}
function removeApprovalDismissal(): void {
  approvalSettings.value?.ownerDocument.removeEventListener('click', dismissApprovalOnOutsideClick, true);
}
onDeactivated(() => {
  if (approvalSettings.value) approvalSettings.value.open = false;
  removeApprovalDismissal();
});
onBeforeUnmount(removeApprovalDismissal);

function closeApprovalSettings(event: KeyboardEvent): void {
  const details = event.currentTarget as HTMLDetailsElement;
  if (!details.open) return;
  event.stopPropagation();
  details.open = false;
  details.querySelector('summary')?.focus();
}
function submitAnswers(item: TimelineItem): void {
  const requestId = text(item.data, 'requestId');
  const values = Object.fromEntries(records(item.data.questions).map((question) => {
    const id = text(question, 'id');
    const key = answerKey(requestId, id);
    const custom = customAnswers[key];
    return [id, [custom?.trim() ? custom : answers[key] ?? '']];
  }));
  if (Object.values(values).some(([value]) => !value?.trim())) {
    answerErrors[requestId] = '请回答每道问题';
  } else if (Object.values(values).some(([value]) => value && [...value].length > 65536)
      || new TextEncoder().encode(JSON.stringify(values)).length > 512 * 1024) {
    answerErrors[requestId] = '回答内容过长，请缩短后提交';
  } else {
    delete answerErrors[requestId];
    emit('resolveUserInput', requestId, text(item.data, 'turnId'), values);
  }
}
</script>

<template>
  <section class="agent-view">
    <div ref="timelineElement" class="agent-timeline" :class="{ 'desktop-timeline': desktop }" @scroll.passive="handleTimelineScroll" @click="openFileLink">
      <div v-if="hasOlder || loadingOlder" class="timeline-history-status" :data-loading="loadingOlder">
        <span v-if="loadingOlder" class="timeline-history-spinner" aria-hidden="true" />
        <span v-if="loadingOlder">正在载入更早记录</span>
        <button v-else type="button" @click="requestOlderHistory">加载更早记录</button>
      </div>
      <div
        v-if="timeline.length"
        ref="virtualList"
        class="agent-virtual-list"
        :style="{ height: `${virtualizer.getTotalSize()}px` }"
      >
        <article
          v-for="virtualRow in virtualizer.getVirtualItems()"
          :key="timeline[virtualRow.index]!.id"
          :ref="measureVirtualElement"
          :data-index="virtualRow.index"
          class="agent-virtual-row"
          :style="{ transform: `translateY(${virtualRow.start}px)` }"
        >
        <template v-if="timeline[virtualRow.index]" :key="timeline[virtualRow.index]!.id">
        <template v-for="item in [timeline[virtualRow.index]!]" :key="item.id">
        <div class="agent-event" :data-kind="item.kind">
        <small>{{ itemLabel(item.kind) }}</small>
        <template v-if="['user.message', 'assistant', 'reasoning.delta', 'plan.updated'].includes(item.kind)">
          <AgentMessageText v-if="item.text" :text="item.text" :markdown="item.kind !== 'user.message'" :streaming="item.isStreaming" :bounded="desktop" />
          <ChatAttachmentCard v-for="attachment in messageAttachments(item.data)" :key="attachment.id" :session-id="sessionId" :attachment="attachment" @resize="virtualizer.measure()" />
        </template>
        <div v-else-if="item.kind === 'command'">
          <pre v-if="text(item.data, 'command')">{{ text(item.data, 'command') }}</pre>
          <pre v-if="item.text">{{ item.text }}</pre>
          <p v-if="item.data.exitCode !== undefined">退出码：{{ item.data.exitCode ?? '—' }}</p>
        </div>
        <div v-else-if="item.kind === 'approval.requested'" class="approval-card" :data-risk="text(item.data, 'risk')" :data-outcome="item.resolved ? approvalPresentation(item.decision).outcome : undefined">
          <strong>{{ text(item.data, 'title') }}</strong><pre v-if="text(item.data, 'detail')">{{ text(item.data, 'detail') }}</pre>
          <div v-if="item.resolved" class="approval-status">
            <span class="approval-status-icon" aria-hidden="true">{{ approvalPresentation(item.decision).icon }}</span>
            <span>{{ approvalPresentation(item.decision).label }}</span>
          </div>
          <div v-else class="approval-actions">
            <button v-for="decision in strings(item.data, 'availableDecisions') as Decision[]" :key="decision" type="button" :class="{ approve: decision === 'allowOnce' }" :disabled="!interactive" @click="emit('resolveApproval', text(item.data, 'approvalId'), text(item.data, 'turnId'), decision)">{{ decisionLabels[decision] }}</button>
          </div>
        </div>
        <div v-else-if="item.kind === 'user-input.requested'" class="approval-card user-input-card">
          <strong>Agent 需要你的回答</strong>
          <template v-for="question in item.resolved ? [] : records(item.data.questions)" :key="text(question, 'id')">
            <label>{{ text(question, 'header') }}<small>{{ text(question, 'question') }}</small></label>
            <select v-if="records(question.options).length" v-model="answers[answerKey(text(item.data, 'requestId'), text(question, 'id'))]" :disabled="item.resolved || !interactive">
              <option value="">请选择</option>
              <option v-for="option in records(question.options)" :key="text(option, 'label')" :value="text(option, 'label')">{{ text(option, 'label') }} — {{ text(option, 'description') }}</option>
            </select>
            <template v-if="question.allowsOther === true || !records(question.options).length">
              <input v-if="question.isSecret === true" v-model="customAnswers[answerKey(text(item.data, 'requestId'), text(question, 'id'))]" aria-label="私密回答" placeholder="输入私密回答" type="password" :disabled="!interactive">
              <textarea v-else v-model="customAnswers[answerKey(text(item.data, 'requestId'), text(question, 'id'))]" :aria-label="text(question, 'header') || text(question, 'question')" :placeholder="records(question.options).length ? '其他回答' : '输入回答'" rows="3" :disabled="!interactive" />
            </template>
          </template>
          <p v-if="answerErrors[text(item.data, 'requestId')]" role="alert">{{ answerErrors[text(item.data, 'requestId')] }}</p>
          <button v-if="!item.resolved" type="button" class="approve" :disabled="!interactive" @click="submitAnswers(item)">提交回答</button><p v-else>回答已提交</p>
        </div>
        <p v-else-if="item.kind === 'user-input.closed'">本轮已结束，问题未回答</p>
        <p v-else-if="item.kind === 'file.changed'">{{ item.text }}</p>
        <p v-else-if="item.kind === 'warning' || item.kind === 'error'">{{ text(item.data, 'message') }}</p>
        <TimelineDetail v-if="preview(item.data)" :session-id="sessionId" v-bind="preview(item.data)!" />
        </div>
        </template>
        </template>
      </article>
      </div>
      <button v-if="readingHistory" type="button" :disabled="loadingOlder" @click="emit('loadNewer')">显示较新消息</button>
      <div v-if="!timeline.length && !showTurnLoading" class="terminal-placeholder">
        {{ desktop && latestSeq === -1 ? '正在加载会话历史…' : '还没有 ACP 消息' }}
      </div>
      <div v-if="showTurnLoading" class="turn-loading" aria-live="polite">
        <span class="turn-loading-dots"><i /><i /><i /></span>
        <span>Agent 正在处理</span>
      </div>
      <div v-else-if="turnCompleted && !turnCompletedWithAnswer" class="turn-completed" role="status">
        <span class="turn-completed-icon" aria-hidden="true">✓</span>
        <span>任务已完成</span>
      </div>
    </div>
    <div v-if="desktop && (readingHistory || !timelinePinnedToBottom)" class="timeline-jump">
      <button type="button" @click="scrollToLatest(true)">↓ {{ hasNewOutput ? '有新消息' : '跳到末尾' }}</button>
    </div>
    <p v-if="external">项目调用：新一轮由项目 API 提交，审批由 Mac 自动处理。
      <button type="button" :disabled="!interactive || !turnActive" @click="emit('interrupt')">中断当前任务</button>
    </p>
    <form v-if="!external" class="agent-composer" @submit.prevent="submitTurn" @dragover.prevent @drop="dropFiles">
      <div v-if="configOptions.length" class="agent-config" role="group" aria-label="会话配置" :aria-busy="configurationUpdating">
        <template v-for="option in configOptions" :key="option.id">
          <label v-if="option.choices.length" class="shortcut-picker">
            <span>{{ option.name }}</span>
            <select :value="option.currentValue" :disabled="configurationDisabled" @change="setOption(option, $event)">
              <option v-for="choice in option.choices" :key="choice.value" :value="choice.value">{{ choice.name }}</option>
            </select>
          </label>
          <div v-else-if="option.id === 'model'" class="manual-model">
            <label for="agent-manual-model">模型 ID</label>
            <input id="agent-manual-model" v-model="manualModel" maxlength="128" placeholder="模型 ID" :disabled="configurationDisabled || queueOccupied" @keydown.enter.prevent="submitManualModel">
            <button type="button" :disabled="configurationDisabled || queueOccupied || !/^[\w.\-]{1,128}$/.test(manualModel.trim())" @click="submitManualModel">切换</button>
          </div>
        </template>
        <small v-if="configurationUpdating" role="status">正在更新会话配置…</small>
      </div>
      <div class="draft-attachments">
        <div v-for="item in draftAttachments" :key="item.metadata.id" class="draft-attachment">
          <img v-if="item.preview" :src="item.preview" :alt="item.metadata.name">
          <span>{{ item.metadata.name }} · {{ item.state === 'ready' ? '已就绪' : item.state === 'failed' ? '上传失败' : `${item.progress}%` }}</span>
          <button v-if="item.state === 'failed'" type="button" :disabled="sending" @click="runUpload(item.metadata.id)">重试</button>
          <button type="button" :disabled="item.state === 'uploading' || sending" @click="removeAttachment(item.metadata.id)">移除</button>
        </div>
      </div>
      <p v-if="attachmentError" role="alert">{{ attachmentError }}</p>
      <SessionTodo v-if="!todoInSidebar && todo && (todo.running || todo.pending.length)"
        class="inline-todo" :todo="todo" :interactive="interactive" :turn-active="turnActive"
        @update-todo="emit('updateTodo', $event)" />
      <div v-if="attachmentsSupported" class="attachment-picker">
        <input ref="fileInput" type="file" :accept="attachmentAccept" multiple hidden @change="chooseFiles">
        <button type="button" :disabled="!interactive || sending || draftAttachments.length >= 8" @click="fileInput?.click()">添加图片 / 文件</button>
        <small v-if="todo && queueOccupied && draftAttachments.length">带附件的消息可在会话空闲后发送。</small>
        <small v-else>支持粘贴、拖入；每条最多 8 个，单文件 20 MiB</small>
      </div>
      <textarea v-model="prompt" rows="3" placeholder="发送消息给 Agent…" :disabled="!interactive || sending" @paste="pasteFiles" @keydown="handlePromptKeydown" />
      <div class="composer-actions">
        <details ref="approvalSettings" class="auto-approve-settings" @toggle="syncApprovalDismissal" @keydown.esc="closeApprovalSettings">
          <summary><span>自动审批</span><strong>{{ approvalPolicyLabel }}</strong></summary>
          <div class="auto-approve-panel" :aria-busy="autoApproveUpdating">
            <h3>自动审批策略</h3>
            <fieldset aria-label="预设策略" :disabled="autoApproveUpdating">
              <div class="auto-approve-presets">
                <button v-for="preset in approvalPresets" :key="preset.policy" type="button"
                  :aria-pressed="autoApprovePolicy === preset.policy" @click="emit('setAutoApprove', preset.policy)">
                  {{ preset.label }}
                </button>
              </div>
            </fieldset>
            <fieldset class="auto-approve-categories" :disabled="autoApproveUpdating">
              <legend>按权限分类</legend>
              <label v-for="category in approvalCategories" :key="category.bit">
                <span>{{ category.label }}</span>
                <input type="checkbox" :checked="(selectedApprovalCategories & category.bit) !== 0"
                  @click.prevent="emit('setAutoApprove', selectedApprovalCategories ^ category.bit)">
              </label>
            </fieldset>
            <small>仅对此会话生效，自动批准使用单次授权。全部审批也不会代你回答问题。</small>
          </div>
        </details>
        <label v-if="shortcutEnabled" class="shortcut-picker">
          <span>发送快捷键</span>
          <select v-model="sendShortcut">
            <option v-for="option in shortcutOptions" :key="option.value" :value="option.value">{{ option.label }}</option>
          </select>
        </label>
        <div class="composer-buttons">
          <button v-if="hasUnconfirmedTurn" type="button" @click="checkTurnStatus?.()">核实发送结果</button>
          <button type="button" class="interrupt-turn" title="取消本次发送后正在执行的任务；不会关闭会话，也不能从中断处继续" :disabled="!interactive || !turnActive" @click="emit('interrupt')">中断当前任务</button>
          <button v-if="replyTarget" type="button" :disabled="!canReply" title="将纯文本直接发给正在运行的任务，不加入待办" @click="reply">回复当前任务</button>
          <button type="submit" class="approve" :disabled="!canSubmit">{{ todo && queueOccupied ? '加入待办' : '发送并执行' }}</button>
        </div>
      </div>
    </form>
  </section>
  <FilePreview v-if="previewPath" :session-id="sessionId" :path="previewPath" @close="previewPath = undefined" />
</template>

<style scoped>
.draft-attachments { display: flex; gap: 8px; flex-wrap: wrap; }
.draft-attachment { display: flex; align-items: center; gap: 6px; padding: 8px; border: 1px solid #485065; border-radius: 8px; max-width: 100%; overflow-wrap: anywhere; }
.draft-attachment img { width: 56px; height: 48px; object-fit: contain; }
.attachment-picker { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin: 8px 0; }
</style>
