///|
/// The graph camera: canvas point `p` is drawn at `x + p * scale`. The maths is
/// pure; `ffi.mbt` feeds it pointer and wheel positions and paints the result
/// directly, and the model learns where a gesture ended.
#derive(Eq, @debug.Debug)
pub(all) struct Camera {
  x : Double
  y : Double
  scale : Double
}

///|
/// The part of the canvas a drawer does not cover, in screen pixels.
#derive(Eq, @debug.Debug)
pub(all) struct Viewport {
  width : Double
  height : Double
}

///|
/// A camera change that needs the canvas size, which only the DOM knows.
#derive(Eq, @debug.Debug)
pub(all) enum CameraMove {
  /// Show every card.
  FitAll
  /// Move only when a filter left nothing in sight.
  KeepInSight
  /// Bring one card out from under the drawer or an edge, no further.
  Reveal(String)
  /// Put one card in the middle.
  CenterOn(String)
  ZoomBy(Double)
  ZoomTo(Double)
}

///|
const MIN_SCALE : Double = 0.05

///|
const MAX_SCALE : Double = 2.0

///|
/// The clear space kept between cards and the edge of the canvas.
const CANVAS_MARGIN : Double = 32.0

///|
/// The toolbar's `+` and `-` step.
const ZOOM_STEP : Double = 1.25

///|
fn initial_camera() -> Camera {
  { x: CANVAS_MARGIN, y: CANVAS_MARGIN, scale: 1.0 }
}

///|
fn clamp_scale(scale : Double) -> Double {
  if scale < MIN_SCALE {
    MIN_SCALE
  } else if scale > MAX_SCALE {
    MAX_SCALE
  } else {
    scale
  }
}

///|
/// Scale by `factor` while the canvas point under `(px, py)` stays put.
pub fn Camera::zoom_about(
  self : Camera,
  px : Double,
  py : Double,
  factor : Double,
) -> Camera {
  let scale = clamp_scale(self.scale * factor)
  let ratio = scale / self.scale
  { x: px - (px - self.x) * ratio, y: py - (py - self.y) * ratio, scale }
}

///|
/// Show the whole layout, never larger than life, centred on both axes.
pub fn fit_camera(layout : GraphLayout, view : Viewport) -> Camera {
  let width = layout.width.to_double()
  let height = layout.height.to_double()
  let across = (view.width - CANVAS_MARGIN * 2.0) / width
  let down = (view.height - CANVAS_MARGIN * 2.0) / height
  let tightest = if across < down { across } else { down }
  let scale = clamp_scale(if tightest > 1.0 { 1.0 } else { tightest })
  {
    x: (view.width - width * scale) / 2.0,
    y: (view.height - height * scale) / 2.0,
    scale,
  }
}

///|
/// The smallest shift that brings `[low, high]` inside the margins of `[0, size]`.
fn nudge(low : Double, high : Double, size : Double) -> Double {
  if low < CANVAS_MARGIN {
    CANVAS_MARGIN - low
  } else if high > size - CANVAS_MARGIN {
    // A card wider than the view keeps its leading edge in sight.
    let shift = size - CANVAS_MARGIN - high
    if low + shift < CANVAS_MARGIN {
      CANVAS_MARGIN - low
    } else {
      shift
    }
  } else {
    0.0
  }
}

///|
fn Camera::card_edges(
  self : Camera,
  node : GraphNode,
) -> (Double, Double, Double, Double) {
  let left = self.x + node.x.to_double() * self.scale
  let top = self.y + node.y.to_double() * self.scale
  (
    left,
    top,
    left + CARD_WIDTH.to_double() * self.scale,
    top + CARD_HEIGHT.to_double() * self.scale,
  )
}

///|
pub fn Camera::apply(
  self : Camera,
  motion : CameraMove,
  layout : GraphLayout,
  view : Viewport,
) -> Camera {
  if layout.nodes.length() == 0 {
    return self
  }
  match motion {
    FitAll => fit_camera(layout, view)
    KeepInSight => {
      let in_sight = layout.nodes.any(fn(node) {
        let (left, top, right, bottom) = self.card_edges(node)
        right > 0.0 && bottom > 0.0 && left < view.width && top < view.height
      })
      if in_sight {
        self
      } else {
        fit_camera(layout, view)
      }
    }
    Reveal(id) =>
      match layout.node(id) {
        Some(node) => {
          let (left, top, right, bottom) = self.card_edges(node)
          {
            ..self,
            x: self.x + nudge(left, right, view.width),
            y: self.y + nudge(top, bottom, view.height),
          }
        }
        None => self
      }
    CenterOn(id) =>
      match layout.node(id) {
        Some(node) => {
          let (left, top, right, bottom) = self.card_edges(node)
          {
            ..self,
            x: self.x + (view.width - left - right) / 2.0,
            y: self.y + (view.height - top - bottom) / 2.0,
          }
        }
        None => self
      }
    ZoomBy(factor) =>
      self.zoom_about(view.width / 2.0, view.height / 2.0, factor)
    ZoomTo(target) =>
      self.zoom_about(
        view.width / 2.0,
        view.height / 2.0,
        clamp_scale(target) / self.scale,
      )
  }
}

///|
/// The dot grid's spacing on screen. It scales with the cards, and skips dots
/// when they would crowd into a grey wash.
pub fn grid_step(scale : Double) -> Double {
  let mut step = 24.0 * scale
  while step < 14.0 {
    step = step * 2.0
  }
  step
}
