// How a match's first seconds look on the page: what the auto camera shows a visitor, second by
// second, and a score for it (tools/featured.mjs plays a pair's candidate seeds and records the
// best). A visitor decides in the first 10-20 seconds whether to stay, and what keeps them is
// what is on the screen, not the match's numbers: soldiers of both sides in the picture together,
// gunfire, someone hit, a death, a grenade's blast, a flag carried with someone after it, a fast
// flight; what loses them is a picture with nothing in it, a long run with no one to meet, the
// camera cutting through black.
//
// What the camera shows is worked out as the page's player gets it: the recorder's director
// (flagrun/recorder/director.odin, a port of Soldat TV's director.js) picks whom Auto follows,
// each pick 800 ms early, and the game's auto camera (soldat-web-reloaded tv.odin, auto_frame)
// frames that soldier with the enemies within 750 x 420 of them, zoomed out to fit.
//
//   node tools/opening.mjs <alpha> <bravo> <map> <seed> [--seconds n]   a timeline and the score
//     <alpha>, <bravo>: a bot module (.wasm) or a house bot's name (site/arena/modules/<name>.wasm)
//   as a worker (featured.mjs): workerData.opening = { map, seed, minutes, alpha, bravo } (sides as
//   runner/play.mjs side() makes them) -> postMessage({ score, first, ... })
import { isMainThread, parentPort, workerData } from 'node:worker_threads';
import { fileURLToPath } from 'node:url';

export const SECONDS = 20;
const TPS = 60;
const LEAD = 48;                       // the director's picks go 800 ms early
const ENGAGE = [750, 420], ENGAGE_OUT = 1.25;   // the auto camera's enemies in the picture
const HALF_VIEW = [380, 230];          // the picture around them, at the closest it frames
const FAR = Math.exp(0.7);             // the widest the auto camera goes (AUTO_FAR)
const FIGHT = [600, 350];              // enemies this close are fighting (the director's)
// how much each second counts: the first seconds decide whether a visitor stays
const weight = (s) => (s < 5 ? 1.6 : s < 10 ? 1.3 : 1);

// ------------------------------------------------------------------ the director (director.odin)
function director(frames) {
  const n = frames[0].soldiers.length;
  const P = Array.from({ length: n }, () => ({ firedAt: -1e9, hurtAt: -1e9, deadAt: -1e9, kills: [], health: 0, dead: false }));
  let target = 0, since = 0, lastKill = { killer: 0, victim: 0, at: -1e9 };
  const picks = []; // [tick, slot (index)]
  const ms = (t) => (t * 1000) / TPS;
  for (const f of frames) {
    const now = ms(f.tick);
    f.soldiers.forEach((s, i) => {
      const p = P[i];
      if (s.buttons.includes('Fire')) p.firedAt = now;
      if (s.alive && s.health < p.health - 0.5) p.hurtAt = now;
      if (!s.alive && !p.dead) p.deadAt = now;
      p.dead = !s.alive; p.health = s.health;
    });
    for (const k of f.kills) {
      if (k.killer !== k.victim && k.killer >= 0) { P[k.killer].kills.push(now); lastKill = { killer: k.killer, victim: k.victim, at: now }; }
    }
    if (f.tick % 30) continue;
    const score = (i) => {
      const s = f.soldiers[i], p = P[i];
      if (!s.active || !s.alive) return null;
      let v = 1, fight = 0;
      const flag = s.flag;
      if (flag) v += 50;
      for (let j = 0; j < n; j++) {
        const o = f.soldiers[j];
        if (j === i || !o.active || !o.alive) continue;
        const dx = Math.abs(o.pos[0] - s.pos[0]), dy = Math.abs(o.pos[1] - s.pos[1]);
        if (dx < 700 && dy < 700) v += 1;
        if (o.team === s.team) { if (o.flag && dx < 500 && dy < 400) v += 8; continue; }
        if (dx < FIGHT[0] && dy < FIGHT[1]) {
          fight += now - p.firedAt < 1500 || now - P[j].firedAt < 1500 ? 10 : 6;
          if (o.flag) v += 20;
        }
      }
      v += Math.min(fight, 30);
      for (const t of p.kills) if (now - t < 8000) v += 12 * (1 - (now - t) / 8000);
      if (now - p.hurtAt < 2000) v += 4;
      if (now - p.firedAt < 1500) v += 3;
      v += Math.min(3, Math.hypot(...s.vel) / 3);
      return { v, fight: fight > 0 && now - p.firedAt < 1500, flag };
    };
    const sc = f.soldiers.map((_, i) => score(i));
    let best = -1, bestV = -1;
    sc.forEach((r, i) => {
      if (!r) return;
      if (lastKill.victim === target && lastKill.killer === i && now - lastKill.at < 3000) r.v += 15;
      if (r.v > bestV) { best = i; bestV = r.v; }
    });
    let next = target;
    const held = now - since;
    if (!picks.length) next = best >= 0 ? best : 0;
    else if (!sc[target]) { if (now - P[target].deadAt >= 1500 && best >= 0) next = best; }
    else if (best >= 0 && best !== target) {
      const mine = sc[target], theirs = sc[best];
      const need = mine.v * 1.25 + 6 + (mine.fight ? 10 : 0);
      if (theirs.flag && !mine.flag && held > 1000) next = best;
      else if (held > 3000 && theirs.v > need) next = best;
      else if (held > 25000 && mine.v < 5 && theirs.v > mine.v + 3) next = best;
    }
    if (next !== target || !picks.length) { target = next; since = now; picks.push([f.tick, next]); }
  }
  // each pick LEAD early (the first from the start)
  return picks.map(([t, s], i) => [i ? Math.max(0, t - LEAD) : 0, s]);
}

