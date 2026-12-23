'use strict';

const test = require('node:test');
const assert = require('node:assert');
const path = require('path');
const {
  resolveCalendarHelper, INSTALLED_APP_EXECUTABLE, INSTALLED_HELPER_PATH, CALENDAR_HELPER_FLAG,
} = require('./paths');

const only = (...present) => (p) => present.includes(p);

test('the installed native app is preferred, behind --calendar-helper', () => {
  const r = resolveCalendarHelper({ repoRoot: '/repo', existsSync: only(INSTALLED_APP_EXECUTABLE) });
  assert.deepStrictEqual(r, { command: INSTALLED_APP_EXECUTABLE, prefixArgs: [CALENDAR_HELPER_FLAG] });
});

test('an installed Electron app keeps using its signed Resources helper', () => {
  const r = resolveCalendarHelper({
    repoRoot: '/repo', existsSync: only(INSTALLED_APP_EXECUTABLE, INSTALLED_HELPER_PATH),
  });
  assert.deepStrictEqual(r, { command: INSTALLED_HELPER_PATH, prefixArgs: [] });
});

test('with nothing installed, a dev build of the native app is used', () => {
  const dev = path.join('/repo', 'macos', '.build', 'debug', 'CXNotes');
  const r = resolveCalendarHelper({ repoRoot: '/repo', existsSync: only(dev) });
  assert.deepStrictEqual(r, { command: dev, prefixArgs: [CALENDAR_HELPER_FLAG] });
});

test('the legacy dev helper is the last resort', () => {
  const r = resolveCalendarHelper({ repoRoot: '/repo', existsSync: only() });
  assert.strictEqual(r.command, path.join('/repo', 'native', 'calendar-helper', '.build', 'release', 'calendar-helper'));
  assert.deepStrictEqual(r.prefixArgs, []);
});
