// Form Studio's pairing page: opened once per device with /pair#token=<token> (form serve --print-token prints the
// link). The token stays in the URL fragment, which browsers never send, and goes from here to the engine once
// (POST /api/pair), which answers with the session cookie downloads rely on. docs/plans/ipad/04-web-client.md §2.1.
import { api, health, h, token, unpair } from './core.js';

const $ = id => document.getElementById(id);
const state = $('state');
const manual = $('manual');
const input = $('manual-input');

function say(html, cls = '') { state.className = cls; state.replaceChildren(...(Array.isArray(html) ? html : [html])); }

async function show() {
  const hz = await health();
  const version = hz ? `Form Studio ${hz.version}` : null;
  $('version').textContent = version || '';
  if (!hz) {
    say([h('b', null, `The engine at ${location.hostname} is not answering.`),
      h('br'), 'Check that Form Studio runs on it and that this device is on its network. ',
      location.protocol === 'https:' ? '' : 'On an iPad, open this page at its https address once the Pi has its certificate.'],
    'bad');
    return;
  }
  if (!token()) {
    say([h('b', null, 'This device is not paired with the engine.'), h('br'),
      'Open the pairing link the engine printed (form serve --print-token), or paste it below.']);
    manual.hidden = false;
    return;
  }
  try {
    const r = await api('/pair', {});
    say([h('b', null, `Paired with ${location.host}.`), h('br'),
      `${version}${hz.remote ? '' : ' (loopback engine: pairing is not needed here)'}`, h('br'),
      h('small', null, `token ${r.hint}`)], 'ok');
    $('open').hidden = false;
    $('forget').hidden = false;
  } catch (e) {
    unpair();
    say([h('b', null, 'That pairing link is no longer valid for this engine.'), h('br'),
      'On the engine, run ', h('code', null, 'form serve --print-token'), ' and open the link it prints, or paste it below.'], 'bad');
    manual.hidden = false;
  }
}

function take(link) {
  const m = /[#=]token=([A-Za-z0-9_\-]+)/.exec(link || '');
  if (!m) return null;
  localStorage.setItem('form.token', m[1]);
  return m[1];
}

manual.onsubmit = e => {
  e.preventDefault();
  if (take(input.value.trim())) { input.value = ''; show(); }
  else say([h('b', null, 'That is not a pairing link.'), h('br'), 'It looks like ', h('code', null, 'https://…/pair#token=…'), '.'], 'bad');
};
$('forget').onclick = async () => { try { await api('/unpair', {}); } catch { /* clearing here is what matters */ } unpair(); show(); };
$('open').onclick = () => { location.href = '/'; };

take(location.hash.slice(1));
if (location.hash) history.replaceState(null, '', location.pathname);   // the fragment goes from the address bar
show();
