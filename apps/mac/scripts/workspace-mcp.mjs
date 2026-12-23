import { createConnection } from 'node:net';
import { createInterface } from 'node:readline';

const socketPath = process.argv[2];
if (!socketPath) throw new Error('Expected a workspace socket path');

function tool(name, description, fields = [], optional = []) {
  return {
    name, description,
    inputSchema: {
      type: 'object', additionalProperties: false, required: fields,
      properties: Object.fromEntries([...fields, ...optional].map(key => [key, { type: 'string', minLength: key === 'after' ? 0 : 1 }])),
    },
  };
}

const tools = [
  tool('list_files', 'List project files relative to the workspace root. Optional path limits to a directory.', [], ['path', 'offset']),
  tool('search_text', 'Find literal text in project files.', ['text'], ['path', 'offset']),
  tool('read_file', 'Read a project file and its revision. Use nextOffset for more.', ['path'], ['offset']),
  tool('create_file', 'Create a new text file in an existing directory.', ['path', 'content']),
  tool('edit_file', 'Replace one unique literal match at the revision returned by read_file.',
    ['path', 'revision', 'before', 'after']),
  tool('run_tests', 'Run local Node.js tests with node --test, read-only, no network or subprocesses.'),
];

async function call(params) {
  const socket = createConnection(socketPath);
  socket.setTimeout(90000, () => socket.destroy(new Error('Workspace timed out')));
  try {
    socket.end(JSON.stringify(params));
    let response = '';
    for await (const chunk of socket.setEncoding('utf8')) response += chunk;
    return JSON.parse(response);
  } finally {
    socket.destroy();
  }
}

function failure(message) {
  return { isError: true, content: [{ type: 'text', text: message }] };
}

async function dispatch({ method, params }) {
  switch (method) {
    case 'initialize':
      return { result: {
        protocolVersion: '2025-06-18',
        capabilities: { tools: {} },
        serverInfo: { name: 'termrelay-workspace', version: '0.1.0' },
      } };
    case 'ping': return { result: {} };
    case 'tools/list': return { result: { tools } };
    case 'tools/call': {
      const schema = tools.find(t => t.name === params?.name)?.inputSchema;
      const args = params?.arguments ?? {};
      if (!schema || !schema.required.every(k => typeof args[k] === 'string' && args[k].length >= schema.properties[k].minLength)
          || Object.keys(args).some(k => !Object.hasOwn(schema.properties, k) || typeof args[k] !== 'string')) {
        return { result: failure('Invalid workspace tool or arguments') };
      }
      try {
        const reply = await call({ name: params.name, arguments: args });
        return { result: reply.error ? failure(reply.error)
          : { content: [{ type: 'text', text: JSON.stringify(reply.result) }] } };
      } catch (error) {
        return { result: failure(`Workspace unavailable: ${error.message}`) };
      }
    }
    default: return { error: { code: -32601, message: 'Method not found' } };
  }
}

for await (const line of createInterface({ input: process.stdin })) {
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    console.log(JSON.stringify({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } }));
    continue;
  }
  if (request?.id == null) continue;
  console.log(JSON.stringify({ jsonrpc: '2.0', id: request.id, ...await dispatch(request) }));
}