// ------------------------------------------------------------------ what the picture shows
export function look(frames, seconds = SECONDS) {
  const picks = director(frames);
  const n = frames[0].soldiers.length;
  const shown = new Array(n).fill(false);
  const sec = Array.from({ length: seconds }, () => ({ raw: 0, clash: 0, fire: 0, hit: 0, kill: 0, nade: 0, flag: 0, speed: 0, enemies: 0, cut: 0, out: 0, ticks: 0 }));
  let pi = 0, followed = picks[0][1], lastFrame = null, black = 0;
  const prev = frames[0].soldiers.map((s) => ({ health: s.health, nades: s.nades, alive: s.alive }));
  for (const f of frames) {
    const s = Math.floor(f.tick / TPS);
    if (s >= seconds) break;
    const S = sec[s];
    while (pi + 1 < picks.length && picks[pi + 1][0] <= f.tick) {
      pi++;
      const was = f.soldiers[followed].pos, to = f.soldiers[picks[pi][1]].pos;
      // a pick farther than a picture away: a cut through black (19 ticks)
      if (lastFrame && (Math.abs(to[0] - lastFrame[0]) > 2 * HALF_VIEW[0] || Math.abs(to[1] - lastFrame[1]) > 2 * HALF_VIEW[1])) { S.cut++; black = 19; }
      followed = picks[pi][1]; void was;
    }
    const me = f.soldiers[followed];
    // the enemies framed with the followed soldier, and the picture's box
    let lo = [...me.pos], hi = [...me.pos];
    f.soldiers.forEach((o, j) => {
      if (j === followed || o.team === me.team || !o.alive || !o.active) { shown[j] = false; return; }
      const r = shown[j] ? ENGAGE_OUT : 1;
      shown[j] = Math.abs(o.pos[0] - me.pos[0]) < ENGAGE[0] * r && Math.abs(o.pos[1] - me.pos[1]) < ENGAGE[1] * r;
      if (shown[j]) { lo = [Math.min(lo[0], o.pos[0]), Math.min(lo[1], o.pos[1])]; hi = [Math.max(hi[0], o.pos[0]), Math.max(hi[1], o.pos[1])]; }
    });
    lastFrame = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2];
    // how far out the camera goes to fit them: the farther, the smaller everyone looks; a fight
    // seen up close reads, six specks in a wide shot do not
    const out = Math.min(FAR, Math.max(1, (hi[0] - lo[0] + 2 * HALF_VIEW[0]) / (2 * HALF_VIEW[0]), (hi[1] - lo[1] + 2 * HALF_VIEW[1]) / (2 * HALF_VIEW[1])));
    const inView = (p) => p[0] > lo[0] - HALF_VIEW[0] && p[0] < hi[0] + HALF_VIEW[0] && p[1] > lo[1] - HALF_VIEW[1] && p[1] < hi[1] + HALF_VIEW[1];
    if (black > 0) { black--; f.soldiers.forEach((o, j) => { prev[j] = { health: o.health, nades: o.nades, alive: o.alive }; }); continue; }
    const vis = f.soldiers.map((o, j) => o.active && (o.alive || prev[j].alive) && inView(o.pos));
    let raw = 0, teams = new Set(), firing = new Set(), enemies = 0;
    f.soldiers.forEach((o, j) => {
      if (!vis[j]) return;
      teams.add(o.team);
      if (o.team !== me.team && o.alive) enemies++;
      if (o.alive && o.buttons.includes('Fire')) { firing.add(o.team); raw += 0.5; S.fire++; }
      if (o.alive && o.health < prev[j].health - 0.5) { raw += 2; S.hit++; }
      if (o.nades < prev[j].nades) { raw += 3; S.nade++; }
      if (o.flag) {
        const chased = f.soldiers.some((e) => e.alive && e.team !== o.team && Math.abs(e.pos[0] - o.pos[0]) < FIGHT[0] && Math.abs(e.pos[1] - o.pos[1]) < FIGHT[1]);
        raw += chased ? 2 : 1; S.flag++;
      }
    });
    // enemies close enough to fight, both in the picture
    let clash = 0;
    for (let a = 0; a < n; a++) for (let b = a + 1; b < n; b++) {
      const A = f.soldiers[a], B = f.soldiers[b];
      if (vis[a] && vis[b] && A.alive && B.alive && A.team !== B.team && Math.abs(A.pos[0] - B.pos[0]) < FIGHT[0] && Math.abs(A.pos[1] - B.pos[1]) < FIGHT[1]) clash++;
    }
    if (clash) { raw += Math.min(clash, 3); S.clash++; }
    if (firing.size === 2) raw += 1; // an exchange of fire
    if (teams.size === 2) raw += 0.5;
    raw += Math.min(1, Math.hypot(...me.vel) / 12) * 0.8; // a fast run or flight
    S.speed += Math.hypot(...me.vel);
    S.enemies += enemies;
    for (const k of f.kills) if (vis[k.victim] || inView(f.soldiers[k.victim].pos)) { raw += 8; S.kill++; }
    S.raw += raw;
    S.out += out; S.ticks++;
    f.soldiers.forEach((o, j) => { prev[j] = { health: o.health, nades: o.nades, alive: o.alive }; });
  }
  // each second: how much was in the picture, saturating (a busy second is good, a second as
  // busy again only a little better); seconds with no enemy in the picture and no shot are dead
  let score = 0, dead = 0, run = 0, first = null;
  const line = sec.map((S, s) => {
    // how close the camera was: everyone at full size counts in full, the widest shot about 80 %
    const near = S.ticks ? 0.55 + 0.45 / (S.out / S.ticks) : 1;
    const v = (1 - Math.exp(-(S.raw / TPS) / 1.5)) * near;
    const quiet = S.enemies === 0 && S.fire === 0 && S.kill === 0 && S.flag === 0;
    if (quiet) { run++; dead++; score -= 0.3 * (1 + 0.5 * (run - 1)) * weight(s); } else run = 0;
    if (first === null && (S.clash > 10 || S.kill)) first = s;
    score += v * weight(s) - 0.4 * S.cut;
    return S.kill ? 'K' : S.nade && S.clash ? '*' : S.clash > 20 ? 'X' : S.clash ? 'x' : S.flag ? 'f' : quiet ? (S.speed / TPS > 7 ? '~' : '.') : 'o';
  }).join('');
  // the hook: how soon the first fight is in the picture
  score += 2 * Math.max(0, 1 - (first ?? seconds) / 10);
  const sum = (k) => sec.reduce((a, S) => a + S[k], 0);
  return {
    score: Math.round(score * 100) / 100, first, dead, cuts: sum('cut'), kills: sum('kill'), nades: sum('nade'), line,
    zoom: Math.round((sum('out') / (seconds * TPS)) * 100) / 100,
  };
}

