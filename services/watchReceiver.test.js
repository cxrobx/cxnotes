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
