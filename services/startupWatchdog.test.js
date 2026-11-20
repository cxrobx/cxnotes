'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const {
  createStartupTrace,
  audioStartupVerdict,
  watchAudioStartup,
  collectHangEvidence,
  audioHangMessage,
  AUDIO_STARTUP_TIMEOUT_MS
} = require('./startupWatchdog');

function tmpDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), 'cxn-watchdog-'));
}

function fakeClock() {
  let now = 0;
  let tick = null;
  return {
    now: () => now,
    setInterval: (fn) => { tick = fn; return 1; },
    clearInterval: () => { tick = null; },
    advance(ms) { now += ms; if (tick) tick(); },
    get armed() { return tick !== null; }
  };
}

test('verdict: both up is up at any time', () => {
  assert.strictEqual(audioStartupVerdict({ systemUp: true, micUp: true, elapsedMs: 0, timeoutMs: 10 }), 'up');
});

test('verdict: waits until the deadline', () => {
  assert.strictEqual(audioStartupVerdict({ systemUp: false, micUp: false, elapsedMs: 9, timeoutMs: 10 }), 'wait');
});

test('verdict: neither up at the deadline is a hang', () => {
  assert.strictEqual(audioStartupVerdict({ systemUp: false, micUp: false, elapsedMs: 10, timeoutMs: 10 }), 'hung');
});

test('verdict: one track down alone is NOT a hang (left to per-track handling)', () => {
  assert.strictEqual(audioStartupVerdict({ systemUp: true, micUp: false, elapsedMs: 10, timeoutMs: 10 }), 'up');
  assert.strictEqual(audioStartupVerdict({ systemUp: false, micUp: true, elapsedMs: 10, timeoutMs: 10 }), 'up');
});

test('watch: fires onHang exactly once when nothing opens', () => {
  const c = fakeClock();
  const hangs = [];
  watchAudioStartup({
    isSystemUp: () => false, isMicUp: () => false, isRecording: () => true,
    onHang: (i) => hangs.push(i), timeoutMs: 1000,
    _setInterval: c.setInterval, _clearInterval: c.clearInterval, _now: c.now
  });
  c.advance(500);
  assert.strictEqual(hangs.length, 0);
  c.advance(500);
  assert.strictEqual(hangs.length, 1);
  assert.deepStrictEqual({ s: hangs[0].systemUp, m: hangs[0].micUp }, { s: false, m: false });
  assert.strictEqual(c.armed, false);
});

test('watch: tracks coming up cancels without a hang', () => {
  const c = fakeClock();
  let up = false;
  const seen = [];
  watchAudioStartup({
    isSystemUp: () => up, isMicUp: () => up, isRecording: () => true,
    onUp: () => seen.push('up'), onHang: () => seen.push('hang'), timeoutMs: 1000,
    _setInterval: c.setInterval, _clearInterval: c.clearInterval, _now: c.now
  });
  up = true;
  c.advance(500);
  assert.deepStrictEqual(seen, ['up']);
  assert.strictEqual(c.armed, false);
});

test('watch: a stop before the deadline never reports a hang', () => {
  const c = fakeClock();
  let recording = true;
  const hangs = [];
  watchAudioStartup({
    isSystemUp: () => false, isMicUp: () => false, isRecording: () => recording,
    onHang: (i) => hangs.push(i), timeoutMs: 1000,
    _setInterval: c.setInterval, _clearInterval: c.clearInterval, _now: c.now
  });
  recording = false;
  c.advance(2000);
  assert.strictEqual(hangs.length, 0);
});

test('trace: appends one fsync-ed line per step and never throws', () => {
  const dir = tmpDir();
  const t = createStartupTrace(dir);
  t.mark('a');
  t.mark('b');
  const lines = fs.readFileSync(t.file, 'utf-8').trim().split('\n');
  assert.strictEqual(lines.length, 2);
  assert.match(lines[1], / b$/);
  const broken = createStartupTrace(path.join(dir, 'missing', 'deeper'));
  assert.doesNotThrow(() => broken.mark('x'));
});

