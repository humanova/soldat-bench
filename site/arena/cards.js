// The soldier cards of the tick inspector (notes/workshop-design.md, "The tick inspector's visual
// language"), shared by the workshop and the Agent Arena page. Everything a bot says is a
// stranger's text: it is set escaped, never as HTML.
const TPS = 60;
export const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
export const PAD = [['←', '', 0], ['→', '', 1], ['▲', '', 2], ['▼', '', 3], ['J', 'jet', 5], ['F', 'fire', 6], ['G', 'nade', 7], ['R', 'rel', 8]];
export const label = (d, s) => (s.team === 1 ? 'A' : 'B') + (d.soldiers.filter((x) => x.team === s.team).indexOf(s) + 1);

// the gun: its picture when the page gives one (weaponSrc), with its name as alt and title; else the name
const gunHtml = (s) => s.weaponSrc
  ? `<img class="gun-ic" src="${esc(s.weaponSrc)}" srcset="${esc(s.weaponSrc)} 2x" alt="${esc(s.weapon || '')}" title="${esc(s.weapon || '')}">`
  : `<span>${esc(s.weapon || '')}</span>`;

// what a bot says, made safe to show: control characters out, cut to `n` characters
export const clip = (t, n) => { const v = String(t || '').replace(/[\u0000-\u001f\u007f-\u009f]/g, ' '); return v.length > n ? v.slice(0, n - 1) + '…' : v; };
export function sanitize(d) {
  if (!d) return d;
  for (const s of d.soldiers) {
    s.role = clip(s.role, 40);
    s.goal = clip(s.goal, 80);
    s.say = (s.say || []).slice(0, 12).map((x) => ({ text: clip(x.text, 200), line: Number.isFinite(+x.line) ? +x.line : 0 }));
  }
  return d;
}

// badge: has flag, or back in n s
export function badgeOf(s) {
  if (!s.alive) return `<span class="badge dead">${s.respawn > 0 ? `back in ${(s.respawn / TPS).toFixed(1)} s` : 'dead'}</span>`;
  return s.flag ? '<span class="badge">has flag</span>' : '';
}

// one card: o = {sel, mini, lines (the says' line numbers are this page's source)}
export function card(d, s, o = {}) {
  const id = label(d, s);
  const t = s.team === 1 ? 'a' : 'b';
  const { sel = false, mini = false, lines = true } = o;
  const badge = badgeOf(s);
  const role = s.role ? `<span class="role">${esc(s.role)}</span>` : '';
  const goal = s.goal ? `<span class="goal">${esc(s.goal)}</span>` : '<span class="goal empty"></span>';
  // body
  let body = '';
  if (s.health >= 0) {
    const ammo = s.clip > 0 && s.clip <= 10
      ? `<span class="pips">${Array.from({ length: s.clip }, (_, i) => `<i class="${i < s.ammo ? '' : 'o'}"></i>`).join('')}</span>`
      : s.clip > 10 ? `<span class="bar"><u style="width:30px"><i style="width:${Math.min(100, (100 * s.ammo) / s.clip)}%;background:var(--teamchat)"></i></u><b>${s.ammo}</b></span>` : '';
    const nades = s.nades >= 0 ? `<span class="pips nade" title="grenades">${[0, 1].map((i) => `<i class="${i < s.nades ? '' : 'o'}"></i>`).join('')}</span>` : '';
    body = `<div class="c2"><span class="bar${s.health < 50 ? ' low' : ''}" title="health"><u><i style="width:${s.health}%"></i></u><b>${s.health}</b></span>`
      + `<span class="bar jet" title="jet fuel"><u><i style="width:${Math.max(0, s.jet)}%"></i></u></span>`
      + `<span class="gun">${gunHtml(s)}${ammo}${nades}</span></div>`;
  }
  // now: the keys, the aim
  const pad = PAD.map(([g, c, bit], i) => `<i class="${s.buttons & (1 << bit) ? 'on ' + c : ''}${i === 4 ? ' gap' : ''}">${g}</i>`).join('');
  const ang = Math.atan2(s.aim[1] - s.pos[1], s.aim[0] - s.pos[0]) * 180 / Math.PI;
  const now = `<div class="c3"><span class="pad">${pad}</span><span class="dial" style="--a:${ang.toFixed(1)}deg"><i></i></span><span class="aim">${aimText(d, s)}</span></div>`;
  // next: the plan's roll
  let roll = '<div class="roll none">no plan this tick</div>';
  const p = s.plan;
  if (p && p.buttons && p.buttons.length) {
    const n = p.buttons.length;
    let blocks = '';
    PAD.forEach(([, c, bit], lane) => {
      for (let j = 0; j < n; j++) {
        if (!(p.buttons[j] & (1 << bit))) continue;
        if (bit === 7) { if (j > 0 && p.buttons[j - 1] & (1 << bit)) continue; blocks += `<i class="nade" style="top:${lane * 4 + 1}px;left:calc(${(j / 60) * 100}% - 3px)"></i>`; continue; }
        let k = j;
        while (k + 1 < n && p.buttons[k + 1] & (1 << bit)) k++;
        blocks += `<i class="${c}" style="top:${lane * 4 + 1}px;left:${(j / 60) * 100}%;width:${((k - j + 1) / 60) * 100}%"></i>`;
        j = k;
      }
    });
    const short = n < 60 && !p.made;
    roll = `<div class="roll">${blocks}${short ? `<span class="end" style="left:${(n / 60) * 100}%"></span>` : ''}<em>${short ? 'plan ends' : p.made ? 'made so far' : '1 s'}</em></div>`;
  }
  // says
  let dbg;
  if (s.say && s.say.length) {
    const src = (x) => (x.line && lines ? `<span class="src" data-line="${x.line}" title="Line ${x.line} wrote this">:${x.line}</span>` : x.line ? `<span class="src">:${x.line}</span>` : '<span class="src">·</span>');
    dbg = `<p class="dbg">${src(s.say[0])}${esc(s.say[0].text)}${s.say.slice(1).map((x) => `<span class="more">\n${src(x)}${esc(x.text)}</span>`).join('')}</p>`;
  } else dbg = `<p class="dbg none">${s.alive ? 'no debug text' : ''}</p>`;
  return `<article class="card ${t}${sel ? ' sel' : ''}${s.alive ? '' : ' dead'}${mini ? ' mini' : ''}" data-slot="${s.slot}" tabindex="0">`
    + `<div class="c1"><span class="slot">${id}</span>${role}${goal}${badge}</div>${body}${now}${roll}${dbg}</article>`;
}

// what the aim is on: the enemy nearest the aim point (if close to it), its distance, the lead
export function aimText(d, s) {
  if (!s.alive) return '';
  const dist = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1]);
  const foes = d.soldiers.filter((o) => o.team !== s.team && o.alive);
  let best = null, bd = 1e9;
  for (const o of foes) {
    const v = Math.hypot(o.vel[0], o.vel[1]);
    // the aim's distance from the foe, in ticks of its own motion ahead
    const k = dist(s.aim, o.pos);
    if (k < bd) { bd = k; best = { o, v }; }
  }
  if (best && bd < 60) {
    const lead = best.v > 0.5 ? Math.round(bd / best.v) : 0;
    return `<b>${label(d, best.o)}</b> · ${Math.round(dist(s.pos, best.o.pos))} px${lead >= 1 ? ` · lead ${lead} tick${lead === 1 ? '' : 's'}` : ''}`;
  }
  return `${Math.round(dist(s.pos, s.aim))} px away`;
}
