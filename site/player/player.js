// The player: the web build of Soldat Reloaded (its main.js, from gameBase()) playing a
// demo in its Soldat TV mode (apps/client/match/tv.odin), with Soldat TV's replay bar under
// it: play, the time, the timeline with the captures (and the kills) marked, the score and
// the round's clock, the speed, the camera (Auto, Wide, the whole map, any of the six),
// sound, full screen.
//
// Reused from Soldat TV (soldat-web-reloaded, MIT): the bar's markup, look and behaviour
// (web/spectate.html #replaybar, web/spectate.css, web/js/spectate/main.js: showBar,
// renderBar, showTip, the timeline drag with its seeks every 90 ms, the keys, SPEEDS, timeText);
// how a replay talks to the game (web/js/spectate/reloaded-replay.js: soldat_tv_demo_at,
// _length, _seek, _speed, _pick, _caps); the camera modes (main.js setMode, syncAuto: Auto is
// soldat_spectator_auto on the director's picks, Map soldat_spectator_overview, a player
// soldat_spectator_follow with Auto off).
//
//   index.html?demo=<url>      the .srdm; its sidecar <same name>.json, if there, has the marks
//     &from=<tick>&to=<tick>   the stretch played, in the demo's ticks (60 a second); default all
//     &loop=0                  play it once (default: again from `from`)
//     &speed=<x>               default 1
//     &camera=auto|wide|map|<slot>   default auto (the recorder's director)
//     &alpha=<text>&bravo=<text>      the teams' names over the picture
//     &paused=1, &sound=1      start held; start with sound (default muted)
//     &kills=0                 no kill ticks on the timeline
//     &sidecar=<url>           the sidecar elsewhere; &sidecar=0 none (the game's own captures then)
//     &game=<url>              the web game's folder (config.js)
//     &clock=timer             frames on a 60 Hz timer (a hidden test browser)
//     &pixels=<n>              the picture's backing store at most n device pixels (default
//                              default 0: the game's own, up to 2 device pixels a CSS pixel)
//     &glerror=1               keep WebGL's getError (by default it answers "no error" at once)
//     &map=<name>&mapUrl=<url>  a map the game's pack lacks, put in its files (the game page's own)
//     &live=1                  no &demo: the demo comes from the page around the player as it is
//                              made (site/arena/), by postMessage: {type: 'flagrun-demo', bytes, done},
//                              'flagrun-side' {players}, 'flagrun-events' {events} (the sidecar's),
//                              'flagrun-ahead' {tick} (made so far), 'flagrun-end' {ticks} (its true
//                              length; the header says the time limit's). The player tells the page
//                              where it is: {type: 'flagrun-at', at, playing, speed, score}.
//     &bar=0                   no bar of its own: the page around it drives it (web/workshop/). It
//                              takes {type: 'flagrun-cmd', cmd, ...} from its parent:
//                                cmd 'play' | 'pause' | 'toggle'
//                                    'seek' {tick}       (demo ticks; held there if paused)
//                                    'step' {n}          n ticks on (or back, n < 0), paused
//                                    'speed' {speed}     'camera' {camera: auto|wide|map|<slot>}
//                                    'sound' {on, volume} (volume: the slider's place, 0-1; volume.js)
//                                    'view' {on}         report the camera, below (needs &view=1)
//                              and reports {type: 'flagrun-at', at, playing, speed, score, clock,
//                              length, seeking} ten times a second and after each command; the
//                              keys pressed in it go to the parent as {type: 'flagrun-key', key,
//                              code, shiftKey, ctrlKey, metaKey, altKey} (the page's keys work
//                              over the picture).
//     &view=1                  the camera's transform taken from the game's world drawing (its
//                              mvp, as WebGL is handed it), posted once a frame while it changes and
//                              the page asked ('view' {on: true}): {type: 'flagrun-view', t: [a, b,
//                              c, d], w, h, at}: a world point (x, y) is at (a x + b, c y + d) in the
//                              frame's CSS pixels.
//                              And each frame the game drew, window.flagrunFrame(t, w, h, at) if the
//                              page around it set one (the arena's plans, drawn with the game's frame).
//
// Kept cheap, so the game's frame has the thread (a same-origin frame shares the page's main
// thread): nothing of ours runs in the animation frames. The bar, the camera's picks and the
// loop are looked after ten times a second on a timer, the bar's text written at most four
// times a second and only when it changes, its position moved by transforms (no layout), the
// marks drawn once; no layout is read but on a resize.
//
// The page around it (embed.js) may call window.flagrunPlayer.{play,pause,release,state}().
import { gameBase } from './config.js';
import { volumeControl, gain } from './volume.js';
import { gunNode } from './guns.js';

