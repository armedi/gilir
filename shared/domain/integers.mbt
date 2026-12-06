///|
/// Exact integer JSON.
///
/// `Json::number` stores a `Double`, so an `Int64` above 2^53 would be printed
/// rounded (`9223372036854775807` becomes `9223372036854776000`). The core
/// parser keeps the original decimal spelling in `Number.repr`, and
/// `stringify` writes that spelling verbatim, so encoding every integer with
/// its exact text makes ids and counts survive a request/response round trip.
/// A script reading `--json` output, or a server reading args, sees the exact
/// value instead of a lossy approximation.
///
/// Only values outside the exactly representable range carry a `repr`; a small
/// number prints the same either way, so leaving it absent keeps debug output
/// and parsed-shaped comparisons unchanged.
pub fn int64_json(value : Int64) -> @json.Json {
  if value > 9007199254740992L || value < -9007199254740992L {
    @json.Json::number(value.to_double(), repr=value.to_string())
  } else {
    @json.Json::number(value.to_double())
  }
}

///|
/// Exact integer JSON for a 32-bit value (counts, ports, booleans-as-ints).
pub fn int_json(value : Int32) -> @json.Json {
  int64_json(value.to_int64())
}

///|
/// True when `text` is a plain decimal integer literal: an optional `-`, then
/// digits, with no sign, fraction, exponent, space or separator.
fn is_integer_literal(text : String) -> Bool {
  let body = if text.has_prefix("-") { text[1:].to_owned() } else { text }
  if body.length() == 0 {
    return false
  }
  for i = 0; i < body.length(); i = i + 1 {
    let ch = body.get_char(i).unwrap()
    if ch < '0' || ch > '9' {
      return false
    }
  }
  true
}

///|
/// Read an integer from a JSON number. The exact source spelling wins when the
/// parser retained it; a `Double`-only input is accepted only when it is a
/// whole number, so a fractional or out-of-range value is rejected rather than
/// silently truncated.
pub fn exact_int64(value : @json.Json) -> Int64? {
  match value {
    @json.Json::Number(number, repr~) =>
      match repr {
        Some(text) =>
          if is_integer_literal(text) {
            let parsed = @string.parse_int64(text) catch { _ => return None }
            Some(parsed)
          } else {
            None
          }
        None => {
          if number != number.floor() ||
            number != number ||
            number > 9007199254740992.0 ||
            number < -9007199254740992.0 {
            None
          } else {
            Some(number.to_int64())
          }
        }
      }
    _ => None
  }
}

///|
/// Read a 32-bit integer from a JSON number with the same exactness rule as
/// `exact_int64`, rejecting values outside `Int32` instead of wrapping them.
pub fn exact_int(value : @json.Json) -> Int32? {
  match exact_int64(value) {
    Some(number) =>
      if number > 2147483647L || number < -2147483648L {
        None
      } else {
        Some(number.to_int())
      }
    None => None
  }
}
