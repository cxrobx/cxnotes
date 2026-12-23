// The install script must never quit the app over a recording in flight —
// including one that started DURING the build (third review, item 3). Run
// against shims: a stub build, a scratch destination, and fake pgrep / lsof /
// osascript / pkill / ditto, so nothing real is built, quit or installed.
const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const SCRIPT = path.join(__dirname, 'build-and-install.sh');

function shim(dir, name, body) {
  const file = path.join(dir, name);
  fs.writeFileSync(file, `#!/bin/bash\n${body}\n`, { mode: 0o755 });
}

/** Run the script; `meetingStartsDuringBuild` makes the fake sox appear only
 *  once the stub build has run. */
function run({ meetingStartsDuringBuild = false, systemOnlyRecording = false }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cxnotes-install-test-'));
  const bin = path.join(dir, 'bin');
  fs.mkdirSync(bin);
  const log = path.join(dir, 'calls.log');
  const built = path.join(dir, 'built');
  const src = path.join(dir, 'src', 'CXNotes.app');
  fs.mkdirSync(src, { recursive: true });
  const record = `echo "$(basename "$0") $*" >> "${log}"`;
  shim(bin, 'pgrep', `${record}
if [ "$1" = "-f" ] && [ "$2" = "sox -t coreaudio" ]; then
  ${meetingStartsDuringBuild ? `[ -f "${built}" ] && exit 0` : ''}
  exit 1
fi
${systemOnlyRecording ? `case "$2" in *CXNotes*) echo 4242; exit 0;; esac` : ''}
exit 1`);
  // A system-only recording: no sox, just the app holding system.wav open.
  // The WAV line comes FIRST and a long tail follows, so a \`grep -q\` that
  // exits on the match leaves lsof writing into a closed pipe (SIGPIPE) —
  // under \`pipefail\` that failed the whole check (fourth review, item 1).
  shim(bin, 'lsof', `${record}
${systemOnlyRecording ? `echo "CXNotes 4242 cx 12w REG 1,18 123 456 /rec/2026_session/system.wav"
i=0; while [ $i -lt 20000 ]; do echo "CXNotes 4242 cx txt REG 1,18 1 $i /usr/lib/lib$i.dylib"; i=$((i+1)); done` : ''}
exit 0`);
  shim(bin, 'osascript', `${record}\nexit 0`);
  shim(bin, 'pkill', `${record}\nexit 1`);
  shim(bin, 'ditto', `${record}\nmkdir -p "$2"`);
  shim(dir, 'build.sh', `${record}\ntouch "${built}"`);
  const r = spawnSync('/bin/bash', [SCRIPT, '--no-launch'], {
    encoding: 'utf8',
    env: {
      PATH: `${bin}:/usr/bin:/bin:/usr/sbin:/sbin`,
      HOME: dir,
      CXNOTES_APP_SRC: src,
      CXNOTES_APP_DST: path.join(dir, 'dst', 'CXNotes.app'),
      CXNOTES_BUILD_CMD: path.join(dir, 'build.sh'),
    },
  });
  const calls = fs.existsSync(log) ? fs.readFileSync(log, 'utf8') : '';
  fs.rmSync(dir, { recursive: true, force: true });
  return { status: r.status, stderr: r.stderr, calls };
}

test('a meeting that starts during the build is never quit or replaced', () => {
  const r = run({ meetingStartsDuringBuild: true });
  assert.match(r.calls, /build\.sh/, 'the build ran');
  assert.doesNotMatch(r.calls, /osascript/, 'the app must not be quit mid-meeting');
  assert.doesNotMatch(r.calls, /ditto/, 'nor replaced');
  assert.notStrictEqual(r.status, 0);
  assert.match(r.stderr, /in flight/);
});

test('with nothing recording the install proceeds', () => {
  const r = run({ meetingStartsDuringBuild: false });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.match(r.calls, /osascript/);
  assert.match(r.calls, /ditto/);
});

test('a system-only recording (no sox, an open WAV) is never quit or replaced', () => {
  const r = run({ systemOnlyRecording: true });
  assert.doesNotMatch(r.calls, /osascript/, 'the app must not be quit mid-meeting');
  assert.doesNotMatch(r.calls, /ditto/, 'nor replaced');
  assert.notStrictEqual(r.status, 0);
  assert.match(r.stderr, /in flight/);
});
