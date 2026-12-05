///|
/// Embedded dashboard assets. `styles_css.mbt` and `app_js.mbt` are generated
/// at build time (gitignored); `scripts/build_assets.sh` compiles the Rabbita
/// client and refreshes both files before building the native binary.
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
