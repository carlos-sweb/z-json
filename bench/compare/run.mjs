#!/usr/bin/env node
// Interleaved cross-engine benchmark runner & reporter for z-json.
// Usage: node bench/compare/run.mjs [rounds=5] [out_json]

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';

const rounds = Number(process.argv[2] || 5);
const outJson = process.argv[3] || 'bench/compare/raw/results.json';
const cmpDir = path.resolve('bench/compare');
const binDir = path.join(cmpDir, 'bin');
const corpusDir = path.join(cmpDir, 'corpus');

const CASE_IDS = [
  'twitter_like',
  'canada_like',
  'citm_like',
  'strings_clean',
  'strings_escaped',
  'small_api',
];

const ENGINES = [
  { id: 'zjson_doc',         label: 'zjson_doc', cmd: path.join(binDir, 'zjson_xbench'),   args: [corpusDir, '--mode', 'doc'] },
  { id: 'zjson_gpa',         label: 'zjs_gpa',   cmd: path.join(binDir, 'zjson_xbench'),   args: [corpusDir, '--mode', 'gpa'] },
  { id: 'zjson_arena',       label: 'zjs_arn',   cmd: path.join(binDir, 'zjson_xbench'),   args: [corpusDir, '--mode', 'arena'] },
  { id: 'yyjson',            label: 'yyjson',    cmd: path.join(binDir, 'yyjson_bench'),   args: [corpusDir] },
  { id: 'simdjson_dom',      label: 'simd_dom',  cmd: path.join(binDir, 'simdjson_bench'), args: [corpusDir, '--mode', 'dom'] },
  { id: 'simdjson_ondemand', label: 'simd_od',   cmd: path.join(binDir, 'simdjson_bench'), args: [corpusDir, '--mode', 'ondemand'] },
  { id: 'sonic_rs',          label: 'sonic_rs',  cmd: path.join(binDir, 'sonic_bench'),    args: [corpusDir] },
  { id: 'v8',                label: 'v8',        cmd: process.execPath,                    args: [path.join(cmpDir, 'v8_bench.mjs'), corpusDir] },
];

const manifest = JSON.parse(fs.readFileSync(path.join(corpusDir, 'manifest.json'), 'utf8'));
const versions = {};
const samples = {};
for (const e of ENGINES) {
  samples[e.id] = {};
  for (const cid of CASE_IDS) {
    samples[e.id][cid] = { parse_mbps: [], parse_ns: [], stringify_mbps: [], stringify_ns: [], stringify_bytes: null, checksum: null };
  }
}

for (let r = 0; r < rounds; r++) {
  const order = ENGINES.map((_, idx) => ENGINES[(idx + r) % ENGINES.length]);
  for (const eng of order) {
    const raw = execFileSync(eng.cmd, eng.args, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
    const parsed = JSON.parse(raw);
    versions[eng.id] = parsed.version;
    for (const cid of CASE_IDS) {
      const c = parsed.cases[cid];
      const expectedNodes = manifest.cases[cid].nodes;
      if (c.checksum !== expectedNodes) {
        throw new Error(`Checksum mismatch: ${eng.id} on ${cid}: got ${c.checksum}, expected ${expectedNodes}`);
      }
      const bucket = samples[eng.id][cid];
      bucket.parse_mbps.push(c.parse_mbps);
      bucket.parse_ns.push(c.parse_ns);
      if (c.stringify_mbps !== null) {
        bucket.stringify_mbps.push(c.stringify_mbps);
        bucket.stringify_ns.push(c.stringify_ns);
        bucket.stringify_bytes = c.stringify_bytes;
      }
      bucket.checksum = c.checksum;
    }
  }
  process.stderr.write(`round ${r + 1}/${rounds} done (all checksums verified)\n`);
}

function summarize(arr, higherIsBetter) {
  if (!arr.length) return null;
  const sorted = [...arr].sort((a, b) => a - b);
  return {
    best: higherIsBetter ? sorted[sorted.length - 1] : sorted[0],
    median: sorted[Math.floor(sorted.length / 2)],
    min: sorted[0],
    max: sorted[sorted.length - 1],
    n: sorted.length,
  };
}

const summary = {};
for (const e of ENGINES) {
  summary[e.id] = {};
  for (const cid of CASE_IDS) {
    const b = samples[e.id][cid];
    summary[e.id][cid] = {
      bytes: manifest.cases[cid].bytes,
      nodes: manifest.cases[cid].nodes,
      stringify_bytes: b.stringify_bytes,
      parse_mbps: summarize(b.parse_mbps, true),
      parse_ns: summarize(b.parse_ns, false),
      stringify_mbps: summarize(b.stringify_mbps, true),
      stringify_ns: summarize(b.stringify_ns, false),
    };
  }
}

fs.mkdirSync(path.dirname(outJson), { recursive: true });
fs.writeFileSync(outJson, JSON.stringify({
  generated: new Date().toISOString(),
  rounds,
  cpu: os.cpus()[0]?.model || 'unknown',
  versions,
  manifest: manifest.cases,
  summary,
}, null, 2) + '\n');

const fmtM = (obj) => obj ? obj.best.toFixed(1).padStart(9) : '      n/a';
const fmtN = (obj) => obj ? obj.best.toFixed(0).padStart(9) : '      n/a';
const header = 'case'.padEnd(18) + ' ' + ENGINES.map((e) => e.label.padStart(9)).join(' ');
const rule = '-'.repeat(header.length);

console.log(`\n=== PARSE Throughput (MB/s, best of ${rounds} interleaved rounds) ===`);
console.log(header);
console.log(rule);
for (const cid of CASE_IDS) {
  const cols = ENGINES.map((e) => fmtM(summary[e.id][cid].parse_mbps)).join(' ');
  console.log(`${cid.padEnd(18)} ${cols}`);
}

console.log(`\n=== STRINGIFY Throughput (MB/s, best of ${rounds} interleaved rounds) ===`);
console.log(header);
console.log(rule);
for (const cid of CASE_IDS) {
  const cols = ENGINES.map((e) => fmtM(summary[e.id][cid].stringify_mbps)).join(' ');
  console.log(`${cid.padEnd(18)} ${cols}`);
}

console.log(`\n=== small_api Latency (ns/op, best of ${rounds} rounds; lower is better) ===`);
console.log(header);
console.log(rule);
console.log(`${'parse_ns'.padEnd(18)} ${ENGINES.map((e) => fmtN(summary[e.id].small_api.parse_ns)).join(' ')}`);
console.log(`${'stringify_ns'.padEnd(18)} ${ENGINES.map((e) => fmtN(summary[e.id].small_api.stringify_ns)).join(' ')}`);
console.log(`\nSaved JSON report to ${outJson}`);
