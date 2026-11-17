'use strict';

const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const crypto = require('node:crypto');
const { Transform } = require('node:stream');
const { pipeline } = require('node:stream/promises');
const { readTransferDiagnostics, STAGES } = require('./watchDiagnostics');

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DEFAULT_MAX_BYTES = 128 * 1024 * 1024;
const DEFAULT_MAX_STORED_BYTES = 2 * 1024 * 1024 * 1024;

function atomicJSON(file, value) {
  const temporary = `${file}.${crypto.randomUUID()}.tmp`;
  const fd = fs.openSync(temporary, 'wx', 0o600);
  try { fs.writeFileSync(fd, JSON.stringify(value, null, 2)); fs.fsyncSync(fd); }
  finally { fs.closeSync(fd); }
  fs.renameSync(temporary, file);
}

function fail(status, message) { return Object.assign(new Error(message), { status }); }

function uploadMetadata(req, id, maxBytes) {
  const bytes = Number(req.headers['content-length']);
  const sha256 = req.headers['x-cxnotes-sha256'];
  const startedAt = req.headers['x-cxnotes-started-at'];
  const duration = Number(req.headers['x-cxnotes-duration']);
  if (!Number.isSafeInteger(bytes) || bytes < 16) throw fail(400, 'A non-empty Content-Length is required.');
  if (bytes > maxBytes) throw fail(413, 'Recording exceeds the upload limit.');
  if (req.headers['content-type'] !== 'audio/mp4') throw fail(415, 'Expected audio/mp4.');
  if (!/^[a-f0-9]{64}$/.test(sha256 || '')) throw fail(400, 'A SHA-256 checksum is required.');
  if (!startedAt || !Number.isFinite(Date.parse(startedAt)) ||
      req.headers['x-cxnotes-duration'] === undefined || !Number.isFinite(duration) || duration < 0 || duration > 86_400) {
    throw fail(400, 'Invalid recording time or duration.');
  }
  return { id, bytes, sha256, startedAt: new Date(startedAt).toISOString(), duration, source: 'apple-watch' };
}

/**
 * Single-user receiver: loopback listener, exposed ONLY by tailnet HTTPS Serve.
 * Existing Tailscale device ACLs are the access boundary; no public hosting.
 * No Electron or MCP channel, no changes to desktop capture or its settings.
 */
