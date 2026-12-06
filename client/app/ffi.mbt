///|
/// Thin JS boundary: browser storage, origin, delegated clicks, focus, and
/// Markdown. Everything else is MoonBit.
extern "js" fn js_origin() -> String =
  #|() => (typeof window === "undefined" ? "" : window.location.origin)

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
extern "js" fn js_bind_body_clicks(
  on_toggle : (Int32) -> Unit,
) -> (() -> Unit) =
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
extern "js" fn js_now_ms() -> Int64 =
  #|() => BigInt(Date.now())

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
pub fn bind_body_clicks(on_toggle : (Int32) -> Unit) -> (() -> Unit) {
  js_copy_code_hook()
  js_bind_body_clicks(on_toggle)
}

///|
extern "js" fn js_bind_body_keys(
  on_save : () -> Unit,
  on_discard : () -> Unit,
) -> (() -> Unit) =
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
  js_focus_selector("[data-body-editor]")
}

///|
/// Focus the new-task title after the composer opens or the title is missing on
/// submit, matching the original's `titleInput?.focus()`.
pub fn focus_new_task_title() -> Unit {
  js_focus_selector("[data-new-task-title]")
}

///|
pub fn bind_body_keys(
  on_save : () -> Unit,
  on_discard : () -> Unit,
) -> (() -> Unit) {
  js_bind_body_keys(on_save, on_discard)
}
