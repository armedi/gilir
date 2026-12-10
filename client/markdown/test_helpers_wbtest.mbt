///|
/// Shared white-box helpers for the Markdown test suites.

///|
fn count_occurrences(haystack : String, needle : String) -> Int {
  if needle.length() == 0 {
    return 0
  }
  let mut count = 0
  let mut index = 0
  while index + needle.length() <= haystack.length() {
    if haystack[index:index + needle.length()].to_owned() == needle {
      count = count + 1
      index = index + needle.length()
    } else {
      index = index + 1
    }
  }
  count
}
