///|
/// Embedded dashboard assets. The generated `.mbt` files beside this one are
/// built from the real sources at build time (and gitignored):
///
/// - `styles_css.mbt` from `client/styles.css`
/// - `app_js.mbt` from the release JS bundle
/// - `index_html.mbt` from `client/index.html` (main's `web/index.html`)
/// - `favicon_svg.mbt` from `client/assets/favicon.svg`
///
/// Run `scripts/build_assets.sh` to compile the Rabbita client before the first
/// native check, test, or build; later rebuilds re-embed it.
pub fn index_html() -> String {
  embedded_index_html
}

///|
pub fn styles_css() -> String {
  embedded_styles_css
}

///|
pub fn app_js() -> String {
  embedded_app_js
}

///|
pub fn favicon_svg() -> String {
  embedded_favicon_svg
}
