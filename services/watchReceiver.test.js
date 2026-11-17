'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { once } = require('node:events');
const { createWatchReceiver, atomicJSON } = require('./watchReceiver');

const audio = Buffer.concat([Buffer.from([0, 0, 0, 24]), Buffer.from('ftypM4A '), Buffer.alloc(4096, 7)]);
const hash = data => crypto.createHash('sha256').update(data).digest('hex');
const tick = () => new Promise(resolve => setImmediate(resolve));

async function fixture(t, opts = {}) {
  const root = opts.root || fs.mkdtempSync(path.join(os.tmpdir(), 'cxnotes-watch-'));
  const receiver = createWatchReceiver({ root, processRecording: async () => ({}), ...opts });
  receiver.server.listen(0, '127.0.0.1');
  await once(receiver.server, 'listening');
  const base = `http://127.0.0.1:${receiver.server.address().port}`;
  let closed = false;
  const close = async () => { if (!closed) { closed = true; await receiver.close(); } };
  t.after(async () => { await close(); if (!opts.root) fs.rmSync(root, { recursive: true, force: true }); });
  return { root, receiver, base, close };
}

function put(base, id = crypto.randomUUID(), data = audio, headers = {}) {
  return fetch(`${base}/v1/recordings/${id}`, { method: 'PUT', body: data, headers: {
    'Content-Type': 'audio/mp4', 'Content-Length': String(data.length),
    'X-CXNotes-SHA256': hash(data), 'X-CXNotes-Started-At': '2026-11-16T12:00:00Z',
    'X-CXNotes-Duration': '3600', ...headers,
  } });
}

test('acknowledges only durable audio; retries never duplicate processing or overwrite audio', async t => {
  let runs = 0;
  const f = await fixture(t, { processRecording: async () => { runs++; return {}; } });
  const id = crypto.randomUUID();
  const response = await put(f.base, id);
  assert.equal(response.status, 201);
  assert.deepEqual(await response.json(), { id, sha256: hash(audio), bytes: audio.length, status: 'queued' });
  assert.deepEqual(fs.readFileSync(path.join(f.root, id, 'audio.m4a')), audio);
  assert.equal((await put(f.base, id)).status, 200);
  const different = Buffer.from(audio); different[20] = 9;
  assert.equal((await put(f.base, id, different)).status, 409);
  assert.deepEqual(fs.readFileSync(path.join(f.root, id, 'audio.m4a')), audio);
  assert.equal(runs, 1);
});

test('rejects corruption, invalid media, oversize uploads, traversal and missing metadata', async t => {
  const f = await fixture(t, { maxBytes: audio.length });
  assert.equal((await put(f.base, crypto.randomUUID(), audio, { 'X-CXNotes-SHA256': '0'.repeat(64) })).status, 422);
  assert.equal((await put(f.base, crypto.randomUUID(), Buffer.alloc(100))).status, 415);
  assert.equal((await put(f.base, crypto.randomUUID(), Buffer.concat([audio, audio]))).status, 413);
  assert.equal((await put(f.base, crypto.randomUUID(), audio, { 'X-CXNotes-Duration': 'NaN' })).status, 400);
  assert.equal((await put(f.base, '..%2f..%2fconfig')).status, 404);
  assert.deepEqual(fs.readdirSync(f.root), []);
});

test('storage cap and concurrency keep work bounded and leave failed uploads unacknowledged', async t => {
  let release;
  const blocked = new Promise(resolve => { release = resolve; });
  const f = await fixture(t, { maxStoredBytes: audio.length, processRecording: async () => { await blocked; return {}; } });
  t.after(() => release());
  const id = crypto.randomUUID();
  assert.equal((await put(f.base, id)).status, 201);
  assert.equal((await put(f.base)).status, 507);
  assert.equal((await put(f.base, id)).status, 200);
  release();
});

test('restart resumes interrupted processing; failed jobs retry only on explicit request', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'cxnotes-watch-restart-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const id = crypto.randomUUID();
  fs.mkdirSync(path.join(root, id));
  fs.writeFileSync(path.join(root, id, 'audio.m4a'), audio);
  atomicJSON(path.join(root, id, 'capture.json'), { id, sha256: hash(audio), bytes: audio.length, status: 'processing' });
  let runs = 0;
  const f = await fixture(t, { root, processRecording: async () => { runs++; throw new Error('private transcript MUST NOT leak'); } });
  for (let i = 0; i < 20; i++) { await tick(); }
  const failed = await (await fetch(`${f.base}/v1/recordings/${id}`)).json();
  assert.equal(failed.status, 'failed');
  assert.ok(!JSON.stringify(failed).includes('private transcript'));
  assert.equal(runs, 1);
  await f.close();
  const next = await fixture(t, { root, processRecording: async () => { runs++; return {}; } });
  assert.equal(runs, 1);
  const retry = await fetch(`${next.base}/v1/recordings/${id}/retry`, { method: 'POST' });
  assert.equal(retry.status, 200);
  for (let i = 0; i < 20; i++) { await tick(); }
  assert.equal((await (await fetch(`${next.base}/v1/recordings/${id}`)).json()).status, 'complete');
  assert.equal(runs, 2);
  await next.close();
});

test('one worker at a time and graceful stop waits for the active job', async t => {
  let release;
  const blocked = new Promise(resolve => { release = resolve; });
  let running = 0;
  let peak = 0;
  const f = await fixture(t, { processRecording: async () => {
    running++; peak = Math.max(peak, running); await blocked; running--; return {};
  } });
  await put(f.base);
  await put(f.base);
  let closed = false;
  const closing = f.close().then(() => { closed = true; });
  await tick();
  assert.equal(closed, false);
  assert.equal(peak, 1);
  release();
  await closing;
  assert.equal(running, 0);
});

