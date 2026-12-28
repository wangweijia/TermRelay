import type { ToolEventPayload } from '@termrelay/contracts';
import type { SessionEventRecord } from './session.repository';

export interface TimelinePage {
  events: SessionEventRecord[];
  beforeSeq: number | null;
}

const PAGE_ROWS = 20;
const PAGE_BYTES = 128 * 1024;
const BATCH = 32;
const SCAN_LIMIT = 256;

function groupKey({ kind, correlation, data }: ToolEventPayload): string | undefined {
  const turn = correlation.turnId ?? '';
  if (kind.startsWith('command.')) return JSON.stringify(['command', turn, data.commandId]);
  if (kind === 'assistant.completed' || kind === 'assistant.delta') {
    return JSON.stringify(['assistant', turn, correlation.itemId]);
  }
  if (kind === 'reasoning.delta' || kind === 'plan.updated') return JSON.stringify([kind, turn, correlation.itemId]);
  return undefined;
}

// Each group covers consecutive events, so expanding a preview needs only its original sequence range.
function summarize(group: SessionEventRecord[]): SessionEventRecord {
  const newest = group[0]!;
  const oldest = group.at(-1)!;
  const payload = newest.payload as unknown as ToolEventPayload;
  const data = { ...payload.data };
  const command = payload.kind.startsWith('command.');
  if (payload.kind === 'user-input.resolved') delete data.answers;
  if (command) Object.assign(data, oldest.payload.data);
  const field = payload.kind === 'file.changed' ? 'summary' : 'text';
  const complete = payload.kind === 'assistant.completed';
  let value = '';
  let size = 0;
  const previewLimit = command || payload.kind === 'reasoning.delta' ? 1024 : 8192;
  for (const event of group) {
    const part = (event.payload.data as Record<string, unknown>)[field];
    if (typeof part === 'string') {
      size += Buffer.byteLength(part);
      if (size <= previewLimit) value = part + value;
    }
    if (complete) break;
  }
  if (size > previewLimit) {
    const sample = (newest.payload.data as Record<string, unknown>)[field];
    data[field] = !command && typeof sample === 'string' ? `${sample.slice(0, 240)}…` : '';
    data.preview = { from: complete ? newest.seq : oldest.seq, to: newest.seq, field, bytes: size };
  } else if (size) {
    data[field] = value;
  }
  return {
    ...oldest,
    payload: { ...payload, kind: command && size ? 'command.output' : payload.kind, data },
  };
}

export async function timelinePage(
  read: (before: number, limit: number) => Promise<SessionEventRecord[]>,
  before: number,
): Promise<TimelinePage> {
  const events: SessionEventRecord[] = [];
  let bytes = 0;
  let rows = 0;
  let group: SessionEventRecord[] = [];
  let key: string | undefined;
  let cursor = before;
  function finish(): boolean {
    if (!group.length) return true;
    const event = summarize(group);
    const size = Buffer.byteLength(JSON.stringify(event)) + 1;
    const visible = !['turn.started', 'turn.completed', 'approval.resolved', 'user-input.resolved'].includes(String(event.payload.kind));
    if ((visible && rows === PAGE_ROWS) || events.length >= PAGE_ROWS * 2
        || (events.length && bytes + size > PAGE_BYTES - 128)) return false;
    if (visible) rows++;
    bytes += size;
    events.unshift(event);
    group = [];
    return true;
  }
  for (let scanned = 0; scanned < SCAN_LIMIT; scanned += BATCH) {
    const batch = await read(cursor, BATCH);
    for (const event of batch.reverse()) {
      if (event.type !== 'tool.event' || event.payload.kind === 'config.updated') continue;
      const payload = event.payload as unknown as ToolEventPayload;
      const next = groupKey(payload);
      if (!next || next !== key || payload.kind === 'assistant.completed' || payload.kind === 'command.completed') {
        if (!finish()) return { events, beforeSeq: events[0]!.seq };
      }
      group.push(event);
      key = next;
    }
    cursor = batch.at(-1)?.seq ?? cursor;
    if (batch.length < BATCH || cursor === 0) {
      return { events, beforeSeq: finish() ? null : events[0]!.seq };
    }
  }
  return { events, beforeSeq: finish() ? cursor : events[0]!.seq };
}
