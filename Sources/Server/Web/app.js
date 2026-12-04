// Kumanda web client: WebSocket -> WebCodecs VideoDecoder -> <canvas>, plus input back.
// Vanilla ES module, no build step.
// Wire layout: Sources/Core/Wire/Wire.swift (docs/ARCHITECTURE.md, "Wire protocol").
import { attachTouch } from './touch.js';
import { t, applyI18n } from './i18n.js';

const T = {
  CONFIG: 0x01, FRAME: 0x02, STATUS: 0x10, PONG: 0x42,
  POINTER: 0x20, WHEEL: 0x21, KEY: 0x22, TEXT: 0x23,
  KEYFRAME: 0x30, MAXWIDTH: 0x31, STATS: 0x40, PING: 0x41,
};
const INPUT_TYPES = new Set([T.POINTER, T.WHEEL, T.KEY, T.TEXT]);
const MOD = { SHIFT: 1, CTRL: 2, ALT: 4, META: 8 };
const CLOSE = { LINK_INVALID: 4001, FORBIDDEN: 4003 };
const MAX_TEXT_BYTES = 4096;

const $ = (id) => document.getElementById(id);
const canvas = $('screen'), stage = $('stage'), hud = $('hud'), msgEl = $('msg');
const connEl = $('conn'), connText = $('conn-text'), badgesEl = $('badges');
const kbd = $('kbd'), sendForm = $('sendform'), sendText = $('sendtext'), cmdBtn = $('cmd');
const ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });

applyI18n();

const params = new URLSearchParams(location.search);
const coarse = matchMedia('(pointer: coarse)').matches;
const maxWidth = params.has('maxWidth') ? Number(params.get('maxWidth')) || 0 : (coarse ? 1600 : 0);
const tag = params.get('tag') || '';
const statsOn = params.get('stats') === '1';
if (statsOn) { hud.classList.remove('off'); $('hudbtn').hidden = false; }

// ---------------------------------------------------------------- stats
const st = {
  connectAt: 0, ttffMs: null, decoded: 0, decodeErrors: 0, framesRx: 0, keysRx: 0, bytesRx: 0,
  configs: 0, droppedBeforeKey: 0, queueMax: 0, lat: [], offsetUs: null, rttUs: null,
  width: 0, height: 0, codec: '', status: null, reconnects: 0, unsupported: null,
  conn: 'connecting', closeCode: null,
};
window.__kumanda = st;
const nowUs = () => (performance.timeOrigin + performance.now()) * 1000;
function pct(arr, p) {
  if (!arr.length) return null;
  const s = arr.slice().sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(s.length * p))];
}

// ---------------------------------------------------------------- view / layout
const view = { s: 1, tx: 0, ty: 0, bx: 0, by: 0, bw: 1, bh: 1 };
function layout() {
  const r = stage.getBoundingClientRect();
  const aspect = canvas.width / canvas.height || 16 / 9;
  let w = r.width, h = w / aspect;
  if (h > r.height) { h = r.height; w = h * aspect; }
  view.bw = w; view.bh = h; view.bx = (r.width - w) / 2; view.by = (r.height - h) / 2;
  canvas.style.left = `${view.bx}px`; canvas.style.top = `${view.by}px`;
  canvas.style.width = `${w}px`; canvas.style.height = `${h}px`;
  setView(view.s, view.tx, view.ty);
}
function setView(s, tx, ty) {
  s = Math.min(6, Math.max(1, s));
  // keep the zoomed canvas covering its base box
  tx = Math.min(0, Math.max(view.bw * (1 - s), tx));
  ty = Math.min(0, Math.max(view.bh * (1 - s), ty));
  view.s = s; view.tx = tx; view.ty = ty;
  canvas.style.transform = `translate(${tx}px, ${ty}px) scale(${s})`;
}
addEventListener('resize', layout);
visualViewport?.addEventListener('resize', layout);

function showMsg(text) { msgEl.textContent = text; msgEl.hidden = !text; }

// ---------------------------------------------------------------- connection state
function setConn(state, text) {
  st.conn = state;
  if (text) { connText.textContent = text; connEl.classList.remove('off'); } else connEl.classList.add('off');
}

