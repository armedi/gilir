///|
/// Thin JS boundary: browser storage, origin, delegated clicks, focus, and
/// Markdown. Everything else is MoonBit.
extern "js" fn js_origin() -> String =
  #|() => (typeof window === "undefined" ? "" : window.location.origin)

///|
/// The current pathname. The History API router reads the URL from here rather
/// than from Rabbita's `@url` helpers, which split the authority on `":"` and so
/// cannot parse the IPv6 literal hosts Gilir also serves on.
extern "js" fn js_location_path() -> String =
  #|() => (typeof window === "undefined" ? "/" : (window.location.pathname || "/"))

///|
/// Push or replace one history entry without a page load.
extern "js" fn js_history_go(path : String, replace : Bool) -> Unit =
  #|(path, replace) => {
  #|  try {
  #|    if (replace) window.history.replaceState(null, "", path)
  #|    else window.history.pushState(null, "", path)
  #|  } catch (_) {}
  #|}

///|
/// Listen for Back/Forward (`popstate`). Returns an unsubscribe function.
extern "js" fn js_bind_popstate(on_change : () -> Unit) -> () -> Unit =
  #|(onChange) => {
  #|  const handler = () => onChange()
  #|  window.addEventListener('popstate', handler)
  #|  return () => window.removeEventListener('popstate', handler)
  #|}

///|
/// The JS half of one RPC round trip. Reports `("response", status, text)`,
/// `("timeout", 0, "")` or `("network", 0, "")`. A request superseded by a newer
/// one on the same `slot` is aborted and reports nothing: its successor owns the
/// slot, so a stale reply can never reach the app.
extern "js" fn js_rpc(
  url : String,
  body : String,
  timeout_ms : Int32,
  slot : String,
  done : (String, Int32, String) -> Unit,
) -> Unit =
  #|(url, body, timeoutMs, slot, done) => {
  #|  const inflight = (globalThis.__gilirRequests ||= new Map())
  #|  if (slot) { const previous = inflight.get(slot); if (previous) previous.abort() }
  #|  const controller = new AbortController()
  #|  if (slot) inflight.set(slot, controller)
  #|  let timedOut = false
  #|  const timer = setTimeout(() => { timedOut = true; controller.abort() }, timeoutMs)
  #|  const settle = (kind, status, text) => {
  #|    clearTimeout(timer)
  #|    if (slot && inflight.get(slot) === controller) inflight.delete(slot)
  #|    if (controller.signal.aborted && !timedOut) return
  #|    done(kind, status, text)
  #|  }
  #|  try {
  #|    fetch(url, {
  #|      method: 'POST',
  #|      body,
  #|      signal: controller.signal,
  #|      headers: { Accept: 'application/json', 'Content-Type': 'application/json' },
  #|    }).then(
  #|      (response) => response.text().then(
  #|        (text) => settle('response', response.status, text),
  #|        () => settle(timedOut ? 'timeout' : 'response', response.status, '')),
  #|      () => settle(timedOut ? 'timeout' : 'network', 0, ''))
  #|  } catch (_) { settle('network', 0, '') }
  #|}

///|
extern "js" fn js_storage_set(key : String, value : String) -> Unit =
  #|(key, value) => {
  #|  try { window.localStorage.setItem(key, value) } catch (_) {}
  #|}

///|
/// A missing key is distinct from an empty draft: a stored empty body must still
/// count as a draft, otherwise clearing a body would silently look untouched.
extern "js" fn js_storage_get_opt(key : String) -> String? =
  #|(key) => {
  #|  try { const value = window.localStorage.getItem(key); return value === null ? undefined : value }
  #|  catch (_) { return undefined }
  #|}

///|
extern "js" fn js_storage_remove(key : String) -> Unit =
  #|(key) => {
  #|  try { window.localStorage.removeItem(key) } catch (_) {}
  #|}

