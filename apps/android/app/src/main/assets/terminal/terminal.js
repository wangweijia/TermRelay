'use strict';
const view = document.getElementById('terminal');
const terminal = new Terminal({
    fontFamily: 'monospace',
    fontSize: 14,
    lineHeight: 1.15,
    scrollback: 1000,
    cursorBlink: false,
    theme: { background: '#10161a', foreground: '#e4ecea' },
});
terminal.open(view);
terminal.onData((data) => TermRelayTerminal.input(data));
terminal.onBinary((data) => TermRelayTerminal.binary(btoa(data)));
const measure = document.createElement('canvas').getContext('2d');
measure.font = '14px monospace';
new ResizeObserver(() => {
    const columns = Math.max(2, Math.min(400, Math.floor((view.clientWidth - 12) / Math.ceil(measure.measureText('W').width))));
    const rows = Math.max(2, Math.min(240, Math.floor((view.clientHeight - 8) / Math.ceil(14 * 1.15))));
    terminal.resize(columns, rows);
    TermRelayTerminal.resize(columns, rows);
}).observe(view);
globalThis.writeTerminalPage = (encoded, reset) => {
    if (reset) terminal.reset();
    terminal.write(Uint8Array.from(atob(encoded), c => c.charCodeAt(0)), () => TermRelayTerminal.written());
};
TermRelayTerminal.ready();
