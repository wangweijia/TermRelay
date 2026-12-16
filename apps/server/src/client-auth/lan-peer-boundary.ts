import type { IncomingMessage } from 'node:http';
import { isIP } from 'node:net';
import type WebSocket from 'ws';

export const lanPeerSockets = new WeakSet<WebSocket>();

export function isDirectLanRequest(request: IncomingMessage): boolean {
  const { headers, socket } = request;
  if (Object.keys(headers).some(name => name === 'forwarded' || name.startsWith('x-forwarded-') ||
    name === 'x-real-ip' || name.startsWith('cf-'))) return false;
  if (!socket.remoteAddress || !isLanAddress(socket.remoteAddress) || !headers.host) return false;
  const host = /^(\[[\da-f:.]+\]|[\da-z.-]+)(?::\d+)?$/iu.exec(headers.host)?.[1]?.toLowerCase();
  return !!host && (host === 'localhost' || host.endsWith('.local') || isLanAddress(host.replace(/^\[|\]$/gu, '')));
}

function isLanAddress(value: string): boolean {
  const address = value.toLowerCase().split('%')[0]!.replace(/^::ffff:/u, '');
  if (isIP(address) === 6) return address === '::1' || /^(?:f[cd]|fe[89ab])/u.test(address);
  if (isIP(address) !== 4) return false;
  const [first, second] = address.split('.').map(Number);
  return first === 127 || first === 10 || (first === 192 && second === 168) ||
    (first === 172 && second! >= 16 && second! <= 31) || (first === 169 && second === 254);
}
