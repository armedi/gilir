///|
/// Embedded dashboard assets. The generated `.mbt` files beside this one are
/// built from the real sources at build time (and gitignored):
///
/// - `styles_css.mbt` from `client/styles.css`
/// - `app_js.mbt` from the release JS bundle
/// - `index_html.mbt` from `client/index.html` (main's `web/index.html`)
/// - `favicon_svg.mbt` from `client/assets/favicon.svg`
/// - `fonts_css.mbt` from `client/assets/fonts/fonts.css`
/// - `fonts_woff2.mbt` from the vendored `.woff2` files
///
/// Run `scripts/build_assets.sh` to compile the Rabbita client before the first
/// native check, test, or build; later rebuilds re-embed it.
pub fn index_html() -> String {
  embedded_index_html
}

///|
/// The dashboard stylesheet: the vendored `@font-face` rules followed by
/// `client/styles.css`. Serving one stylesheet mirrors main's single CSS bundle
/// and keeps `styles.css` itself byte-identical to main's.
pub fn styles_css() -> String {
  embedded_fonts_css + "\n" + embedded_styles_css
}

///|
pub fn app_js() -> String {
  embedded_app_js
}

///|
pub fn favicon_svg() -> String {
  embedded_favicon_svg
}

///|
/// The body of a vendored font asset, keyed by its `/assets/<file>` path.
pub fn font(path : String) -> Bytes? {
  for entry in embedded_fonts {
    if entry.0 == path {
      return Some(entry.1)
    }
  }
  None
}

///|
/// Every served font path, in the order the embed script wrote them.
pub fn font_paths() -> Array[String] {
  embedded_fonts.map(fn(entry) { entry.0 })
}
