#!/usr/bin/env node
// Deterministic JSON benchmark corpus generator for z-json vs yyjson/simdjson/sonic-rs/V8.
// Produces 6 reproducible JSON files + manifest.json with SHA-256 hashes.

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const outDir = process.argv[2] || 'bench/compare/corpus';
fs.mkdirSync(outDir, { recursive: true });

function makeRng(seed) {
  let s = seed >>> 0;
  return () => {
    s ^= s << 13;
    s ^= s >>> 17;
    s ^= s << 5;
    return (s >>> 0);
  };
}

function sha256(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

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

// 1. twitter_like (~600 KiB): nested objects, mixed types, Unicode, light escapes
function genTwitter() {
  const rng = makeRng(0x20260601);
  const words = [
    'zig', 'simd', 'avx2', 'json', 'parser', 'fast', 'engine', 'memory',
    'latency', 'throughput', 'benchmark', 'café', 'naïve', '日本語', '🚀',
    'stream', 'buffer', 'vector', 'alloc', 'zero-copy', 'schema', 'runtime',
  ];
  const statuses = [];
  for (let i = 0; i < 1200; i++) {
    const wc = 8 + (rng() % 14);
    const parts = [];
    for (let j = 0; j < wc; j++) parts.push(words[rng() % words.length]);
    const text = parts.join(' ') + (i % 5 === 0 ? ' "quote"\nline2' : '');
    statuses.push({
      id: 1000000000000 + i * 7919,
      created_at: `2026-12-06T0${i % 10}:${String(i % 60).padStart(2, '0')}:00Z`,
      text,
      truncated: (i % 7) === 0,
      retweet_count: rng() % 5000,
      favorite_count: rng() % 20000,
      in_reply_to_status_id: (i % 3 === 0) ? null : (999000000 + i),
      lang: (i % 4 === 0) ? 'es' : 'en',
      user: {
        id: 50000 + (i % 300),
        name: `User ${i % 300} — Dev`,
        screen_name: `dev_user_${i % 300}`,
        followers_count: rng() % 100000,
        friends_count: rng() % 2000,
        verified: (i % 11) === 0,
        description: `Building systems in Zig #${i % 50}`,
      },
      entities: {
        hashtags: [
          { text: words[rng() % words.length], indices: [0, 6] },
          { text: words[rng() % words.length], indices: [7, 15] },
        ],
        urls: (i % 2 === 0) ? [{ url: `https://example.org/p/${i}`, display: `example.org/p/${i}` }] : [],
      },
    });
  }
  return JSON.stringify({ statuses, search_metadata: { count: statuses.length, completed_in: 0.042 } });
}

// 2. canada_like (~2.0 MiB): GeoJSON FeatureCollection dense in f64 coordinates
function genCanada() {
  const rng = makeRng(0x20260602);
  const features = [];
  for (let f = 0; f < 160; f++) {
    const ring = [];
    let lon = -135.0 + (rng() % 7000) / 100.0;
    let lat = 42.0 + (rng() % 3000) / 100.0;
    for (let p = 0; p < 400; p++) {
      lon += ((rng() % 2001) - 1000) / 100000.0;
      lat += ((rng() % 2001) - 1000) / 100000.0;
      ring.push([Number(lon.toFixed(6)), Number(lat.toFixed(6))]);
    }
    features.push({
      type: 'Feature',
      properties: { name: `Region_${f}`, area_km2: Number(((rng() % 900000) / 13.7).toFixed(3)) },
      geometry: { type: 'Polygon', coordinates: [ring] },
    });
  }
  return JSON.stringify({ type: 'FeatureCollection', features });
}

// 3. citm_like (~1.5 MiB, pretty-printed 2-space indent): whitespace + repeated keys + ints + nulls
function genCitm() {
  const rng = makeRng(0x20260603);
  const events = {};
  const performances = [];
  for (let i = 0; i < 600; i++) {
    events[String(10000 + i)] = {
      id: 10000 + i,
      name: `Concert Event #${i}`,
      description: (i % 3 === 0) ? null : `Live performance series ${i % 20}`,
      logo: null,
      subTopicIds: [100 + (i % 15), 200 + (i % 30)],
      topicIds: [1, 2, 3 + (i % 7)],
    };
  }
  for (let i = 0; i < 1400; i++) {
    const prices = [];
    for (let j = 0; j < 4; j++) {
      prices.push({ amount: 2500 + (rng() % 15000), audienceSubCategoryId: 10 + j, seatCategoryId: 100 + j });
    }
    performances.push({
      eventId: 10000 + (i % 600),
      id: 500000 + i,
      logo: null,
      name: null,
      prices,
      seatCategories: [
        { areas: [{ areaId: 1000 + (i % 50), blockIds: [] }], seatCategoryId: 100 },
        { areas: [{ areaId: 2000 + (i % 50), blockIds: [1, 2, 3] }], seatCategoryId: 101 },
      ],
      start: 1700000000000 + i * 3600000,
      venueCode: `HALL_${i % 12}`,
    });
  }
  return JSON.stringify({ events, performances }, null, 2);
}

// 4. strings_clean (~1.0 MiB): long clean strings without backslashes (SIMD scan/copy ceiling)
function genStringsClean() {
  const rng = makeRng(0x20260604);
  const alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-./:';
  const items = [];
  for (let i = 0; i < 2400; i++) {
    const makeStr = (len) => {
      let out = '';
      for (let k = 0; k < len; k++) out += alphabet[rng() % alphabet.length];
      return out;
    };
    items.push({
      key: `record_identifier_${String(i).padStart(6, '0')}`,
      title: makeStr(64),
      summary: makeStr(180),
      url: `https://cdn.example.net/assets/v1/${makeStr(48)}.json`,
    });
  }
  return JSON.stringify({ items });
}

// 5. strings_escaped (~512 KiB): heavy escapes (\", \\, \n, \t, \uXXXX, surrogate pairs)
function genStringsEscaped() {
  const rng = makeRng(0x20260605);
  const snippets = [
    'path\\\\to\\\\file\\n\\t\\"quoted\\" value',
    'line1\\nline2\\r\\n\\tindented \\"ok\\" \\\\ end',
    'unicode \\u0041\\u00e9\\u00f1 and emoji \\ud83d\\ude00\\ud83d\\ude80!',
    'ctrl \\u0001\\u0007\\u001f + slash \\/ + quote \\"test\\"',
  ];
  const parts = [];
  for (let i = 0; i < 1800; i++) {
    const a = snippets[rng() % snippets.length];
    const b = snippets[rng() % snippets.length];
    parts.push(`{"id":${i},"msg":"${a} | ${b}","tag":"\\"${i}\\"\\\\${a}"}`);
  }
  return `{"escaped":[${parts.join(',')}]}`;
}

// 6. small_api (~512 B): typical REST JSON payload (latency in ns)
function genSmallApi() {
  return JSON.stringify({
    ok: true,
    request_id: 'req_01J9X7K2M8N4P6Q8R0S2T4V6W8',
    user: {
      id: 482910,
      username: 'carlos_dev',
      email: 'carlos@example.dev',
      roles: ['admin', 'maintainer', 'ci'],
      active: true,
      balance: 1492.75,
      quota: null,
    },
    metrics: { latency_ms: 1.42, cache_hit: true, retries: 0 },
  });
}

const specs = [
  ['twitter_like', genTwitter],
  ['canada_like', genCanada],
  ['citm_like', genCitm],
  ['strings_clean', genStringsClean],
  ['strings_escaped', genStringsEscaped],
  ['small_api', genSmallApi],
];

const manifest = { generated: new Date().toISOString(), cases: {} };
for (const [id, fn] of specs) {
  const text = fn();
  const buf = Buffer.from(text, 'utf8');
  const file = path.join(outDir, `${id}.json`);
  fs.writeFileSync(file, buf);
  const parsed = JSON.parse(text);
  const nodes = countNodes(parsed);
  manifest.cases[id] = {
    file: `${id}.json`,
    bytes: buf.length,
    sha256: sha256(buf),
    nodes,
  };
  console.log(`${id.padEnd(18)} ${String(buf.length).padStart(9)} B  nodes=${String(nodes).padStart(8)}  sha256=${manifest.cases[id].sha256.slice(0, 12)}`);
}
fs.writeFileSync(path.join(outDir, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n');
