///|
/// The dashboard's inline SVG icons, kept as the exact markup main renders.
///
/// They go through `@html.Attrs::inner_html`, the same trusted-HTML path the
/// Markdown renderer uses. Rabbita's `rabbita/svg` package cannot express them:
/// its `Attrs::attribute` is package-private, so the arbitrary `stroke-*` and
/// `stop-*` attributes are unreachable, it has no `aria_hidden` helper, and
/// `rect` takes `Int32` geometry while the brand mark uses `0.75`, `62.5` and
/// `14.25`. These constants are never interpolated with user data.

///|
/// The brand "G" mark, from main's `Header.jsx` `BrandMark`.
pub let brand_mark_svg : String = "<svg width=\"24\" height=\"24\" viewBox=\"0 0 64 64\" fill=\"none\" aria-hidden=\"true\"><defs><linearGradient id=\"gilir-header-mark-bg\" x1=\"8\" y1=\"2\" x2=\"56\" y2=\"62\" gradientUnits=\"userSpaceOnUse\"><stop offset=\"0%\" stop-color=\"#14805e\"/><stop offset=\"55%\" stop-color=\"#0f6b4e\"/><stop offset=\"100%\" stop-color=\"#094c37\"/></linearGradient></defs><rect width=\"64\" height=\"64\" rx=\"15\" fill=\"url(#gilir-header-mark-bg)\"/><rect x=\"0.75\" y=\"0.75\" width=\"62.5\" height=\"62.5\" rx=\"14.25\" fill=\"none\" stroke=\"#ffffff\" stroke-opacity=\"0.12\" stroke-width=\"1.5\"/><path d=\"M24 13H49C50.1046 13 51 13.8954 51 15V19C51 20.1046 50.1046 21 49 21H24C22.3431 21 21 22.3431 21 24V40C21 41.6569 22.3431 43 24 43H32.6L30.2 51H24C17.9249 51 13 46.0751 13 40V24C13 17.9249 17.9249 13 24 13Z\" fill=\"#ffffff\"/><path d=\"M31.4 28H47C49.2091 28 51 29.7909 51 32V40C51 46.0751 46.0751 51 40 51H35.2L37.6 43H40C41.6569 43 43 41.6569 43 40V37.5C43 36.6716 42.3284 36 41.5 36H29L31.4 28Z\" fill=\"#86efc7\"/></svg>"

///|
/// Attributes that inject one of the trusted icon constants above.
#warnings("-alert_xss_vulnerable")
pub fn icon_attrs(svg : String) -> @html.Attrs {
  @html.Attrs::build().inner_html(svg)
}

///|
/// Add an icon's trusted markup to attributes that already carry the element's
/// other attributes, so a caller never calls `inner_html` itself.
#warnings("-alert_xss_vulnerable")
pub fn icon_into(attrs : @html.Attrs, svg : String) -> @html.Attrs {
  attrs.inner_html(svg)
}
