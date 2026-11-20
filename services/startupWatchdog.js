'use strict';

/**
 * Startup watchdog for a dual-track recording (gotcha #26).
 *
 * 2026-11-20: pressing Record froze the whole Mac. coreaudiod stopped answering
 * the instant the ScreenCaptureKit helper and sox started; neither ever wrote a
 * byte, WindowServer stalled 53 s later, and the only way out was the power
 * button. Nothing in CXNotes noticed, and nothing was left on disk to say what
 * had hung.
 *
 * Three pieces, each independent of the others:
 *
 *  - `createStartupTrace` — a breadcrumb file in the session dir, fsync'd per
 *    step, so a force-off still leaves the last step that completed.
 *  - `watchAudioStartup` — gives the two tracks a deadline to come up. A track
 *    is "up" when its helper has opened its device: SCK prints its Capturing
 *    line, sox has created its output file. Both block inside coreaudiod when
 *    it hangs, so neither being up by the deadline is the hang signature.
 *  - `collectHangEvidence` — samples our own helpers (no root needed; it shows
 *    the exact Core Audio call each is blocked in) and records coreaudiod's and
 *    replayd's thread counts and state. Every command has its own timeout and
 *    runs asynchronously, so collecting evidence can never add to a hang.
 */

const fs = require('fs');
const path = require('path');
const { execFile: defaultExecFile } = require('child_process');

const AUDIO_STARTUP_TIMEOUT_MS = 10000;
const AUDIO_STARTUP_POLL_MS = 500;
const EVIDENCE_COMMAND_TIMEOUT_MS = 6000;
const TRACE_FILE = 'startup-trace.log';
const EVIDENCE_DIR = 'hang-evidence';

/**
 * Append-only, fsync'd breadcrumbs. Never throws: a trace that cannot be
 * written must not take the recording with it.
 *
 * @param {string} sessionDir
 * @param {object} [opts]
 * @returns {{mark: (step: string) => void, file: string}}
 */
function createStartupTrace(sessionDir, { fsImpl = fs, now = () => new Date() } = {}) {
  const file = path.join(sessionDir, TRACE_FILE);
  const mark = (step) => {
    let fd = null;
    try {
      fd = fsImpl.openSync(file, 'a');
      fsImpl.writeSync(fd, `${now().toISOString()} ${step}\n`);
      fsImpl.fsyncSync(fd);
    } catch (err) {
      console.warn(`[startup-trace] could not write "${step}": ${err.message}`);
    } finally {
      if (fd !== null) { try { fsImpl.closeSync(fd); } catch { /* ignore */ } }
    }
  };
  return { mark, file };
}

/**
 * Pure verdict: which tracks are still down, and has the deadline passed?
 *
 * @returns {'wait'|'up'|'hung'}
 */
function audioStartupVerdict({ systemUp, micUp, elapsedMs, timeoutMs }) {
  if (systemUp && micUp) return 'up';
  if (elapsedMs < timeoutMs) return 'wait';
  // Only the case where NEITHER came up is the coreaudiod hang. One track down
  // alone is the existing per-track failure, which has its own handling
  // (watchSckStartup, the mic signal checks) and must not stop the recording.
  return (!systemUp && !micUp) ? 'hung' : 'up';
}

/**
 * Poll until both tracks are up, or call `onHang` once at the deadline.
 *
 * @returns {{cancel: () => void}}
 */
function watchAudioStartup({
  isSystemUp,
  isMicUp,
  isRecording,
  onUp,
  onHang,
  timeoutMs = AUDIO_STARTUP_TIMEOUT_MS,
  pollMs = AUDIO_STARTUP_POLL_MS,
  _setInterval = setInterval,
  _clearInterval = clearInterval,
  _now = Date.now
}) {
  const startedAt = _now();
  let handle = null;
  let settled = false;

  const settle = () => {
    settled = true;
    if (handle !== null) _clearInterval(handle);
  };

  const tick = () => {
    if (settled) return;
    if (!isRecording()) { settle(); return; }
    const systemUp = Boolean(isSystemUp());
    const micUp = Boolean(isMicUp());
    const verdict = audioStartupVerdict({ systemUp, micUp, elapsedMs: _now() - startedAt, timeoutMs });
    if (verdict === 'wait') return;
    settle();
    if (verdict === 'up') { if (onUp) onUp({ systemUp, micUp }); return; }
    onHang({ systemUp, micUp, waitedMs: _now() - startedAt });
  };

  handle = _setInterval(tick, pollMs);
  return { cancel: settle };
}