///|
/// Subscribe to clicks on rendered Markdown. A task checkbox in the editable body
/// becomes a `task_toggle` message and the browser's native toggle is cancelled;
/// the Copy button is handled entirely here because it only touches the
/// clipboard. Copy works in every `.markdown` region (task bodies, comments and
/// previews), while toggling only applies to the editable body. Returns an
/// unsubscribe function.
extern "js" fn js_bind_body_clicks(on_toggle : (Int32) -> Unit) -> () -> Unit =
  #|(onToggle) => {
  #|  const handler = (event) => {
  #|    const target = event.target
  #|    if (!target || !target.closest) return
  #|    const copy = target.closest('button.md-code-copy')
  #|    if (copy) {
  #|      if (window.__gilirCopyCode) window.__gilirCopyCode(copy)
  #|      return
  #|    }
  #|    const box = target.closest('input.task-checkbox[data-task-index]')
  #|    if (!box) return
  #|    const host = box.closest('[data-body-host]')
  #|    if (!host) return
  #|    // The source Markdown owns the checked state; the browser's native toggle
  #|    // is discarded and a re-render supplies the new markup.
  #|    event.preventDefault()
  #|    if (box.disabled) return
  #|    const index = Number(box.getAttribute('data-task-index'))
  #|    if (Number.isInteger(index) && index >= 0) onToggle(index)
  #|  }
  #|  document.addEventListener('click', handler)
  #|  return () => document.removeEventListener('click', handler)
  #|}

///|
/// Copy the raw text of the code block that owns `button`, announce the outcome
/// through the region's `role="status"` node, and reset the label. The async
/// clipboard needs a secure context and can still reject, so a selection copy
/// backs it up; a late result is ignored once the button was re-rendered.
extern "js" fn js_copy_code_hook() -> Unit =
  #|() => {
  #|  if (window.__gilirCopyCode) return
  #|  const legacy = (value) => {
  #|    const scratch = document.createElement('textarea')
  #|    scratch.value = value
  #|    scratch.setAttribute('readonly', '')
  #|    scratch.className = 'sr-only'
  #|    document.body.append(scratch)
  #|    try {
  #|      scratch.select()
  #|      if (!document.execCommand('copy')) throw new Error('copy_failed')
  #|    } finally {
  #|      scratch.remove()
  #|    }
  #|  }
  #|  // Mirror main's copyCodeText: the selection copy runs synchronously inside
  #|  // the click (which keeps user activation for execCommand), and only its
  #|  // own failure rejects.
  #|  const copyText = (value) => {
  #|    if (navigator.clipboard && navigator.clipboard.writeText) {
  #|      return navigator.clipboard.writeText(value).catch(() => { legacy(value) })
  #|    }
  #|    try {
  #|      legacy(value)
  #|      return Promise.resolve()
  #|    } catch (error) {
  #|      return Promise.reject(error)
  #|    }
  #|  }
  #|  window.__gilirCopyCode = (button) => {
  #|    const block = button.closest('.md-code-block')
  #|    const pre = block && block.querySelector('pre')
  #|    if (!pre) return
  #|    const text = (pre.textContent || '').replace(/\n$/, '')
  #|    const region = button.closest('.markdown')
  #|    const status = region && region.nextElementSibling
  #|    const announce = (message) => {
  #|      if (status && status.getAttribute('role') === 'status') status.textContent = message
  #|    }
  #|    const reset = () => {
  #|      if (button.isConnected) button.textContent = 'Copy'
  #|    }
  #|    const settle = (label, message) => {
  #|      if (!button.isConnected) return
  #|      button.textContent = label
  #|      announce(message)
  #|      window.setTimeout(reset, 1600)
  #|    }
  #|    try {
  #|      Promise.resolve(copyText(text)).then(
  #|        () => settle('Copied', 'Code copied to clipboard.'),
  #|        () => settle('Copy failed', 'Could not copy the code.'),
  #|      )
  #|    } catch (_) {
  #|      settle('Copy failed', 'Could not copy the code.')
  #|    }
  #|  }
  #|}

///|
/// Focus the first element matching `selector` once Rabbita has rendered, e.g.
/// the new-task title or the body textarea.
extern "js" fn js_focus_selector(selector : String) -> Unit =
  #|(selector) => {
  #|  if (typeof document === 'undefined' || typeof requestAnimationFrame === 'undefined') return
  #|  requestAnimationFrame(() => {
  #|    const element = document.querySelector(selector)
  #|    if (!element) return
  #|    element.focus()
  #|    if (typeof element.value === 'string') {
  #|      const end = element.value.length
  #|      try { element.setSelectionRange(end, end) } catch (_) {}
  #|    }
  #|  })
  #|}

///|
/// Hand keyboard focus between the graph and the drawer once Rabbita has
/// rendered. `only_if_lost` leaves focus alone when some element still has it.
extern "js" fn js_hand_focus(selector : String, only_if_lost : Bool) -> Unit =
  #|(selector, onlyIfLost) => {
  #|  if (typeof document === 'undefined' || typeof requestAnimationFrame === 'undefined') return
  #|  requestAnimationFrame(() => {
  #|    const active = document.activeElement
  #|    if (onlyIfLost && active && active !== document.body) return
  #|    const element = document.querySelector(selector)
  #|    if (element) element.focus({ preventScroll: true })
  #|  })
  #|}