let finalShown = false;
function showFinal(kind) {
  if (finalShown) return;
  finalShown = true;
  st.conn = `final:${kind}`;
  clearTimeout(reconnectTimer);
  $('final-title').textContent = t(kind === 'forbidden' ? 'forbiddenTitle' : 'expiredTitle');
  $('final-body').textContent = t(kind === 'forbidden' ? 'forbiddenBody' : 'expiredBody');
  $('final').hidden = false;
  document.body.classList.add('final');
  showMsg('');
  resetDecoder(null);
  if (ws) { try { ws.close(); } catch {} }
}

// ---------------------------------------------------------------- mode + badges
let mode = null; // 'control' | 'view-only' once the first status arrives
const canControl = () => mode === 'control';

function onStatus(s) {
  st.status = s;
  if (s.mode !== mode) {
    mode = s.mode;
    document.body.classList.remove('mode-unknown', 'view-only', 'control');
    document.body.classList.add(mode === 'view-only' ? 'view-only' : 'control');
    if (!canControl()) { releaseAll(); kbd.blur(); sendText.blur(); }
    layout();
  }
  const badges = [];
  if (mode === 'view-only') badges.push(['info', t('viewOnly')]);
  if (s.capture === 'permission-missing') badges.push(['warn', t('capturePermission')]);
  else if (s.capture === 'failed') badges.push(['warn', t('captureFailed')]);
  if (mode === 'control' && s.input === false) badges.push(['warn', t('inputUnavailable')]);
  if (s.viewers > 1) badges.push(['', t('viewers', s.viewers)]);
  const key = JSON.stringify(badges);
  if (badgesEl.dataset.key !== key) {
    badgesEl.dataset.key = key;
    badgesEl.replaceChildren(...badges.map(([cls, text]) => {
      const b = document.createElement('div');
      b.className = `badge ${cls}`.trim();
      b.textContent = text;
      return b;
    }));
  }
}

// ---------------------------------------------------------------- websocket
let ws = null, opened = false, attempt = 0, reconnectTimer = 0, pingCount = 0;
function sendRaw(bytes) { if (ws && ws.readyState === 1) ws.send(bytes); }
function send(bytes) {
  const type = bytes instanceof ArrayBuffer ? new DataView(bytes).getUint8(0) : bytes[0];
  if (INPUT_TYPES.has(type) && !canControl()) return; // view-only: never send input
  sendRaw(bytes);
}

function connect() {
  if (finalShown) return;
  clearTimeout(reconnectTimer);
  setConn(st.reconnects ? 'reconnecting' : 'connecting', st.reconnects ? t('reconnecting') : t('connecting'));
  const url = `${location.protocol === 'https:' ? 'wss:' : 'ws:'}//${location.host}/ws`;
  const sock = new WebSocket(url);
  ws = sock;
  opened = false;
  sock.binaryType = 'arraybuffer';
  let chain = Promise.resolve();
  sock.onopen = () => {
    opened = true;
    attempt = 0;
    pingCount = 0;
    st.connectAt = performance.now();
    st.ttffMs = null;
    setConn('open', t('waitingVideo'));
    if (st.unsupported) showMsg(st.unsupported);
    const m = new DataView(new ArrayBuffer(3));
    m.setUint8(0, T.MAXWIDTH); m.setUint16(1, maxWidth);
    sendRaw(m.buffer);
    ping();
  };
  // Serialize handling: config needs an async isConfigSupported() before the keyframe behind it.
  sock.onmessage = (e) => { chain = chain.then(() => onMessage(e.data)).catch((err) => console.error(err)); };
  sock.onclose = (e) => {
    if (ws !== sock) return;
    st.closeCode = e.code;
    resetDecoder(null);
    releaseAll();
    if (finalShown) return;
    if (e.code === CLOSE.LINK_INVALID) return showFinal('expired');
    if (e.code === CLOSE.FORBIDDEN) return showFinal('forbidden');
    if (opened) { scheduleReconnect(); return; }
    // Refused before opening (the browser hides the HTTP status): ask the server why.
    probe().then((reason) => {
      if (reason) showFinal(reason); else scheduleReconnect();
    });
  };
}

