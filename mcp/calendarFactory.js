'use strict';

/**
 * Builds the calendar source the MCP server uses: the SAME cxmail-first source
 * as the app (cxmail's invites + its synced Google Calendar, EventKit as the
 * fallback, chosen by the app's own `calendarSource` setting). It used to be
 * EventKit only, so a meeting the MCP staged carried an EventKit fingerprint
 * while the app, reading cxmail, looked it up by a cxmail one and never found
 * it (invariant #12's handoff is keyed on the fingerprint). Built with a process-lifecycle
 * shim that mirrors the app's invariant #3 (all spawned children are tracked and
 * SIGTERM'd on shutdown). The MCP server is a long-lived stdio process, so a
 * helper left running after Ctrl-C would be an orphan (gotcha #4 territory).
 *
 * Helper resolution prefers the installed app's signed binary (Phase 0 finding:
 * a headless dev helper returns "denied" because macOS keys the Calendar grant
 * to the code signature — gotcha #7; the packaged app's Developer-ID helper owns
 * the granted permission).
 */

const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');
const os = require('os');
const { MacOSCalendarSource, CxmailCalendarSource, FallbackCalendarSource } = require('../services/calendarSources');
const { STORE_DIR_NAMES } = require('../services/vaultLocator');
const { resolveCalendarHelper } = require('../shared/paths');

function helperExists(helperPath) {
  try {
    return fs.existsSync(helperPath);
  } catch {
    return false;
  }
}

/**
 * The app's calendar settings, read from its config.json (the MCP runs outside
 * the app, like the standalone scripts' `readStoredLlmOptions`). Read live per
 * query so a change in Settings applies without restarting the MCP. Any failure
 * is the defaults, never a throw.
 */
function readStoredCalendarSettings({ home = os.homedir(), fsImpl = fs, storeDirNames = STORE_DIR_NAMES } = {}) {
  for (const dirName of storeDirNames) {
    try {
      const parsed = JSON.parse(fsImpl.readFileSync(path.join(home, 'Library', 'Application Support', dirName, 'config.json'), 'utf-8'));
      if (!parsed || typeof parsed !== 'object') continue;
      return {
        calendarSource: typeof parsed.calendarSource === 'string' ? parsed.calendarSource : 'auto',
        cxmailCalendarMinConfidence: parsed.cxmailCalendarMinConfidence,
      };
    } catch {
      continue;
    }
  }
  return { calendarSource: 'auto', cxmailCalendarMinConfidence: undefined };
}

// Guard so repeated createCalendarSource() calls don't stack signal handlers.
let signalsWired = false;

/**
 * @param {object} [opts]
 * @param {string} [opts.repoRoot]
 * @param {boolean} [opts.wireSignals=true] - register SIGINT/SIGTERM cleanup
 *   (disable in tests)
 * @returns {{ source: MacOSCalendarSource, helperPath: string, killAll: Function }}
 * @throws {Error} code 'HELPER_MISSING' when the helper binary is absent
 */
function createCalendarSource({ repoRoot = null, wireSignals = true, readSettings = readStoredCalendarSettings } = {}) {
  const { command: helperPath, prefixArgs } = resolveCalendarHelper({
    repoRoot: repoRoot || path.resolve(__dirname, '..'),
    preferInstalled: true,
  });

  if (!helperExists(helperPath)) {
    const err = new Error(
      `calendar-helper not found at ${helperPath}. Install the CXNotes app (scripts/build-and-install.sh).`
    );
    err.code = 'HELPER_MISSING';
    err.helperPath = helperPath;
    err.fix = 'scripts/build-and-install.sh';
    throw err;
  }

  // Track live helper children and tear them down on shutdown (invariant #3).
  const liveChildren = new Set();
  const registerProcess = (child) => {
    liveChildren.add(child);
    child.on('exit', () => liveChildren.delete(child));
  };
  const killAll = () => {
    for (const child of liveChildren) {
      try {
        child.kill('SIGTERM');
      } catch {
        /* already dead */
      }
    }
  };

  if (wireSignals && !signalsWired) {
    signalsWired = true;
    process.once('exit', killAll);
    process.once('SIGINT', () => { killAll(); process.exit(0); });
    process.once('SIGTERM', () => { killAll(); process.exit(0); });
  }

  // The native app takes the helper's subcommands behind `--calendar-helper`.
  const spawnHelper = (cmd, args, opts) => spawn(cmd, [...prefixArgs, ...args], opts);
  const macos = new MacOSCalendarSource({ helperPath, spawn: spawnHelper, registerProcess });
  const cxmail = new CxmailCalendarSource({
    spawn,
    registerProcess,
    getMinConfidence: () => readSettings().cxmailCalendarMinConfidence,
  });
  const source = new FallbackCalendarSource({
    cxmail,
    macos,
    getMode: () => readSettings().calendarSource,
    // stderr, never stdout: stdout is the MCP's JSON-RPC stream.
    onPick: (label, mode) => process.stderr.write(`[calendar] source → ${label} (mode=${mode})\n`),
  });
  return { source, helperPath, prefixArgs, killAll };
}

module.exports = { createCalendarSource, helperExists, readStoredCalendarSettings };
