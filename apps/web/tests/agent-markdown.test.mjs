import assert from 'node:assert/strict';
import { test } from 'node:test';
import { isAgentMarkdown, localPreviewPath, renderAgentMarkdown } from '../src/agent-markdown.ts';

test('detects structured Markdown without changing ordinary ACP output', () => {
  for (const value of ['# Heading', 'Heading\n===', '- first\n- second', '```ts\nconst x = 1\n```', '| A | B |\n| --- | --- |', '**bold**', '*italic*', '_italic_', '[site](https://example.com)']) {
    assert.equal(isAgentMarkdown(value), true, value);
  }
  for (const value of ['普通回答', 'result: 42\nnext line', 'a * b = c', 'https://example.com']) {
    assert.equal(isAgentMarkdown(value), false, value);
  }
});

test('renders formatting and escapes unsafe HTML and URLs', () => {
  assert.match(renderAgentMarkdown('```js\nconst x = 1\n```'), /<pre><code class="language-js">/);
  assert.match(renderAgentMarkdown('**bold**'), /<strong>bold<\/strong>/);
  assert.match(renderAgentMarkdown('[site](https://example.com)'), /rel="noopener noreferrer"/);
  const unsafe = renderAgentMarkdown('<script>alert(1)</script>\n[bad](javascript:alert(1))\n![track](https://example.com/pixel)');
  assert.doesNotMatch(unsafe, /<script|<img|href="javascript:/);
});

test('renders bare and fenced flowcharts, preserving prose and escaping graph labels', () => {
  const graph = `flowchart TD
    A["手机 H5 / 快捷指令 / 分享菜单"]
    B["ai-t 公网服务 8015"]
    C["个人兴趣档案"]
    A --> B --> C

    B -->|用户开启记录| D["<img src=x>"]
    D --> C`;
  assert.equal(isAgentMarkdown(graph), true);
  for (const message of [`${graph}\n现有 PC 流程保持独立`, `\`\`\`mermaid\n${graph}\n\`\`\`\n\n现有 PC 流程保持独立`]) {
    const html = renderAgentMarkdown(message);
    assert.equal((html.match(/<rect /g) ?? []).length, 4);
    assert.equal((html.match(/<polygon /g) ?? []).length, 4);
    assert.match(html, /用户开启记录/);
    assert.match(html, /&lt;img src=x&gt;/);
    assert.doesNotMatch(html, /<img /);
    assert.match(html, /<p>现有 PC 流程保持独立<\/p>/);
  }
  assert.doesNotMatch(renderAgentMarkdown(graph, '', false), /<svg/);
  assert.match(renderAgentMarkdown('```mermaid\nsequenceDiagram\nA->>B: test\n```'), /<code class="language-mermaid">/);
  assert.doesNotMatch(renderAgentMarkdown(`~~~text\n${graph}\n~~~`), /<svg/);
});

test('renders the search workflow with three parallel sources and the interest graph', () => {
  const html = renderAgentMarkdown(`flowchart TD
    A["手机 H5 / 快捷指令 / 分享菜单"]
    B["ai-t 公网服务 8015"]
    C["快捷授权校验"]
    D["智能搜索服务"]

    E["个人知识库检索"]
    F["个人兴趣档案"]
    G["实时网络搜索"]

    H["DSH Skill Runtime"]
    I["AI 综合分析"]
    J["结构化搜索结果"]
    K["手机展示"]

    L["搜索兴趣事件"]
    M["Neo4j 兴趣图谱"]

    A --> B --> C --> D
    D --> E
    D --> F
    D --> G
    E --> H
    F --> H
    G --> H
    H --> I --> J --> K
    D -->|用户开启记录| L
    L --> M
    M --> F
现有的 PC 搜索和图片上传流程保持独立，新增智能搜索业务`);
  assert.equal((html.match(/<rect /g) ?? []).length, 13);
  assert.equal((html.match(/<polygon /g) ?? []).length, 15);
  assert.match(html, /<p>现有的 PC 搜索和图片上传流程保持独立，新增智能搜索业务<\/p>/);
});

test('marks only same-origin Mac file links and recognizes bare URLs', () => {
  const origin = 'https://termrelay.wqyhomes.com';
  const href = `${origin}/Users/weijiawang/project/docs/TECHNICAL_DESIGN.md`;
  assert.equal(isAgentMarkdown(href), true);
  assert.match(renderAgentMarkdown(href, origin), /data-termrelay-file-link="\/Users\/weijiawang\/project\/docs\/TECHNICAL_DESIGN.md"/);
  assert.match(renderAgentMarkdown(`[file](${href})`, origin), /data-termrelay-file-link=/);
  assert.equal(localPreviewPath('/Users/me/project/readme.md', origin), '/Users/me/project/readme.md');
  for (const value of [
    'https://example.com/Users/me/project/readme.md',
    `${origin}/api/sessions`,
    `${origin}/Users/me/project/a.md?download=true`,
    'javascript:alert(1)',
  ]) assert.equal(localPreviewPath(value, origin), undefined, value);
  assert.equal(localPreviewPath(`${origin}/Users/me/project/a%20b.md#section`, origin), '/Users/me/project/a b.md');
  assert.match(renderAgentMarkdown('[outside](https://example.com/a.md)', origin), /target="_blank"/);
});
