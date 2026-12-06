// Soldat Agent Arena's match, in a frame on the arena page and the viewer: two bots play here, in
// a worker (match-worker.js, the same match as placement's), and the player (../player/index.html,
// in a frame of its own) shows it as it is made. Over the picture, when asked, each soldier's plan
// for the next second; to the page around it, each side's compute and (&think=1) what each soldier
// is thinking at the tick on the screen.
//
//   embed.html?alpha=<id>&bravo=<id>&seed=<n>      (&map=ctf_X, else drawn from the seed)
//     &minutes=<n>                                 shorter than the full 10
//     &controls=1                                  the player's own bar (pause, timeline, speed, camera,
//                                                  sound, fullscreen): the viewer's full control
//     &camera=<auto|wide|map|1-6>                  the camera to start with
//     &plans=1                                     the plans drawn from the start
//     &think=1                                     'arena-tick' for every tick shown (the viewer's cards)
//   embed.html?rec=<n>&alpha=<id>&bravo=<id>&seed=<n>&map=ctf_X[&v=<text>]
//     a featured match, recorded (tools/featured.mjs): ../featured/<n>.srdm.gz and its sidecar
//     <n>.json, played back; no bot runs here. Its compute (<n>.meter.gz) and plans (<n>.plans.gz,
//     fetched once the plans are drawn) come beside it. v: the record's version (a cache key).
//   <id>: a house bot by name (stock, stock-aimbot, starter, fr-nav, flagrun-v2, flagrun-v2-mid,
//   flagrun-v2-max), or a community bot, community/<login>/<name>: ../modules/<login>/<name>.wasm
//
// It tells the page around it (window.parent.postMessage, '*': nothing in it is private):
//   {type: 'arena-ready'}                          the picture is on
//   {type: 'arena-at', score: [a, b], clock, playing, tick}   as it plays, a few times a second
//   {type: 'arena-meter', tick, alpha: {used, bank}|null, bravo}   each side's compute at the tick
//                                                  shown (null: a bot without a meter), ten times a second
//   {type: 'arena-info', clock: {increment, bank}, sides: {alpha: {name, module}, bravo}, weapons}
//   {type: 'arena-compute', from, alpha: {used, bank, over}, bravo}   (&think=1, live) each tick's
//                                                  compute as it is made (arrays, from tick `from`)
//   {type: 'arena-tick', tick, data}               (&think=1) inspect() of the tick shown
//   {type: 'arena-ended', winner: 'alpha'|'bravo'|'draw', score: [a, b]}   when the picture ends
//   {type: 'arena-plans'}                          once, if the match has plans to draw: live, when a
//                                                  bot first sends one (lib.plan); a record, from its
//                                                  plans file. Without it the page offers no plans.
//   {type: 'arena-error', message}
// and takes from it {type: 'arena-cmd', cmd: 'play' | 'pause' | 'sound' | 'plans', on} ('sound' also
// takes volume, the slider's place, 0-1) and
// {type: 'arena-cmd', cmd: 'seek', tick} (a match tick).
import { drawPlans, pathFrom, readMeter, readPlans, fetchGz } from './thinking.js';
import { volumeControl } from '../player/volume.js';

const $ = (id) => document.getElementById(id);
const q = new URLSearchParams(location.search);
const SITE = new URL('../', location.href);          // the site's root: modules/, featured/
const NOT_IN_PACK = new Set(['ctf_redshep', 'ctf_Tv', 'ctf_Catch']);
const BUILTIN = new Set(['stock', 'stock-aimbot', 'starter']); // in the runner itself: no meter, no plans
const HOUSE = new Set(['fr-nav', 'flagrun-v2', 'flagrun-v2-mid', 'flagrun-v2-max']); // modules/<name>.wasm beside this
const COMMUNITY = /^community\/([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))\/([a-z0-9][a-z0-9-]{0,31})$/;
const THINK = q.get('think') === '1';

const toParent = (msg) => { if (window.parent !== window) window.parent.postMessage(msg, '*'); };
function fail(message) {
  $('note').className = 'error';
  $('note').textContent = message;
  $('note').hidden = false;
  toParent({ type: 'arena-error', message });
}

// a side: what the worker plays, and the name over the picture
function side(id) {
  if (!id) throw new Error('two bots are needed');
  if (BUILTIN.has(id) || HOUSE.has(id)) return { spec: { builtin: id }, label: id };
  const m = COMMUNITY.exec(id);
  if (!m) throw new Error(`no bot ${id}`);
  return { spec: { url: new URL(`modules/${m[1]}/${m[2]}.wasm`, SITE).href, name: m[2] }, label: m[2] };
}

