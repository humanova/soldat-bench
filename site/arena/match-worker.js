// The workshop's match worker (notes/modules.md): one match between bot modules and/or the
// runner's built-in bots (host.js), played in this thread, its demo streamed to the player as
// the arena's worker does (worker.js: the same 'demo', 'events', 'stats', 'result' messages),
// and every tick recorded for the inspector (record.js). A module worker:
//   new Worker(new URL('../arena/match-worker.js', import.meta.url), { type: 'module' })
//
// The page posts:
//   {type: 'start', map, seed, minutes, alpha, bravo, alphaDelay, bravoDelay, ahead, demo, record}
//       alpha, bravo: {builtin: 'stock' | 'stock-aimbot' | 'starter' | '<anchor>'}
//                     {module: ArrayBuffer | Uint8Array | WebAssembly.Module, name}
//                     {url: '<a .wasm>', name}   (fetched here, e.g. the compile service's;
//                     a relative URL is the worker's, so pass an absolute one)
//       ahead: seconds of match played past the picture (default 30; 0: no limit, as fast as it
//       goes, for a gauntlet); demo: false to make no demo (a gauntlet's match); record: false
//       to keep no inspector record
//   {type: 'watch', at, playing}     the picture's position (demo ticks), as for worker.js
//   {type: 'inspect', tick, id}      that tick's inspect() (played on to it if need be)
//   {type: 'compute', from, to, id}  each side's instructions, bank and overrun a tick
//   {type: 'run'}                    play on to the end, ignoring the picture
// It posts:
//   {type: 'ready', info}            the players, weapons, button names, the clock, the sides
//   {type: 'demo', bytes, done} {type: 'events', events} {type: 'stats', ...}   as worker.js
//   {type: 'plans'}                  once, when a bot first sends a plan with a path (lib.plan)
//   {type: 'progress', ticks, compute: {from, to, alpha: {used, bank, over}, bravo}}
//                                    after each slice: the ticks made and their compute
//   {type: 'overrun', side, tick, kind, call, message}   as they happen ('fuel' or 'trap')
//   {type: 'inspect', tick, id, data}   {type: 'compute', id, data}
//   {type: 'result', line}           the harness's JSON line with `meter` and `overruns`
//   {type: 'error', message}
import { createMatch } from './host.js';
import { Record } from './record.js';

const SLICE_MS = 40;
const POST_MS = 250;

let match = null, rec = null, opts = null;
let watch = { at: 0, playing: true };
let made = 0, busyMs = 0, wallStart = 0, lastPost = 0, parked = false, over = false, running = false;
let pending = [], pendingEvents = [], posted = 0, computeFrom = 1, overrunsSent = { alpha: 0, bravo: 0 };
let planned = false; // a soldier's plan with a path has come (from either side)
let wantTick = 0; // an inspect asked past what is made: play to it
const waiting = []; // inspects to answer once made

async function side(s) {
  if (!s) return s;
  if (s.url) { // relative to this worker's URL: pass an absolute one
    const r = await fetch(s.url);
    if (!r.ok) throw new Error(`${s.url}: HTTP ${r.status}`);
    return { module: new Uint8Array(await r.arrayBuffer()), name: s.name || 'bot' };
  }
  return s;
}

async function start(m) {
  opts = { ahead: 30, demo: true, record: true, ...m };
  match = await createMatch({
    map: m.map, seed: m.seed, minutes: m.minutes || 10, alpha: await side(m.alpha), bravo: await side(m.bravo),
    alphaDelay: m.alphaDelay || 0, bravoDelay: m.bravoDelay || 0,
    onOut: (line, err, who) => (err ? console.warn : console.log)(`[${who}]`, line),
  });
  rec = opts.record ? new Record(match.info) : null;
  wallStart = performance.now();
  postMessage({ type: 'ready', info: match.info });
  postMessage({ type: 'players', players: match.players() });
  loop();
}

