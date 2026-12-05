///|
/// The single gilir version string. `scripts/stamp_version.sh` rewrites this
/// from the release tag, and both `gilir --version` and `self-update` read it,
/// so a released binary can never disagree with its own tag.
pub const VERSION : String = "0.5.0"