async function pickMap(seed) {
  const files = await (await fetch('data/files.json')).json();
  const want = q.get('map');
  if (want) {
    const name = want.startsWith('ctf_') ? want : 'ctf_' + want;
    if (!files.maps[name]) throw new Error(`no map ${want}`);
    return name;
  }
  const maps = Object.keys(files.maps).sort();
  return maps[(Math.imul(seed, 2654435761) >>> 0) % maps.length];
}

let rec = null, recUrl = null, stats = null, worker = null, frame = null, ready = false, queue = [], result = null, ended = false, live = false;
let plansOn = q.get('plans') === '1';
let view = null;                 // the player's camera, from its 'flagrun-view'
const compute = { from: 1, alpha: null, bravo: null, n: 0 }; // live: every tick's compute, as made
let meterRec = null, plansRec = null, plansLoading = false;  // a record's
let info = null;

function toPlayer(msg, transfer) {
  if (!ready) { queue.push([msg, transfer]); return; }
  frame.contentWindow.postMessage(msg, location.origin, transfer || []);
}
const cmd = (c, extra = {}) => { if (ready) frame.contentWindow.postMessage({ type: 'flagrun-cmd', cmd: c, ...extra }, location.origin); };

async function begin() {
  const seed = /^\d+$/.test(q.get('seed') || '') ? Number(q.get('seed')) % 4294967296 : 1;
  const alpha = side(q.get('alpha')), bravo = side(q.get('bravo'));
  const minutes = Math.max(1, Math.min(10, Math.floor(+q.get('minutes') || 10)));
  const map = await pickMap(seed);
  rec = /^\d{1,2}$/.test(q.get('rec') || '') ? Number(q.get('rec')) : null;

  const u = new URL('../player/index.html', location.href);
  if (rec === null) u.searchParams.set('live', '1');
  else {
    const v = q.get('v') ? `?v=${encodeURIComponent(q.get('v').slice(0, 40))}` : '';
    recUrl = (ext) => new URL(`featured/${rec}.${ext}${v}`, SITE).href;
    u.searchParams.set('demo', recUrl('srdm.gz'));
    u.searchParams.set('sidecar', recUrl('json'));
    u.searchParams.set('loop', '0');
    // the compute bars' numbers (small); the plans only once they are drawn
    fetchGz(recUrl('meter.gz')).then((b) => { meterRec = readMeter(b); }).catch(() => {});
    // whether it has plans, from the plans file's size: one with none is under 100 bytes (a soldier's
    // path a few ticks apart for a whole match is a hundred KB or more); not told: offered
    fetch(recUrl('plans.gz'), { method: 'HEAD' }).then((r) => {
      const n = Number(r.headers.get('content-length'));
      if (r.ok && !(n > 0 && n < 1024)) toParent({ type: 'arena-plans' });
    }).catch(() => {});
    info = { clock: { increment: 40e6, bank: 2400e6 }, sides: { alpha: { name: alpha.label, module: !BUILTIN.has(q.get('alpha')) }, bravo: { name: bravo.label, module: !BUILTIN.has(q.get('bravo')) } } };
    toParent({ type: 'arena-info', ...info });
  }
  const controls = q.get('controls') === '1';
  if (!controls) { u.searchParams.set('bar', '0'); document.body.classList.add('still'); }
  else $('tools').remove();
  if (/^(auto|wide|map|[1-6])$/.test(q.get('camera') || '')) u.searchParams.set('camera', q.get('camera'));
  u.searchParams.set('alpha', alpha.label);
  u.searchParams.set('bravo', bravo.label);
  u.searchParams.set('view', '1'); // the camera, for the plans
  if (NOT_IN_PACK.has(map)) {
    u.searchParams.set('map', map);
    u.searchParams.set('mapUrl', new URL(`data/maps/${map}.pms`, location.href).pathname);
  }
  for (const k of ['clock', 'game', 'pixels']) if (q.has(k)) u.searchParams.set(k, q.get(k));
  frame = document.createElement('iframe');
  frame.title = `${alpha.label} vs ${bravo.label}`;
  frame.allow = 'fullscreen; autoplay';
  frame.src = u.pathname + u.search;
  frame.addEventListener('load', () => { try { frame.contentWindow.flagrunFrame = onFrame; } catch { /* */ } });
  $('screen').append(frame);
  requestAnimationFrame(tick);
  if (rec !== null) return;

  worker = new Worker(new URL('match-worker.js', import.meta.url), { type: 'module' });
  worker.onmessage = (e) => {
    const d = e.data;
    if (d.type === 'demo') toPlayer({ type: 'flagrun-demo', bytes: d.bytes, done: d.done }, [d.bytes]);
    else if (d.type === 'players') toPlayer({ type: 'flagrun-side', players: d.players });
    else if (d.type === 'events') toPlayer({ type: 'flagrun-events', events: d.events });
    else if (d.type === 'stats') { stats = d; toPlayer({ type: 'flagrun-ahead', tick: d.taken_ticks }); }
    else if (d.type === 'ready') {
      info = { clock: { increment: d.info.clock.increment, bank: d.info.clock.bank }, sides: d.info.sides, weapons: d.info.weapons };
      toParent({ type: 'arena-info', ...info });
    } else if (d.type === 'progress' && d.compute) keepCompute(d.compute);
    else if (d.type === 'inspect') answer(d);
    else if (d.type === 'plans') toParent({ type: 'arena-plans' });
    else if (d.type === 'result' && d.line) { result = d.line; toPlayer({ type: 'flagrun-end', ticks: d.line.ticks }); }
    else if (d.type === 'error') fail('The match could not be played: ' + d.message);
  };
  worker.onerror = (e) => fail('The match stopped: ' + (e.message || 'an error'));
  worker.postMessage({ type: 'start', alpha: alpha.spec, bravo: bravo.spec, map, seed, minutes, record: true });
}

