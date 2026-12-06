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
extern "js" fn js_storage_get(key : String) -> String =
  #|(key) => {
  #|  try { return window.localStorage.getItem(key) || "" } catch (_) { return "" }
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
/// Subscribe to clicks on the task body. Checkbox clicks in view mode become
/// `task_toggle` messages and are not applied by the browser; the Copy button is
/// handled entirely here because it only touches the clipboard. Returns an
/// unsubscribe function.
extern "js" fn js_bind_body_clicks(on_toggle : (Int32) -> Unit) -> () -> Unit =
  #|(onToggle) => {
  #|  const root = () => document.querySelector('[data-body-host]')
  #|  const handler = (event) => {
  #|    const host = root()
  #|    if (!host || !host.contains(event.target)) return
  #|    const copy = event.target.closest && event.target.closest('.md-code-copy')
  #|    if (copy) {
  #|      if (window.__gilirCopyCode) window.__gilirCopyCode(copy)
  #|      return
  #|    }
  #|    const box = event.target.closest && event.target.closest('input[type="checkbox"][data-task-index]')
  #|    if (!box || box.disabled) return
  #|    event.preventDefault()
  #|    const index = Number(box.getAttribute('data-task-index'))
  #|    if (Number.isInteger(index) && index >= 0) onToggle(index)
  #|  }
  #|  document.addEventListener('click', handler)
  #|  return () => document.removeEventListener('click', handler)
  #|}

///|
/// Copy the raw text of the code block that owns `button`. The async clipboard
/// needs a secure context and can still reject, so a selection copy backs it up.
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
  #|  window.__gilirCopyCode = (button) => {
  #|    const block = button.closest('.md-code-block')
  #|    const code = block && block.querySelector('pre code')
  #|    if (!code) return
  #|    const value = (code.textContent || '').replace(/\n$/, '')
  #|    const done = (ok) => {
  #|      button.textContent = ok ? 'Copied' : 'Copy failed'
  #|      window.setTimeout(() => { button.textContent = 'Copy' }, 1500)
  #|    }
  #|    if (navigator.clipboard && navigator.clipboard.writeText) {
  #|      navigator.clipboard.writeText(value).then(
  #|        () => done(true),
  #|        () => { try { legacy(value); done(true) } catch (_) { done(false) } },
  #|      )
  #|      return
  #|    }
  #|    try { legacy(value); done(true) } catch (_) { done(false) }
  #|  }
  #|}

///|
/// Focus the body textarea with the caret at the end after Rabbita re-renders.
extern "js" fn js_focus_body_editor() -> Unit =
  #|() => {
  #|  if (typeof document === 'undefined' || typeof requestAnimationFrame === 'undefined') return
  #|  requestAnimationFrame(() => {
  #|    const editor = document.querySelector('[data-body-editor]')
  #|    if (!editor) return
  #|    editor.focus()
  #|    const end = editor.value.length
  #|    try { editor.setSelectionRange(end, end) } catch (_) {}
  #|  })
  #|}

///|
extern "js" fn js_now_ms() -> Int64 =
  #|() => BigInt(Date.now())

///|
/// Watch one panel-resizer drag. JS clamps the width as the pointer moves and
/// writes it straight to the panel's `style.width`, so the dashboard does not
/// re-render on every pointer event. On release it reports the final width,
/// which the model clamps, persists and re-renders once.
///
/// The drag ends on `pointerup` or `pointercancel` (and on
/// `lostpointercapture`), so a cancelled gesture never leaves the panel
/// half-dragged with live listeners. A competing drag is torn down first, so
/// two gestures can never stack listeners and fight over the width.
extern "js" fn js_start_panel_drag(
  selector : String,
  direction : Double,
  start_x : Double,
  start_width : Double,
  min : Double,
  max : Double,
  done : (Int32) -> Unit,
) -> Unit =
  #|(selector, direction, startX, startWidth, min, max, done) => {
  #|  // Tear down a competing drag without committing it: its pending
  #|  // `ResizeEnded` must not clear this drag's `dragging` class or overwrite its
  #|  // width. A superseded drag is simply abandoned at its start width.
  #|  if (window.__gilirDrag) window.__gilirDrag.abort()
  #|  const panel = document.querySelector(selector)
  #|  let width = startWidth
  #|  let finished = false
  #|  const onMove = (event) => {
  #|    width = Math.max(min, Math.min(max, startWidth + direction * (event.clientX - startX)))
  #|    if (panel) panel.style.width = width + 'px'
  #|  }
  #|  const cleanup = () => {
  #|    window.removeEventListener('pointermove', onMove)
  #|    window.removeEventListener('pointerup', onUp)
  #|    window.removeEventListener('pointercancel', onUp)
  #|    window.removeEventListener('lostpointercapture', onUp)
  #|    window.removeEventListener('blur', onBlur)
  #|  }
  #|  const onUp = () => {
  #|    if (finished) return
  #|    finished = true
  #|    cleanup()
  #|    window.__gilirDrag = null
  #|    done(Math.round(width))
  #|  }
  #|  // Losing focus mid-drag (Alt-Tab, a browser dialog) can swallow the
  #|  // pointerup; end the drag at the current width so listeners never linger.
  #|  const onBlur = () => onUp()
  #|  const abort = () => {
  #|    if (finished) return
  #|    finished = true
  #|    cleanup()
  #|    if (window.__gilirDrag === handle) window.__gilirDrag = null
  #|    if (panel) panel.style.width = startWidth + 'px'
  #|  }
  #|  const handle = { abort, finish: onUp }
  #|  window.__gilirDrag = handle
  #|  window.addEventListener('pointermove', onMove)
  #|  window.addEventListener('pointerup', onUp)
  #|  window.addEventListener('pointercancel', onUp)
  #|  window.addEventListener('lostpointercapture', onUp)
  #|  window.addEventListener('blur', onBlur)
  #|}

///|
pub fn start_panel_drag(
  selector : String,
  direction : Double,
  start_x : Double,
  start_width : Double,
  min : Double,
  max : Double,
  done : (Int32) -> Unit,
) -> Unit {
  js_start_panel_drag(selector, direction, start_x, start_width, min, max, done)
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
pub fn bind_popstate(on_change : () -> Unit) -> () -> Unit {
  js_bind_popstate(on_change)
}

///|
pub fn storage_get(key : String) -> String {
  js_storage_get(key)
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
  #|    const editor = event.target
  #|    if (!editor || !editor.matches || !editor.matches('[data-body-editor]')) return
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
  js_focus_body_editor()
}

///|
pub fn bind_body_keys(
  on_save : () -> Unit,
  on_discard : () -> Unit,
) -> () -> Unit {
  js_bind_body_keys(on_save, on_discard)
}
