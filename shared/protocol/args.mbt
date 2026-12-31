///|
/// Strict per-command argument decoding.
///
/// `ArgReader` is the one place that knows which keys a command accepts: each
/// accessor records the key it read, so `finish` can reject anything left over
/// without a second, hand-maintained field list per command. It mirrors the
/// acceptance rules of main's per-command arg structs decoded with
/// `DisallowUnknownFields`: absent and `null` differ for pointer fields, ids
/// must be positive integers, and a numeric field never silently truncates a
/// float or saturates an out-of-range value.
///
/// The accessors never raise. They record the first error of each class, and
/// `finish` raises the winning one after the command value is built, so a
/// command with several faults reports the same class main would.

///|
priv struct ArgReader {
  fields : Map[String, @json.Json]
  seen : Set[String]
  mut type_error : String?
  mut semantic_error : AppError?
}

///|
fn ArgReader::new(args : @json.Json) -> ArgReader raise AppError {
  match args {
    @json.Json::Object(fields) =>
      { fields, seen: Set([]), type_error: None, semantic_error: None }
    _ => raise Invalid("args must be a JSON object")
  }
}

///|
/// Record the first type fault. A Go decode failure surfaces before any
/// command-specific validation, so a type error always wins over a semantic
/// one regardless of field order.
fn ArgReader::fail_type(self : ArgReader, message : String) -> Unit {
  if self.type_error is None {
    self.type_error = Some(message)
  }
}

///|
/// Record the first semantic fault (an invalid value or a missing record) in
/// the order fields are read, matching the command's post-decode checks.
fn ArgReader::fail_semantic(self : ArgReader, error : AppError) -> Unit {
  if self.semantic_error is None {
    self.semantic_error = Some(error)
  }
}

///|
fn ArgReader::fail_value(self : ArgReader, message : String) -> Unit {
  self.fail_semantic(Invalid(message))
}

///|
/// Raise the recorded faults in main's order: an unknown key beats a decode
/// (type) error, which beats the first semantic fault.
fn ArgReader::finish(self : ArgReader) -> Unit raise AppError {
  for key in self.fields.keys() {
    if !self.seen.contains(key) {
      raise Invalid("unknown field \{quote(key)}")
    }
  }
  match self.type_error {
    Some(message) => raise Invalid(message)
    None => ()
  }
  match self.semantic_error {
    Some(error) => raise error
    None => ()
  }
}

///|
fn ArgReader::has(self : ArgReader, key : String) -> Bool {
  self.fields.contains(key)
}

///|
/// A Go `string` field: absent or `null` decodes to the empty string, a JSON
/// string is itself, and anything else is a type error.
fn ArgReader::string(self : ArgReader, key : String) -> String {
  self.seen.insert(key)
  match self.fields.get(key) {
    None | Some(@json.Json::Null) => ""
    Some(@json.Json::String(value)) => value
    Some(_) => {
      self.fail_type("\{key} must be a string")
      ""
    }
  }
}

///|
/// A Go `*string` field: absent or `null` is `None`; any other value must be a
/// string.
fn ArgReader::opt_string(self : ArgReader, key : String) -> String? {
  self.seen.insert(key)
  match self.fields.get(key) {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) => Some(value)
    Some(_) => {
      self.fail_type("\{key} must be a string")
      None
    }
  }
}

///|
/// A required, non-blank string. Blank input is a value error whose message the
/// caller sets, because main's wording differs per field.
fn ArgReader::nonblank(
  self : ArgReader,
  key : String,
  message : String,
) -> String {
  let value = self.string(key)
  if @domain.is_blank(value) {
    self.fail_value(message)
  }
  value
}

///|
/// Optional metadata text: trimmed, with blank treated as absent.
fn ArgReader::opt_text(self : ArgReader, key : String) -> String? {
  match self.opt_string(key) {
    Some(value) if !@domain.is_blank(value) =>
      Some(@domain.trim_unicode_space(value))
    _ => None
  }
}