test('restart removes unacknowledged staging data without touching saved audio', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'cxnotes-watch-partial-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const partial = path.join(root, `.incoming-${crypto.randomUUID()}`);
  fs.mkdirSync(partial);
  fs.writeFileSync(path.join(partial, 'audio.m4a'), audio);
  fs.mkdirSync(path.join(root, 'unrelated'));
  const f = await fixture(t, { root });
  assert.equal(fs.existsSync(partial), false);
  assert.equal(fs.existsSync(path.join(root, 'unrelated')), true);
  assert.equal((await put(f.base)).status, 201);
  await f.close();
});

test('handoff diagnostics separate delivery from processing and omit arbitrary client content', async t => {
  const events = [];
  const f = await fixture(t, { onEvent: event => events.push(event),
    processRecording: async (directory, record, { onStage }) => {
      onStage('transcription', 'started'); onStage('transcription', 'complete');
      onStage('summarisation', 'started'); onStage('summarisation', 'complete');
      // An arbitrary stage from a caller must not become a log entry.
      onStage('private transcript content', 'failed');
      return {};
    } });
  const id = crypto.randomUUID();
  const diagnostics = { savedAt: '2026-11-16T12:00:28Z',
    watchTransferQueuedAt: '2026-11-16T12:00:29Z', phoneReceivedAt: '2026-11-16T14:00:00Z',
    firstUploadEnqueuedAt: '2026-11-16T14:00:01Z', uploadAttempts: 2,
    lastUploadErrorCode: -1009, transcript: 'PRIVATE CONTENT', error: 'PRIVATE CONTENT' };
  assert.equal((await put(f.base, id, audio, {
    'X-CXNotes-Diagnostics': Buffer.from(JSON.stringify(diagnostics)).toString('base64'),
  })).status, 201);
  for (let i = 0; i < 20; i++) await tick();
  const state = JSON.parse(fs.readFileSync(path.join(f.root, id, 'capture.json')));
  const result = await (await fetch(`${f.base}/v1/recordings/${id}`)).json();
  assert.equal(result.status, 'complete');
  assert.equal(result.transferDiagnostics.phoneReceivedAt, '2026-11-16T14:00:00.000Z');
  assert.equal(result.transferDiagnostics.uploadAttempts, 2);
  assert.equal(result.transferDiagnostics.lastUploadErrorCode, -1009);
  assert.ok(state.uploadStartedAt <= state.receivedAt);
  assert.ok(state.receivedAt <= state.processingStartedAt);
  assert.ok(state.processingStartedAt <= state.completedAt);
  assert.deepEqual(result.processingTimeline.map(e => [e.stage, e.status]), [
    ['transcription', 'started'], ['transcription', 'complete'],
    ['summarisation', 'started'], ['summarisation', 'complete'],
  ]);
  assert.deepEqual(events.map(e => e.event), ['upload_started', 'upload_saved', 'processing_started',
    'stage_started', 'stage_complete', 'stage_started', 'stage_complete', 'processing_complete']);
  assert.ok(events.every(e => e.id === id && Number.isFinite(Date.parse(e.at))));
  assert.ok(!JSON.stringify([state, result, events]).includes('PRIVATE CONTENT'));
  assert.ok(!JSON.stringify(events).includes('private transcript'));
  // Duplicate uploads cannot replace the first observed handoff timeline.
  await put(f.base, id);
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(f.root, id, 'capture.json'))), state);
});

test('malformed optional diagnostics cannot block audio delivery; log sink cannot break jobs', async t => {
  const f = await fixture(t, { onEvent() { throw new Error('sink unavailable'); } });
  for (const value of ['not-json', Buffer.from('{"savedAt":"bad", "uploadAttempts":"secret"}').toString('base64'), 'A'.repeat(4097)]) {
    const id = crypto.randomUUID();
    assert.equal((await put(f.base, id, audio, { 'X-CXNotes-Diagnostics': value })).status, 201);
    for (let i = 0; i < 20; i++) await tick();
    const result = await (await fetch(`${f.base}/v1/recordings/${id}`)).json();
    assert.equal(result.status, 'complete');
    assert.equal(result.transferDiagnostics, undefined);
  }
});

test('failed stage stays available in status without leaking provider stderr', async t => {
  const events = [];
  const f = await fixture(t, { onEvent: event => events.push(event), processRecording: async (dir, record, { onStage }) => {
    onStage('conversion', 'started'); onStage('conversion', 'failed');
    throw new Error('PRIVATE provider stderr');
  } });
  const id = crypto.randomUUID();
  await put(f.base, id);
  for (let i = 0; i < 20; i++) await tick();
  const result = await (await fetch(`${f.base}/v1/recordings/${id}`)).json();
  assert.equal(result.status, 'failed');
  assert.equal(result.processingStage, 'conversion');
  assert.equal(events.at(-1).event, 'processing_failed');
  assert.equal(events.at(-1).stage, 'conversion');
  assert.ok(!JSON.stringify([events, result]).includes('PRIVATE'));
  assert.deepEqual(fs.readFileSync(path.join(f.root, id, 'audio.m4a')), audio);
});

test('repeated stage events cannot grow a capture timeline without bound', async t => {
  const f = await fixture(t, { processRecording: async (dir, record, { onStage }) => {
    for (let i = 0; i < 40; i++) onStage('conversion', 'started');
    return {};
  } });
  const id = crypto.randomUUID();
  await put(f.base, id);
  for (let i = 0; i < 20; i++) await tick();
  const result = await (await fetch(`${f.base}/v1/recordings/${id}`)).json();
  assert.equal(result.status, 'complete');
  assert.equal(result.processingTimeline.length, 32);
});
