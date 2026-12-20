type Edge = { from: string; to: string; label: string };

const header = /^(?:flowchart|graph)[ \t]+(?:TD|TB)[ \t]*$/u;
const node = /([A-Za-z_][\w-]*?)(?:\["([^"\r\n]{1,80})"\])?(?=\s*(?:-->|$))/uy;

export function renderFlowchart(source: string, escape: (text: string) => string): string | undefined {
  if (source.length > 8192 || new TextEncoder().encode(source).length > 8192) return undefined;
  const [first, ...lines] = source.trim().split(/\r?\n/u);
  if (!first || !header.test(first)) return undefined;
  const labels = new Map<string, string>();
  const edges: Edge[] = [];
  for (const raw of lines) {
    const line = raw.trim();
    if (!line) continue;
    let offset = 0;
    let previous: string | undefined;
    let label = '';
    while (true) {
      node.lastIndex = offset;
      const match = node.exec(line);
      if (!match) return undefined;
      const id = match[1]!;
      labels.set(id, match[2] ?? labels.get(id) ?? id);
      if (previous) edges.push({ from: previous, to: id, label });
      if (labels.size > 32 || edges.length > 64) return undefined;
      const tail = line.slice(node.lastIndex).trimStart();
      if (!tail) break;
      const arrow = /^-->\s*(?:\|([^|\r\n]{1,40})\|\s*)?/u.exec(tail);
      if (!arrow) return undefined;
      previous = id;
      label = arrow[1] ?? '';
      offset = line.length - tail.length + arrow[0].length;
    }
  }
  if (!labels.size) return undefined;
  const pending = new Set(labels.keys());
  const positions = new Map<string, { x: number; y: number }>();
  const rows: string[][] = [];
  while (pending.size) {
    const ready = [...pending].filter(id => !edges.some(edge => edge.to === id && pending.has(edge.from)));
    // Place back edges on adjacent ranks rather than refusing diagrams with cycles.
    const row = ready.length ? ready : [[...pending][0]!];
    rows.push(row);
    for (const id of row) pending.delete(id);
  }
  const width = Math.max(...rows.map(row => row.length)) * 224 + 64;
  rows.forEach((row, rank) => row.forEach((id, column) => {
    positions.set(id, { x: width / 2 + (column - (row.length - 1) / 2) * 224, y: rank * 116 + 44 });
  }));
  const paths = edges.map(({ from, to, label }) => {
    const a = positions.get(from)!;
    const b = positions.get(to)!;
    const direction = b.y >= a.y ? 1 : -1;
    const start = a.y + direction * 26;
    const end = b.y - direction * 26;
    const bend = (start + end) / 2;
    const side = width - 10;
    const back = b.y < a.y;
    const d = from === to
      ? `M${a.x + 100},${a.y + 8} C${a.x + 116},${a.y + 8} ${a.x + 116},${a.y - 8} ${a.x + 100},${a.y - 8}`
      : back ? `M${a.x},${a.y + 26} V${a.y + 34} H${side} V${b.y - 36} H${b.x} V${b.y - 26}`
      : `M${a.x},${start} C${a.x},${bend} ${b.x},${bend} ${b.x},${end}`;
    const arrow = from === to
      ? `${a.x + 100},${a.y - 8} ${a.x + 107},${a.y - 12} ${a.x + 107},${a.y - 4}`
      : back ? `${b.x},${b.y - 26} ${b.x - 4},${b.y - 33} ${b.x + 4},${b.y - 33}`
      : `${b.x},${end} ${b.x - 4},${end - direction * 7} ${b.x + 4},${end - direction * 7}`;
    return `<path d="${d}" fill="none" stroke="currentColor" opacity=".65"/><polygon points="${arrow}" fill="currentColor"/>`
      + (label ? `<text x="${(a.x + b.x) / 2}" y="${bend - 5}" text-anchor="middle" font-size="11">${escape(label)}</text>` : '');
  });
  const boxes = [...labels].map(([id, label]) => {
    const { x, y } = positions.get(id)!;
    return `<rect x="${x - 100}" y="${y - 26}" width="200" height="52" rx="8" fill="currentColor" fill-opacity=".09" stroke="currentColor" stroke-opacity=".35"/>`
      + `<foreignObject x="${x - 94}" y="${y - 24}" width="188" height="48"><div xmlns="http://www.w3.org/1999/xhtml" class="agent-flowchart-label">${escape(label)}</div></foreignObject>`;
  });
  return `<div class="agent-flowchart"><svg role="img" aria-label="流程图" width="${width}" height="${rows.length * 116 - 28}" xmlns="http://www.w3.org/2000/svg">${paths.join('')}${boxes.join('')}</svg></div>\n`;
}

export function rawFlowchartLine(line: string): boolean {
  return /^\s*[A-Za-z_][\w-]*(?:\["[^"\r\n]+"\]|\s*-->)/u.test(line);
}

export function isFlowchartHeader(line: string): boolean {
  return header.test(line.trim());
}