///|
/// Decode a JSON number that must be an integer, and return its value only when
/// it is exact and in range. `repr` holds the source text for values the parser
/// could not keep losslessly, which is the only way to tell `1` from `1.0` or
/// from a saturated `2^63`.
fn json_integer(value : @json.Json) -> Int64? {
  match value {
    @json.Json::Number(number, repr~) =>
      match repr {
        Some(text) => {
          let text = text.trim()
          guard text.length() > 0 else { return None }
          let mut start = 0
          if text.get_char(0).unwrap() == '-' {
            start = 1
          }
          guard start < text.length() else { return None }
          for i = start; i < text.length(); i = i + 1 {
            let ch = text.get_char(i).unwrap()
            guard ch >= '0' && ch <= '9' else { return None }
          }
          let parsed = @string.parse_int64(text) catch { _ => return None }
          Some(parsed)
        }
        // Without a preserved literal the value came from a caller that built
        // the JSON directly (the CLI), so accept an exact integral double.
        None =>
          if number != number.floor() || number.abs() > 9007199254740991.0 {
            None
          } else {
            Some(number.to_int64())
          }
      }
    _ => None
  }
}

///|
/// A Go `int64` field: absent or `null` is zero; a non-integer or out-of-range
/// number is a type error.
fn ArgReader::int64_value(self : ArgReader, key : String) -> Int64 {
  self.seen.insert(key)
  match self.fields.get(key) {
    None | Some(@json.Json::Null) => 0L
    Some(value) =>
      match json_integer(value) {
        Some(number) => number
        None => {
          self.fail_type("\{key} must be an integer")
          0L
        }
      }
  }
}

///|
/// A Go `*int64` field: absent or `null` is `None`.
fn ArgReader::opt_int64(self : ArgReader, key : String) -> Int64? {
  self.seen.insert(key)
  match self.fields.get(key) {
    None | Some(@json.Json::Null) => None
    Some(value) =>
      match json_integer(value) {
        Some(number) => Some(number)
        None => {
          self.fail_type("\{key} must be an integer")
          None
        }
      }
  }
}

///|
/// A Go `*int64` used as an id: absent or `null` is `None`, but a present
/// zero or negative value is invalid (`validateID` after the pointer decode).
fn ArgReader::opt_positive_int(self : ArgReader, key : String) -> Int64? {
  match self.opt_int64(key) {
    Some(value) => Some(self.positive(key, value))
    None => None
  }
}

///|
fn ArgReader::positive(
  self : ArgReader,
  key : String,
  value : Int64,
) -> Int64 {
  if value <= 0L {
    self.fail_value("\{key} must be a positive ID")
  }
  value
}

///|
/// A required id (`requireID`): absent, `null`, zero and negatives are all
/// invalid, unlike a plain integer field.
fn ArgReader::id(self : ArgReader, key : String) -> Int64 {
  self.positive(key, self.int64_value(key))
}

///|
/// An optional id that still distinguishes presence from absence
/// (`optionalIDValue`): absent is `None`, while an explicit `null`, zero, or
/// negative value is invalid.
fn ArgReader::opt_id(self : ArgReader, key : String) -> Int64? {
  if !self.has(key) {
    self.seen.insert(key)
    return None
  }
  Some(self.id(key))
}

///|
fn ArgReader::opt_bool(self : ArgReader, key : String) -> Bool? {
  self.seen.insert(key)
  match self.fields.get(key) {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::True) => Some(true)
    Some(@json.Json::False) => Some(false)
    Some(_) => {
      self.fail_type("\{key} must be a boolean")
      None
    }
  }
}

///|
/// A required boolean (`requireBool`): `null` is not a value, so it is missing.
fn ArgReader::required_bool(self : ArgReader, key : String) -> Bool {
  self.seen.insert(key)
  match self.fields.get(key) {
    None | Some(@json.Json::Null) => {
      self.fail_type("\{key} is required")
      false
    }
    Some(@json.Json::True) => true
    Some(@json.Json::False) => false
    Some(_) => {
      self.fail_type("\{key} must be a boolean")
      false
    }
  }
}