///|
pub fn hand_focus(selector : String, only_if_lost~ : Bool) -> Unit {
  js_hand_focus(selector, only_if_lost)
}

///|
/// Restore keyboard focus to the same task checkbox after a re-render, so Space
/// keeps working on repeated presses. Runs synchronously so it can sit in
/// Rabbita's own post-render effect, which is already scheduled.
extern "js" fn js_focus_task_checkbox(index : Int32) -> Unit =
  #|(index) => {
  #|  if (typeof document === 'undefined') return
  #|  const box = document.querySelector(
  #|    '[data-body-host] input.task-checkbox[data-task-index="' + index + '"]',
  #|  )
  #|  if (box) box.focus()
  #|}

///|
extern "js" fn js_now_ms() -> Int64 =
  #|() => BigInt(Date.now())

///|
/// Watch one drag of the drawer's left edge. JS clamps the width as the pointer
/// moves and writes it straight to the drawer, so the dashboard does not
/// re-render on every pointer event. On release it reports the final width,
/// which the model clamps, persists and re-renders once.
///
/// A cancelled gesture or a window that loses focus ends the drag too, so it
/// never leaves live listeners behind.
extern "js" fn js_start_drawer_drag(
  start_x : Double,
  min : Double,
  max : Double,
  clearance : Double,
  done : (Int32) -> Unit,
) -> Unit =
  #|(startX, min, max, clearance, done) => {
  #|  const drawer = document.querySelector('.drawer')
  #|  if (!drawer) return
  #|  const start = drawer.getBoundingClientRect().width
  #|  const widest = Math.max(min, Math.min(max, drawer.parentElement.clientWidth - clearance))
  #|  let width = start
  #|  const ends = ['pointerup', 'pointercancel', 'blur']
  #|  const onMove = (event) => {
  #|    width = Math.max(min, Math.min(widest, start + startX - event.clientX))
  #|    drawer.style.width = width + 'px'
  #|  }
  #|  const onEnd = () => {
  #|    window.removeEventListener('pointermove', onMove)
  #|    for (const name of ends) window.removeEventListener(name, onEnd)
  #|    done(Math.round(width))
  #|  }
  #|  window.addEventListener('pointermove', onMove)
  #|  for (const name of ends) window.addEventListener(name, onEnd)
  #|}

///|
pub fn start_drawer_drag(
  start_x : Double,
  min : Double,
  max : Double,
  clearance : Double,
  done : (Int32) -> Unit,
) -> Unit {
  js_start_drawer_drag(start_x, min, max, clearance, done)
}

///|
/// The canvas size in CSS pixels. Reports nothing when no canvas is mounted.
extern "js" fn js_measure_graph(done : (Double, Double) -> Unit) -> Unit =
  #|(done) => {
  #|  const canvas = document.querySelector('.graph-canvas')
  #|  if (canvas) done(canvas.clientWidth, canvas.clientHeight)
  #|}

///|
pub fn measure_graph(done : (Double, Double) -> Unit) -> Unit {
  js_measure_graph(done)
}

