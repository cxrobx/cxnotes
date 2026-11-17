'use strict';

// Never copy arbitrary client fields, error messages, paths or transcript content.
// Diagnostics are best-effort metadata, not grounds for rejecting retained audio.
const DATE_FIELDS = ['savedAt', 'watchTransferQueuedAt', 'watchTransferFinishedAt',
  'phoneReceivedAt', 'firstUploadEnqueuedAt', 'lastUploadEnqueuedAt',
  'lastConnectivityWaitAt', 'lastUploadFinishedAt', 'uploadAcknowledgedAt'];
const NUMBER_FIELDS = ['watchTransferErrorCode', 'uploadAttempts',
  'lastUploadHTTPStatus', 'lastUploadErrorCode'];
const STAGES = new Set(['conversion', 'transcription', 'summarisation', 'export']);

function readTransferDiagnostics(header) {
  if (typeof header !== 'string' || header.length > 4096 || !/^[A-Za-z0-9+/]+={0,2}$/.test(header)) return undefined;
  let value;
  try { value = JSON.parse(Buffer.from(header, 'base64').toString('utf8')); }
  catch { return undefined; }
  if (!value || typeof value !== 'object' || Array.isArray(value)) return undefined;
  const safe = {};
  for (const key of DATE_FIELDS) {
    if (typeof value[key] === 'string' && value[key].length <= 32 && Number.isFinite(Date.parse(value[key]))) {
      safe[key] = new Date(value[key]).toISOString();
    }
  }
  for (const key of NUMBER_FIELDS) {
    if (Number.isSafeInteger(value[key]) && Math.abs(value[key]) <= 1_000_000) safe[key] = value[key];
  }
  return Object.keys(safe).length ? safe : undefined;
}

module.exports = { readTransferDiagnostics, STAGES };
