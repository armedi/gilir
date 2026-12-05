/// Typed JSON accessors for the OpenCode V2 wire shapes.
///
/// They are strict on purpose: a plausible-looking but wrong shape (a string
/// pid, a top-level array where an object belongs, a wrapped `data`) must fail
/// the read instead of silently substituting a default, because a wrong value
/// here makes the watcher settle or dispatch on a false reading.

///|
pub fn field(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
/// Read an optional string member. `null` and absence are `None`; a non-string
/// value is a malformed response.
pub fn optional_string(value : @json.Json, name : String) -> String? raise Error {
  match field(value, name) {
    None => None
    Some(@json.Json::Null) => None
    Some(@json.Json::String(text)) => Some(text)
    Some(_) =>
      raise Failure(
        "opencode: field " + quote(name) + " must be a string",
      )
  }
}

///|
/// Read an optional Unix-millisecond timestamp. Fractions truncate; anything
/// negative or beyond 2^53 is out of range.
pub fn optional_millis(value : @json.Json, name : String) -> Int64? raise Error {
  match field(value, name) {
    None => None
    Some(@json.Json::Null) => None
    Some(@json.Json::Number(number, ..)) => {
      let fraction = number
      if fraction < 0.0 || fraction > 9007199254740992.0 {
        raise Failure(
          "opencode: timestamp " +
          fraction.to_string() +
          " out of range",
        )
      }
      Some(fraction.to_int64())
    }
    Some(_) =>
      raise Failure(
        "opencode: field " + quote(name) + " must be a number",
      )
  }
}

///|
/// Require a non-null object member; absence or `null` is a malformed response.
pub fn require_object(value : @json.Json, name : String) -> @json.Json raise Error {
  match field(value, name) {
    Some(@json.Json::Object(_) as object) => object
    _ =>
      raise Failure(
        "opencode: field " + quote(name) + " must be an object",
      )
  }
}