/// 'expired' | 'forbidden' when the page itself is no longer allowed, null when it is (or the Mac is unreachable).
async function probe() {
  try {
    const res = await fetch(location.pathname, { cache: 'no-store', credentials: 'same-origin', redirect: 'manual' });
    if (res.status !== 403) return null;
    return res.headers.get('X-Kumanda-Reason') === 'forbidden' ? 'forbidden' : 'expired';
  } catch {
    return null;
  }
}

function scheduleReconnect() {
  st.reconnects++;
  const base = Math.min(15000, 1000 * 2 ** Math.min(attempt, 4));
  const delay = Math.round(base * (0.8 + Math.random() * 0.4));
  attempt++;
  setConn('reconnecting', delay >= 2000 ? t('reconnectingIn', Math.round(delay / 1000)) : t('reconnecting'));
  reconnectTimer = setTimeout(connect, delay);
}

// Coming back to a backgrounded tab: retry now instead of waiting out the backoff.
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && st.conn === 'reconnecting' && (!ws || ws.readyState === 3)) connect();
});

async function onMessage(buf) {
  const dv = new DataView(buf);
  const type = dv.getUint8(0);
  st.bytesRx += buf.byteLength;
  switch (type) {
    case T.FRAME: return onFrame(dv, buf);
    case T.CONFIG: return onConfig(JSON.parse(new TextDecoder().decode(new Uint8Array(buf, 1))));
    case T.STATUS: return onStatus(JSON.parse(new TextDecoder().decode(new Uint8Array(buf, 1))));
    case T.PONG: return onPong(dv);
  }
}

// ---------------------------------------------------------------- clock offset (ping/pong)
const pings = [];
function ping() {
  const m = new DataView(new ArrayBuffer(9));
  m.setUint8(0, T.PING); m.setBigUint64(1, BigInt(Math.round(nowUs())));
  sendRaw(m.buffer);
}
function onPong(dv) {
  const t1 = nowUs();
  const t0 = Number(dv.getBigUint64(1)), server = Number(dv.getBigUint64(9));
  const rtt = t1 - t0;
  pings.push({ rtt, offset: server - (t0 + t1) / 2 });
  if (pings.length > 20) pings.shift();
  const best = pings.reduce((a, b) => (b.rtt < a.rtt ? b : a)); // min-RTT sample is the least skewed
  st.offsetUs = best.offset; st.rttUs = best.rtt;
}
setInterval(() => { if (pingCount++ < 10 || pingCount % 5 === 0) ping(); }, 1000);

// ---------------------------------------------------------------- decoding
let decoder = null, decoderConfig = null, waitingKey = true;

function b64(s) { return Uint8Array.from(atob(s), (c) => c.charCodeAt(0)); }

async function onConfig(cfg) {
  st.configs++;
  st.codec = cfg.codec;
  if (!('VideoDecoder' in window)) {
    st.unsupported = t('noWebCodecs', isSecureContext);
    showMsg(st.unsupported);
    return;
  }
  const config = {
    codec: cfg.codec, description: b64(cfg.description),
    codedWidth: cfg.width, codedHeight: cfg.height,
    optimizeForLatency: true, hardwareAcceleration: 'no-preference',
  };
  let support;
  try { support = await VideoDecoder.isConfigSupported(config); } catch (e) { support = { supported: false, error: e }; }
  if (!support.supported) {
    st.unsupported = t('codecUnsupported', cfg.codec, cfg.width, cfg.height);
    showMsg(st.unsupported);
    return;
  }
  st.unsupported = null;
  showMsg('');
  if (canvas.width !== cfg.width || canvas.height !== cfg.height) {
    canvas.width = cfg.width; canvas.height = cfg.height;
    layout();
  }
  st.width = cfg.width; st.height = cfg.height;
  resetDecoder(config);
}

function resetDecoder(config) {
  if (decoder && decoder.state !== 'closed') { try { decoder.close(); } catch {} }
  decoder = null;
  waitingKey = true;
  if (config) decoderConfig = config;
  if (!config) return;
  decoder = new VideoDecoder({ output: onDecoded, error: onDecodeError });
  decoder.configure(decoderConfig);
}