function run(execFile, file, args, timeoutMs) {
  return new Promise((resolve) => {
    execFile(file, args, { timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
      resolve({
        ok: !err,
        error: err ? (err.killed ? `timed out after ${timeoutMs}ms` : err.message) : null,
        stdout: String(stdout || ''),
        stderr: String(stderr || '')
      });
    });
  });
}

/**
 * Snapshot what is stuck. Resolves with a summary; never rejects.
 *
 * @param {object} opts
 * @param {string} opts.sessionDir
 * @param {Object<string, number|undefined>} opts.helperPids - name → pid of our own helpers
 */
async function collectHangEvidence({
  sessionDir,
  helperPids,
  execFile = defaultExecFile,
  fsImpl = fs,
  timeoutMs = EVIDENCE_COMMAND_TIMEOUT_MS
}) {
  const dir = path.join(sessionDir, EVIDENCE_DIR);
  try { fsImpl.mkdirSync(dir, { recursive: true }); } catch { /* reported below */ }

  const summary = { collectedAt: new Date().toISOString(), daemons: {}, samples: {} };

  // Daemon state first: cheap, and the single most telling number (a healthy
  // coreaudiod has ~15-40 threads; the 2026-09-25 deadlock had 474).
  for (const name of ['coreaudiod', 'replayd']) {
    const pg = await run(execFile, '/usr/bin/pgrep', ['-x', name], timeoutMs);
    const pid = parseInt(pg.stdout.trim().split('\n')[0], 10);
    if (!Number.isFinite(pid)) { summary.daemons[name] = { running: false }; continue; }
    const threads = await run(execFile, '/bin/ps', ['-M', '-p', String(pid)], timeoutMs);
    const state = await run(execFile, '/bin/ps', ['-o', 'pid=,stat=,etime=,%cpu=', '-p', String(pid)], timeoutMs);
    const threadCount = threads.ok ? Math.max(0, threads.stdout.trim().split('\n').length - 1) : null;
    summary.daemons[name] = { pid, threads: threadCount, ps: state.stdout.trim(), error: threads.error || state.error };
  }

  // Our helpers: `sample` works on our own processes without root and names
  // the Core Audio call each one is blocked in. Run them in parallel so the
  // whole collection takes one sampling window, not one per helper.
  await Promise.all(Object.entries(helperPids || {}).map(async ([name, pid]) => {
    if (!pid) return;
    const out = path.join(dir, `sample-${name}.txt`);
    const r = await run(execFile, '/usr/bin/sample', [String(pid), '2', '-file', out], timeoutMs);
    summary.samples[name] = { pid, file: r.ok ? out : null, error: r.error };
  }));

  try {
    fsImpl.writeFileSync(path.join(dir, 'summary.json'), JSON.stringify(summary, null, 2));
  } catch (err) {
    summary.writeError = err.message;
  }
  summary.dir = dir;
  return summary;
}

/**
 * The user-facing text for a detected hang. Kept here so it is tested.
 */
function audioHangMessage(summary) {
  const ca = summary && summary.daemons && summary.daemons.coreaudiod;
  const threads = ca && Number.isFinite(ca.threads) ? ` (coreaudiod has ${ca.threads} threads)` : '';
  return {
    message: "macOS's audio system stopped responding when recording started",
    detail:
      `Neither the system audio nor the microphone could open within ${AUDIO_STARTUP_TIMEOUT_MS / 1000} seconds${threads}. `
      + 'CXNotes has stopped its recorders so it does not add to the hang. '
      + 'Restarting the audio system usually clears this without a reboot; it drops audio in every app for a second, including your call.'
  };
}

module.exports = {
  AUDIO_STARTUP_TIMEOUT_MS,
  TRACE_FILE,
  EVIDENCE_DIR,
  createStartupTrace,
  audioStartupVerdict,
  watchAudioStartup,
  collectHangEvidence,
  audioHangMessage
};