///|
/// A 32-bit integer field such as `limit`. Counts are
/// `Int32`, so a value that fits a Go `int` but not an `Int32` is rejected
/// instead of being truncated.
fn ArgReader::opt_int32(self : ArgReader, key : String) -> Int32? {
  match self.opt_int64(key) {
    Some(value) =>
      if value > 2147483647L || value < -2147483648L {
        self.fail_value("\{key} must be a 32-bit integer")
        None
      } else {
        Some(value.to_int())
      }
    None => None
  }
}

///|
/// A `GILIR-<n>` task id. The value must parse as a positive 64-bit decimal.
fn ArgReader::task_id(self : ArgReader, key : String) -> @domain.TaskId {
  let text = self.string(key)
  if @domain.is_blank(text) {
    self.fail_type("\{key} is required")
    return @domain.TaskId::new(1L).unwrap()
  }
  match @domain.TaskId::parse(text) {
    Some(id) => id
    None => {
      self.fail_value("\{key} must look like GILIR-42")
      @domain.TaskId::new(1L).unwrap()
    }
  }
}

///|
/// Only the human entry states are valid on creation. Echo the original
/// status if it is invalid, as main does.
fn ArgReader::creation_status(
  self : ArgReader,
  key : String,
) -> @domain.TaskStatus? {
  match self.opt_string(key) {
    None | Some("") => None
    Some(text) =>
      match @domain.TaskStatus::parse(text) {
        Some(status) if status.is_creatable() => Some(status)
        _ => {
          self.fail_semantic(uncreatable_status(text))
          None
        }
      }
  }
}

///|
/// A `task.update` status: a patch field, so an empty string is a value to
/// reject rather than an absent field.
fn ArgReader::status(self : ArgReader, key : String) -> @domain.TaskStatus? {
  match self.opt_string(key) {
    None => None
    Some(text) => {
      let status = @domain.TaskStatus::parse(text)
      if status is None {
        self.fail_value("unsupported task status \{quote(text)}")
      }
      status
    }
  }
}

///|
/// `task.list` statuses: an optional JSON array of status names.
/// Absent or `null` is no status scope; a non-array is a type error. Each
/// element must be a known status.
fn ArgReader::statuses(
  self : ArgReader,
  key : String,
) -> Array[@domain.TaskStatus] {
  self.seen.insert(key)
  match self.fields.get(key) {
    None => []
    Some(@json.Json::Null) => {
      self.fail_type("\{key} must be an array")
      []
    }
    Some(@json.Json::Array(items)) => {
      let statuses : Array[@domain.TaskStatus] = []
      for item in items {
        match item {
          @json.Json::String(text) =>
            match @domain.TaskStatus::parse(text) {
              Some(status) => statuses.push(status)
              None => self.fail_value("unsupported task status \{quote(text)}")
            }
          _ => self.fail_type("\{key} must be an array of strings")
        }
      }
      statuses
    }
    Some(_) => {
      self.fail_type("\{key} must be an array")
      []
    }
  }
}

///|
/// A non-negative `task.list` limit. Absent or null is the default cap; a
/// negative value is a semantic error, and `opt_int32` already type-checks
/// integrality and range.
fn ArgReader::task_list_limit(self : ArgReader, key : String) -> Int32 {
  match self.opt_int32(key) {
    None => @domain.DEFAULT_TASK_LIST_LIMIT
    Some(value) => {
      if value < 0 {
        self.fail_value("\{key} must be a non-negative integer")
      }
      value
    }
  }
}