function onDecodeError(e) {
  st.decodeErrors++;
  console.warn('decode error', e);
  // The decoder is closed now: rebuild it and ask the server for a fresh keyframe.
  setTimeout(() => {
    if (!decoderConfig || finalShown) return;
    resetDecoder(decoderConfig);
    sendRaw(new Uint8Array([T.KEYFRAME]));
  }, 0);
}

function onFrame(dv, buf) {
  const key = (dv.getUint8(1) & 1) === 1;
  const ts = Number(dv.getBigUint64(2));
  st.framesRx++; if (key) st.keysRx++;
  if (!decoder || decoder.state !== 'configured') return;
  if (waitingKey) {
    if (!key) { st.droppedBeforeKey++; return; }
    waitingKey = false;
  }
  if (decoder.decodeQueueSize > 30) {
    // Hopelessly behind: drop and resync from a keyframe.
    resetDecoder(decoderConfig);
    sendRaw(new Uint8Array([T.KEYFRAME]));
    return;
  }
  decoder.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: ts, data: new Uint8Array(buf, 10) }));
  st.queueMax = Math.max(st.queueMax, decoder.decodeQueueSize);
}

function onDecoded(frame) {
  if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
    canvas.width = frame.displayWidth; canvas.height = frame.displayHeight;
    layout();
  }
  ctx.drawImage(frame, 0, 0);
  const capture = frame.timestamp;
  frame.close();
  st.decoded++;
  if (st.ttffMs === null) {
    st.ttffMs = performance.now() - st.connectAt;
    setConn('open', '');
    showMsg(st.unsupported || '');
  }
  if (st.offsetUs !== null) {
    st.lat.push((nowUs() + st.offsetUs - capture) / 1000);
    if (st.lat.length > 20000) st.lat.splice(0, 10000);
  }
}

// ---------------------------------------------------------------- stats overlay + report (?stats=1)
let prev = { t: performance.now(), decoded: 0, bytes: 0, latN: 0 };
if (statsOn) {
  setInterval(() => {
    const now = performance.now(), dt = (now - prev.t) / 1000;
    const fps = (st.decoded - prev.decoded) / dt;
    const kbps = ((st.bytesRx - prev.bytes) * 8) / dt / 1000;
    const recent = st.lat.slice(prev.latN);
    prev = { t: now, decoded: st.decoded, bytes: st.bytesRx, latN: st.lat.length };
    if (hud.classList.contains('off')) return;
    const p50 = pct(recent, 0.5);
    hud.textContent =
      `${st.width}×${st.height} ${st.codec}\n` +
      `fps ${fps.toFixed(1)}  ${kbps >= 1000 ? (kbps / 1000).toFixed(2) + ' Mbps' : kbps.toFixed(0) + ' kbps'}\n` +
      `latency ${p50 === null ? '–' : p50.toFixed(0) + ' ms'}  rtt ${st.rttUs === null ? '–' : (st.rttUs / 1000).toFixed(1) + ' ms'}\n` +
      `queue ${decoder ? decoder.decodeQueueSize : '-'} (max ${st.queueMax})  err ${st.decodeErrors}\n` +
      (st.status ? `viewers ${st.status.viewers}  ${st.status.mode}  capture ${st.status.capture}  input ${st.status.input ? 'on' : 'off'}` : st.conn);
  }, 1000);

  setInterval(() => {
    const r = {
      tag, ua: navigator.userAgent, maxWidth,
      elapsedS: st.connectAt ? (performance.now() - st.connectAt) / 1000 : 0,
      decoded: st.decoded, decodeErrors: st.decodeErrors, framesRx: st.framesRx, keysRx: st.keysRx,
      bytesRx: st.bytesRx, ttffMs: st.ttffMs, droppedBeforeKey: st.droppedBeforeKey, queueMax: st.queueMax,
      latN: st.lat.length, latP50: pct(st.lat, 0.5), latP95: pct(st.lat, 0.95),
      offsetMs: st.offsetUs === null ? null : st.offsetUs / 1000, rttMs: st.rttUs === null ? null : st.rttUs / 1000,
      width: st.width, height: st.height, codec: st.codec, reconnects: st.reconnects,
    };
    sendRaw(new Uint8Array([T.STATS, ...new TextEncoder().encode(JSON.stringify(r))]));
  }, 2000);
}

