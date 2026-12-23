// Chromium sends ctrl+wheel deltas. WebKit reports scale since gesturestart.
export function watchTrackpad(target, enabled, pinch, scroll) {
  let gesture, touching = false;
  // iOS may emit gesture events alongside the existing touchscreen gestures.
  for (const type of ["touchstart", "touchend", "touchcancel"]) {
    target.addEventListener(type, event => { touching = event.touches.length > 0; }, { passive: true });
  }
  target.addEventListener("gesturestart", event => {
    if (touching || !enabled(event)) return;
    event.preventDefault();
    gesture = 1;
  }, { passive: false });
  target.addEventListener("gesturechange", event => {
    if (!gesture) return;
    event.preventDefault();
    if (event.scale > 0 && Number.isFinite(event.scale)) {
      pinch(event.scale / gesture, event.clientX, event.clientY);
      gesture = event.scale;
    }
  }, { passive: false });
  target.addEventListener("gestureend", event => {
    if (!gesture) return;
    event.preventDefault();
    gesture = undefined;
  }, { passive: false });
  target.addEventListener("wheel", event => {
    if (event.metaKey || event.altKey || !enabled(event)) return;
    const { deltaMode, deltaX, deltaY } = event;
    const unit = deltaMode === 2 ? target.clientHeight : deltaMode === 1 ? 16 : 1;
    if (gesture || event.ctrlKey) {
      event.preventDefault();
      if (!gesture) pinch(Math.exp(-deltaY * unit / 100), event.clientX, event.clientY);
    } else {
      scroll(event, deltaX * unit, deltaY * unit);
    }
  }, { passive: false });
}

export function watchFrames(frames) {
  let size = 1;
  function resize(ratio, cx, cy) {
    const next = Math.max(0.5, Math.min(2, size * ratio));
    if (next === size) return;
    // Keep the same point on the thumbnail at the same height as columns reflow.
    const anchor = frames.ownerDocument.elementFromPoint(cx, cy)?.closest("button");
    const before = anchor?.getBoundingClientRect();
    size = next;
    frames.style.setProperty("--thumb-scale", size);
    if (before?.height && frames.contains(anchor)) {
      const after = anchor.getBoundingClientRect();
      frames.scrollTop += after.top + (cy - before.top) * after.height / before.height - cy;
    }
  }
  const film = () => frames.classList.contains("film");
  const enabled = event => !film() || (event.type === "wheel" && !event.ctrlKey);
  watchTrackpad(frames, enabled, resize, (event, dx, dy) => {
    // Let the grid and horizontal trackpad motion scroll natively.
    if (!film() || Math.abs(dy) <= Math.abs(dx)) return;
    event.preventDefault();
    frames.scrollLeft += dy;
  });
}

