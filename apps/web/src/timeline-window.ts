import type { SessionEventRecord, ToolEventPayload } from './types';

export const PAGE_SIZE = 20;
export const MAX_ROWS = PAGE_SIZE * 2;
export const MAX_MOUNTED_ROWS = 32;

export function mountedRange({ startIndex, endIndex, count }: { startIndex: number; endIndex: number; count: number }): number[] {
  const padding = Math.min(4, Math.max(0, Math.floor((MAX_MOUNTED_ROWS - endIndex + startIndex - 1) / 2)));
  const start = Math.max(0, startIndex - padding);
  const end = Math.min(count, endIndex + padding + 1, start + MAX_MOUNTED_ROWS);
  return Array.from({ length: end - start }, (_, index) => start + index);
}

export interface HistoryWindow {
  cursors: number[];
  beforeSeq: number | null;
  events: SessionEventRecord[];
}

export function updatePending(pending: SessionEventRecord[], event: SessionEventRecord): SessionEventRecord[] {
  const { kind, data } = event.payload as unknown as ToolEventPayload;
  if (kind === 'approval.requested' || kind === 'user-input.requested') {
    return [...pending.filter(item => item.seq !== event.seq), event].slice(-PAGE_SIZE);
  }
  if (kind !== 'approval.resolved' && kind !== 'user-input.resolved' && kind !== 'turn.completed') return pending;
  return pending.filter(item => {
    const request = item.payload.data as Record<string, unknown>;
    if (kind === 'turn.completed') return request.turnId !== data.turnId;
    const field = kind === 'approval.resolved' ? 'approvalId' : 'requestId';
    return request[field] !== data[field];
  });
}

export function appendTimeline(current: SessionEventRecord[], incoming: SessionEventRecord[]) {
  const events = current.slice();
  for (const event of incoming) {
    if (event.type !== 'tool.event' || event.payload.kind === 'config.updated') continue;
    const previous = events.at(-1);
    const next = event.payload as unknown as ToolEventPayload;
    const prior = previous?.payload as unknown as ToolEventPayload | undefined;
    if (previous && prior && prior.correlation.turnId === next.correlation.turnId &&
        prior.correlation.itemId === next.correlation.itemId) {
      if (prior.kind === 'assistant.delta' && next.kind === 'assistant.completed') events.pop();
      if (prior.kind === next.kind && ['assistant.delta', 'reasoning.delta', 'command.output'].includes(next.kind)
        && prior.data.commandId === next.data.commandId) {
        const text = String(prior.data.text ?? '') + String(next.data.text ?? '');
        const data = prior.data.preview || next.data.preview || text.length > 8192
          ? { ...prior.data, text: '', preview: { from: previous.seq, to: event.seq, field: 'text' } }
          : { ...prior.data, text };
        events[events.length - 1] = { ...previous, payload: { ...previous.payload, data } };
        continue;
      }
    }
    const field = next.kind === 'file.changed' ? 'summary' : 'text';
    const content = next.data[field];
    if (typeof content === 'string' && content.length > (next.kind === 'command.output' ? 1024 : 8192)) {
      const data = { ...next.data, [field]: `${content.slice(0, 240)}…`, preview: { from: event.seq, to: event.seq, field } };
      events.push({ ...event, payload: { ...event.payload, data } });
    } else events.push(event);
  }
  return events;
}
