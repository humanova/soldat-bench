// The sound's control, the player's bar's (player.js) and the arena embed's (../arena/embed.js): a
// speaker that turns the sound on and off and, beside it, a slider for how loud. The sound starts
// off; turned on, it starts low (LOW) unless the slider was set on an earlier visit (its place is
// kept in this site's localStorage). The game hears the slider's place squared (an ear's taper: the
// lower half of the slider is the quiet, finely graded part).
export const LOW = 0.3;
const KEY = 'soldat-arena-volume';
export const gain = (v) => v * v;
const clamp = (v) => Math.min(1, Math.max(0, +v || 0));

function stored() {
  try {
    const v = parseFloat(localStorage.getItem(KEY));
    return Number.isFinite(v) && v > 0 ? clamp(v) : LOW;
  } catch { return LOW; }
}
function keep(v) { try { localStorage.setItem(KEY, String(v)); } catch { /* private mode */ } }

// button: the speaker (an <svg><use> of #i-mute, #i-sound-low, #i-sound); range: <input type=range
// min=0 max=1>; apply(state) after each change, state = {on, volume} (volume: the slider's place).
// Returns {state, toggle(), set(on, volume)}.
export function volumeControl(button, range, apply, { on = false, key = '' } = {}) {
  const state = { on, volume: stored() };
  const render = () => {
    const shown = state.on ? state.volume : 0;
    button.querySelector('use').setAttribute('href', !state.on ? '#i-mute' : state.volume < 0.5 ? '#i-sound-low' : '#i-sound');
    button.setAttribute('aria-label', (state.on ? 'Mute' : 'Sound on') + key);
    button.title = (state.on ? 'Mute' : 'Sound on') + key;
    range.value = String(shown);
    range.style.setProperty('--v', String(shown));
    range.setAttribute('aria-valuetext', `${Math.round(shown * 100)}%`);
  };
  const set = (on, volume = state.volume) => {
    state.volume = clamp(volume);
    if (state.volume === 0) { state.volume = LOW; on = false; }
    state.on = !!on;
    render();
    apply(state);
  };
  // turned on with the slider at nothing, it comes back at LOW
  const toggle = () => set(!state.on);
  button.addEventListener('click', toggle);
  range.addEventListener('input', () => {
    const v = clamp(range.value);
    keep(v);
    set(v > 0, v); // dragged to nothing: off (and back at LOW when turned on again)
  });
  render();
  return { state, toggle, set };
}
