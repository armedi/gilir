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
/// The text an input currently holds. `Attrs::on_input` hands over the raw
/// `InputEvent`, and the value lives on its target, so read it here rather than
/// letting the view reach into the DOM.
extern "js" fn js_input_value(event : @dom.InputEvent) -> String =
  #|(event) => {
  #|  if (!event || !event.target) return ''
  #|  const value = event.target.value
  #|  return typeof value === 'string' ? value : ''
  #|}

///|
pub fn focus_select_selector(selector : String) -> Unit {
  js_focus_select_selector(selector)
}

///|
pub fn input_value(event : @dom.InputEvent) -> String {
  js_input_value(event)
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
