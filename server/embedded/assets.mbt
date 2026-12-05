///|
/// Embedded dashboard assets. `styles_css.mbt` and `app_js.mbt` are generated
/// at build time (gitignored) from `client/styles.css` and the release JS
/// bundle. Run `scripts/build_assets.sh` to compile the Rabbita client before
/// the first native check, test, or build; later rebuilds re-embed it.
pub fn index_html() -> String {
  "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Gilir</title><link rel=\"stylesheet\" href=\"/assets/styles.css\"></head><body><div id=\"app\"><noscript>Gilir needs JavaScript.</noscript></div><script type=\"module\" src=\"/assets/app.js\"></script></body></html>"
}

///|
pub fn styles_css() -> String {
  embedded_styles_css
}

///|
pub fn app_js() -> String {
  embedded_app_js
}
