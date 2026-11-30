///|
/// Thin JS boundary: browser storage, origin, and optional Markdown
/// sanitization. Everything else is MoonBit.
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
extern "js" fn js_render_markdown(text : String) -> String =
  #|(text) => {
  #|  try {
  #|    if (window.marked && window.DOMPurify) {
  #|      return window.DOMPurify.sanitize(window.marked.parse(text))
  #|    }
  #|  } catch (_) {}
  #|  return text.replace(/[<>&]/g, (c) => ({"<":"&lt;",">":"&gt;","&":"&amp;"}[c]))
  #|}

///|
pub fn origin() -> String {
  js_origin()
}

///|
pub fn storage_get(key : String) -> String {
  js_storage_get(key)
}

///|
pub fn storage_set(key : String, value : String) -> Unit {
  js_storage_set(key, value)
}

///|
pub fn render_markdown(text : String) -> String {
  js_render_markdown(text)
}
