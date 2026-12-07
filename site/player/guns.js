// The game's weapons (game/core/resources/weapons.odin, Weapon), in its order: the name a player
// knows, and the kill feed's picture of it that soldat.live serves on this origin (/gfx/kill/<n>.png:
// trimmed, drawn at twice the size it is shown, hence the 2x srcset). The name stays as alt and title.
const GUNS = [
  ['Punch', 'Punch', 206], ['Desert_Eagles', 'Desert Eagles', 1], ['MP5', 'HK MP5', 2], ['AK74', 'Ak-74', 3],
  ['Steyr_AUG', 'Steyr AUG', 4], ['Spas12', 'Spas-12', 5], ['Ruger77', 'Ruger 77', 6], ['M79', 'M79', 7],
  ['Barrett', 'Barrett M82A1', 8], ['Minimi', 'FN Minimi', 9], ['Minigun', 'XM214 Minigun', 10], ['USSOCOM', 'USSOCOM', 0],
  ['Knife', 'Combat Knife', 211], ['Chainsaw', 'Chainsaw', 212], ['LAW', 'M72 LAW', 224], ['Frag_Grenade', 'Frag Grenade', 222],
  ['Thrown_Knife', 'Thrown Knife', 211],
];
const BY_ID = new Map(GUNS.map(([id, name, n]) => [id, { name, src: `/gfx/kill/${n}.png` }]));

// a weapon by the game's name for it (Desert_Eagles): {name, src}, or a name alone if unknown
export const gun = (id) => BY_ID.get(id) || { name: String(id ?? '').replace(/_/g, ' '), src: null };

// the picture as an <img> element (its name as alt and title), or the name as text
export function gunNode(id) {
  const g = gun(id);
  if (!g.src) return document.createTextNode(g.name);
  const img = new Image();
  img.className = 'gun-ic'; img.src = g.src; img.srcset = `${g.src} 2x`; img.alt = g.name; img.title = g.name;
  return img;
}