///|
/// Pan, zoom, background clicks, hand mode, Escape and camera shortcuts. A
/// gesture starts from the camera on screen, paints every step directly and
/// reports only where it ended, so the dashboard renders once per gesture.
/// Plain wheel / two-finger trackpad scroll pans in 2D; pinch and Ctrl/Cmd+wheel
/// zoom about the pointer. Dragging from a card pans once past the drag
/// threshold and suppresses the trailing click.
extern "js" fn js_bind_graph_gestures(
  zoom : (
    Double,
    Double,
    Double,
    Double,
    Double,
    Double,
    (Double, Double, Double) -> Unit,
  ) -> Unit,
  grid : (Double) -> Double,
  on_camera : (Double, Double, Double) -> Unit,
  on_background : () -> Unit,
  on_escape : () -> Unit,
  on_card_focus : (String) -> Unit,
  on_shortcut : (String) -> Unit,
) -> Unit =
  #|(zoom, grid, onCamera, onBackground, onEscape, onCardFocus, onShortcut) => {
  #|  const DRAG_THRESHOLD = 4
  #|  const CARD_DRAG_THRESHOLD = 6
  #|  // A finger wobbles further than a mouse during a tap.
  #|  const TOUCH_CARD_DRAG_THRESHOLD = 12
  #|  let canvas = null
  #|  let camera = null
  #|  let wheelTimer = 0
  #|  let suppressTimer = 0
  #|  let suppressClick = false
  #|  let handMode = false
  #|  let moved = false
  #|  let origin = null
  #|  let onControl = false
  #|  let startedOnCard = false
  #|  let startedInHand = false
  #|  const pointers = new Map()
  #|  const setHand = (active) => {
  #|    if (handMode === active) return
  #|    handMode = active
  #|    const el = document.querySelector('.graph-canvas')
  #|    if (!el) return
  #|    if (active) el.setAttribute('data-hand', '')
  #|    else el.removeAttribute('data-hand')
  #|  }
  #|  const begin = (element) => {
  #|    canvas = element
  #|    // The computed transform is where a running glide is now, not its end.
  #|    const now = new DOMMatrix(getComputedStyle(canvas.querySelector('.graph-world')).transform)
  #|    canvas.classList.remove('is-gliding')
  #|    camera = { x: now.e, y: now.f, scale: now.a }
  #|  }
  #|  const paint = (x, y, scale) => {
  #|    camera = { x, y, scale }
  #|    const world = canvas.querySelector('.graph-world')
  #|    if (!world) return
  #|    const step = grid(scale) + 'px'
  #|    world.style.transform = `translate(${x}px, ${y}px) scale(${scale})`
  #|    canvas.style.backgroundSize = `${step} ${step}`
  #|    canvas.style.backgroundPosition = `${x}px ${y}px`
  #|    const level = document.querySelector('.zoom-level')
  #|    if (level && level.firstChild) level.firstChild.nodeValue = Math.round(scale * 100) + '%'
  #|  }
  #|  const zoomAt = (clientX, clientY, factor) => {
  #|    const box = canvas.getBoundingClientRect()
  #|    zoom(camera.x, camera.y, camera.scale, clientX - box.left, clientY - box.top, factor, paint)
  #|  }
  #|  const finish = () => {
  #|    const { x, y, scale } = camera
  #|    camera = null
  #|    onCamera(x, y, scale)
  #|  }
  #|  const endWheel = () => {
  #|    clearTimeout(wheelTimer)
  #|    const on = document.querySelector('.graph-canvas[data-wheeling]')
  #|    if (on) on.removeAttribute('data-wheeling')
  #|    if (!camera || pointers.size > 0) return
  #|    finish()
  #|    // Hover was held back while wheeling: report the card now under the pointer.
  #|    const card = on && on.querySelector('[data-task-card]:hover')
  #|    if (card) card.dispatchEvent(new MouseEvent('mouseenter'))
  #|  }
  #|  // Cards passing under a still pointer must not re-render the graph on every
  #|  // step. They stay hit-testable, so a click right after a scroll still lands.
  #|  const holdHover = (event) => {
  #|    if (event.target.closest && event.target.closest('.graph-canvas[data-wheeling]')) event.stopPropagation()
  #|  }
  #|  document.addEventListener('mouseenter', holdHover, true)
  #|  document.addEventListener('mouseleave', holdHover, true)
  #|  // The middle of the pressed pointers and how far apart they are.
  #|  const grip = () => {
  #|    const [a, b = a] = [...pointers.values()]
  #|    return { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2, spread: Math.hypot(a.x - b.x, a.y - b.y) }
  #|  }
  #|  document.addEventListener('pointerdown', (event) => {
  #|    // A new press never inherits the previous gesture's click suppression.
  #|    suppressClick = false
  #|    const on = event.target.closest && event.target.closest('.graph-canvas')
  #|    if (!on || (event.button !== 0 && event.button !== 1) || pointers.size > 1) return
  #|    if (pointers.size === 0) {
  #|      const card = event.target.closest('[data-task-card]')
  #|      // Non-card links and buttons (e.g. empty-state CTAs) keep their presses.
  #|      // A finger on one is still tracked so a second finger can pinch.
  #|      const onNonCardControl = !card && event.target.closest('a, button') !== null
  #|      if (event.button === 1 && (card || onNonCardControl)) return
  #|      if (onNonCardControl && !handMode && event.pointerType !== 'touch') return
  #|      if (event.button === 1 || handMode) event.preventDefault()
  #|      onControl = onNonCardControl
  #|      startedOnCard = card !== null
  #|      startedInHand = handMode
  #|      moved = false
  #|      origin = { x: event.clientX, y: event.clientY }
  #|      canvas = on
  #|    }
  #|    pointers.set(event.pointerId, { x: event.clientX, y: event.clientY })
  #|  })
  #|  document.addEventListener('pointermove', (event) => {
  #|    if (!pointers.has(event.pointerId)) return
  #|    // A native context menu can swallow the release.
  #|    if (event.buttons === 0) {
  #|      release(event)
  #|      return
  #|    }
  #|    if (!moved) {
  #|      const distance = Math.hypot(event.clientX - origin.x, event.clientY - origin.y)
  #|      const cardThreshold = event.pointerType === 'touch' ? TOUCH_CARD_DRAG_THRESHOLD : CARD_DRAG_THRESHOLD
  #|      const threshold = startedInHand ? 0 : startedOnCard ? cardThreshold : DRAG_THRESHOLD
  #|      if (pointers.size === 1 && (onControl || distance < threshold)) return
  #|      moved = true
  #|      // An empty canvas has nothing to pan.
  #|      if (canvas.querySelector('[data-task-card]')) {
  #|        clearTimeout(wheelTimer)
  #|        canvas.removeAttribute('data-wheeling')
  #|        if (!camera) begin(canvas)
  #|        canvas.setAttribute('data-panning', '')
  #|        try { canvas.setPointerCapture(event.pointerId) } catch (_) {}
  #|      }
  #|    }
  #|    if (!camera) return
  #|    const before = grip()
  #|    pointers.set(event.pointerId, { x: event.clientX, y: event.clientY })
  #|    const after = grip()
  #|    paint(camera.x + after.x - before.x, camera.y + after.y - before.y, camera.scale)
  #|    if (before.spread > 0 && after.spread > 0) zoomAt(after.x, after.y, after.spread / before.spread)
  #|  })
  #|  const release = (event) => {
  #|    if (!pointers.delete(event.pointerId) || pointers.size > 0) return
  #|    const wasMoved = moved
  #|    const wasCard = startedOnCard
  #|    const wasHand = startedInHand
  #|    if (canvas) canvas.removeAttribute('data-panning')
  #|    // A pan that began on a card leaves the pointer over the same <a>; swallow
  #|    // the trailing click so releasing never opens the drawer. Touch browsers can
  #|    // send it some time after the release.
  #|    if ((wasMoved || wasHand) && (wasCard || wasHand)) {
  #|      suppressClick = true
  #|      clearTimeout(suppressTimer)
  #|      suppressTimer = setTimeout(() => { suppressClick = false }, 400)
  #|    }
  #|    // A press without movement can still outlast the wheel timer, which then
  #|    // leaves its zoom/pan for this release to report.
  #|    if (camera) finish()
  #|    if (!wasMoved && !wasCard && !onControl && !wasHand && event.type === 'pointerup' && event.button === 0) {
  #|      onBackground()
  #|    }
  #|  }
  #|  document.addEventListener('pointerup', release)
  #|  document.addEventListener('pointercancel', release)
  #|  document.addEventListener('click', (event) => {
  #|    // A keyboard click has no pointer behind it, so its detail is 0.
  #|    if (!suppressClick || event.detail === 0) return
  #|    suppressClick = false
  #|    clearTimeout(suppressTimer)
  #|    event.preventDefault()
  #|    event.stopPropagation()
  #|  }, true)
  #|  document.addEventListener('wheel', (event) => {
  #|    const on = event.target.closest && event.target.closest('.graph-canvas')
  #|    if (!on) return
  #|    event.preventDefault()
  #|    if (!on.querySelector('[data-task-card]')) return
  #|    if (!camera) begin(on)
  #|    on.setAttribute('data-wheeling', '')
  #|    const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? 400 : 1
  #|    if (event.ctrlKey || event.metaKey) {
  #|      // Trackpad pinch arrives as small Ctrl-wheel steps; coarse mouse wheels use a gentler rate.
  #|      const pinch = event.ctrlKey && event.deltaMode === 0 && Math.abs(event.deltaY) < 40
  #|      const rate = pinch ? 0.01 : 0.0025
  #|      const delta = Math.max(-240, Math.min(240, event.deltaY * unit))
  #|      zoomAt(event.clientX, event.clientY, Math.exp(-delta * rate))
  #|    } else {
  #|      let dx = event.deltaX * unit
  #|      let dy = event.deltaY * unit
  #|      if (event.shiftKey) {
  #|        if (dx === 0) dx = dy
  #|        dy = 0
  #|      }
  #|      paint(camera.x - dx, camera.y - dy, camera.scale)
  #|    }
  #|    clearTimeout(wheelTimer)
  #|    wheelTimer = setTimeout(endWheel, 140)
  #|  }, { passive: false })
  #|  // A shortcut moves the model's camera, so a scroll still settling is reported
  #|  // first. During a drag the pointer owns the camera and shortcuts wait.
  #|  const shortcut = (name) => {
  #|    if (camera && moved && pointers.size > 0) return
  #|    if (camera) {
  #|      clearTimeout(wheelTimer)
  #|      const on = document.querySelector('.graph-canvas[data-wheeling]')
  #|      if (on) on.removeAttribute('data-wheeling')
  #|      finish()
  #|    }
  #|    onShortcut(name)
  #|  }
  #|  document.addEventListener('keydown', (event) => {
  #|    if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return
  #|    const editable = event.target.closest && event.target.closest('input, textarea, select, [contenteditable]')
  #|    if (event.key === 'Escape') {
  #|      // Escape first leaves a text field or select; the next one is ours.
  #|      if (editable) {
  #|        event.target.blur()
  #|        return
  #|      }
  #|      onEscape()
  #|      return
  #|    }
  #|    if (editable) return
  #|    const graph = document.querySelector('.graph-canvas')
  #|    // A maximized drawer, or any drawer in a narrow window, hides the canvas.
  #|    if (!graph || !graph.querySelector('[data-task-card]') || getComputedStyle(graph).visibility === 'hidden') return
  #|    if (event.code === 'Space' && !event.ctrlKey && !event.metaKey && !event.altKey) {
  #|      if (event.target.closest && event.target.closest('.drawer')) return
  #|      // Space presses a focused control, but does nothing on a card's link.
  #|      if (event.target.matches && event.target.matches(':focus-visible') && event.target.closest('a:not([data-task-card]), button')) return
  #|      event.preventDefault()
  #|      setHand(true)
  #|      return
  #|    }
  #|    if (event.ctrlKey || event.metaKey || event.altKey) return
  #|    if (event.key === '+' || event.key === '=') {
  #|      event.preventDefault()
  #|      shortcut('zoom-in')
  #|    } else if (event.key === '-' || event.key === '_') {
  #|      event.preventDefault()
  #|      shortcut('zoom-out')
  #|    } else if (event.key === '0') {
  #|      event.preventDefault()
  #|      shortcut('zoom-reset')
  #|    } else if (event.shiftKey && (event.code === 'Digit1' || event.key === '!')) {
  #|      event.preventDefault()
  #|      shortcut('fit')
  #|    }
  #|  })
  #|  document.addEventListener('keyup', (event) => {
  #|    if (event.code === 'Space') setHand(false)
  #|  })
  #|  window.addEventListener('blur', () => setHand(false))
  #|  document.addEventListener('focusin', (event) => {
  #|    const card = event.target.closest && event.target.closest('[data-task-card]')
  #|    if (card && card.matches(':focus-visible')) onCardFocus(card.getAttribute('data-task-card'))
  #|  })
  #|}