function createWatchReceiver({ root, processRecording, maxBytes = DEFAULT_MAX_BYTES,
  maxStoredBytes = DEFAULT_MAX_STORED_BYTES, onError = () => {}, onEvent = () => {} }) {
  fs.mkdirSync(root, { recursive: true, mode: 0o700 });
  // CLI holds the single-receiver lock before reaching here. A terminated upload
  // has never been acknowledged; discard only our own orphaned staging folders.
  for (const name of fs.readdirSync(root)) {
    if (name.startsWith('.incoming-') && UUID.test(name.slice('.incoming-'.length))) {
      fs.rmSync(path.join(root, name), { recursive: true, force: true });
    }
  }
  const inflight = new Set();
  let reserved = 0;
  let working = false;
  let stopping = false;
  let workerPromise = Promise.resolve();
  const queue = [];
  const dirFor = id => path.join(root, id);
  const stateFor = id => path.join(dirFor(id), 'capture.json');
  const read = id => JSON.parse(fs.readFileSync(stateFor(id), 'utf8'));
  const receipt = record => ({ id: record.id, bytes: record.bytes, sha256: record.sha256, status: record.status });
  const event = (name, id, details = {}) => {
    // A broken diagnostic sink must never interrupt acknowledgement or processing.
    try { onEvent({ at: new Date().toISOString(), event: name, id, ...details }); } catch {}
  };

  function usedBytes() {
    return fs.readdirSync(root).filter(id => UUID.test(id)).reduce((total, id) => total + read(id).bytes, 0);
  }

  async function drain() {
    if (working || stopping) return;
    working = true;
    try {
      while (queue.length && !stopping) {
        const id = queue.shift();
        let record = read(id);
        if (record.status !== 'queued') continue;
        record.status = 'processing';
        record.processingStartedAt = new Date().toISOString();
        atomicJSON(stateFor(id), record);
        event('processing_started', id);
        try {
          const result = await processRecording(dirFor(id), record, { onStage(stage, status) {
            if (!STAGES.has(stage) || !['started', 'complete', 'failed'].includes(status)) return;
            record.processingStage = stage;
            const entry = { stage, status, at: new Date().toISOString() };
            record.processingTimeline = [...(record.processingTimeline || []), entry].slice(-32);
            atomicJSON(stateFor(id), record);
            event(`stage_${status}`, id, { stage });
          } });
          record = { ...record, status: 'complete', completedAt: new Date().toISOString(), result };
        } catch (error) {
          // No transcript or external-provider stderr in logs or HTTP responses.
          onError(new Error(`Watch recording ${id}: processing failed; original audio retained.`));
          record = { ...record, status: 'failed', error: 'Processing failed. Original audio is saved; retry on the Mac.' };
        }
        atomicJSON(stateFor(id), record);
        event(record.status === 'complete' ? 'processing_complete' : 'processing_failed', id,
          { stage: STAGES.has(record.processingStage) ? record.processingStage : 'unknown' });
      }
    } finally { working = false; }
  }

  function enqueue(id) {
    if (!queue.includes(id)) queue.push(id);
    if (!working) workerPromise = drain().catch(onError);
  }

  // Interrupted processing resumes on restart; failed jobs require an explicit retry.
  for (const id of fs.readdirSync(root).filter(id => UUID.test(id))) {
    const record = read(id);
    if (record.status === 'processing') {
      record.status = 'queued';
      atomicJSON(stateFor(id), record);
      event('processing_resumed', id);
    }
    if (record.status === 'queued') queue.push(id);
  }

  const server = http.createServer(async (req, res) => {
    const send = (status, value) => {
      res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(value));
    };
    let temporary;
    let reservedBytes = 0;
    let ownedID;
    let requestID;
    const uploadStartedAt = new Date().toISOString();
    try {
      if (req.method === 'GET' && req.url === '/health') return send(200, { service: 'cxnotes-watch', version: 1 });
      const match = /^\/v1\/recordings\/([^/]+)(\/retry)?$/.exec(req.url);
      if (!match || !UUID.test(match[1])) throw fail(404, 'Not found.');
      const id = match[1].toLowerCase();
      requestID = id;
      if (req.method === 'GET' && !match[2]) {
        if (!fs.existsSync(stateFor(id))) throw fail(404, 'Recording not found.');
        const record = read(id);
        const result = record.result || {};
        return send(200, { ...receipt(record), error: record.error,
          uploadStartedAt: record.uploadStartedAt, receivedAt: record.receivedAt, processingStartedAt: record.processingStartedAt,
          completedAt: record.completedAt, transferDiagnostics: record.transferDiagnostics,
          processingStage: record.processingStage, processingTimeline: record.processingTimeline,
          transcript: result.transcript ? fs.readFileSync(result.transcript, 'utf8') : undefined,
          summary: result.summary ? fs.readFileSync(result.summary, 'utf8') : undefined });
      }
      if (req.method === 'POST' && match[2]) {
        if (!fs.existsSync(stateFor(id))) throw fail(404, 'Recording not found.');
        const record = read(id);
        if (record.status === 'failed') {
          record.status = 'queued';
          delete record.error;
          atomicJSON(stateFor(id), record);
          event('processing_retry', id);
          enqueue(id);
        }
        return send(200, receipt(read(id)));
      }
      if (req.method !== 'PUT' || match[2]) throw fail(405, 'Method not allowed.');
      const metadata = uploadMetadata(req, id, maxBytes);
      event('upload_started', id);
      if (stopping || inflight.size >= 2 || inflight.has(id)) throw fail(503, 'Receiver busy. Retry later.');
      if (!fs.existsSync(stateFor(id)) && usedBytes() + reserved + metadata.bytes > maxStoredBytes) {
        throw fail(507, 'Recording storage limit reached. Audio remains on your iPhone.');
      }
      inflight.add(id); ownedID = id;
      reserved += metadata.bytes; reservedBytes = metadata.bytes;
      temporary = path.join(root, `.incoming-${crypto.randomUUID()}`);
      fs.mkdirSync(temporary, { mode: 0o700 });
      const hash = crypto.createHash('sha256');
      let count = 0;
      let prefix = Buffer.alloc(0);
      const verify = new Transform({ transform(chunk, encoding, callback) {
        count += chunk.length;
        if (count > metadata.bytes || count > maxBytes) return callback(fail(413, 'Recording exceeds the upload limit.'));
        if (prefix.length < 16) prefix = Buffer.concat([prefix, chunk]).subarray(0, 16);
        hash.update(chunk); callback(null, chunk);
      } });
      const audio = path.join(temporary, 'audio.m4a');
      await pipeline(req, verify, fs.createWriteStream(audio, { flags: 'wx', mode: 0o600 }));
      if (count !== metadata.bytes || hash.digest('hex') !== metadata.sha256) throw fail(422, 'Recording checksum mismatch.');
      if (prefix.toString('ascii', 4, 8) !== 'ftyp') throw fail(415, 'Not an MPEG-4 audio file.');
      const fd = fs.openSync(audio, 'r');
      try { fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
      if (fs.existsSync(stateFor(id))) {
        const existing = read(id);
        if (existing.sha256 !== metadata.sha256 || existing.bytes !== metadata.bytes) throw fail(409, 'Identifier already belongs to a different recording.');
        event('upload_duplicate', id);
        return send(200, receipt(existing));
      }
      const record = { ...metadata, status: 'queued', uploadStartedAt,
        receivedAt: new Date().toISOString(),
        transferDiagnostics: readTransferDiagnostics(req.headers['x-cxnotes-diagnostics']) };
      atomicJSON(path.join(temporary, 'capture.json'), record);
      fs.renameSync(temporary, dirFor(id)); temporary = null;
      event('upload_saved', id, { transferDiagnostics: record.transferDiagnostics });
      send(201, receipt(record)); // Only acknowledge after both durable files exist.
      enqueue(id);
    } catch (error) {
      if (req.method === 'PUT' && requestID) event('upload_failed', requestID, { httpStatus: error.status || 500 });
      if (!res.destroyed) send(error.status || 500, { error: error.status ? error.message : 'Receiver failed. Original audio remains on your iPhone.' });
      if (!error.status) onError(new Error('Watch receiver request failed.'));
    } finally {
      if (temporary) fs.rmSync(temporary, { recursive: true, force: true });
      if (ownedID) inflight.delete(ownedID);
      reserved -= reservedBytes;
    }
  });
  server.requestTimeout = 10 * 60 * 1000;
  server.headersTimeout = 30 * 1000;
  server.maxConnections = 8;
  server.on('listening', () => { workerPromise = drain().catch(onError); });

  return {
    server,
    async close() {
      stopping = true;
      await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
      await workerPromise;
    },
  };
}

module.exports = { createWatchReceiver, uploadMetadata, atomicJSON, UUID };
