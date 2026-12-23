'use strict';

/**
 * The MCP reads the calendar the way the app does: cxmail first (invites and
 * its synced Google Calendar), EventKit as the fallback, per the app's own
 * `calendarSource` setting. It used to read EventKit only, so a meeting it
 * staged carried a fingerprint the app (reading cxmail) never looked up.
 */
const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { createCalendarSource, readStoredCalendarSettings } = require('./calendarFactory');
const { FallbackCalendarSource } = require('../services/calendarSources');

function homeWith(config) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'cxnotes-mcpcal-'));
  if (config) {
    const dir = path.join(home, 'Library', 'Application Support', 'CXNotes');
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, 'config.json'), typeof config === 'string' ? config : JSON.stringify(config));
  }
  return home;
}

test('reads the app\'s calendarSource and threshold; defaults on anything unreadable', () => {
  const set = homeWith({ calendarSource: 'macos', cxmailCalendarMinConfidence: 0.9 });
  assert.deepEqual(readStoredCalendarSettings({ home: set }), { calendarSource: 'macos', cxmailCalendarMinConfidence: 0.9 });
  assert.equal(readStoredCalendarSettings({ home: homeWith(null) }).calendarSource, 'auto');
  assert.equal(readStoredCalendarSettings({ home: homeWith('{not json') }).calendarSource, 'auto');
  assert.equal(readStoredCalendarSettings({ home: homeWith({ calendarSource: 7 }) }).calendarSource, 'auto');
});

test('builds the cxmail-first source the app uses, following the live setting', async (t) => {
  let built;
  try {
    built = createCalendarSource({ wireSignals: false, readSettings: () => ({ calendarSource: 'macos' }) });
  } catch (err) {
    if (err.code === 'HELPER_MISSING') return t.skip('no calendar helper on this machine');
    throw err;
  }
  assert.ok(built.source instanceof FallbackCalendarSource);
  // The picker's diagnostics must not touch stdout, the MCP's JSON-RPC stream.
  const written = [];
  const original = process.stdout.write;
  process.stdout.write = (chunk, ...rest) => { written.push(String(chunk)); return true; };
  try {
    built.source._pick();
  } finally {
    process.stdout.write = original;
  }
  assert.equal(built.source.getActiveLabel(), 'macos', 'the app\'s setting decides');
  assert.deepEqual(written, []);
});
