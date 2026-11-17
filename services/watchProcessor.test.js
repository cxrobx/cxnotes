'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { processWatchRecording } = require('./watchProcessor');

test('watch processing preserves strict provider settings, recording date, and cleared vault', async t => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'watch-process-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const options = { provider: 'ollama', strict: true, models: { ollama: 'local-model' } };
  const calls = [];
  const stages = [];
  const result = await processWatchRecording(directory, { startedAt: '2026-11-16T12:00:00.000Z' }, {
    onStage: (stage, status) => stages.push([stage, status]),
    convert: async (source, output) => { calls.push('convert'); assert.ok(source.endsWith('audio.m4a')); },
    transcribe: async (wav, output, callback, prefix) => { calls.push('transcribe'); assert.match(prefix, /2026-11-16_\d{2}-00-00_session_transcript$/); return `${prefix}.txt`; },
    readOptions: () => options,
    readProfile: () => ({ profile: {} }),
    generateNotes: async (transcript, callback, actual) => { calls.push('summarise'); assert.deepEqual(actual, options); return path.join(directory, 'notes.md'); },
    resolveVault: () => null,
    exportNotes: (notes, vault, actual) => {
      calls.push('export'); assert.equal(vault, null); assert.equal(actual.startTime, '2026-11-16T12:00:00.000Z'); return null;
    },
  });
  assert.deepEqual(calls, ['convert', 'transcribe', 'summarise', 'export']);
  assert.deepEqual(stages, ['conversion', 'transcription', 'summarisation', 'export']
    .flatMap(stage => [[stage, 'started'], [stage, 'complete']]));
  assert.equal(result.exported, null);
  assert.ok(result.transcript.endsWith('_transcript.txt'));
});

test('conversion failure never reaches summarisation or filing', async t => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'watch-process-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  let called = false;
  const stages = [];
  await assert.rejects(processWatchRecording(directory, { startedAt: '2026-11-16T12:00:00Z' }, {
    onStage: (stage, status) => stages.push([stage, status]),
    convert: async () => { throw new Error('bad audio'); },
    transcribe: async () => { called = true; },
  }), /bad audio/);
  assert.equal(called, false);
  assert.deepEqual(stages, [['conversion', 'started'], ['conversion', 'failed']]);
});