// ---------------------------------------------------------------- input: messages
function norm(clientX, clientY) {
  const r = canvas.getBoundingClientRect(); // includes the zoom transform
  const nx = Math.min(1, Math.max(0, (clientX - r.left) / r.width));
  const ny = Math.min(1, Math.max(0, (clientY - r.top) / r.height));
  return [Math.round(nx * 65535), Math.round(ny * 65535)];
}
let lastPtr = '';
let lastXY = [0, 0], lastButtons = 0;
function sendPointer([x, y], buttons) {
  if (!canControl()) return;
  const k = `${x},${y},${buttons}`;
  if (k === lastPtr) return;
  lastPtr = k; lastXY = [x, y]; lastButtons = buttons;
  const m = new DataView(new ArrayBuffer(6));
  m.setUint8(0, T.POINTER); m.setUint16(1, x); m.setUint16(3, y); m.setUint8(5, buttons);
  send(m.buffer);
}
const clamp16 = (v) => Math.max(-32768, Math.min(32767, Math.round(v)));
function sendWheel(dx, dy) {
  if (!dx && !dy) return;
  const m = new DataView(new ArrayBuffer(5));
  m.setUint8(0, T.WHEEL); m.setInt16(1, clamp16(dx)); m.setInt16(3, clamp16(dy));
  send(m.buffer);
}
function sendKey(code, down, mods) {
  const c = new TextEncoder().encode(code);
  send(new Uint8Array([T.KEY, down ? 1 : 0, mods, c.length, ...c]));
}
function sendTextMsg(text) {
  if (!text) return;
  // The server caps one text message at 4 KiB: split on character boundaries.
  const enc = new TextEncoder();
  let chunk = '';
  for (const ch of text) {
    if (enc.encode(chunk + ch).length > MAX_TEXT_BYTES) { send(new Uint8Array([T.TEXT, ...enc.encode(chunk)])); chunk = ''; }
    chunk += ch;
  }
  if (chunk) send(new Uint8Array([T.TEXT, ...enc.encode(chunk)]));
}

// sticky ⌘: held down on the Mac until the next key, or until tapped again
let cmdSticky = false;
function setCmd(on) {
  if (on === cmdSticky) return;
  cmdSticky = on;
  cmdBtn.classList.toggle('on', on);
  sendKey('MetaLeft', on, on ? MOD.META : 0);
}
function tapKey(code, mods = 0) {
  if (cmdSticky) mods |= MOD.META;
  sendKey(code, true, mods); sendKey(code, false, mods);
  if (cmdSticky) setCmd(false);
}

// ---------------------------------------------------------------- input: mouse
stage.addEventListener('pointerdown', (e) => {
  if (e.pointerType === 'touch') return;
  if (document.activeElement && document.activeElement !== document.body) document.activeElement.blur();
  stage.setPointerCapture(e.pointerId);
  sendPointer(norm(e.clientX, e.clientY), e.buttons);
  e.preventDefault();
});
stage.addEventListener('pointermove', (e) => {
  if (e.pointerType === 'touch') return;
  sendPointer(norm(e.clientX, e.clientY), e.buttons);
});
stage.addEventListener('pointerup', (e) => {
  if (e.pointerType === 'touch') return;
  sendPointer(norm(e.clientX, e.clientY), e.buttons);
});
addEventListener('contextmenu', (e) => e.preventDefault());
stage.addEventListener('wheel', (e) => {
  e.preventDefault();
  const k = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? 400 : 1;
  sendPointer(norm(e.clientX, e.clientY), e.buttons);
  sendWheel(e.deltaX * k, e.deltaY * k);
}, { passive: false });