// Use the displayed image and one snapshot of the decoded neighbor. Cloning
// a no-store image can re-request it. Only transform and opacity change per frame.
function prepareSlide(stage, step, vertical, neighbor, offset = 0) {
  const doc = stage.ownerDocument;
  const thumbnail = stage.querySelector(":scope > .thumbnail canvas");
  const current = thumbnail || stage.querySelector(":scope > img:not([hidden])");
  if (!(current?.naturalWidth ?? current?.width) ||
      (neighbor !== null && (!neighbor?.complete || !neighbor.naturalWidth)) ||
      doc.defaultView.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
  const w = stage.clientWidth, h = stage.clientHeight;
  function span(img) {
    const width = img.naturalWidth ?? img.width, height = img.naturalHeight ?? img.height;
    const fit = Math.min(w / width, h / height);
    return fit * (vertical ? height : width);
  }
  const travel = Math.round((span(current) + span(neighbor || current)) / 2 + 30);
  const start = neighbor ? Math.min(offset, travel) : 0;
  let incoming, mask, advancing = false;
  let placeholder = thumbnail?.parentNode, fallback = thumbnail;
  if (neighbor) {
    incoming = doc.createElement("canvas");
    const fit = Math.min(w / neighbor.naturalWidth, h / neighbor.naturalHeight);
    const scale = Math.min(1, fit * doc.defaultView.devicePixelRatio);
    incoming.width = Math.max(1, Math.round(neighbor.naturalWidth * scale));
    incoming.height = Math.max(1, Math.round(neighbor.naturalHeight * scale));
    const context = incoming.getContext("2d");
    if (!context) return;
    context.drawImage(neighbor, 0, 0, incoming.width, incoming.height);
  }
  function cover() {
    if (!mask) {
      mask = doc.createElement("div");
      mask.className = "slide";
      mask.setAttribute("aria-hidden", "true");
      mask.append(current);
    }
    stage.append(mask);
  }
  // The preview may load and remove its placeholder during a drag or rebound.
  // Move the thumbnail onto an opaque layer so the preview cannot shine through.
  if (thumbnail) cover();
  if (incoming) stage.append(incoming);
  const translate = value => (vertical ? "translateY(" : "translateX(") + value + "px)";
  const animations = [];
  function place(tile, offset, opacity, duration) {
    const transform = translate(offset);
    if (duration) {
      animations.push(tile.animate({ transform: [tile.style.transform, transform] },
        { duration, easing: "cubic-bezier(.20,.68,.24,1)" }));
      animations.push(tile.animate({ opacity: [tile.style.opacity, opacity] },
        { duration, easing: "cubic-bezier(.24,.48,.27,1)" }));
    }
    tile.style.transform = transform;
    tile.style.opacity = opacity;
  }
  function remove() {
    for (const animation of animations) {
      animation.onfinish = null;
      animation.cancel();
    }
    current.style.transform = current.style.opacity = "";
    incoming?.remove();
    // An interrupted turn may still be the only source of pixels for this photo.
    if (mask?.parentNode === stage && placeholder?.parentNode === stage) {
      fallback.style.transform = fallback.style.opacity = "";
      placeholder.replaceChildren(fallback);
    }
    mask?.remove();
    mask = undefined;
  }
  return {
    step,
    remove,
    get advancing() { return advancing; },
    reverseOffset(dx, dy) {
      if (!advancing || !mask?.isConnected || (Math.abs(dy) > Math.abs(dx)) !== vertical ||
          step * (vertical ? dy : dx) >= 0) return 0;
      // Sample once before cancellation resets the incoming frame to the center.
      const axis = vertical ? "top" : "left";
      return Math.abs(incoming.getBoundingClientRect()[axis] - mask.getBoundingClientRect()[axis]);
    },
    drag(distance) {
      const amount = start + Math.min((travel - start) * 0.92, Math.abs(distance) * (incoming ? 1 : 0.18));
      const t = incoming ? amount / travel : 0;
      place(current, -step * amount, 1 - t * t);
      if (incoming) place(incoming, step * (travel - amount), t * (2 - t));
    },
    finish(advance, done) {
      // The gallery has selected and installed the next preview. Keep both
      // moving layers above it until the transition hands off to that preview.
      if (advance) {
        advancing = true;
        placeholder = stage.querySelector(":scope > .thumbnail");
        fallback = incoming;
        cover();
        mask.append(incoming);
      }
      const duration = advance ? 210 : 160;
      place(current, advance ? -step * travel : 0, advance ? 0 : 1, duration);
      if (incoming) place(incoming, advance ? 0 : step * travel, advance ? 1 : 0, duration);
      animations[0].onfinish = async () => {
        advancing = false;
        if (!mask || (!advance && placeholder?.isConnected)) return done();
        // Moving backwards often starts with a thumbnail. Don't fade it to a
        // loading indicator while the full preview is still crossing the network.
        const preview = stage.querySelector(":scope > img:not([hidden])");
        try { await preview.decode(); } catch { /* The gallery owns error and retry. */ }
        if (!mask) return; // Another input interrupted the handoff.
        if (!mask.isConnected) return done();
        const fade = mask.animate({ opacity: [1, 0] }, { duration: 85, easing: "ease-in-out" });
        animations.push(fade);
        fade.onfinish = done;
      };
    }
  };
}

// WheelEvent has no reliable finger-up phase. Keep the previous flick's
// deceleration across selection changes so new input can interrupt inertia.
function photoSwipe(stage, actions) {
  const idle = 85, axisThreshold = 6, turnDistance = 52;
  let last = -Infinity, stroke, coast, timer, slide;
  function clearSlide() {
    slide?.remove();
    slide = undefined;
  }
  function cancel() {
    clearTimeout(timer);
    stroke = undefined;
    clearSlide();
  }
  function release() {
    clearTimeout(timer);
    const { distance, speed, vertical } = stroke;
    coast = { vertical, distance, peak: stroke.peak, low: Math.abs(stroke.delta) };
    stroke = undefined;
    if (vertical === undefined) return;
    const step = Math.sign(distance);
    const commit = Math.abs(distance) >= turnDistance ||
      Math.abs(distance) >= 18 && Math.abs(speed) > 470 && speed * distance > 0;
    const neighbor = commit && actions.neighbor(step);
    if (!commit || neighbor === null) return slide?.finish(false, cancel);
    // Either frame may have finished loading since the last wheel event.
    if (!slide && neighbor) {
      slide = prepareSlide(stage, step, vertical, neighbor);
      slide?.drag(distance);
    }
    if (!slide || !neighbor) return actions.move(step);
    // A page turn may wait for the listing. Keep the drag cancellable until
    // selection actually resets gestures and installs the new preview.
    let waiting = slide;
    const prefetched = neighbor.hidden;
    const transition = select => {
      if (slide !== waiting) return select();
      slide = undefined;
      select();
      slide = waiting;
      waiting = undefined;
      if (prefetched && (neighbor.hidden || !stage.contains(neighbor))) return cancel();
      slide.drag(distance);
      slide.finish(true, clearSlide);
    };
    actions.move(step, transition)?.finally(() => {
      if (waiting && slide === waiting) cancel();
    });
  }
  function startsAgain(gap, dx, dy) {
    if (!coast) return gap > 160; // Preserve the guard after a pan or cancellation.
    if (gap >= idle) return true;
    const vertical = Math.abs(dy) > Math.abs(dx);
    const delta = vertical ? dy : dx;
    const magnitude = Math.abs(delta);
    const rising = coast.rising;
    coast.rising = magnitude > coast.low;
    coast.low = Math.min(coast.low, magnitude);
    if (magnitude < axisThreshold) return false;
    if (vertical !== coast.vertical || delta * coast.distance < 0) return true;
    // A new push can build gradually from the trough. Below the distance
    // threshold require a second sample to rule out one coalesced event.
    return coast.low < coast.peak && magnitude >= coast.low + 5 && magnitude >= coast.low * 2 &&
      (rising || magnitude >= turnDistance);
  }
  function scroll(event, dx, dy) {
    if (!dx && !dy) return;
    event.preventDefault();
    const gap = event.timeStamp - last;
    if (event.isMomentum) {
      if (stroke) release();
      last = -Infinity; // The next unmarked event starts a new stroke.
      return;
    }
    last = event.timeStamp;
    // Queued wheel events can arrive before an overdue idle timer.
    if (stroke && gap >= idle) release();
    if (event.deltaMode === 1) {
      dx = event.deltaX * 24;
      dy = event.deltaY * 24;
    }
    if (!stroke) {
      if (!startsAgain(gap, dx, dy)) return;
      // Tiny opening deltas have no axis yet. Let the preceding turn keep moving.
      if (!slide?.advancing) cancel();
      coast = undefined;
      stroke = { x: 0, y: 0, speed: 0, delta: 0, decay: 0, peak: 0 };
    }
    stroke.x += dx;
    stroke.y += dy;
    const x = Math.abs(stroke.x), y = Math.abs(stroke.y);
    let offset;
    if (stroke.vertical === undefined && Math.max(x, y) >= axisThreshold) {
      stroke.vertical = y > x;
      offset = slide?.reverseOffset(stroke.x, stroke.y);
      clearSlide();
    }
    stroke.distance = stroke.vertical ? stroke.y : stroke.x;
    const delta = stroke.vertical ? dy : dx;
    if (gap > 0 && gap <= 160) {
      const velocity = delta * 1000 / Math.max(4, gap);
      stroke.speed = 0.65 * velocity + 0.35 * stroke.speed;
    }
    if (stroke.vertical !== undefined) {
      const step = Math.sign(stroke.distance);
      if (slide?.step !== step) {
        slide?.remove();
        slide = step ? prepareSlide(stage, step, stroke.vertical, actions.neighbor(step), offset) : undefined;
      }
      slide?.drag(stroke.distance);
    }
    // Most browsers don't mark momentum. Until the idle timer fires, count
    // decreases across repeated pixel deltas without treating steady drags as decay.
    if (delta * stroke.delta <= 0 || Math.abs(delta) > Math.abs(stroke.delta)) stroke.decay = 0;
    else if (delta !== stroke.delta) stroke.decay++;
    stroke.delta = delta;
    stroke.peak = Math.max(stroke.peak, Math.abs(delta));
    if (Math.abs(stroke.distance) >= turnDistance) {
      if (stroke.decay >= 4) return release();
      // Tiny residual deltas can continue for seconds. Leave the idle timer
      // running for those, but keep slow, steady drags under finger control.
      if (stroke.peak >= axisThreshold && Math.abs(delta) <= 3) return;
    }
    clearTimeout(timer);
    timer = setTimeout(release, idle);
  }
  // A pan can still be coasting when zoom returns to fit.
  return { cancel, scroll, pan(event) { last = event.timeStamp; coast = undefined; } };
}

// Pointer coordinates stay in CSS pixels, even on a Retina display.
export function watchStage(stage, actions) {
  let scale = 1, x = 0, y = 0;

  function draw() {
    const image = stage.querySelector("img:not([hidden])");
    if (!image || actions.full()) return;
    // The object-fit letterbox is outside the pannable photograph.
    const w = stage.clientWidth, h = stage.clientHeight;
    const ratio = image.naturalWidth / image.naturalHeight || w / h || 1;
    const clamp = (value, room) => Math.sign(value) * Math.min(Math.abs(value), Math.max(0, room / 2));
    x = clamp(x, scale * Math.min(w, h * ratio) - w);
    y = clamp(y, scale * Math.min(h, w / ratio) - h);
    image.style.transform = scale === 1 ? "" : `translate(${x}px, ${y}px) scale(${scale})`;
  }

  function magnify(next, cx, cy, dx = 0, dy = 0) {
    const rect = stage.getBoundingClientRect();
    const factor = next / scale;
    x += dx + (cx - rect.left - rect.width / 2 - x) * (1 - factor);
    y += dy + (cy - rect.top - rect.height / 2 - y) * (1 - factor);
    scale = next;
    draw();
    actions.zoom(scale > 1);
  }

  function transform(ratio, cx, cy, dx, dy) {
    if (!actions.full()) magnify(Math.max(1, Math.min(8, scale * ratio)), cx, cy, dx, dy);
  }

  function pinch(ratio, cx, cy) {
    swipe.cancel();
    if (!actions.full()) return transform(ratio, cx, cy);
    // Originals use native two-axis scrolling. Resize their scrollable bounds
    // and restore the pixel under the pointer, including any centered margin.
    const image = stage.querySelector("img:not([hidden])");
    if (!image?.naturalWidth) return;
    const before = image.getBoundingClientRect();
    const fit = Math.min(stage.clientWidth, stage.clientHeight * image.naturalWidth / image.naturalHeight);
    if (ratio < 1 && before.width * ratio <= fit) return actions.toggleResolution();
    image.style.width = Math.min(8 * image.naturalWidth, before.width * ratio) + "px";
    const after = image.getBoundingClientRect();
    stage.scrollLeft += after.left + (cx - before.left) * after.width / before.width - cx;
    stage.scrollTop += after.top + (cy - before.top) * after.height / before.height - cy;
  }

  const swipe = photoSwipe(stage, actions);
  const win = stage.ownerDocument.defaultView;
  new win.ResizeObserver(() => {
    if (scale > 1) draw();
    if (!stage.clientWidth) swipe.cancel();
  }).observe(stage);
  win.addEventListener("blur", swipe.cancel);
  stage.addEventListener("gesturestart", swipe.cancel, { passive: true });
  stage.addEventListener("pointerdown", swipe.cancel);
  const enabled = event => !event.target.closest("button");
  watchTrackpad(stage, enabled, pinch, (event, dx, dy) => {
    if (actions.full()) return swipe.pan(event);
    if (scale > 1) {
      event.preventDefault();
      swipe.pan(event);
      transform(1, event.clientX, event.clientY, -dx, -dy);
      return;
    }
    swipe.scroll(event, dx, dy);
  });
  const cancel = watchGestures(stage, {
    ...actions,
    zoomed: () => scale > 1 || actions.full(),
    doubleTap(e) {
      if (actions.full()) actions.toggleResolution();
      else magnify(scale > 1 ? 1 : 2, e.clientX, e.clientY);
    },
    transform
  });
  return {
    cancelSwipe: swipe.cancel,
    reset() {
      cancel();
      swipe.cancel();
      scale = 1;
      x = y = 0;
      draw();
    }
  };
}

// Recognize the same gestures in the single viewer and individual comparison panes.
export function watchGestures(stage, actions) {
  const fingers = new Map();
  let start, tap, timer, dragged;
  const cancelHold = watchHold(stage, event => {
    if (event !== start || !actions.organize || actions.zoomed()) return false;
    start = null;
    cancelTap();
    actions.organize();
    return true;
  });
  function cancelTap() {
    clearTimeout(timer);
    tap = null;
  }

  function tapped(e) {
    if (actions.place?.(e)) return cancelTap();
    const twice = tap && distance(tap, e) < 36;
    cancelTap();
    if (twice) {
      actions.doubleTap(e);
    } else {
      tap = e;
      timer = setTimeout(() => {
        tap = null;
        actions.hide();
      }, 280);
    }
  }

  stage.onpointerdown = e => {
    if (e.button !== 0 || e.target.closest("button")) return;
    if (e.isTrusted) stage.setPointerCapture(e.pointerId);
    fingers.set(e.pointerId, e);
    if (fingers.size > 1) cancelTap();
    start = fingers.size === 1 ? e : null;
    dragged = false;
  };
  stage.onpointercancel = e => {
    fingers.delete(e.pointerId);
    start = null;
    cancelTap();
  };
  stage.onpointermove = e => {
    const last = fingers.get(e.pointerId);
    if (!last) return;
    fingers.set(e.pointerId, e);
    if (fingers.size === 2) {
      const other = [...fingers.values()].find(point => point !== e);
      const ratio = distance(e, other) / Math.max(1, distance(last, other));
      actions.transform(ratio,
        (last.clientX + other.clientX) / 2, (last.clientY + other.clientY) / 2,
        (e.clientX - last.clientX) / 2, (e.clientY - last.clientY) / 2);
      return;
    }
    if (start && distance(start, e) > 10) {
      dragged = true;
      cancelTap();
    }
    if (fingers.size === 1 && actions.zoomed()) {
      actions.transform(1, last.clientX, last.clientY, e.clientX - last.clientX, e.clientY - last.clientY);
    }
  };
  stage.onpointerup = e => {
    if (!fingers.delete(e.pointerId) || !start) return;
    if (!dragged && distance(start, e) < 10) return tapped(e);
    if (actions.zoomed()) return;
    const dx = e.clientX - start.clientX, dy = e.clientY - start.clientY;
    if (Math.abs(dx) > Math.max(48, Math.abs(dy) * 1.4)) actions.move(dx < 0 ? 1 : -1);
    if (Math.abs(dy) > Math.max(48, Math.abs(dx) * 1.4)) {
      if (dy > 0) actions.grid();
      else actions.info();
    }
  };
  return () => {
    cancelTap();
    cancelHold();
    fingers.clear();
  };
}

function distance(a, b) {
  return Math.hypot(b.clientX - a.clientX, b.clientY - a.clientY);
}

// Let grid scrolling stay native. Discard the compatibility click following a hold.
export function watchHold(target, activate) {
  let timer, start, held;
  const cancel = () => clearTimeout(timer);
  target.addEventListener("pointerdown", e => {
    cancel();
    held = false;
    if (e.button !== 0) return;
    start = e;
    timer = setTimeout(() => { held = activate(start); }, 500);
  });
  target.addEventListener("pointermove", e => {
    if (start && distance(start, e) > 10) cancel();
  });
  for (const type of ["pointercancel", "pointerup", "pointerleave"]) target.addEventListener(type, cancel);
  target.addEventListener("contextmenu", e => e.preventDefault());
  target.addEventListener("click", e => {
    if (held) {
      held = false;
      e.stopImmediatePropagation();
    }
  }, true);
  return cancel;
}
