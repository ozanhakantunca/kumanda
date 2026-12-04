// Covered by a 16-case phone emulation test.
// Direct touch mode:
//   tap               -> left click exactly there (a quick second tap near the first = double click)
//   press + drag      -> mouse drag (button held from the touch-down point)
//   long press        -> right click
//   pinch             -> zooms the local view only (nothing sent to the Mac)
//   two-finger drag   -> pans the view when zoomed, otherwise scrolls the Mac (wheel)
const LONG_PRESS_MS = 550;
const DRAG_SLOP_PX = 10;
const PINCH_SLOP_PX = 24;
const PAN_SLOP_PX = 10;
const DOUBLE_TAP_MS = 400;
const DOUBLE_TAP_PX = 28;

export function attachTouch(el, api) {
  const touches = new Map(); // pointerId -> {x, y}
  let mode = 'idle';          // idle | pending | drag | multi | done
  let start = null;           // first finger {x, y}
  let last = null;            // last single-finger position
  let timer = 0;
  let lastTap = null;         // {x, y, t}
  let g = null;               // two-finger gesture

  const dist = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);
  const mid = (a, b) => ({ x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 });
  const two = () => [...touches.values()].slice(0, 2);
  const at = (p, buttons) => api.sendPointer(api.norm(p.x, p.y), buttons);

  function onLongPress() {
    if (mode !== 'pending') return;
    mode = 'done';
    navigator.vibrate?.(25);
    at(start, 0); at(start, 2); at(start, 0);
  }

  function beginMulti() {
    const [a, b] = two();
    const v = api.view();
    const m = mid(a, b);
    g = { d0: dist(a, b), m0: m, lastM: m, s0: v.s, tx0: v.tx, ty0: v.ty, kind: null };
  }

  function updateMulti() {
    const [a, b] = two();
    const d = dist(a, b), m = mid(a, b);
    if (!g.kind) {
      if (Math.abs(d - g.d0) > PINCH_SLOP_PX) g.kind = 'pinch';
      else if (dist(m, g.m0) > PAN_SLOP_PX) g.kind = api.view().s > 1.01 ? 'pan' : 'scroll';
      else return;
      if (g.kind === 'scroll') { // put the Mac pointer under the fingers first (m0 is stage-local)
        const r = el.getBoundingClientRect();
        at({ x: g.m0.x + r.left, y: g.m0.y + r.top }, 0);
      }
      g.lastM = m;
    }
    if (g.kind === 'scroll') {
      const k = api.pxScale();
      // fingers up => content up => DOM deltaY > 0
      api.sendWheel(-(m.x - g.lastM.x) * k, -(m.y - g.lastM.y) * k);
    } else {
      // Zoom about the gesture: the content point that was under m0 stays under the current midpoint.
      const v = api.view();
      const s = g.kind === 'pinch' ? Math.min(6, Math.max(1, g.s0 * d / g.d0)) : g.s0;
      const cx = (g.m0.x - v.bx - g.tx0) / g.s0;
      const cy = (g.m0.y - v.by - g.ty0) / g.s0;
      api.setView(s, m.x - v.bx - s * cx, m.y - v.by - s * cy);
    }
    g.lastM = m;
  }

  function local(e) {
    const r = el.getBoundingClientRect();
    return { x: e.clientX - r.left, y: e.clientY - r.top, cx: e.clientX, cy: e.clientY };
  }

  el.addEventListener('pointerdown', (e) => {
    if (e.pointerType !== 'touch') return;
    e.preventDefault();
    if (document.activeElement && document.activeElement.id === 'sendtext') document.activeElement.blur();
    const p = local(e);
    touches.set(e.pointerId, p);
    if (touches.size === 1) {
      mode = 'pending';
      start = { x: p.cx, y: p.cy };
      last = start;
      clearTimeout(timer);
      timer = setTimeout(onLongPress, LONG_PRESS_MS);
    } else if (touches.size === 2) {
      clearTimeout(timer);
      if (mode === 'drag') at(last, 0); // end the drag cleanly
      mode = 'multi';
      beginMulti();
    }
  }, { passive: false });

  el.addEventListener('pointermove', (e) => {
    if (e.pointerType !== 'touch' || !touches.has(e.pointerId)) return;
    e.preventDefault();
    const p = local(e);
    touches.set(e.pointerId, p);
    const cur = { x: p.cx, y: p.cy };
    if (mode === 'pending' && dist(cur, start) > DRAG_SLOP_PX) {
      clearTimeout(timer);
      mode = 'drag';
      at(start, 0); at(start, 1);
    }
    if (mode === 'drag') { last = cur; at(cur, 1); }
    else if (mode === 'multi' && touches.size >= 2) {
      updateMulti(); // stage-local coordinates, like view.bx/by
    }
  }, { passive: false });

  function end(e) {
    if (e.pointerType !== 'touch' || !touches.has(e.pointerId)) return;
    e.preventDefault();
    touches.delete(e.pointerId);
    if (mode === 'pending') {
      clearTimeout(timer);
      let p = start;
      const now = performance.now();
      if (lastTap && now - lastTap.t < DOUBLE_TAP_MS && dist(p, lastTap) < DOUBLE_TAP_PX) p = lastTap; // snap for double click
      at(p, 0); at(p, 1); at(p, 0);
      lastTap = { x: p.x, y: p.y, t: now };
      mode = 'idle';
    } else if (mode === 'drag') {
      at(last, 0);
      mode = 'idle';
    } else if (mode === 'multi' && touches.size < 2) {
      mode = touches.size ? 'done' : 'idle';
      g = null;
    }
    if (touches.size === 0) mode = 'idle';
  }
  el.addEventListener('pointerup', end, { passive: false });
  el.addEventListener('pointercancel', end, { passive: false });
}
