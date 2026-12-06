#!/usr/bin/env node
// V8 (Node.js) JSON.parse / JSON.stringify benchmark harness (warm).

import fs from 'node:fs';
import path from 'node:path';

const corpusDir = process.argv[2] || 'bench/compare/corpus';
const CASE_IDS = [
  'twitter_like',
  'canada_like',
  'citm_like',
  'strings_clean',
  'strings_escaped',
  'small_api',
];

function countNodes(v) {
  if (v === null || typeof v !== 'object') return 1;
  if (Array.isArray(v)) {
    let n = 1;
    for (let i = 0; i < v.length; i++) n += countNodes(v[i]);
    return n;
  }
  let n = 1;
  const keys = Object.keys(v);
  for (let i = 0; i < keys.length; i++) n += countNodes(v[keys[i]]);
  return n;
}

function median(arr) {
  arr.sort((a, b) => a - b);
  return arr[Math.floor(arr.length / 2)];
}

const out = {
  engine: 'v8',
  version: `${process.versions.v8} (Node ${process.version})`,
  cases: {},
};

let sink = 0;
for (const cid of CASE_IDS) {
  const file = path.join(corpusDir, `${cid}.json`);
  const buf = fs.readFileSync(file);
  const text = buf.toString('utf8');
  const bytes = buf.length;

  const isSmall = bytes < 4096;
  const parseIters = isSmall ? 20000 : (bytes < 800000 ? 25 : 10);
  const strIters = isSmall ? 20000 : (bytes < 800000 ? 25 : 10);

  // Warm-up V8 JIT & inline caches.
  let warm = null;
  for (let w = 0; w < (isSmall ? 5000 : 5); w++) {
    warm = JSON.parse(text);
    sink ^= JSON.stringify(warm).length;
  }
  const checksum = countNodes(warm);
  const strBytes = Buffer.byteLength(JSON.stringify(warm), 'utf8');

  const parseSamples = [];
  for (let s = 0; s < 5; s++) {
    const t0 = process.hrtime.bigint();
    for (let it = 0; it < parseIters; it++) {
      const v = JSON.parse(text);
      if (v === null) sink++;
    }
    const dt = Number(process.hrtime.bigint() - t0);
    parseSamples.push(dt / parseIters);
  }
  const parseNs = median(parseSamples);
  const parseMbps = (bytes / (1024 * 1024)) / (parseNs / 1e9);

  const strSamples = [];
  for (let s = 0; s < 5; s++) {
    const t0 = process.hrtime.bigint();
    for (let it = 0; it < strIters; it++) {
      const st = JSON.stringify(warm);
      sink ^= st.length;
    }
    const dt = Number(process.hrtime.bigint() - t0);
    strSamples.push(dt / strIters);
  }
  const strNs = median(strSamples);
  const strMbps = (strBytes / (1024 * 1024)) / (strNs / 1e9);

  out.cases[cid] = {
    bytes,
    parse_mbps: Number(parseMbps.toFixed(2)),
    parse_ns: Number(parseNs.toFixed(1)),
    stringify_mbps: Number(strMbps.toFixed(2)),
    stringify_ns: Number(strNs.toFixed(1)),
    stringify_bytes: strBytes,
    checksum,
  };
}

if (sink === 0x7fffffff) process.stderr.write('');
process.stdout.write(JSON.stringify(out) + '\n');
