'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const net = require('node:net');
const { spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');

const launcher = path.resolve(__dirname, '../scripts/watch-receiver.py');

async function freePort() {
  const server = net.createServer();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const port = server.address().port;
  await new Promise(resolve => server.close(resolve));
  return port;
}

function start(root, port) {
  const child = spawn('/usr/bin/python3', [launcher, process.execPath], {
    env: { ...process.env, CXNOTES_WATCH_ROOT: root, CXNOTES_WATCH_PORT: String(port) },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const exited = once(child, 'exit');
  let output = '';
  child.stdout.on('data', chunk => { output += chunk; });
  child.stderr.on('data', chunk => { output += chunk; });
  const ready = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Receiver startup timed out: ${output}`)), 10000);
    child.stdout.on('data', () => {
      for (const line of output.split('\n')) {
        let event;
        try { event = JSON.parse(line); } catch { continue; }
        if (event.service === 'cxnotes-watch' && event.event === 'receiver_started' && event.port === port) {
          clearTimeout(timer); resolve(event);
        }
      }
    });
    child.once('exit', () => { clearTimeout(timer); reject(new Error(output)); });
  });
  return { child, ready, exited };
}

test('OS lock survives exec, rejects duplicate writers, and recovers from SIGKILL without deleting audio', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'watch-service-'));
  const port = await freePort();
  let running;
  t.after(async () => {
    if (running && running.child.exitCode === null && running.child.signalCode === null) {
      running.child.kill('SIGKILL');
      await running.exited;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });
  // Old PID text from a crash or reboot must not prevent startup.
  fs.writeFileSync(path.join(root, '.receiver.lock'), '99999999');
  fs.writeFileSync(path.join(root, 'retained.m4a'), 'retained recording');
  running = start(root, port);
  const started = await running.ready;
  assert.ok(Number.isFinite(Date.parse(started.at)));
  assert.equal((await fetch(`http://127.0.0.1:${port}/health`)).status, 200);
  const duplicate = spawnSync('/usr/bin/python3', [launcher, process.execPath], {
    env: { ...process.env, CXNOTES_WATCH_ROOT: root, CXNOTES_WATCH_PORT: '0' },
    timeout: 3000, encoding: 'utf8',
  });
  assert.equal(duplicate.status, 75, duplicate.stderr);
  assert.match(duplicate.stderr, /Another watch receiver/);
  running.child.kill('SIGKILL');
  await running.exited;
  assert.ok(fs.existsSync(path.join(root, '.receiver.lock')));
  running = start(root, port);
  await running.ready;
  assert.equal((await fetch(`http://127.0.0.1:${port}/health`)).status, 200);
  assert.equal(fs.readFileSync(path.join(root, 'retained.m4a'), 'utf8'), 'retained recording');
  running.child.kill('SIGTERM');
  const [code] = await running.exited;
  assert.equal(code, 0);
});

test('installed agent runs in the user login context and restarts without a shell or network rebinding', () => {
  const installer = path.resolve(__dirname, '../scripts/install-watch-service.py');
  const result = spawnSync('/usr/bin/python3', ['-c',
    'import json,runpy,sys; from pathlib import Path; m=runpy.run_path(sys.argv[1]); print(json.dumps(m["service_config"](Path("/tmp/example-home"),Path("/tmp/example-repo"),sys.argv[2])))',
    installer, process.execPath], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  const config = JSON.parse(result.stdout);
  assert.equal(config.RunAtLoad, true);
  assert.equal(config.KeepAlive, true);
  assert.equal(config.LimitLoadToSessionType, 'Aqua');
  assert.ok(config.ThrottleInterval >= 10);
  assert.deepEqual(config.ProgramArguments, ['/usr/bin/python3', '/tmp/example-repo/scripts/watch-receiver.py', process.execPath]);
  assert.ok(path.isAbsolute(config.StandardErrorPath));
  assert.ok(!config.EnvironmentVariables.CXNOTES_WATCH_ROOT);
});