///|
pub fn bind_graph_gestures(
  on_camera : (Camera) -> Unit,
  on_background : () -> Unit,
  on_escape : () -> Unit,
  on_card_focus : (String) -> Unit,
  on_shortcut : (CameraMove) -> Unit,
) -> Unit {
  js_bind_graph_gestures(
    fn(x, y, scale, px, py, factor, paint) {
      let next = Camera::{ x, y, scale }.zoom_about(px, py, factor)
      paint(next.x, next.y, next.scale)
    },
    grid_step,
    fn(x, y, scale) { on_camera({ x, y, scale }) },
    on_background,
    on_escape,
    on_card_focus,
    fn(name) {
      match name {
        "zoom-in" => on_shortcut(ZoomBy(ZOOM_STEP))
        "zoom-out" => on_shortcut(ZoomBy(1.0 / ZOOM_STEP))
        "zoom-reset" => on_shortcut(ZoomTo(1.0))
        "fit" => on_shortcut(FitAll)
        _ => ()
      }
    },
  )
}

///|
/// A relative label ("just now", "3 hours ago") computed in JS, where the
/// timestamp arithmetic is plain numbers. MoonBit's Int64 is a BigInt on this
/// target, and mixing it with number literals throws.
extern "js" fn js_relative_time(ms : Int64) -> String =
  #|(ms) => {
  #|  const delta = Date.now() - Number(ms)
  #|  if (!Number.isFinite(delta) || delta < 45000) return 'just now'
  #|  const units = [['year', 31536000000], ['month', 2592000000], ['week', 604800000], ['day', 86400000], ['hour', 3600000], ['minute', 60000]]
  #|  for (const [unit, size] of units) {
  #|    if (delta >= size) {
  #|      const amount = Math.floor(delta / size)
  #|      return `${amount} ${unit}${amount === 1 ? '' : 's'} ago`
  #|    }
  #|  }
  #|  return 'just now'
  #|}

