#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { createWatchReceiver } = require('../services/watchReceiver');
const { processWatchRecording } = require('../services/watchProcessor');
const { getAppSupportRoot } = require('../shared/paths');

const root = process.env.CXNOTES_WATCH_ROOT || path.join(getAppSupportRoot(), 'watch-captures');
const port = Number(process.env.CXNOTES_WATCH_PORT || 8931);
fs.mkdirSync(root, { recursive: true, mode: 0o700 });
// The Python launcher owns an inherited flock descriptor. Its OS lock survives
// exec and is released on every exit, even SIGKILL; stale PID text is harmless.
const lockFD = Number(process.env.CXNOTES_WATCH_LOCK_FD);
if (!Number.isInteger(lockFD) || lockFD < 3) {
  console.error('Start the locked receiver with npm run watch:receiver.');
  process.exit(1);
}
fs.fstatSync(lockFD);
const receiver = createWatchReceiver({ root, processRecording: processWatchRecording,
  onEvent: event => console.log(JSON.stringify({ service: 'cxnotes-watch', ...event })),
  onError: error => console.error(error.message) });
receiver.server.on('error', () => { console.error('Could not start watch receiver. Check the port and storage permissions.'); process.exitCode = 1; });
receiver.server.listen(port, '127.0.0.1', () => console.log(JSON.stringify({
  service: 'cxnotes-watch', event: 'receiver_started', at: new Date().toISOString(), port,
})));
let closing = false;
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, async () => {
  if (closing) return;
  closing = true;
  console.log(JSON.stringify({ service: 'cxnotes-watch', event: 'receiver_stopping', at: new Date().toISOString() }));
  await receiver.close();
});