const q = new URLSearchParams(location.search);
if (q.get('clock') === 'timer') {
  window.requestAnimationFrame = (f) => setTimeout(() => f(performance.now()), 16);
  window.cancelAnimationFrame = (id) => clearTimeout(id);
}
// The game asks WebGL for its errors once a frame (glGetError), which makes the browser wait
// for the GPU process each time: a quarter of the game's frame on an M2, more on a slower
// machine. The game only logs what it says; answered at once with "no error".
if (q.get('glerror') !== '1' && window.WebGL2RenderingContext) {
  WebGL2RenderingContext.prototype.getError = function () { return 0; };
}
// The picture's backing store: the device's pixels (up to 2 a CSS pixel, the game's own cap),
// but no more than PIXELS in all. The game's platform reads devicePixelRatio as it sizes the
// canvas each frame; it is answered from the canvas's size as last observed (no layout read).
const PIXELS = q.has('pixels') ? Math.max(0, +q.get('pixels') || 0) : 0; // (0: the game's own cap; a smaller one blurred fullscreen)
const cssSize = { w: 0, h: 0 }; // the picture's CSS size, as last observed
{
  const real = Object.getOwnPropertyDescriptor(Window.prototype, 'devicePixelRatio') || Object.getOwnPropertyDescriptor(window, 'devicePixelRatio');
  const device = () => (real && real.get ? real.get.call(window) : 1);
  let area = 0;
  const canvas = document.getElementById('game');
  new ResizeObserver(([e]) => { const b = e.contentRect; area = b.width * b.height; cssSize.w = b.width; cssSize.h = b.height; }).observe(canvas);
  if (PIXELS > 0) {
    Object.defineProperty(window, 'devicePixelRatio', {
      configurable: true,
      get: () => { const d = device(); return area > 0 ? Math.min(d, Math.max(1, Math.sqrt(PIXELS / area))) : d; },
    });
  }
}
// &view=1: the camera, as the game hands WebGL its world drawing's transform. raylib uploads
// one mvp matrix per batch (uniformMatrix4fv); the HUD's is a plain ortho (the top-left at
// -1, 1), the world's (BeginMode2D) carries the camera. Only what is drawn to the canvas
// itself counts (not a render texture). The frame's first world matrix is the camera.
const view = { capture: q.get('view') === '1', on: false, frame: null, vp: [0, 0, 0, 0], fb: null, last: '', loop: 0 };
if (view.capture && window.WebGL2RenderingContext) {
  const P = WebGL2RenderingContext.prototype;
  const bindFb = P.bindFramebuffer, setVp = P.viewport, mat4 = P.uniformMatrix4fv;
  P.bindFramebuffer = function (target, fb) {
    if (target === 0x8D40 || target === 0x8CA9) view.fb = fb; // FRAMEBUFFER, DRAW_FRAMEBUFFER
    return bindFb.call(this, target, fb);
  };
  P.viewport = function (x, y, w, h) {
    if (!view.fb) view.vp = [x, y, w, h];
    return setVp.call(this, x, y, w, h);
  };
  P.uniformMatrix4fv = function (loc, transpose, data, ...rest) {
    if (!view.frame && !view.fb && data && data.length >= 16 && !transpose) {
      const m = data;
      const ortho = Math.abs(m[12] + 1) < 1e-4 && Math.abs(m[13] - 1) < 1e-4;
      if (!ortho && m[0] > 0 && Math.abs(m[1]) < 1e-6 && Math.abs(m[4]) < 1e-6) {
        view.frame = { a: m[0], b: m[12], c: m[5], d: m[13], vp: view.vp.slice(), cw: this.canvas.width, ch: this.canvas.height };
      }
    }
    return mat4.call(this, loc, transpose, data, ...rest);
  };
}
// world -> the frame's CSS pixels, from the last frame's matrix
function viewTransform() {
  const f = view.frame;
  if (f && !cssSize.w) { const c = document.getElementById('game'); cssSize.w = c.clientWidth; cssSize.h = c.clientHeight; } // (no resize seen yet: a hidden page)
  if (!f || !f.cw || !cssSize.w) return null;
  const [vx, vy, vw, vh] = f.vp;
  const sx = cssSize.w / f.cw, sy = cssSize.h / f.ch;
  return [f.a * vw / 2 * sx, (vx + (f.b + 1) / 2 * vw) * sx, -f.c * vh / 2 * sy, (f.ch - vy - (f.d + 1) / 2 * vh) * sy];
}
function viewFrame() {
  if (!view.on) { view.loop = 0; return; }
  view.loop = requestAnimationFrame(viewFrame);
  const t = viewTransform();
  view.frame = null; // the next frame's first world matrix
  if (!t) return;
  // the page's overlay, drawn in this same frame, just after the game's (so it never trails the camera)
  if (typeof window.flagrunFrame === 'function') { try { window.flagrunFrame(t, cssSize.w, cssSize.h, call('soldat_tv_demo_at')); } catch { /* */ } }
  const key = t.map((v) => v.toFixed(2)).join(',');
  if (key === view.last) return;
  view.last = key;
  window.parent.postMessage({ type: 'flagrun-view', t, w: cssSize.w, h: cssSize.h, at }, '*');
}

