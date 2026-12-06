///|
/// GFM pipe tables.
///
/// cmark only recognises a table when every row starts with `|`, while GFM (and
/// therefore main) also accepts tables whose rows have no leading pipe, such as
/// `a | b` over `--- | ---`. The detection and cell splitting below follow
/// marked's own table tokenizer, and the cells are inline-parsed on their own so
/// emphasis, code, links and raw HTML inside a cell behave as they do on a line
/// of a paragraph.

///|
priv struct TableSpec {
  /// Index of the header line in the run.
  start : Int
  aligns : Array[String?]
  header : Array[String]
  rows : Array[Array[String]]
}

///|
/// Split a line into table cells: pipes escaped with a backslash do not split,
/// a pipe inside a code span still does, a blank first or last cell is dropped,
/// and the result is truncated or padded to `count` when given.
fn split_row(line : String, count : Int?) -> Array[String] {
  let cells : Array[String] = []
  let current = StringBuilder()
  let mut index = 0
  while index < line.length() {
    let c = line.get_char(index).unwrap_or(' ')
    if c == '|' {
      let mut slashes = 0
      let mut back = index - 1
      while back >= 0 && line.get_char(back) == Some('\\') {
        slashes = slashes + 1
        back = back - 1
      }
      if slashes % 2 == 1 {
        current.write_char('|')
        index = index + 1
        continue
      }
      cells.push(current.to_string())
      current.reset()
      index = index + 1
      continue
    }
    current.write_char(c)
    index = index + 1
  }
  cells.push(current.to_string())
  let result : Array[String] = []
  let mut start = 0
  if cells.length() > 0 && truncate_js(cells[0]).length() == 0 {
    start = 1
  }
  let mut end = cells.length()
  if end > start && truncate_js(cells[end - 1]).length() == 0 {
    end = end - 1
  }
  if start < end {
    let mut position = start
    while position < end {
      result.push(unescape_pipe(truncate_js(cells[position])))
      position = position + 1
    }
  }
  match count {
    Some(want) =>
      if result.length() > want {
        while result.length() > want {
          let _ = result.pop()
        }
      } else {
        while result.length() < want {
          result.push("")
        }
      }
    None => ()
  }
  result
}

///|
fn unescape_pipe(cell : String) -> String {
  let out = StringBuilder()
  let mut index = 0
  while index < cell.length() {
    if cell.get_char(index) == Some('\\') && cell.get_char(index + 1) == Some('|') {
      out.write_char('|')
      index = index + 2
      continue
    }
    match cell.get_char(index) {
      Some(c) => out.write_char(c)
      None => ()
    }
    index = index + 1
  }
  out.to_string()
}

///|
/// The delimiter row's cells: leading spaces, one leading pipe and a trailing
/// `|` are dropped, then every pipe separates.
fn delim_cells(line : String) -> Array[String] {
  let mut start = 0
  while start < line.length() {
    match line.get_char(start) {
      Some(c) if c == ' ' || c == '\t' => start = start + 1
      _ => break
    }
  }
  let mut end = line.length()
  while end > start {
    match line.get_char(end - 1) {
      Some(c) if c == ' ' || c == '\t' => end = end - 1
      _ => break
    }
  }
  if start < end && line.get_char(start) == Some('|') {
    start = start + 1
  }
  if end > start && line.get_char(end - 1) == Some('|') {
    end = end - 1
  }
  let text = line[start:end].to_owned()
  let cells : Array[String] = []
  let cell = StringBuilder()
  for c in text {
    if c == '|' {
      cells.push(cell.to_string())
      cell.reset()
    } else {
      cell.write_char(c)
    }
  }
  cells.push(cell.to_string())
  cells
}

