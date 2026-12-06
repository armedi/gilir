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
/// Subscribe to clicks on rendered Markdown. A task checkbox in the editable body
/// becomes a `task_toggle` message and the browser's native toggle is cancelled;
/// the Copy button is handled entirely here because it only touches the
/// clipboard. Copy works in every `.markdown` region (task bodies, comments and
/// previews), while toggling only applies to the editable body. Returns an
/// unsubscribe function.
extern "js" fn js_bind_body_clicks(
  on_toggle : (Int32) -> Unit,
) -> (() -> Unit) =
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
  js_focus_body_editor()
}

///|
pub fn focus_task_checkbox(index : Int32) -> Unit {
  js_focus_task_checkbox(index)
}

///|
pub fn bind_body_keys(
  on_save : () -> Unit,
  on_discard : () -> Unit,
) -> (() -> Unit) {
  js_bind_body_keys(on_save, on_discard)
}
