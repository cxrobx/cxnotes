'use strict';

const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { execFile } = require('node:child_process');
const { resolveBinary } = require('../utils/binaries');
const { transcribe } = require('./transcriber');
const { generateNotes, exportNotesToObsidian } = require('./summariser');
const { readStoredLlmOptions } = require('./llmProviders');
const { readStoredProfile, setVaultProfile } = require('./vaultProfile');
const { resolveVaultDirectoryForScript } = require('./vaultLocator');

/** One mono room recording: never invent speaker identities or dual-track labels. */
async function processWatchRecording(directory, record, deps = {}) {
  const stage = async (name, operation) => {
    deps.onStage?.(name, 'started');
    try {
      const result = await operation();
      deps.onStage?.(name, 'complete');
      return result;
    } catch (error) {
      deps.onStage?.(name, 'failed');
      throw error;
    }
  };
  const convert = deps.convert || ((source, output) => new Promise((resolve, reject) => {
    const ffmpeg = resolveBinary('ffmpeg');
    if (!ffmpeg) return reject(new Error('Install ffmpeg to process watch audio.'));
    execFile(ffmpeg, ['-nostdin', '-v', 'error', '-y', '-i', source,
      '-vn', '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', output],
    { timeout: 5 * 60 * 1000, maxBuffer: 1024 * 1024 }, error => error ? reject(new Error('Audio conversion failed.')) : resolve());
  }));
  const wav = path.join(directory, 'audio.wav');
  // Timestamp in the prefix preserves the recording date in the existing summariser.
  const when = new Date(record.startedAt);
  const two = n => String(n).padStart(2, '0');
  const stamp = `${when.getFullYear()}-${two(when.getMonth() + 1)}-${two(when.getDate())}_${two(when.getHours())}-${two(when.getMinutes())}-${two(when.getSeconds())}`;
  const prefix = path.join(directory, `${stamp}_session_transcript`);
  await stage('conversion', () => convert(path.join(directory, 'audio.m4a'), wav));
  const transcript = await stage('transcription', () => (deps.transcribe || transcribe)(wav, directory, undefined, prefix));
  // Read fresh per job: respect the desktop's strict-local preference and vault setting.
  const options = (deps.readOptions || readStoredLlmOptions)();
  const profile = (deps.readProfile || readStoredProfile)();
  setVaultProfile(profile.profile);
  const summary = await stage('summarisation', () => (deps.generateNotes || generateNotes)(transcript, undefined, options));
  const vault = (deps.resolveVault || resolveVaultDirectoryForScript)({ preferPaths: [path.join(os.homedir(), 'Documents', 'CX')] });
  // Inbox is deliberately conservative: no client routing from unverified voices.
  // Save the export path before marking the job complete so retries reuse it.
  const exportState = path.join(directory, 'export.json');
  const previous = fs.existsSync(exportState) ? JSON.parse(fs.readFileSync(exportState, 'utf8')).path : null;
  const exported = await stage('export', () => (deps.exportNotes || exportNotesToObsidian)(summary, vault, {
    title: 'Watch conversation', startTime: record.startedAt, subdirectory: 'Inbox', existingPath: previous,
  }));
  require('./watchReceiver').atomicJSON(exportState, { path: exported });
  return { transcript, summary, exported };
}

module.exports = { processWatchRecording };