// ------------------------------------------------------------------ what the bots think

// live: each tick's compute as the worker makes it (typed arrays, grown)
function keepCompute(c) {
  for (const s of ['alpha', 'bravo']) {
    if (!c[s]) continue;
    const need = c.to;
    let k = compute[s];
    if (!k || k.used.length < need) {
      const n = Math.max(need, (k?.used.length || 0) * 2, 4096);
      const g = { used: new Float64Array(n), bank: new Float64Array(n) };
      if (k) { g.used.set(k.used); g.bank.set(k.bank); }
      compute[s] = k = g;
    }
    k.used.set(c[s].used, c.from - 1);
    k.bank.set(c[s].bank, c.from - 1);
  }
  compute.n = Math.max(compute.n, c.to);
  if (THINK) toParent({ type: 'arena-compute', ...c });
}

function meterAt(t) {
  const out = {};
  for (const s of ['alpha', 'bravo']) {
    if (info && info.sides[s] && !info.sides[s].module) { out[s] = null; continue; }
    if (rec !== null) out[s] = meterRec ? meterRec.at(s, t) : undefined;
    else out[s] = compute[s] && t >= 1 && t <= compute.n ? { used: compute[s].used[t - 1], bank: compute[s].bank[t - 1] } : undefined;
  }
  return out;
}