// ---------------------------------------------------------------- input: touch (direct mode)
attachTouch(stage, {
  norm, sendPointer, sendWheel,
  view: () => view, setView,
  // video pixels per CSS px at the current zoom, so a two-finger scroll moves content ~1:1.
  pxScale: () => canvas.width / canvas.getBoundingClientRect().width || 1,
});

// ---------------------------------------------------------------- input: physical keyboard
const pressed = new Set();
function mods(e) {
  return (e.shiftKey ? MOD.SHIFT : 0) | (e.ctrlKey ? MOD.CTRL : 0) | (e.altKey ? MOD.ALT : 0) |
         (e.metaKey ? MOD.META : 0) | (cmdSticky ? MOD.META : 0);
}
addEventListener('keydown', (e) => {
  if (e.target === kbd || e.target === sendText || !canControl()) return;
  if (!e.code || e.code === 'Unidentified') return;
  e.preventDefault();
  pressed.add(e.code);
  sendKey(e.code, true, mods(e));
});
addEventListener('keyup', (e) => {
  if (e.target === kbd || e.target === sendText || !canControl()) return;
  if (!e.code || e.code === 'Unidentified') return;
  e.preventDefault();
  pressed.delete(e.code);
  sendKey(e.code, false, mods(e));
  if (cmdSticky && !e.code.startsWith('Meta')) setCmd(false);
});
/// Release held keys and buttons (focus loss, disconnect, switch to view-only).
function releaseAll() {
  for (const c of pressed) sendKey(c, false, 0);
  pressed.clear();
  if (lastButtons) sendPointer(lastXY, 0);
  if (cmdSticky) { cmdSticky = false; cmdBtn.classList.remove('on'); }
}
addEventListener('blur', releaseAll);

// ---------------------------------------------------------------- input: soft keyboard (hidden input)
// Diff the field against its previous value: works with Gboard composition/autocorrect, which do
// not produce usable keydown codes (keyCode 229).
let kbdLast = '';
kbd.addEventListener('input', () => {
  const v = kbd.value;
  let i = 0;
  while (i < v.length && i < kbdLast.length && v[i] === kbdLast[i]) i++;
  const removed = [...kbdLast.slice(i)].length;
  const added = v.slice(i);
  for (let n = 0; n < removed; n++) tapKey('Backspace');
  if (added) {
    const ch = added.length === 1 ? added.toLowerCase() : '';
    if (cmdSticky && /^[a-z]$/.test(ch)) tapKey(`Key${ch.toUpperCase()}`);
    else if (cmdSticky && /^[0-9]$/.test(ch)) tapKey(`Digit${ch}`);
    else sendTextMsg(added);
  }
  kbdLast = v;
});
kbd.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') { e.preventDefault(); tapKey('Enter'); kbd.value = ''; kbdLast = ''; }
  else if (e.key === 'Backspace' && kbd.value === '') { e.preventDefault(); tapKey('Backspace'); }
  else if (['Tab', 'Escape', 'ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(e.key)) {
    e.preventDefault(); tapKey(e.key); // key names equal DOM codes for these
  }
});
kbd.addEventListener('blur', () => { kbd.value = ''; kbdLast = ''; });

// ---------------------------------------------------------------- toolbar
const toolbar = $('toolbar');
// Keep focus (and the soft keyboard) where it is when tapping toolbar buttons.
toolbar.addEventListener('pointerdown', (e) => { if (e.target.closest('button')) e.preventDefault(); });
toolbar.addEventListener('click', (e) => {
  const b = e.target.closest('button');
  if (!b || b.type === 'submit') return;
  if (b.dataset.key) return tapKey(b.dataset.key);
  switch (b.dataset.act) {
    case 'kbd':
      if (document.activeElement === kbd) kbd.blur(); else { kbd.value = ''; kbdLast = ''; kbd.focus(); }
      break;
    case 'cmd': setCmd(!cmdSticky); break;
    case 'fit': setView(1, 0, 0); break;
    case 'hud': hud.classList.toggle('off'); break;
  }
});
sendForm.addEventListener('submit', (e) => {
  e.preventDefault();
  sendTextMsg(sendText.value);
  sendText.value = '';
  sendText.blur();
});

layout();
connect();
