// The featured matches of Soldat Agent Arena's page ("Up next", and what plays first): picked
// from the leaderboard, played once here, and kept as demos for the page to play back, so a
// visitor's browser only draws them. (A match a visitor picks is still played live, in their
// browser, by the site's embed: site/arena/embed.html.)
//
//   node tools/featured.mjs <published dir> [--draw <text>] [--tries <n>] [--jobs <n>] [--minutes <n>, tests only]
//
// Reads <dir>/leaderboard.json and the community modules in <dir>/modules/; the house bots are
// site/arena/modules/ (tools/ci-build.sh house). Writes <dir>/featured/<n>.srdm.gz (the demo),
// <dir>/featured/<n>.json (its sidecar: players and events, the player's marks), what the bots
// were thinking (<n>.meter.gz, each side's compute; <n>.plans.gz, each soldier's plan: see
// site/arena/thinking.js) and <dir>/featured.json.
//
// Which map and seed: the first 20 seconds decide whether a visitor stays, so each pair gets --tries
// candidates (12: three maps of the page's weighted pool, the drawn one and the next two, four
// seeds each; seeds sha256(<draw text>, the pair, the try)), their openings are played (--jobs at
// once) and judged by what the auto camera would show (tools/opening.mjs), and the best one on a
// map no earlier match took is recorded.
// featured.json keeps the seed and map (the page passes them to the embed), so a record and a live
// match of the same pair, seed and map are the same match. --tries 1: no search, the first seed.
import { readFileSync, writeFileSync, mkdirSync, rmSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { createHash } from 'node:crypto';
import { gzipSync } from 'node:zlib';
import { nodeMatch } from '../runner/play.mjs';
import { ThinkRecord } from '../site/arena/thinking.js';
import { Worker } from 'node:worker_threads';
import { availableParallelism } from 'node:os';
import { SECONDS } from './opening.mjs';

const args = process.argv.slice(2);
const dir = args[0] && !args[0].startsWith('--') ? args[0] : null;
const drawAt = args.indexOf('--draw');
const draw = drawAt >= 0 ? args[drawAt + 1] : new Date().toISOString().slice(0, 10);
if (!dir) { console.error('node tools/featured.mjs <published dir> [--draw <text>]'); process.exit(2); }
const minAt = args.indexOf('--minutes');
const MINUTES = minAt >= 0 ? Math.max(1, Math.min(10, +args[minAt + 1] || 10)) : 10;   // shorter only for tests
const COUNT = 4;
const num = (k, d, lo, hi) => { const i = args.indexOf(k); return i >= 0 ? Math.max(lo, Math.min(hi, Math.round(+args[i + 1]) || d)) : d; };
const TRIES = num('--tries', 12, 1, 40);
const JOBS = num('--jobs', Math.max(1, Math.min(4, availableParallelism() - 1)), 1, 32);

// the house bots the page shows, on their scales (leaderboard.json `scales`)
const HOUSE = [['flagrun-v2-max', 'top', 0], ['flagrun-v2-mid', 'top', -171], ['flagrun-v2', 'top', -444], ['stock-aimbot', 'bottom', 0]]
  .map(([id, scale, rating]) => ({ kind: 'house', id, name: id, scale, rating }));
const str = (e) => (e.scale === 'top' ? 1e6 : 0) + (e.rating ?? -1e5);

const board = JSON.parse(readFileSync(join(dir, 'leaderboard.json'), 'utf8'));
const B = (board.bots || []).filter((b) => existsSync(join(dir, b.module)))
  .map((b) => ({ ...b, kind: 'bot', id: `community/${b.login}/${b.name}` }));

// the same picks as the page's own fallback (site/index.html, buildQueue)
const targetOf = (bot) => HOUSE.filter((a) => str(a) > str(bot)).sort((x, y) => str(x) - str(y))[0] || HOUSE[0];
const picks = [], seen = new Set();
const add = (tag, a, b, why) => {
  if (!a || !b || a === b) return;
  const k = [a.id, b.id].sort().join('|');
  if (seen.has(k)) return;
  seen.add(k); picks.push({ tag, a, b, why });
};
if (B.length >= 2) add('Title fight', B[0], B[1], 'Number 1 against number 2');
if (B.length) {
  const newest = [...B].sort((x, y) => new Date(y.placed) - new Date(x.placed) || y.rank - x.rank)[0];
  if (Date.now() - new Date(newest.placed) < 14 * 864e5) {
    const above = B[newest.rank - 2], rival = above || B[newest.rank] || targetOf(newest);
    add('New arrival', newest, rival, `The newest bot, against ${above ? 'the bot above it' : rival.kind === 'house' ? rival.name : 'the bot below it'}`);
  }
  const climber = B.find((b) => HOUSE.some((a) => str(a) > str(b)));
  if (climber) { const t = targetOf(climber); add('Step up', climber, t, `${climber.name} takes on ${t.name}`); }
  let best = null;
  for (let i = 0; i + 1 < B.length; i++) {
    const x = B[i], y = B[i + 1];
    if (x.scale !== y.scale || x.rating == null || y.rating == null) continue;
    const gap = Math.abs(x.rating - y.rating);
    if (!seen.has([x.id, y.id].sort().join('|')) && (!best || gap < best.gap)) best = { x, y, gap };
  }
  if (best) add('Close call', best.x, best.y, `${best.gap} points apart`);
  add('Top house bot', B[0], HOUSE[0], 'Number 1 against the strongest house bot');
}
add('House match', HOUSE[0], HOUSE[1], 'The two strongest house bots');
add('House match', HOUSE[1], HOUSE[2], `${HOUSE[1].name} against ${HOUSE[2].name}`);
add('House match', HOUSE[2], HOUSE[3], `${HOUSE[2].name} against ${HOUSE[3].name}`);
const chosen = picks.slice(0, COUNT);

// the seed, and the map as the embed draws it from the seed
const maps = Object.keys(JSON.parse(readFileSync('site/arena/data/files.json', 'utf8')).maps).sort();
const seedOf = (m, k = 0) => 1 + (createHash('sha256').update(`${draw}:${m.a.id}:${m.b.id}${k ? ':' + k : ''}`).digest().readUInt32BE(0) % 9999);
// the page's map pool (site/index.html, MAP_POOL): the best maps to watch, weighted
const MAP_POOL = [['ctf_Guardian', 3], ['ctf_Rotten', 2], ['ctf_Ash', 1], ['ctf_Flash', 1], ['ctf_Hormone', 1], ['ctf_Division', 1], ['ctf_Arabic', 1], ['ctf_redshep', 1]];
const POOL_LIST = MAP_POOL.flatMap(([m, w]) => Array(w).fill(m)).filter((m) => maps.includes(m));
// a pair's candidate maps: the weighted draw from its first seed, then the next ones in the pool
// (the map decides more of how an opening looks than the seed does: some maps bring the two sides
// together in a second or two, some leave a long run first)
const MAPS_TRIED = 3;
const mapsOf = (seed) => {
  const k = (Math.imul(seed, 2654435761) >>> 0) % POOL_LIST.length, out = [];
  for (let i = 0; i < POOL_LIST.length && out.length < MAPS_TRIED; i++) {
    const m = POOL_LIST[(k + i) % POOL_LIST.length];
    if (!out.includes(m)) out.push(m);
  }
  return out;
};
const sideOf = (e) => (e.kind === 'house' ? { builtin: e.id } : { module: new Uint8Array(readFileSync(join(dir, e.module))), name: e.name });

// the candidates' openings, played --jobs at a time, each in a worker of its own
const opening = (o) => new Promise((resolve, reject) => {
  const w = new Worker(new URL('./opening.mjs', import.meta.url), { workerData: { opening: o } });
  w.once('message', resolve); w.once('error', reject);
  w.once('exit', (code) => code && reject(new Error(`opening worker exited with ${code}`)));
});
async function pool(tasks, n, run) {
  const out = new Array(tasks.length); let next = 0;
  await Promise.all(Array.from({ length: Math.min(n, tasks.length) }, async () => { while (next < tasks.length) { const i = next++; out[i] = await run(tasks[i]); } }));
  return out;
}
const t0 = Date.now();
// each pair's candidates: its maps in turn, a seed each (--tries in all; one: the drawn map, the first seed)
const cands = chosen.map((m) => { const ms = mapsOf(seedOf(m)); return Array.from({ length: TRIES }, (_, k) => ({ k, seed: seedOf(m, k), map: ms[k % ms.length] })); });
if (TRIES > 1) {
  const flat = cands.flatMap((cs, i) => cs.map((c) => ({ c, m: chosen[i] })));
  const scores = await pool(flat, JOBS, ({ c, m }) => opening({ map: c.map, seed: c.seed, minutes: MINUTES, alpha: sideOf(m.a), bravo: sideOf(m.b) }));
  flat.forEach(({ c }, i) => { c.opening = scores[i]; });
  console.log(`featured: ${flat.length} openings of ${SECONDS} s played, ${JOBS} at a time, ${((Date.now() - t0) / 1000).toFixed(0)} s`);
}
// each pair's best opening on a map no earlier match has (each featured match on a map of its own;
// the page takes it from featured.json)
const usedMaps = new Set();
for (const [i, m] of chosen.entries()) {
  const free = cands[i].filter((c) => !usedMaps.has(c.map));
  const pool = free.length ? free : cands[i];
  if (TRIES === 1) { m.pick = pool[0]; usedMaps.add(m.pick.map); continue; }
  const ranked = [...pool].sort((x, y) => y.opening.score - x.opening.score || x.k - y.k);
  m.pick = ranked[0];
  usedMaps.add(m.pick.map);
  const s = ranked.map((c) => c.opening.score);
  console.log(`featured ${i}: try ${m.pick.k} on ${m.pick.map} (seed ${m.pick.seed}), opening ${m.pick.opening.score} (candidates ${Math.min(...s)} to ${Math.max(...s)})`);
}

rmSync(join(dir, 'featured'), { recursive: true, force: true });
mkdirSync(join(dir, 'featured'), { recursive: true });
const out = [];
for (const [n, m] of chosen.entries()) {
  const { seed, map } = m.pick, t0 = Date.now();
  // the house bots as the embed plays them: trusted (their debug hook) is what soldat.live runs too
  const match = await nodeMatch({ map, seed, minutes: MINUTES, alpha: sideOf(m.a), bravo: sideOf(m.b), onOut: () => {} });
  const parts = [], events = [];
  const think = new ThinkRecord({ alpha: !!match.info.sides.alpha.module, bravo: !!match.info.sides.bravo.module });
  for (let i = 0; ; i++) {
    const k = match.step(1);
    if (k) think.add(match.inspect());
    if (i % 60 === 59 || match.result()) { parts.push(match.take()); events.push(...match.events()); }
    if (match.result()) break;
    if (!k) throw new Error('no tick played and no result');
  }
  parts.push(match.take()); events.push(...match.events());
  const r = match.result();
  writeFileSync(join(dir, 'featured', `${n}.srdm.gz`), gzipSync(Buffer.concat(parts), { level: 9 }));
  writeFileSync(join(dir, 'featured', `${n}.meter.gz`), gzipSync(think.meterBytes(), { level: 9 }));
  writeFileSync(join(dir, 'featured', `${n}.plans.gz`), gzipSync(think.plansBytes(), { level: 9 }));
  writeFileSync(join(dir, 'featured', `${n}.json`), JSON.stringify({
    version: 1, map, seed, minutes: MINUTES, ticks_per_second: 60, ticks: r.ticks,
    alpha: { bot: m.a.id }, bravo: { bot: m.b.id }, players: match.players(), events,
  }) + '\n');
  const winner = r.result === 'draw' ? 'draw' : r.result === 'win' ? 'alpha' : 'bravo';
  out.push({ tag: m.tag, why: m.why, alpha: m.a.id, bravo: m.b.id, seed, map, rec: n, winner, score: [r.caps, r.opp_caps], ticks: r.ticks,
    ...(m.pick.opening ? { opening: { ...m.pick.opening, try: m.pick.k, tries: TRIES } } : {}) });
  console.log(`featured ${n}: ${m.a.id} ${r.caps} : ${r.opp_caps} ${m.b.id} on ${map} (seed ${seed}), ${((Date.now() - t0) / 1000).toFixed(0)} s`);
}
writeFileSync(join(dir, 'featured.json'), JSON.stringify({ made: new Date().toISOString(), draw, matches: out }, null, 1) + '\n');