const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
const status = $('status');
const num = (k, d) => (q.has(k) && Number.isFinite(+q.get(k)) ? +q.get(k) : d);
const TICKS = 60;
const SPEEDS = [0.25, 0.5, 1, 2, 4, 8]; // Soldat TV's, and 8x for a whole match
const WIDE_BIAS = 0.6;
const CAP_LEAD = 4 * TICKS; // a capture's mark jumps this much before it
const TEAMS = ['', 'Alpha', 'Bravo'];
const opt = {
  demo: q.get('demo'),
  from: Math.max(0, num('from', 0)),
  to: num('to', -1),
  loop: q.get('loop') !== '0',
  speed: num('speed', 1),
  camera: q.get('camera') || 'auto',
  paused: q.get('paused') === '1',
  sound: q.get('sound') === '1',
  kills: q.get('kills') !== '0',
  live: q.get('live') === '1',
  bar: q.get('bar') !== '0',
};
if (!opt.bar) document.body.classList.add('nobar');
// the live feed (&live=1): what has come, until the game takes it
const feed = { parts: [], done: false, ahead: 0, first: null, arrived: null, took: false };
feed.first = new Promise((ok) => { feed.arrived = ok; });
if (opt.live) {
  opt.loop = false;
  window.addEventListener('message', (e) => {
    if (e.source !== window.parent || !e.data || typeof e.data.type !== 'string') return;
    const m = e.data;
    if (m.type === 'flagrun-demo') {
      const bytes = new Uint8Array(m.bytes);
      if (feed.took && game) game.demoMore(bytes, !!m.done);
      else { feed.parts.push(bytes); feed.done = feed.done || !!m.done; }
      feed.arrived();
    } else if (m.type === 'flagrun-side') {
      side = { players: m.players, events: (side && side.events) || [] };
      applySide();
    } else if (m.type === 'flagrun-events') {
      if (!side) side = { players: [], events: [] };
      side.events.push(...m.events);
      applySide();
    } else if (m.type === 'flagrun-ahead') {
      feed.ahead = m.tick;
      renderAhead();
    } else if (m.type === 'flagrun-end') {
      opt.to = m.ticks;
      feed.ahead = m.ticks;
      renderAhead();
      if (ready) showBar();
    }
  });
  window.parent.postMessage({ type: 'flagrun-ready' }, '*');
}
$('alpha').textContent = q.get('alpha') || 'Alpha';
$('bravo').textContent = q.get('bravo') || 'Bravo';

let game = null;
let timer = 0;            // the ten-a-second look after the game (tick)
let lastBar = 0;
let ready = false;
let length = 0;
let playing = !opt.paused;
let pick = -1;
let released = false;
let lastState = 0;
let readyMs = 0;
let at = 0;               // where the game is (demo ticks)
let side = null;          // the sidecar
let marks = { caps: [], kills: [] }; // [{ tick, team, text }]
let roster = [];          // [{ slot, team, name, dead }] from the sidecar, then the game's state
let scrub = null;         // a drag on the timeline: { tick, playing, seeked, at, timer }
let barKey = '';
let seekedAt = 0;

const start0 = () => opt.from;
const end = () => (opt.to > 0 ? Math.min(opt.to, length) : length);
const span = () => Math.max(1, end() - start0());
const setStatus = (t) => { status.textContent = t; };
const call = (name, ...args) => (game ? game.call(name, ...args) : 0);

// m:ss (h:mm:ss), with tenths when asked (Soldat TV's timeText)
function timeText(ticks, tenths = false) {
  const t = Math.max(0, ticks) / TICKS;
  const h = Math.floor(t / 3600), m = Math.floor(t / 60) % 60;
  const sec = tenths ? (Math.floor((t % 60) * 10) / 10).toFixed(1).padStart(4, '0') : String(Math.floor(t % 60)).padStart(2, '0');
  return h ? `${h}:${String(m).padStart(2, '0')}:${sec}` : `${m}:${sec}`;
}

// ------------------------------------------------------------------ the game

