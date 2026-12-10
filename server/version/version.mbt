///|
/// The release version stamped into a binary by `scripts/stamp_version.sh`,
/// which the release workflow runs before building. It is empty in a committed
/// tree, so a plain `moon build` is a local build rather than a release.
///
/// `self-update` gates on this stamp, not on the display string: only a
/// linker-stamped release may replace itself, and a local build must say so
/// instead of pretending to be the version its source happened to carry.
pub const STAMP : String = ""

///|
/// The label of a build that carries no release stamp, mirroring main's
/// `devVersion`. `gilir --version` prints it, so a locally built binary can
/// never be mistaken for a published release.
pub const DEV : String = "dev"

///|
/// The display form of a stamp: one leading `v` removed, and `dev` when the
/// build is unstamped. Release tags carry the `v` and binaries do not.
pub fn display_for(stamp : String) -> String {
  if stamp.length() == 0 {
    return DEV
  }
  if stamp.has_prefix("v") {
    return stamp[1:].to_owned()
  }
  stamp
}

///|
/// The version this binary reports and the release stamp it was built with,
/// like main's `cli.BuildVersion`. The stamp is empty for every build that did
/// not run `scripts/stamp_version.sh`.
pub fn build_version() -> (String, String) {
  let stamped = if STAMP.has_prefix("v") {
    STAMP[1:].to_owned()
  } else {
    STAMP
  }
  (display_for(STAMP), stamped)
}