// the tick on the screen, every frame: the plans drawn, the page told
let shown = 0, asked = 0, asking = false, lastData = null, lastMeterPost = 0, lastTickPost = 0, seq = 0;
function playerState() {
  try { return frame?.contentWindow?.flagrunPlayer?.state(); } catch { return null; }
}
function placeCanvas() {
  // over the game's picture only (with the player's bar, the canvas ends above it)
  try {
    const g = frame.contentDocument.getElementById('game');
    const r = g.getBoundingClientRect();
    const cv = $('plans');
    if (cv.style.top !== r.top + 'px') cv.style.top = r.top + 'px';
    if (cv.style.height !== r.height + 'px') cv.style.height = r.height + 'px';
  } catch { /* */ }
}
function tick() {
  requestAnimationFrame(tick);
  const st = playerState();
  if (!st || !st.ready) return;
  const t = (st.at | 0) + 1; // demo tick k shows match tick k + 1
  const now = performance.now();
  if (t !== shown) {
    shown = t;
    if (worker && (plansOn || THINK) && !asking) { asking = true; asked = t; worker.postMessage({ type: 'inspect', tick: t, id: ++seq }); }
  }
  if (now - lastMeterPost > 100) {
    lastMeterPost = now;
    const m = meterAt(t);
    toParent({ type: 'arena-meter', tick: t, alpha: m.alpha ?? null, bravo: m.bravo ?? null, pending: m.alpha === undefined || m.bravo === undefined });
  }
  if (!plansOn && $('plans').width) $('plans').width = 0;
}
// the player calls this in each frame the game drew, right after it (player.js, flagrunFrame):
// the plans drawn with the same camera and tick as the picture, never a frame behind it
function onFrame(t, w, h, at) {
  view = { t, w, h };
  if (plansOn) draw((at | 0) + 1);
}
function answer(d) {
  asking = false;
  lastData = d.data;
  if (THINK && d.data) {
    const now = performance.now();
    // the cards: ten times a second while it plays, at once when it stands still
    if (now - lastTickPost > 100 || !playerState()?.playing) { lastTickPost = now; toParent({ type: 'arena-tick', tick: d.tick, data: d.data }); }
  }
  if (shown !== asked && (plansOn || THINK)) { asking = true; asked = shown; worker.postMessage({ type: 'inspect', tick: shown, id: ++seq }); }
}
function draw(t) {
  const cv = $('plans');
  if (!plansOn || !view) { if (cv.width) { cv.width = 0; } return; }
  placeCanvas();
  let soldiers = null;
  if (rec !== null) {
    if (!plansRec && !plansLoading) {
      plansLoading = true;
      fetchGz(recUrl('plans.gz')).then((b) => { plansRec = readPlans(b); }).catch(() => {});
    }
    soldiers = plansRec ? plansRec.at(t) : null;
  } else if (lastData) {
    soldiers = lastData.soldiers.map((s) => ({ team: s.team, alive: s.alive, path: pathFrom(s.plan, t), t0: t + 1, step: 1 }));
  }
  drawPlans(cv, soldiers, view);
}

// ------------------------------------------------------------------ the frames' messages

window.addEventListener('message', (e) => {
  const d = e.data;
  if (!d || typeof d.type !== 'string') return;
  if (frame && e.source === frame.contentWindow) {
    if (d.type === 'flagrun-ready') {
      ready = true;
      for (const [msg, transfer] of queue) frame.contentWindow.postMessage(msg, location.origin, transfer || []);
      queue = [];
      cmd('view', { on: true });
    } else if (d.type === 'flagrun-view') {
      view = { t: d.t, w: d.w, h: d.h };
    } else if (d.type === 'flagrun-at') {
      if (!ready) { ready = true; cmd('view', { on: true }); } // (a record's player says nothing before this)
      worker?.postMessage({ type: 'watch', at: d.at, playing: d.playing });
      if (!live && d.at > 0) {
        live = true;
        $('note').hidden = true;
        if ($('tools')) $('tools').hidden = false;
        toParent({ type: 'arena-ready' });
      }
      const score = (d.score || []).map((s) => +s || 0);
      toParent({ type: 'arena-at', score, clock: d.clock || '', playing: !!d.playing, tick: (d.at | 0) + 1, length: d.length });
      if (result && !ended && d.at >= result.ticks - 3) {
        ended = true;
        const winner = result.result === 'draw' ? 'draw' : result.result === 'win' ? 'alpha' : 'bravo';
        toParent({ type: 'arena-ended', winner, score: [result.caps, result.opp_caps] });
      } else if (rec !== null && live && !ended && d.length > 0 && d.at >= d.length - 2) {
        ended = true;
        toParent({ type: 'arena-ended' });
      }
    }
  } else if (e.source === window.parent && d.type === 'arena-cmd') {
    if (d.cmd === 'play' || d.cmd === 'pause') cmd(d.cmd);
    else if (d.cmd === 'sound') speaker.set(!!d.on, d.volume ?? speaker.state.volume);
    else if (d.cmd === 'plans') { plansOn = !!d.on; shown = 0; }
    else if (d.cmd === 'seek' && Number.isFinite(+d.tick)) cmd('seek', { tick: Math.max(0, (+d.tick | 0) - 1) });
  }
});

// the speaker and its slider (../player/volume.js), passed on to the player
const speaker = volumeControl($('sound'), $('vol'), ({ on, volume }) => cmd('sound', { on, volume }));
$('full').onclick = () => {
  if (document.fullscreenElement) document.exitFullscreen();
  else document.documentElement.requestFullscreen?.().catch(() => {});
};
window.addEventListener('pagehide', () => {
  worker?.terminate();
  try { frame?.contentWindow.flagrunPlayer?.release(); } catch { /* */ }
});

// for a look from the console
window.arenaEmbed = { stats: () => stats, result: () => result, ended: () => ended, live: () => live, shown: () => shown, view: () => view };
begin().catch((e) => fail(String(e && e.message || e)));