///|
/// `^ *-+: *$`, `^ *:-+: *$` or `^ *:-+ *$` decide right, center and left.
fn align_of(cell : String) -> String? {
  let mut start = 0
  let mut end = cell.length()
  while start < end {
    match cell.get_char(start) {
      Some(c) if c == ' ' || c == '\t' => start = start + 1
      _ => break
    }
  }
  while end > start {
    match cell.get_char(end - 1) {
      Some(c) if c == ' ' || c == '\t' => end = end - 1
      _ => break
    }
  }
  let mut left_colon = false
  if start < end && cell.get_char(start) == Some(':') {
    left_colon = true
    start = start + 1
  }
  let mut right_colon = false
  if end > start && cell.get_char(end - 1) == Some(':') {
    right_colon = true
    end = end - 1
  }
  if start >= end {
    return None
  }
  let mut index = start
  while index < end {
    if cell.get_char(index) != Some('-') {
      return None
    }
    index = index + 1
  }
  match (left_colon, right_colon) {
    (true, true) => Some("center")
    (true, false) => Some("left")
    (false, true) => Some("right")
    (false, false) => None
  }
}

///|
/// Whether a line is a valid delimiter row: dashes with optional colons,
/// separated by pipes, with at least one `:` or `|`.
fn is_delimiter_row(line : String) -> Bool {
  let mut start = 0
  while start < line.length() {
    match line.get_char(start) {
      Some(c) if c == ' ' || c == '\t' => start = start + 1
      _ => break
    }
  }
  let mut end = line.length()
  while end > start {
    match line.get_char(end - 1) {
      Some(c) if c == ' ' || c == '\t' => end = end - 1
      _ => break
    }
  }
  if start >= end {
    return false
  }
  let cells = delim_cells(line[start:end].to_owned())
  if cells.length() == 0 {
    return false
  }
  let mut marker = false
  for cell in cells {
    let mut i = 0
    let mut j = cell.length()
    while i < j {
      match cell.get_char(i) {
        Some(c) if c == ' ' => i = i + 1
        _ => break
      }
    }
    while j > i {
      match cell.get_char(j - 1) {
        Some(c) if c == ' ' => j = j - 1
        _ => break
      }
    }
    if i < j && cell.get_char(i) == Some(':') {
      marker = true
      i = i + 1
    }
    if j > i && cell.get_char(j - 1) == Some(':') {
      marker = true
      j = j - 1
    }
    if i >= j {
      return false
    }
    let mut k = i
    while k < j {
      if cell.get_char(k) != Some('-') {
        return false
      }
      k = k + 1
    }
  }
  marker || line.contains("|")
}

///|
/// Find the first GFM table in a run of source lines.
fn find_table(lines : Array[String]) -> TableSpec? {
  let mut index = 0
  while index + 1 < lines.length() {
    let header = lines[index]
    let delimiter = lines[index + 1]
    let header_ok = header.length() > 0 && !is_js_space(header.get_char(0).unwrap_or(' '))
    if header_ok &&
      is_delimiter_row(delimiter) &&
      split_row(header, None).length() == delim_cells(strip_delimiter(delimiter)).length() {
      let header_cells = split_row(header, None)
      let align_cells = delim_cells(strip_delimiter(delimiter))
      let aligns : Array[String?] = []
      for cell in align_cells {
        aligns.push(align_of(cell))
      }
      let rows : Array[Array[String]] = []
      let mut row_index = index + 2
      while row_index < lines.length() {
        rows.push(split_row(lines[row_index], Some(header_cells.length())))
        row_index = row_index + 1
      }
      return Some({ start: index, aligns, header: header_cells, rows })
    }
    index = index + 1
  }
  None
}

///|
/// `line.replace(/^\||\| *$/g, "")` — the delimiter row without its outer
/// pipes, which is what marked splits on.
fn strip_delimiter(line : String) -> String {
  let mut start = 0
  let mut end = line.length()
  if start < end && line.get_char(start) == Some('|') {
    start = start + 1
  }
  if end > start && line.get_char(end - 1) == Some('|') {
    end = end - 1
    while end > start {
      match line.get_char(end - 1) {
        Some(c) if c == ' ' => end = end - 1
        _ => break
      }
    }
  }
  line[start:end].to_owned()
}
