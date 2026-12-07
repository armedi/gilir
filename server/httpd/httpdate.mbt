///|
/// HTTP date formatting and parsing for `Last-Modified` and the conditional
/// request headers. Only the preferred IMF-fixdate spelling is emitted, and
/// only it is understood: Go's `http.ParseTime` also accepts the obsolete
/// RFC 850 and asctime forms, but a client that sends those is rare enough
/// that treating the value as unparseable (and so ignoring the precondition)
/// is a safe, deliberately smaller surface.

///|
/// `Tue, 15 Nov 1994 08:12:31 GMT` for a Unix timestamp in seconds.
pub fn format_http_date(seconds : Int64) -> String {
  let days = floor_div(seconds, 86400L)
  let rem = seconds - days * 86400L
  let hour = rem / 3600L
  let minute = (rem % 3600L) / 60L
  let second = rem % 60L
  let weekday = weekday_name(days)
  let (year, month, day) = civil_from_days(days)
  "\{weekday}, \{pad2(day)} \{month} \{pad4(year)} " +
  "\{pad2(hour)}:\{pad2(minute)}:\{pad2(second)} GMT"
}

///|
/// Parse an IMF-fixdate value back to Unix seconds, or `None` when the text is
/// not in that exact shape.
pub fn parse_http_date(text : String) -> Int64? {
  let value = text.trim()
  // "Sun, 06 Nov 1994 08:49:37 GMT" is 29 characters.
  guard value.length() == 29 else { return None }
  guard value.get_char(3) is Some(',') && value.get_char(4) is Some(' ') else { return None }
  guard is_weekday(value[:3].to_owned()) else { return None }
  let day = match decimal(value[5:7]) {
    Some(n) => n
    None => return None
  }
  guard value.get_char(7) is Some(' ') else { return None }
  let month = match month_number(value[8:11].to_owned()) {
    Some(n) => n
    None => return None
  }
  guard value.get_char(11) is Some(' ') else { return None }
  let year = match decimal(value[12:16]) {
    Some(n) => n
    None => return None
  }
  guard value.get_char(16) is Some(' ') else { return None }
  let hour = match decimal(value[17:19]) {
    Some(n) => n
    None => return None
  }
  guard value.get_char(19) is Some(':') else { return None }
  let minute = match decimal(value[20:22]) {
    Some(n) => n
    None => return None
  }
  guard value.get_char(22) is Some(':') else { return None }
  let second = match decimal(value[23:25]) {
    Some(n) => n
    None => return None
  }
  guard value.get_char(25) is Some(' ') && value[26:].to_owned() == "GMT" else {
    return None
  }
  guard day >= 1 && day <= 31 && hour < 24 && minute < 60 && second < 60 else {
    return None
  }
  let days = days_from_civil(year, month, day)
  Some(days * 86400L + hour * 3600L + minute * 60L + second)
}

///|
fn decimal(text : StringView) -> Int64? {
  if text.length() == 0 {
    return None
  }
  let mut value = 0L
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if ch < '0' || ch > '9' {
      return None
    }
    value = value * 10L + (ch.to_int() - '0').to_int64()
  }
  Some(value)
}

///|
fn is_weekday(text : String) -> Bool {
  match text {
    "Mon" | "Tue" | "Wed" | "Thu" | "Fri" | "Sat" | "Sun" => true
    _ => false
  }
}

///|
fn weekday_name(days : Int64) -> String {
  // 1970-01-01 was a Thursday.
  match mod_positive(days + 4L, 7L) {
    0 => "Sun"
    1 => "Mon"
    2 => "Tue"
    3 => "Wed"
    4 => "Thu"
    5 => "Fri"
    _ => "Sat"
  }
}

///|
fn month_number(text : String) -> Int64? {
  match text {
    "Jan" => Some(1L)
    "Feb" => Some(2L)
    "Mar" => Some(3L)
    "Apr" => Some(4L)
    "May" => Some(5L)
    "Jun" => Some(6L)
    "Jul" => Some(7L)
    "Aug" => Some(8L)
    "Sep" => Some(9L)
    "Oct" => Some(10L)
    "Nov" => Some(11L)
    "Dec" => Some(12L)
    _ => None
  }
}

///|
fn month_name(month : Int64) -> String {
  match month {
    1 => "Jan"
    2 => "Feb"
    3 => "Mar"
    4 => "Apr"
    5 => "May"
    6 => "Jun"
    7 => "Jul"
    8 => "Aug"
    9 => "Sep"
    10 => "Oct"
    11 => "Nov"
    _ => "Dec"
  }
}

///|
fn pad2(value : Int64) -> String {
  if value < 10L {
    "0" + value.to_string()
  } else {
    value.to_string()
  }
}

///|
fn pad4(value : Int64) -> String {
  if value < 10L {
    "000" + value.to_string()
  } else if value < 100L {
    "00" + value.to_string()
  } else if value < 1000L {
    "0" + value.to_string()
  } else {
    value.to_string()
  }
}

///|
fn mod_positive(value : Int64, modulus : Int64) -> Int64 {
  let remainder = value % modulus
  if remainder < 0L {
    remainder + modulus
  } else {
    remainder
  }
}

///|
fn floor_div(value : Int64, divisor : Int64) -> Int64 {
  let quotient = value / divisor
  let remainder = value % divisor
  if remainder != 0L && (remainder < 0L) != (divisor < 0L) {
    quotient - 1L
  } else {
    quotient
  }
}

///|
/// Days since 1970-01-01 for a civil date (Howard Hinnant's algorithm).
fn days_from_civil(year : Int64, month : Int64, day : Int64) -> Int64 {
  let adjust = if month <= 2L { 1L } else { 0L }
  let year = year - adjust
  let era = floor_div(year, 400L)
  let year_of_era = year - era * 400L
  let month_index = if month > 2L {
    month - 3L
  } else {
    month + 9L
  }
  let day_of_year = (153L * month_index + 2L) / 5L + day - 1L
  let day_of_era = year_of_era * 365L + year_of_era / 4L - year_of_era / 100L +
    day_of_year
  era * 146097L + day_of_era - 719468L
}

///|
fn civil_from_days(days : Int64) -> (Int64, String, Int64) {
  let z = days + 719468L
  let era = floor_div(z, 146097L)
  let day_of_era = z - era * 146097L
  let year_of_era = (day_of_era - day_of_era / 1460L + day_of_era / 36524L -
    day_of_era / 146096L) / 365L
  let year = year_of_era + era * 400L
  let day_of_year = day_of_era - (365L * year_of_era + year_of_era / 4L -
    year_of_era / 100L)
  let month_index = (5L * day_of_year + 2L) / 153L
  let day = day_of_year - (153L * month_index + 2L) / 5L + 1L
  let month = if month_index < 10L {
    month_index + 3L
  } else {
    month_index - 9L
  }
  let year = if month <= 2L { year + 1L } else { year }
  (year, month_name(month), day)
}