///|
pub fn now_ms() -> Int64 {
  js_now_ms()
}

///|
pub fn relative_time(ms : Int64) -> String {
  js_relative_time(ms)
}

///|
/// "Dec 5, 10:15 AM"-style date, matching the original `formatDateTime`.
extern "js" fn js_format_datetime(ms : Int64) -> String =
  #|(ms) => {
  #|  const value = Number(ms)
  #|  if (!Number.isFinite(value)) return '-'
  #|  try {
  #|    return new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' }).format(value)
  #|  } catch (_) { return '-' }
  #|}

///|
pub fn format_datetime(ms : Int64) -> String {
  js_format_datetime(ms)
}

///|
/// Full date and time, matching the original `formatFullDateTime` tooltip.
extern "js" fn js_format_full_datetime(ms : Int64) -> String =
  #|(ms) => {
  #|  const value = Number(ms)
  #|  if (!Number.isFinite(value)) return 'Unknown time'
  #|  try {
  #|    return new Intl.DateTimeFormat(undefined, { dateStyle: 'medium', timeStyle: 'medium' }).format(value)
  #|  } catch (_) { return 'Unknown time' }
  #|}

///|
pub fn format_full_datetime(ms : Int64) -> String {
  js_format_full_datetime(ms)
}

///|
pub fn origin() -> String {
  js_origin()
}