///|
fn ArgReader::priority(
  self : ArgReader,
  key : String,
  empty_absent~ : Bool = true,
) -> @domain.Priority? {
  match self.opt_string(key) {
    None => None
    Some("") if empty_absent => None
    Some(text) =>
      match @domain.Priority::parse(text) {
        Some(priority) => Some(priority)
        None => {
          self.fail_value("unsupported task priority \{quote(text)}")
          None
        }
      }
  }
}

///|
/// A nullable string patch field: absent keeps, explicit null clears, a string
/// sets. Used by repository settings.
fn ArgReader::text_change(
  self : ArgReader,
  key : String,
) -> @domain.FieldChange[String] {
  self.seen.insert(key)
  match self.fields.get(key) {
    None => @domain.Keep
    Some(@json.Json::Null) => @domain.Clear
    Some(@json.Json::String(value)) => @domain.SetTo(value)
    Some(_) => {
      self.fail_type("\{key} must be a string")
      @domain.Keep
    }
  }
}

///|
/// A nullable number patch field: absent keeps, explicit null clears, a
/// positive finite number sets.
fn ArgReader::number_change(
  self : ArgReader,
  key : String,
) -> @domain.FieldChange[Double] {
  self.seen.insert(key)
  match self.fields.get(key) {
    None => @domain.Keep
    Some(@json.Json::Null) => @domain.Clear
    Some(@json.Json::Number(value, ..)) =>
      if @domain.valid_minimum(value) {
        @domain.SetTo(value)
      } else {
        self.fail_value("\{key} must be a positive number")
        @domain.Keep
      }
    Some(_) => {
      self.fail_type("\{key} must be a number")
      @domain.Keep
    }
  }
}

///|
/// An array of `{path, content}` file upserts. Missing is empty; explicit null
/// and non-arrays are type errors. `content` must be a present string (empty is
/// allowed); `path` is validated later with the whole patch.
fn ArgReader::env_files(
  self : ArgReader,
  key : String,
) -> Array[@domain.EnvFile] {
  self.seen.insert(key)
  match self.fields.get(key) {
    None => []
    Some(@json.Json::Array(items)) => {
      let files : Array[@domain.EnvFile] = []
      for item in items {
        match item {
          @json.Json::Object(fields) => {
            let mut path = ""
            let mut content = ""
            let mut has_path = false
            let mut has_content = false
            for nested_key, value in fields {
              match nested_key {
                "path" => {
                  has_path = true
                  match value {
                    @json.Json::String(text) => path = text
                    _ => self.fail_type("env file path must be a string")
                  }
                }
                "content" => {
                  has_content = true
                  match value {
                    @json.Json::String(text) => content = text
                    _ => self.fail_type("env file content must be a string")
                  }
                }
                _ =>
                  self.fail_type(
                    "unknown field \{quote(nested_key)} in env file",
                  )
              }
            }
            if !has_path {
              self.fail_type("env file path is required")
            }
            if !has_content {
              self.fail_type("env file content is required")
            }
            let file : @domain.EnvFile = { path, content }
            files.push(file)
          }
          _ => self.fail_type("\{key} must be an array of objects")
        }
      }
      files
    }
    Some(@json.Json::Null) => {
      self.fail_type("\{key} must be an array")
      []
    }
    Some(_) => {
      self.fail_type("\{key} must be an array")
      []
    }
  }
}

///|
/// An array of env path strings to remove. Missing is empty; explicit null and
/// non-arrays are type errors.
fn ArgReader::path_list(self : ArgReader, key : String) -> Array[String] {
  self.seen.insert(key)
  match self.fields.get(key) {
    None => []
    Some(@json.Json::Array(items)) => {
      let paths : Array[String] = []
      for item in items {
        match item {
          @json.Json::String(text) => paths.push(text)
          _ => self.fail_type("\{key} must be an array of strings")
        }
      }
      paths
    }
    Some(@json.Json::Null) => {
      self.fail_type("\{key} must be an array")
      []
    }
    Some(_) => {
      self.fail_type("\{key} must be an array")
      []
    }
  }
}