function flush(force) {
  if (opts.demo) {
    const b = match.take();
    if (b.length) pending.push(b);
  } else match.take();
  const ev = match.events();
  if (ev.length) pendingEvents.push(...ev);
  // overruns as they happen
  for (const s of ['alpha', 'bravo']) {
    const b = match.bots[s];
    if (!b) continue;
    while (overrunsSent[s] < b.overruns.length) postMessage({ type: 'overrun', side: s, ...b.overruns[overrunsSent[s]++] });
    // the first plan with a path (lib.plan): the page offers the plans only for a match that has them
    if (!planned && b.plans?.size && [...b.plans.values()].some((p) => p.path)) { planned = true; postMessage({ type: 'plans' }); }
  }
  const now = performance.now();
  if (!force && now - lastPost < POST_MS) return;
  const st = match.stats();
  if (opts.demo && !posted && !over && st.taken_ticks < 60) return; // the first chunk: the demo's opening and some ticks
  lastPost = now;
  if (pending.length) {
    const n = pending.reduce((t, p) => t + p.length, 0);
    const all = new Uint8Array(n);
    let at = 0;
    for (const p of pending) { all.set(p, at); at += p.length; }
    pending = [];
    postMessage({ type: 'demo', bytes: all.buffer, done: over }, [all.buffer]);
    posted++;
  } else if (over && opts.demo) postMessage({ type: 'demo', bytes: new ArrayBuffer(0), done: true });
  if (pendingEvents.length) { postMessage({ type: 'events', events: pendingEvents }); pendingEvents = []; }
  const wall = (now - wallStart) / 1000;
  postMessage({
    type: 'stats', ...st, ahead: st.taken_ticks - watch.at, parked,
    speed: busyMs > 0 ? (made / 60) / (busyMs / 1000) : 0, wallSpeed: wall > 0 ? (made / 60) / wall : 0, busyMs: Math.round(busyMs),
  });
  if (rec && rec.ticks >= computeFrom) {
    const c = rec.compute(computeFrom, rec.ticks);
    computeFrom = rec.ticks + 1;
    postMessage({ type: 'progress', ticks: made, compute: c });
  } else postMessage({ type: 'progress', ticks: made });
  if (over) postMessage({ type: 'result', line: match.result() });
}

function answer() {
  for (let i = waiting.length - 1; i >= 0; i--) {
    const q = waiting[i];
    if (q.tick <= made || over) { postMessage({ type: 'inspect', id: q.id, tick: q.tick, data: rec ? rec.get(Math.min(q.tick, made)) : match.inspect() }); waiting.splice(i, 1); }
  }
}

function loop() {
  running = false;
  if (!match || over) return;
  const t0 = performance.now();
  const ahead = opts.ahead > 0 ? opts.ahead * 60 : Infinity;
  while (performance.now() - t0 < SLICE_MS) {
    if (made - 1 - watch.at >= ahead && made >= wantTick) break;
    const k = match.step(1);
    made += k;
    if (k && rec) rec.add(match);
    if (match.result()) { over = true; break; }
    if (!k) break;
  }
  busyMs += performance.now() - t0;
  flush(over);
  answer();
  if (over) return;
  if (made - 1 - watch.at >= ahead && made >= wantTick) { parked = true; flush(true); return; }
  parked = false;
  running = true;
  setTimeout(loop, 0);
}

const kick = () => { if (match && !over && !running) loop(); };

onmessage = (e) => {
  const m = e.data;
  try {
    if (m.type === 'start') {
      if (match) throw new Error('one match a worker: make a new one');
      start(m).catch((err) => postMessage({ type: 'error', message: String(err && err.message || err) }));
    } else if (m.type === 'watch') {
      watch = { at: m.at | 0, playing: !!m.playing };
      kick();
    } else if (m.type === 'inspect') {
      if (!match) return;
      waiting.push({ tick: m.tick | 0, id: m.id });
      if ((m.tick | 0) > made) { wantTick = Math.max(wantTick, m.tick | 0); kick(); } else answer();
    } else if (m.type === 'compute') {
      postMessage({ type: 'compute', id: m.id, data: rec ? rec.compute(m.from || 1, m.to || rec.ticks) : null });
    } else if (m.type === 'run') {
      if (opts) opts.ahead = 0;
      kick();
    }
  } catch (err) {
    postMessage({ type: 'error', message: String(err && err.message || err) });
  }
};