///|
pub fn current_path() -> String {
  js_location_path()
}

///|
pub fn history_go(path : String, replace : Bool) -> Unit {
  js_history_go(path, replace)
}

///|
/// Push the add-repository form as a forward destination that remembers it was
/// opened from the management screen, the way main's `setAddingRepo` marks the
/// entry with `{fromProjects: true}`. Closing it then pops instead of stacking a
/// second `/projects` entry.
extern "js" fn js_history_push_from_projects(path : String) -> Unit =
  #|(path) => {
  #|  try { window.history.pushState({ fromProjects: true }, "", path) } catch (_) {}
  #|}

///|
pub fn history_push_from_projects(path : String) -> Unit {
  js_history_push_from_projects(path)
}

///|
/// Whether the current history entry was pushed by the management screen. A
/// direct load of the form carries no state, so closing it replaces instead of
/// leaving the app.
extern "js" fn js_history_from_projects() -> Bool =
  #|() => {
  #|  try { return Boolean(window.history.state && window.history.state.fromProjects) } catch (_) { return false }
  #|}

///|
pub fn history_from_projects() -> Bool {
  js_history_from_projects()
}

///|
/// Step back one history entry. The resulting `popstate` reports the path
/// through the same `UrlChanged` message a Back button produces.
extern "js" fn js_history_back() -> Unit =
  #|() => {
  #|  try { window.history.back() } catch (_) {}
  #|}

///|
pub fn history_back() -> Unit {
  js_history_back()
}

///|
pub fn bind_popstate(on_change : () -> Unit) -> (() -> Unit) {
  js_bind_popstate(on_change)
}

///|
pub fn storage_get_opt(key : String) -> String? {
  js_storage_get_opt(key)
}

///|
pub fn storage_set(key : String, value : String) -> Unit {
  js_storage_set(key, value)
}

///|
pub fn storage_remove(key : String) -> Unit {
  js_storage_remove(key)
}

///|
pub fn bind_body_clicks(on_toggle : (Int32) -> Unit) -> () -> Unit {
  js_copy_code_hook()
  js_bind_body_clicks(on_toggle)
}

///|
extern "js" fn js_bind_body_keys(
  on_save : () -> Unit,
  on_discard : () -> Unit,
) -> () -> Unit =
  #|(onSave, onDiscard) => {
  #|  const handler = (event) => {
  #|    const target = event.target
  #|    // The shortcut belongs to the whole editor (textarea and its toolbar), as
  #|    // main binds it on the wrapper. Caret motion inside the textarea is left
  #|    // alone: only a modifier+Enter or Escape is ours.
  #|    const editor = target && target.closest ? target.closest('[data-body-editor-host]') : null
  #|    if (!editor) return
  #|    if (event.isComposing || event.keyCode === 229) return
  #|    if ((event.metaKey || event.ctrlKey) && event.key === 'Enter') {
  #|      event.preventDefault()
  #|      onSave()
  #|    } else if (event.key === 'Escape') {
  #|      event.preventDefault()
  #|      onDiscard()
  #|    }
  #|  }
  #|  document.addEventListener('keydown', handler)
  #|  return () => document.removeEventListener('keydown', handler)
  #|}

///|
pub fn focus_body_editor() -> Unit {
  js_focus_selector("[data-body-editor]")
}