// ------------------------------------------------------------------ playing an opening
// (minutes: the match's own length, as it will be recorded: a bot may play by the round's clock)
export async function playOpening({ map, seed, alpha, bravo, minutes = 10, seconds = SECONDS }) {
  const { nodeMatch } = await import('../runner/play.mjs');
  const m = await nodeMatch({ map, seed, minutes, alpha, bravo, onOut: () => {} });
  const frames = [];
  const until = (seconds + 2) * TPS + LEAD;
  for (let t = 0; t < until; t++) {
    if (!m.step(1)) break;
    m.take();
    const ev = m.events();
    const ins = m.inspect();
    frames.push({
      tick: t,
      soldiers: ins.soldiers.map((s) => ({ team: s.team, active: s.active, alive: s.alive, pos: s.pos, vel: s.vel, health: s.health, nades: s.nades, flag: s.flag, buttons: s.buttons })),
      // (the events' slots count from 1)
      kills: ev.filter((e) => e.type === 'kill' && e.victim >= 1).map((e) => ({ killer: (e.killer ?? 0) - 1, victim: e.victim - 1 })),
    });
  }
  return look(frames, seconds);
}

if (!isMainThread && workerData?.opening) {
  parentPort.postMessage(await playOpening(workerData.opening));
} else if (isMainThread && process.argv[1] === fileURLToPath(import.meta.url)) {
  const [a, b, map, seed] = process.argv.slice(2);
  const i = process.argv.indexOf('--seconds');
  if (!seed) { console.error('node tools/opening.mjs <alpha> <bravo> <map> <seed> [--seconds n]'); process.exit(2); }
  const { side } = await import('../runner/play.mjs');
  const r = await playOpening({ map, seed: +seed, alpha: side(a), bravo: side(b), seconds: i > 0 ? +process.argv[i + 1] : SECONDS });
  console.log(JSON.stringify(r));
}
