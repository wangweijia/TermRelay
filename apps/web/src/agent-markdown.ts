import MarkdownIt from 'markdown-it';
import { isFlowchartHeader, rawFlowchartLine, renderFlowchart } from './agent-flowchart.ts';

export function localPreviewPath(href: string, origin: string): string | undefined {
  if (!origin) return undefined;
  try {
    const url = new URL(href, origin);
    if (url.origin !== origin || url.search || !/^\/(?:Users|Volumes)\//u.test(url.pathname)) return undefined;
    const path = decodeURIComponent(url.pathname);
    return path.includes('\0') || path.length > 4096 ? undefined : path;
  } catch {
    return undefined;
  }
}

const markdown = new MarkdownIt({ html: false, breaks: true, linkify: true });
const renderFence = markdown.renderer.rules.fence!;
markdown.renderer.rules.fence = (tokens, index, options, env, self) => {
  const token = tokens[index]!;
  return (env.diagrams && token.info.trim() === 'mermaid' && renderFlowchart(token.content, markdown.utils.escapeHtml))
    || renderFence(tokens, index, options, env, self);
};

markdown.block.ruler.before('paragraph', 'raw_flowchart', (state, start, end, silent) => {
  const line = (index: number) => state.src.slice(state.bMarks[index]! + state.tShift[index]!, state.eMarks[index]!);
  if (state.sCount[start]! - state.blkIndent >= 4 || !isFlowchartHeader(line(start))) return false;
  let last = start;
  for (let index = start + 1; index < end; index += 1) {
    const value = line(index);
    if (rawFlowchartLine(value)) last = index;
    else if (value.trim()) break;
  }
  if (last === start) return false;
  if (silent) return true;
  state.push('raw_flowchart', '', 0).content = state.src.slice(state.bMarks[start]!, state.eMarks[last]!);
  state.line = last + 1;
  return true;
}, { alt: ['paragraph'] });
markdown.renderer.rules.raw_flowchart = (tokens, index, _options, env) => {
  const { content } = tokens[index]!;
  return (env.diagrams && renderFlowchart(content, markdown.utils.escapeHtml)) || `<pre>${markdown.utils.escapeHtml(content)}</pre>\n`;
};
markdown.renderer.rules.image = (tokens, index) => markdown.utils.escapeHtml(tokens[index]!.content);
markdown.renderer.rules.link_open = (tokens, index, options, env, self) => {
  const path = localPreviewPath(tokens[index]!.attrGet('href') ?? '', env.origin ?? '');
  if (path) {
    tokens[index]!.attrSet('data-termrelay-file-link', path);
  } else {
    tokens[index]!.attrSet('target', '_blank');
    tokens[index]!.attrSet('rel', 'noopener noreferrer');
  }
  return self.renderToken(tokens, index, options);
};

export function isAgentMarkdown(text: string): boolean {
  return /^ {0,3}(?:(?:flowchart|graph)[ \t]+(?:TD|TB)[ \t]*$|#{1,6}\s+\S|[`~]{3,}|>\s+\S|[-*+]\s+\S|\d+[.)]\s+\S|(?:[-*_]\s*){3,}$)/m.test(text)
    || /^\|?.+\|.+\n {0,3}\|? *:?-{3,}:? *(?:\| *:?-{3,}:? *)+\|?$/m.test(text)
    || /^.+\n {0,3}={3,}\s*$/m.test(text)
    || /(?:https?:\/\/[^\s/]+)?\/(?:Users|Volumes)\/[^\s]+/u.test(text)
    || /(?:\[[^\]\n]+\]\((?:https?:\/\/|\/)[^)\n]+\)|\*\*[^*\n]+\*\*|~~[^~\n]+~~|`[^`\n]+`|(?<!\w)\*[^*\n]+\*(?!\w)|(?<!\w)_{1,2}[^_\n]+_{1,2}(?!\w))/.test(text);
}

export function renderAgentMarkdown(text: string, origin = globalThis.location?.origin ?? '', diagrams = true): string {
  return markdown.render(text, { origin, diagrams });
}