// a demo may come gzipped (Soldat Agent Arena's recorded matches: .srdm.gz, served as they are)
async function gunzipped(buf) {
  const b = new Uint8Array(buf);
  if (b[0] !== 0x1f || b[1] !== 0x8b || typeof DecompressionStream === 'undefined') return b;
  return new Uint8Array(await new Response(new Blob([b]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer());
}

async function start() {
  if (!opt.demo && !opt.live) { setStatus('No demo given.'); return; }
  const base = gameBase();
  const { startGame } = await import(base + 'main.js');
  const demo = opt.live ? feed.first.then(takeFeed) : fetch(opt.demo).then((r) => {
    if (!r.ok) throw new Error(`${opt.demo}: HTTP ${r.status}`);
    return r.arrayBuffer();
  }).then(gunzipped);
  // a map the game's own pack lacks (as the game's page takes it: &map=<name>&mapUrl=<url>)
  const mapName = q.get('map'), mapUrl = q.get('mapUrl');
  const mapFile = mapName && mapUrl && /^[\w .~()'-]{1,64}$/.test(mapName)
    ? fetch(mapUrl).then((r) => (r.ok ? r.arrayBuffer() : null)).then((b) => b && { path: `data/downloads/maps/${mapName}.pms`, data: new Uint8Array(b) }).catch(() => null)
    : null;
  if (!opt.live) loadSidecar();
  // a picture to watch, not a game to play: the game may not grab the mouse (pointer lock, which
  // only Escape lets go of), take the keyboard focus (its keys would stop working for the page),
  // or hide the cursor (player.css)
  const cv = $('game');
  cv.requestPointerLock = () => Promise.resolve();
  cv.focus = () => {};
  Object.defineProperty(cv, 'tabIndex', { get: () => -1, set() {}, configurable: true });
  game = await startGame({
    canvas: cv,
    base,
    tv: true,
    args: ['demos/replay.srdm'],
    demoComing: () => opt.live,
    files: async () => [{ path: 'demos/replay.srdm', data: await demo }, ...(mapFile ? [await mapFile] : []).filter(Boolean)],
    onProgress: (got, total) => setStatus(`Loading the game... ${total ? Math.round((got * 100) / total) + '%' : ''}`),
    onError: (e) => setStatus('The game stopped: ' + (e.message || e)),
    onExit: (why) => { if (why !== 'stopped') setStatus('The game ended (' + why + ')'); },
  });
  if (released) { release(); return; }
  if (opt.live) { // what came while the game started goes after the file it began with
    feed.took = true;
    const rest = takeFeed();
    if (rest.length || feed.done) game.demoMore(rest, feed.done);
  }
  applySound(sound.state, false);
  setStatus('Loading the clip...');
  tick();
}

// the live feed's parts so far, as one
function takeFeed() {
  const n = feed.parts.reduce((s, p) => s + p.length, 0);
  const all = new Uint8Array(n);
  let at = 0;
  for (const p of feed.parts) { all.set(p, at); at += p.length; }
  feed.parts = [];
  return all;
}

// how much of a live match has been made, under the timeline (a video's buffered part)
let aheadEl = null;
function renderAhead() {
  if (!length) return; // (the game not open yet: drawn when it is)
  if (!aheadEl) {
    aheadEl = el('i', 'rp-ahead');
    document.querySelector('.rp-track').prepend(aheadEl);
  }
  aheadEl.style.transform = `scaleX(${Math.min(1, Math.max(0, frac(feed.ahead)))})`;
}

// the recorder's sidecar (recorder/demo.odin): the marks and the players, as the match had them
async function loadSidecar() {
  const s = q.get('sidecar');
  if (s === '0') return;
  const url = s || opt.demo.replace(/\.srdm(\?.*)?$/i, '.json');
  if (url === opt.demo) return;
  try {
    const r = await fetch(url);
    if (!r.ok) return;
    side = await r.json();
  } catch { return; }
  applySide();
}

function applySide() {
  const name = (slot) => (side.players.find((p) => p.slot === slot) || {}).name || `#${slot}`;
  const team = (slot) => (side.players.find((p) => p.slot === slot) || {}).team || 0;
  marks.caps = side.events.filter((e) => e.type === 'cap').map((e) => ({ tick: e.tick, team: e.team, text: `${TEAMS[e.team]} scores: ${name(e.slot)}` }));
  marks.kills = side.events.filter((e) => e.type === 'kill' && e.killer !== e.victim)
    .map((e) => ({ tick: e.tick, team: team(e.killer), text: `${name(e.killer)} killed ${name(e.victim)}`, weapon: e.weapon }));
  roster = side.players.map((p) => ({ ...p, dead: false }));
  marks.source = 'sidecar';
  if (ready) showBar();
  renderMenu();
}

// no sidecar: the captures as the game finds them in the demo (reloaded-replay.js: caps())
function gameCaps() {
  const text = game.text('soldat_tv_demo_caps');
  marks.caps = text.split('\n').filter(Boolean).map((l) => {
    const [tick, team] = l.split('\t').map(Number);
    return { tick, team, text: `${TEAMS[team] || 'Team ' + team} scores` };
  });
  marks.source = 'game';
}

function applySpeed() {
  call('soldat_tv_demo_speed', playing && !scrub ? opt.speed : 0);
  renderBar(true);
}

function seek(tick) {
  tick = Math.max(start0(), Math.min(end(), Math.round(tick)));
  if (opt.live && !feed.done) tick = Math.min(tick, Math.max(start0(), feed.ahead - 1)); // not past what is made
  call('soldat_tv_demo_seek', tick);
  at = tick;
  pick = -1;
  seekedAt = performance.now();
  if (ready) applySpeed(); // the game holds itself at a demo's end
}

// ten times a second, off the animation frames: where the game is, the director's pick, the
// loop, the bar (four times a second), the score and who lives
function tick() {
  if (released) return;
  timer = setTimeout(tick, 100);
  const now = call('soldat_tv_demo_at');
  if (!(now >= 0)) return; // the demo not open yet
  if (!ready) {
    ready = true;
    readyMs = Math.round(performance.now());
    length = call('soldat_tv_demo_length');
    call('soldat_tv_visual', 5, 1); // the carriers' trails
    call('soldat_tv_visual', 1, 1); // health bars under the names
    if (!side) gameCaps();
    if (opt.from > 0) seek(opt.from);
    applySpeed();
    applyCamera();
    setStatus('');
    showBar();
    if (opt.live) renderAhead();
  }
  at = now;
  const seeking = call('soldat_tv_demo_seeking');
  if (!seeking) followPick();
  if (!seeking && seekedAt && opt.camera === 'map') { seekedAt = 0; applyCamera(); }
  if (!seeking && !scrub && at >= end() - 1 && playing) {
    if (opt.loop) seek(start0());
    else { playing = false; applySpeed(); }
  }
  const t = performance.now();
  if (scrub || t - lastBar >= 250) renderBar();
  if (t - lastState > 250) {
    lastState = t;
    readState();
    if (opt.live && opt.bar) report(0, true); // (the arena's: four a second, as before)
  }
  if (!opt.bar) report(seeking);
}

// where the picture is, for the page around it (&live=1, or &bar=0 ten times a second)
let reported = '';
function report(seeking = 0, force = false) {
  const msg = { type: 'flagrun-at', at, playing, speed: opt.speed, score: [$('sa').textContent, $('sb').textContent], clock: $('clock').textContent, length: end(), seeking: !!seeking };
  const key = `${at} ${playing} ${opt.speed} ${msg.score} ${msg.clock} ${msg.length} ${msg.seeking}`;
  if (!force && key === reported) return;
  reported = key;
  window.parent.postMessage(msg, '*');
}

const setText = (node, text) => { if (node.textContent !== text) node.textContent = text; };

// the game's state (tv_state): the score and the clock (M), who lives (P)
function readState() {
  const live = [];
  for (const line of game.text('soldat_tv_state').split('\n')) {
    const f = line.split('\t');
    if (f[0] === 'M') {
      const left = +f[3];
      setText($('sa'), f[4]);
      setText($('sb'), f[5]);
      setText($('clock'), `${Math.floor(left / 60)}:${String(left % 60).padStart(2, '0')}`);
    } else if (f[0] === 'P') {
      live.push({ slot: +f[1], team: +f[2], dead: f[6] === '1', name: f.slice(12).join('\t') });
    }
  }
  if (!live.length) return;
  const was = JSON.stringify(roster.map((p) => [p.slot, p.dead]));
  for (const p of live) {
    const r = roster.find((x) => x.slot === p.slot);
    if (r) { r.dead = p.dead; r.team = p.team || r.team; } else roster.push(p);
  }
  roster.sort((a, b) => a.team - b.team || a.slot - b.slot);
  if (JSON.stringify(roster.map((p) => [p.slot, p.dead])) !== was && !$('menu').hidden) renderMenu();
}

// ------------------------------------------------------------------ the camera

const cam = $('cam'), menu = $('menu');

function camLabel() {
  if (opt.camera === 'auto') return 'Auto';
  if (opt.camera === 'wide') return 'Wide';
  if (opt.camera === 'map') return 'Whole map';
  const p = roster.find((x) => String(x.slot) === String(opt.camera));
  return p ? p.name : 'Player ' + opt.camera;
}

function applyCamera() {
  const c = opt.camera;
  cam.querySelector('span').textContent = camLabel();
  if (!ready) return;
  if (c === 'map') {
    call('soldat_spectator_auto', 0, 0);
    const z = call('soldat_spectator_overview');
    call('soldat_spectator_zoom', z, 0.5, 0.5);
    return;
  }
  if (c === 'auto' || c === 'wide') {
    call('soldat_spectator_auto', 1, c === 'wide' ? WIDE_BIAS : 0);
    pick = -1;
    followPick();
    return;
  }
  // a player: Auto off, the camera on them at the game's own zoom (Soldat TV's 'player' mode)
  call('soldat_spectator_auto', 0, 0);
  call('soldat_spectator_zoom', 0, 0.5, 0.5);
  call('soldat_spectator_follow', +c);
}

function followPick() {
  if (opt.camera !== 'auto' && opt.camera !== 'wide') return;
  const p = call('soldat_tv_demo_pick');
  if (p > 0 && p !== pick) {
    pick = p;
    call('soldat_spectator_follow', p);
  }
}

function setCamera(c) {
  opt.camera = String(c);
  applyCamera();
  renderMenu();
}

function renderMenu() {
  menu.textContent = '';
  const item = (value, label, swatch, dead) => {
    const b = el('button', dead ? 'dead' : '', null);
    b.type = 'button';
    b.setAttribute('role', 'menuitemradio');
    b.setAttribute('aria-checked', String(String(opt.camera) === String(value)));
    if (swatch) { const s = el('i', 'swatch'); s.style.background = swatch; b.append(s); }
    b.append(el('span', '', label));
    b.onclick = () => { setCamera(value); toggleMenu(false); };
    menu.append(b);
  };
  item('auto', 'Auto: the director');
  item('wide', 'Wide: Auto, further out');
  item('map', 'Whole map');
  menu.append(el('hr'));
  if (!roster.length) menu.append(el('div', 'hint', 'The players come with the match'));
  for (const p of roster) item(p.slot, p.name + (p.dead ? ' (dead)' : ''), p.team === 2 ? 'var(--bravo)' : 'var(--alpha)', p.dead);
  cam.querySelector('span').textContent = camLabel();
}

function toggleMenu(open = menu.hidden) {
  if (open) renderMenu();
  menu.hidden = !open;
  cam.setAttribute('aria-expanded', String(open));
}
cam.addEventListener('click', (e) => { e.stopPropagation(); toggleMenu(); });
document.addEventListener('click', (e) => { if (!menu.hidden && !menu.contains(e.target)) toggleMenu(false); });

// ------------------------------------------------------------------ the bar (Soldat TV's)

const bar = {
  play: $('rp-play'), time: $('rp-time'), line: $('rp-line'), speed: $('rp-speed'),
  done: document.querySelector('.rp-done'), pos: document.querySelector('.rp-pos'),
  tip: document.querySelector('.rp-tip'), marks: document.querySelector('.rp-marks'),
};
const frac = (tick) => (tick - start0()) / span();
const inside = (m) => m.tick >= start0() && m.tick <= end();

function showBar() {
  bar.marks.textContent = '';
  // kills as faint ticks, while there is room for them (one per 4 pixels at most)
  const w = marksWidth || bar.line.clientWidth || 600; // (a resize or the first draw only)
  const kills = marks.kills.filter(inside);
  if (opt.kills && kills.length && kills.length <= w / 4) {
    for (const m of kills) {
      const i = el('i', 'kill t' + m.team);
      i.style.left = `${100 * frac(m.tick)}%`;
      bar.marks.append(i);
    }
  }
  for (const m of marks.caps.filter(inside)) {
    const i = el('i', 'mark t' + m.team);
    i.style.left = `${100 * frac(m.tick)}%`;
    bar.marks.append(i);
  }
  bar.line.setAttribute('aria-valuemax', String(Math.round(span() / TICKS)));
  renderBar(true);
}
// the marks again only when the bar's width changes (the kill ticks depend on it)
let marksWidth = 0;
new ResizeObserver(([e]) => {
  const w = Math.round(e.contentRect.width);
  if (ready && Math.abs(w - marksWidth) > 8) { marksWidth = w; showBar(); }
}).observe(bar.line);

// The bar as it stands: its position moved by transforms (the browser's compositor, no
// layout), its text written only when it changes. Called at most four times a second (tick),
// at once on the viewer's actions (force).
let shown = { f: -1, time: '', on: null, speed: null };
function renderBar(force) {
  const t = scrub ? scrub.tick : at;
  const on = scrub ? scrub.playing : playing;
  const key = `${Math.round(t / 15)} ${on} ${opt.speed}`; // a quarter of a second
  if (key === barKey && !force) return;
  barKey = key;
  lastBar = performance.now();
  const f = Math.min(1, Math.max(0, frac(t)));
  if (Math.abs(f - shown.f) > 1e-4) {
    shown.f = f;
    bar.done.style.transform = `scaleX(${f})`;
    bar.pos.style.transform = `translateX(${100 * f}%)`;
  }
  const time = `${timeText(t - start0())} / ${timeText(span())}`;
  if (time !== shown.time) {
    shown.time = time;
    bar.time.textContent = time;
    bar.line.setAttribute('aria-valuenow', String(Math.round((t - start0()) / TICKS)));
    bar.line.setAttribute('aria-valuetext', timeText(t - start0()));
  }
  if (on !== shown.on) {
    shown.on = on;
    bar.play.querySelector('use').setAttribute('href', on ? '#i-pause' : '#i-play');
    bar.play.setAttribute('aria-label', on ? 'Pause (Space)' : 'Play (Space)');
  }
  if (opt.speed !== shown.speed) { shown.speed = opt.speed; bar.speed.textContent = `${opt.speed}×`; }
}

function tickAt(x) {
  const r = bar.line.getBoundingClientRect();
  return start0() + Math.min(1, Math.max(0, (x - r.left) / r.width)) * span();
}

// the mark under the pointer: a capture first (6 px either side), then a kill (3 px)
function markAt(x) {
  const r = bar.line.getBoundingClientRect();
  const px = (m) => Math.abs(r.left + frac(m.tick) * r.width - x);
  const cap = marks.caps.filter(inside).sort((a, b) => px(a) - px(b))[0];
  if (cap && px(cap) <= 6) return { ...cap, cap: true };
  const kill = opt.kills && marks.kills.filter(inside).sort((a, b) => px(a) - px(b))[0];
  if (kill && px(kill) <= 3) return kill;
  return null;
}

function showTip(x) {
  if (!ready) return;
  const r = bar.line.getBoundingClientRect();
  const m = !scrub && markAt(x);
  bar.tip.textContent = m ? `${timeText(m.tick - start0(), true)} · ${m.text}${m.cap ? ' (click: 4 s before)' : ''}` : timeText(tickAt(x) - start0(), true);
  if (m && m.weapon != null) bar.tip.append(' ', gunNode(m.weapon)); // a kill: the gun's picture
  bar.tip.hidden = false;
  const w = bar.tip.offsetWidth;
  bar.tip.style.left = `${Math.min(r.width - w / 2, Math.max(w / 2, x - r.left))}px`;
}

function scrubSeek(force) {
  if (!scrub) return;
  clearTimeout(scrub.timer);
  const wait = 90 - (performance.now() - scrub.at);
  if (!force && wait > 0) { scrub.timer = setTimeout(() => scrubSeek(true), wait); return; }
  if (Math.round(scrub.tick) === Math.round(scrub.seeked)) return;
  scrub.at = performance.now();
  scrub.seeked = scrub.tick;
  seek(scrub.tick);
}

bar.line.addEventListener('pointerdown', (e) => {
  if (!ready || e.button !== 0) return;
  e.preventDefault();
  bar.line.focus({ preventScroll: true });
  // a capture's mark: a few seconds before it, and play from there
  const m = markAt(e.clientX);
  if (m && m.cap) {
    seek(m.tick - CAP_LEAD);
    play();
    return;
  }
  try { bar.line.setPointerCapture(e.pointerId); } catch { /* */ }
  scrub = { tick: tickAt(e.clientX), playing, seeked: -1, at: 0, timer: 0 };
  call('soldat_tv_demo_speed', 0);
  bar.line.classList.add('scrubbing');
  showTip(e.clientX);
  scrubSeek(true);
});
bar.line.addEventListener('pointermove', (e) => {
  showTip(e.clientX);
  if (!scrub) return;
  scrub.tick = tickAt(e.clientX);
  renderBar(true);
  scrubSeek(false);
});
function endScrub() {
  if (!scrub) return;
  const s = scrub;
  scrub = null;
  clearTimeout(s.timer);
  bar.line.classList.remove('scrubbing');
  bar.tip.hidden = !bar.line.matches(':hover');
  if (Math.round(s.tick) !== Math.round(s.seeked)) seek(s.tick);
  playing = s.playing;
  applySpeed();
}
bar.line.addEventListener('pointerup', endScrub);
bar.line.addEventListener('pointercancel', endScrub);
bar.line.addEventListener('pointerleave', () => { if (!scrub) bar.tip.hidden = true; });
bar.line.addEventListener('keydown', (e) => {
  const d = { ArrowLeft: -5, ArrowRight: 5, ArrowDown: -5, ArrowUp: 5, PageDown: -30, PageUp: 30 }[e.code];
  if (!d || !ready) return;
  e.preventDefault();
  e.stopPropagation();
  step(e.shiftKey ? Math.sign(d) : d);
});

function play() { if (!playing) { playing = true; if (ready) applySpeed(); } }
function pause() { if (playing) { playing = false; if (ready) applySpeed(); } }
function togglePlay() {
  if (playing) return pause();
  if (at >= end() - 1) seek(start0());
  play();
}
const step = (seconds) => ready && seek(at + seconds * TICKS);

bar.play.addEventListener('click', togglePlay);
bar.speed.addEventListener('click', () => {
  opt.speed = SPEEDS[(SPEEDS.indexOf(opt.speed) + 1) % SPEEDS.length] || 1;
  if (ready) applySpeed(); else renderBar();
});

// the speaker and its slider (volume.js): off to start (&sound=1: on), low when first turned on
function applySound({ on, volume }, resume = true) {
  if (!game) return;
  game.setVolume?.(gain(volume));
  game.setMuted(!on);
  if (resume) game.resumeSound();
}
const sound = volumeControl($('sound'), $('vol'), applySound, { on: opt.sound, key: ' (M)' });
const toggleSound = sound.toggle;

const fs = $('fs');
if (!document.fullscreenEnabled) fs.hidden = true;
function toggleFullscreen() {
  if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
  else document.documentElement.requestFullscreen().catch(() => {});
}
fs.addEventListener('click', toggleFullscreen);

// Soldat TV's keys
const keys = {
  Space: togglePlay, KeyK: togglePlay,
  KeyJ: () => step(-10), KeyL: () => step(10),
  Comma: () => step(-1), Period: () => step(1),
  Home: () => ready && seek(start0()), End: () => ready && seek(end()),
  KeyM: toggleSound, KeyF: toggleFullscreen, KeyC: () => toggleMenu(),
};
window.addEventListener('keydown', (e) => {
  if (!opt.bar) { // the page's keys, wherever the focus is
    const { key, code, shiftKey, ctrlKey, metaKey, altKey } = e;
    window.parent.postMessage({ type: 'flagrun-key', key, code, shiftKey, ctrlKey, metaKey, altKey }, '*');
    if ((!ctrlKey && !metaKey && !altKey && (key === ' ' || key.startsWith('Arrow'))) || ((ctrlKey || metaKey) && /^[sb]$/i.test(key))) e.preventDefault();
    return;
  }
  if (e.ctrlKey || e.metaKey || e.altKey) return;
  const f = keys[e.code];
  if (!f) return;
  e.preventDefault();
  f();
});

// ------------------------------------------------------------------ release

// everything let go: the game's frames, its sound, its WebGL context (a page has only so many)
function release() {
  released = true;
  clearTimeout(timer);
  if (game) game.stop();
  game = null;
  const gl = $('game').getContext('webgl2');
  const lose = gl && gl.getExtension('WEBGL_lose_context');
  if (lose) lose.loseContext();
}
window.addEventListener('pagehide', release);

// the page around it (the arena's embed) drives it, with or without the bar
{
  window.addEventListener('message', (e) => {
    if (e.source !== window.parent || !e.data || e.data.type !== 'flagrun-cmd') return;
    const m = e.data;
    switch (m.cmd) {
      case 'play': if (ready && at >= end() - 1) seek(start0()); play(); break;
      case 'pause': pause(); break;
      case 'toggle': togglePlay(); break;
      case 'seek': if (ready && Number.isFinite(+m.tick)) seek(+m.tick); break;
      case 'step': if (ready) { pause(); seek(at + (Math.round(+m.n) || 0)); } break;
      case 'speed': if (+m.speed > 0) { opt.speed = Math.min(16, Math.max(0.05, +m.speed)); if (ready) applySpeed(); } break;
      case 'camera': if (m.camera != null) setCamera(m.camera); break;
      case 'sound': sound.set(!!m.on, m.volume ?? sound.state.volume); break;
      case 'view':
        view.on = !!m.on && view.capture;
        view.last = '';
        if (view.on && !view.loop) view.loop = requestAnimationFrame(viewFrame);
        break;
      default: return;
    }
    report(game ? call('soldat_tv_demo_seeking') : 0, true);
  });
}
window.flagrunPlayer = {
  play, pause, release, seek: (t) => ready && seek(t), camera: setCamera, view: viewTransform,
  state: () => ({ ready, readyMs, at: call('soldat_tv_demo_at'), length, playing, camera: opt.camera, pick,
    marks: { caps: marks.caps.length, kills: marks.kills.length, source: marks.source || null }, roster: roster.map((p) => p.name) }),
};

renderMenu();
renderBar();
start().catch((e) => setStatus('Could not start: ' + (e.message || e)));