test('evidence: samples our helpers, reads daemon threads, writes summary', async () => {
  const dir = tmpDir();
  const calls = [];
  const execFile = (file, args, opts, cb) => {
    calls.push([file, ...args]);
    if (file === '/usr/bin/pgrep') return cb(null, args[1] === 'coreaudiod' ? '441\n' : '', '');
    if (file === '/bin/ps' && args[0] === '-M') return cb(null, 'USER PID TT\n' + 'x\n'.repeat(474), '');
    if (file === '/bin/ps') return cb(null, '441 Ss 32-00:00:00 0.0', '');
    if (file === '/usr/bin/sample') return cb(null, '', '');
    return cb(new Error('unexpected'));
  };
  const summary = await collectHangEvidence({ sessionDir: dir, helperPids: { sox: 12, 'sck-audio-capture': 13, none: undefined }, execFile });
  assert.strictEqual(summary.daemons.coreaudiod.threads, 474);
  assert.strictEqual(summary.daemons.replayd.running, false);
  assert.deepStrictEqual(Object.keys(summary.samples).sort(), ['sck-audio-capture', 'sox']);
  assert.ok(calls.some((c) => c[0] === '/usr/bin/sample' && c[1] === '12'));
  assert.ok(fs.existsSync(path.join(summary.dir, 'summary.json')));
  // Only our own pids are sampled: never coreaudiod, which would need root.
  assert.ok(!calls.some((c) => c[0] === '/usr/bin/sample' && c[1] === '441'));
});

test('evidence: a timed-out command is recorded, not thrown', async () => {
  const dir = tmpDir();
  const execFile = (file, args, opts, cb) => {
    const err = new Error('killed'); err.killed = true; cb(err, '', '');
  };
  const summary = await collectHangEvidence({ sessionDir: dir, helperPids: { sox: 12 }, execFile });
  assert.strictEqual(summary.daemons.coreaudiod.running, false);
  assert.match(summary.samples.sox.error, /timed out/);
});

test('message names the deadline and the thread count when known', () => {
  const m = audioHangMessage({ daemons: { coreaudiod: { threads: 474 } } });
  assert.match(m.detail, new RegExp(`${AUDIO_STARTUP_TIMEOUT_MS / 1000} seconds`));
  assert.match(m.detail, /474 threads/);
  assert.doesNotMatch(audioHangMessage(null).detail, /threads/);
});

test('DualTrackRecorder: a hang marks the manifest, traces, and calls onAudioSystemHang once', async () => {
  const { DualTrackRecorder } = require('./recorder');
  const dir = tmpDir();
  const rec = new DualTrackRecorder(dir, 'Mic');
  rec.sessionDir = dir;
  rec.micFile = path.join(dir, 'mic.wav'); // never created: sox blocked
  rec.systemProcess = { pid: 13 };         // never prints Capturing
  rec.micProcess = { pid: 12 };
  rec.manifest = {};
  rec.isRecording = true;
  const trace = createStartupTrace(dir);
  const c = fakeClock();
  const got = [];
  rec.onAudioSystemHang = (info) => got.push(info);
  rec._armStartupWatchdog(trace, {
    collect: async ({ helperPids }) => ({ dir: 'ev', helperPids }),
    watch: { timeoutMs: 1000, _setInterval: c.setInterval, _clearInterval: c.clearInterval, _now: c.now }
  });
  c.advance(1000);
  await new Promise((r) => setImmediate(r));
  assert.strictEqual(got.length, 1);
  assert.deepStrictEqual(got[0].summary.helperPids, { 'sck-audio-capture': 13, sox: 12 });
  assert.ok(rec.manifest.startupHang);
  assert.match(fs.readFileSync(trace.file, 'utf-8'), /HANG: neither track opened/);
});

test('DualTrackRecorder: SCK Capturing line + mic file = no hang', async () => {
  const { DualTrackRecorder } = require('./recorder');
  const dir = tmpDir();
  const rec = new DualTrackRecorder(dir, 'Mic');
  rec.sessionDir = dir;
  rec.micFile = path.join(dir, 'mic.wav');
  fs.writeFileSync(rec.micFile, '');
  rec.systemProcess = { pid: 13, cxCapturing: true };
  rec.micProcess = { pid: 12 };
  rec.manifest = {};
  rec.isRecording = true;
  const c = fakeClock();
  let hung = false;
  rec.onAudioSystemHang = () => { hung = true; };
  rec._armStartupWatchdog(createStartupTrace(dir), {
    watch: { timeoutMs: 1000, _setInterval: c.setInterval, _clearInterval: c.clearInterval, _now: c.now }
  });
  c.advance(500);
  c.advance(1000);
  assert.strictEqual(hung, false);
  assert.strictEqual(rec.manifest.startupHang, undefined);
});