///|
/// Focus the new-task title after the composer opens or the title is missing on
/// submit, matching the original's `titleInput?.focus()`.
pub fn focus_new_task_title() -> Unit {
  js_focus_selector("[data-new-task-title]")
}

///|
pub fn focus_task_checkbox(index : Int32) -> Unit {
  js_focus_task_checkbox(index)
}

///|
pub fn bind_body_keys(
  on_save : () -> Unit,
  on_discard : () -> Unit,
) -> () -> Unit {
  js_bind_body_keys(on_save, on_discard)
}

///|
/// Seed, focus and select-all the inline title editor. Rabbita owns no children
/// of that element, so a poll can never overwrite what the user types. Newlines
/// collapse the way main's `textContent` seed does.
extern "js" fn js_open_title_editor(value : String) -> Unit =
  #|(value) => {
  #|  if (typeof document === 'undefined') return
  #|  const editor = document.querySelector('[data-title-editor]')
  #|  if (!editor) return
  #|  editor.textContent = String(value).replace(/[\r\n]+/g, ' ')
  #|  editor.focus()
  #|  const range = document.createRange()
  #|  range.selectNodeContents(editor)
  #|  const selection = window.getSelection()
  #|  if (!selection) return
  #|  selection.removeAllRanges()
  #|  selection.addRange(range)
  #|}

///|
/// The value of the control that owns `event`. Rabbita re-renders on its own
/// frame, so a shortcut pressed right after typing must look at the input itself
/// rather than at the last rendered model.
extern "js" fn js_event_value(event : @dom.Event) -> String =
  #|(event) => {
  #|  const target = (event && event.target) || null
  #|  return target && typeof target.value === 'string' ? target.value : ''
  #|}

///|
/// The title text of the element that owns `event`, which is what main reads.
extern "js" fn js_event_title_text(event : @dom.Event) -> String =
  #|(event) => {
  #|  const target = (event && (event.currentTarget || event.target)) || null
  #|  if (!target) return ''
  #|  return target.innerText || target.textContent || ''
  #|}

///|
/// main's `safeHttpUrl`: parse against the page and accept only http(s).
/// Returns `""` when the value is missing or unsafe.
extern "js" fn js_safe_http_url(value : String) -> String =
  #|(value) => {
  #|  if (!value || !String(value).trim()) return ''
  #|  try {
  #|    const base = typeof window === 'undefined' ? undefined : window.location.href
  #|    const url = new URL(value, base)
  #|    if (url.protocol !== 'http:' && url.protocol !== 'https:') return ''
  #|    return url.href
  #|  } catch (_) { return '' }
  #|}

///|
/// Classify a keydown for the task detail: `"mod-enter"`, `"enter"`, `"escape"`
/// or `""`. An IME owns the keyboard until it commits (`isComposing`/229), so
/// those events are ignored, exactly as main does.
extern "js" fn js_key_intent(event : @dom.KeyboardEvent) -> String =
  #|(event) => {
  #|  if (!event || event.isComposing || event.keyCode === 229) return ''
  #|  if (event.key === 'Enter') return event.metaKey || event.ctrlKey ? 'mod-enter' : 'enter'
  #|  if (event.key === 'Escape') return 'escape'
  #|  return ''
  #|}

///|
/// Focus a selector after the render that mounts it. Rabbita's `after_render`
/// command kind is what makes the element exist: a plain command runs before
/// the new tree is in the document.
extern "js" fn js_focus_select_selector(selector : String) -> Unit =
  #|(selector) => {
  #|  if (typeof document === 'undefined') return
  #|  let element = null
  #|  try { element = document.querySelector(selector) } catch (_) { return }
  #|  if (!element) return
  #|  if (typeof element.focus === 'function') element.focus()
  #|  if (typeof element.select === 'function') {
  #|    try { element.select() } catch (_) {}
  #|  }
  #|}

///|
pub fn focus_select_selector(selector : String) -> Unit {
  js_focus_select_selector(selector)
}

///|
pub fn focus_selector(selector : String) -> Unit {
  js_focus_selector(selector)
}

///|
pub fn open_title_editor(value : String) -> Unit {
  js_open_title_editor(value)
}

///|
pub fn event_value(event : @dom.Event) -> String {
  js_event_value(event)
}

///|
pub fn event_title_text(event : @dom.Event) -> String {
  js_event_title_text(event)
}

///|
pub fn safe_http_url(value : String) -> String {
  js_safe_http_url(value)
}

///|
pub fn key_intent(event : @dom.KeyboardEvent) -> String {
  js_key_intent(event)
}
