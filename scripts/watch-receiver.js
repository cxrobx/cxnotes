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
const lock = path.join(root, '.receiver.lock');
try {
  const fd = fs.openSync(lock, 'wx', 0o600);
  fs.writeFileSync(fd, String(process.pid));
  fs.closeSync(fd);
} catch (error) {
  console.error('Watch receiver lock exists. Check that the old receiver has stopped before removing .receiver.lock.');
  process.exit(1);
}
process.on('exit', () => { try { fs.unlinkSync(lock); } catch {} });
const receiver = createWatchReceiver({ root, processRecording: processWatchRecording,
  onError: error => console.error(error.message) });
receiver.server.on('error', () => { console.error('Could not start watch receiver. Check the port and storage permissions.'); process.exitCode = 1; });
receiver.server.listen(port, '127.0.0.1', () => console.log(`CXNotes watch receiver listening on loopback port ${port}. Tailnet HTTPS Serve required.`));
let closing = false;
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, async () => {
  if (closing) return;
  closing = true;
  console.log('Finishing the active job; queued recordings remain on disk.');
  await receiver.close();
});
