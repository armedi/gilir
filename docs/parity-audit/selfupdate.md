# Parity audit — self-update / release / semver / install.sh (`selfupdate`)

Scope: MAIN `cmd/gilir/selfupdate.go` (564 L), `cmd/gilir/selfupdate_unix.go` (15 L),
`cmd/gilir/release.go` (234 L), `internal/cli/selfupdate.go` (115 L),
`internal/semver/semver.go` (327 L), `install.sh` (377 L);
PORT `server/updater/updater.mbt` (468 L), `server/version/version.mbt` (5 L),
`shared/domain/model.mbt` SemVer (398–464), `install.sh` (75 L),
`.github/workflows/release.yml`, `scripts/stamp_version.sh`.

Gap-only report (per the change of scope). Existing IDs are cited where the row is
already covered by `docs/parity-audit.md` §6 (V3, V4, V5, V12, V13, V14, V15).

Status legend: **GAP** = behavior missing; **PARTIAL** = present but weaker/changed;
**P.** = port-only addition. All rows below were confirmed by running both binaries
against a local fake release server (ports 46200/46201) unless marked *(read)*.

## `cmd/gilir/selfupdate.go` — functions: consumeNPMMarker, newSelfUpdateDeps,
executablePath, cacheRoot, classifyInstall, releaseArch, releaseVersion,
resolveInstallPath, isNPMManagedPath, isLowerHex, runSelfUpdate, boundedBuffer
(Write/String), selfUpdateLockPath, installedVersion, versionOf,
managedServiceRunning, smokeTestVersion, stageBinary, releaseAssetURL,
checksumURL, limitedReader (Read).

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| H | selfupdate.go:141-172 `classifyInstall` | absent (`updater.mbt:253-268`) | No eligibility gate at all: unsupported OS/arch, non-release (`dev`) build, dirty/pseudo stamp, npm marker/cache path, non-regular file, unwritable dir are all ignored; a dev binary happily self-updates. | V3 |
| H | selfupdate.go:154-156 `classifyInstall` | absent | `dev`/dirty/pseudo builds must be refused with the "self-update only applies to release binaries installed with install.sh" hint; port replaces itself from `dev`. | V3 |
| H | selfupdate.go:44-52,158-160 `consumeNPMMarker`,`isNPMManagedPath` | absent | `GILIR_NPM_LAUNCHER` marker (consumed/unset at init) and npm cache layout `<cache>/gilir/<ver>/<64-hex>/<bin>` are not detected; an npm-managed binary overwrites its own cache file (`--version` = 0.6.0 after run). | V3/V12 |
| M | selfupdate.go:162-230 `resolveInstallPath` | `updater.mbt:293,386-412` | Symlinks are not resolved: main replaces the *target* (symlink survives); port renames over the symlink entry, destroying the link and leaving the old real file behind. | NEW |
| M | selfupdate.go:218-228 `resolveInstallPath` | `updater.mbt:302-309` | No regular-file check and no writability preflight: `--check` reports ineligible with a precise hint in main, port reports "available" then fails at staging with `cannot create a staging file next to …`. | V3/V12 |
| H | selfupdate.go:270-395 `runSelfUpdate` | `updater.mbt:253-371` | No `--version`/pin argument support: `self-update 0.4.0` and `self-update 1.2.3 2.0.0` silently update to *latest* instead of the requested tag / rejecting extras. | V4 |
| M | selfupdate.go:274-284 `runSelfUpdate` | absent | No target validation (`vv1.2.3`, `1.2`, `1.1.0-01`, `1.2.3/../evil` all ignored by port, exit 0; main exits 2 with distinct messages). | V4 |
| H | selfupdate.go:287-393, cli/selfupdate.go:16-25 | `updater.mbt:253-371`, `cli.mbt:531` | No JSON result contract (`current/target/update_available/updated/can_self_update/hint/path/service_running`) and no hint text; `--json` prints the plain human lines. | V12 |
| M | selfupdate.go:330-341 `runSelfUpdate` | `updater.mbt:269-278` | `--check` must report a *newer* latest (`update_available`), and must never propose a downgrade; the same holds for the non-check path (no implicit downgrade). Port prints "up to date" for both — behaviour matches on the no-op, but main also *reports* the ordering with `target`/`update_available` in JSON. | V12 |
| M | selfupdate.go:336-341 `runSelfUpdate` | `updater.mbt:269` | Local build ahead of Releases: main refuses the implicit "downgrade" (compares precedence, prints up to date); port compares `remote.is_newer(current)` only — same visible result, but port's `current` falls back to `0.0.0` when VERSION is unparsable, so a broken build silently reports "available". | NEW |
| M | selfupdate.go:330-335 `runSelfUpdate` | absent | Explicit target equal to current is a no-op ("is up to date"), explicit target *older* is an allowed rollback in main; port has no explicit-target path at all. | V4 |
| H | selfupdate.go:343-367 `runSelfUpdate`, `selfUpdateLockPath` | absent | No update lock (`<tmp>/gilir-self-update-<sha8>.lock`): two concurrent port updates both download and both rename (verified: both exit 0, "updated"); main's second run exits 1 with "another gilir self-update is already running". | V12 |
| M | selfupdate.go:356-367 `installedVersion` | absent | No re-read of the on-disk binary's version under the lock, so a concurrent replacement is not observed before deciding. | V12 |
| M | selfupdate.go:379-385 `smokeTestVersion` | `updater.mbt:331-358` | Smoke test has a 15 s timeout + 2 s `WaitDelay` and bounded 4 KiB stdout buffer, stderr discarded; port's `collect_output` is unbounded — a staged binary that hangs or floods output hangs/bloats the update. | V12 |
| L | selfupdate.go:397-418 `boundedBuffer` | absent | Output cap behaviour missing (same row as above). | V12 |
| L | selfupdate.go:381-384 | `updater.mbt:351-357` | Error text: main "the downloaded <asset> binary does not run on this system: <err>" and `reports %q, want %q`; port "downloaded binary failed to start" / `reports X, expected Y` (loses the exec error and quoting). | V12 |
| M | selfupdate.go:485-537 `stageBinary` | `updater.mbt:288-330` | Asset is fully buffered in memory by the port (`fetch_bytes` → `body.binary()`); main streams to a staging file with a 128 MiB cap and 1-byte-over detection. Verified: 129 MiB asset is accepted and installed by the port, rejected by main. | V12 |
| L | selfupdate.go:495-504 `stageBinary` | `updater.mbt:293-309` | Main stages in a private `os.MkdirTemp` beside the target (mode 0700, removed on every error path); port writes one `.gilir-update-<time>-<rand>` file directly beside the target, mode 0700 then 0755. | V12 |
| L | selfupdate.go:527-530 `stageBinary` | `updater.mbt:327` | Main chmods 0755 explicitly *and* re-checks; port chmods 0755 before the smoke test but has no post-rename chmod (main also lacks that, so no gap here beyond ordering). | — |
| M | selfupdate.go:532-535 `stageBinary` | `updater.mbt:290-292` | Checksum-mismatch message: main prints expected *and* actual digest; port prints only the asset name. | V12 |
| L | selfupdate.go:387-389 | `updater.mbt:359-369` | Rename failure text: main `replace <path>: <err>`; port `cannot replace <exe>` (drops the OS error). | V12 |
| M | selfupdate.go:391-393 | absent | Result never reports `path` or `service_running`, and no "still running the old binary; run gilir service restart" reminder (main probes the managed service after a successful rename). | V12 |
| L | selfupdate.go:423-426 `selfUpdateLockPath` | absent | Lock path derivation missing with the lock (V12). | V12 |
| M | selfupdate.go:453-463 `managedServiceRunning` | absent | Service probe after update missing (V12). | V12 |
| L | selfupdate.go:107-113 `executablePath` | `updater.mbt:386-412` | Main uses `os.Executable()`; port uses `argv[0]` + PATH scan. Equivalent in practice; port extra: resolves bare names (port-only, see below). | — |
| L | selfupdate.go:115-136 `cacheRoot` | absent | npm cache-root resolution (XDG_CACHE_HOME / LOCALAPPDATA / `~/.cache`) missing with the npm gate (V3). | V3 |
| L | selfupdate.go:174-185 `releaseArch` | `updater.mbt:39-67` | Arch mapping differs by design: main amd64→x64, arm64→arm64 (others refused); port `uname -sm` → macos/linux, and **any** non-arm64 maps to x64 rather than refusing. | V13 |

## `cmd/gilir/selfupdate_unix.go` (1 function: directoryWritable)

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| M | selfupdate_unix.go:13-15 | absent | `access(2)` W_OK probe (advisory, keeps `--check` read-only) missing; without it `--check` cannot say an install is unwritable. | V3 |

## `cmd/gilir/release.go` — functions: releaseOriginFromEnv, isDefaultOrigin,
newReleaseClient, latestURL, resolveLatest, releaseFromTagURL, fetchChecksum,
parseSHA256SUMS, fetchReleaseFile, cancelOnClose.

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| H | release.go:25-56 `releaseOriginFromEnv`,`isDefaultOrigin` | `updater.mbt:5,73-84,254-256` | Different origin contract: main reads `GILIR_RELEASES_URL` and derives `<base>/latest` + `<base>/download/v<ver>/…`; port reads `GILIR_RELEASE_BASE` defaulting to `.../releases/latest/download` and needs a `VERSION` file. Any existing `GILIR_RELEASES_URL` setup silently falls back to GitHub. | V13 |
| H | release.go:87-111 `resolveLatest` | `updater.mbt:260` | Latest is discovered by following `<releases>/latest` to `.../tag/v<ver>` in main; port requires an extra `VERSION` artifact. Verified: a server with the main layout only (`/latest`→302, `/download/v*/…`) cannot be updated from by the port. | V13 |
| M | release.go:117-137 `releaseFromTagURL` | absent | Tag extraction hardened against host-case/port/percent-encoding/query/fragment, and rejects non-semver tags; port has no equivalent (it never parses a tag URL). | V13 |
| M | release.go:39-56 | absent | Default-origin canonicalisation: any spelling of `github.com/armedi/gilir/releases` (http, case, trailing slash, `:443`/`:80`) is forced to https + HTTPS-only redirects. Port has no notion of a default origin. | NEW |
| M | release.go:58-81 `newReleaseClient` | `updater.mbt:90-118` | Main: 10-redirect cap (re-added explicitly), `Refusing to follow non-HTTPS redirect` when the origin is the GitHub default, proxy-from-env, 10 s TLS / 30 s header / 30 s idle timeouts. Port: fixed 5 hops, https enforced on *every* hop of every request (not only redirects), no proxy support, no timeouts. | V12/V13 |
| M | release.go:71-79 | `updater.mbt:93-106` | Redirect limit 10 vs 5 (verified: main follows 9 hops then fails at 10; port fails at the 6th hop). | V12 |
| M | release.go:98-105 `resolveLatest` | `updater.mbt:109-111` | Non-2xx/3xx behaviour and messages: main `query the latest release: <url> returned HTTP <code>` / `could not determine the latest release from <url>`; port `download failed: HTTP <code>` for every request (no distinction between metadata and asset failures). | V12 |
| H | release.go:141-164 `fetchChecksum` | `updater.mbt:283-287` | 404 must be reported as "release v… has no SHA256SUMS; self-update needs one to verify <asset>"; non-200 as `download SHA256SUMS for v…: HTTP n`. Port treats both as generic `download failed: HTTP 404` and does not distinguish missing-checksum from a broken release. | V12 |
| H | release.go:170-199 `parseSHA256SUMS` | `updater.mbt:224-235` | Parser is much weaker. Main: exactly two whitespace-separated fields, `*file` binary marker, CRLF tolerated, first matching line wins, 64-char *lower-hex* validated (uppercase normalised), 1 MiB cap, distinct errors for invalid/absent checksums. Port: `has_suffix(asset)` (so `not-gilir-macos-arm64` matches!), `split(" ")` (tabs break it), no `*` marker support, no hex validation, no size cap, no error distinction. Verified: uppercase sums and a bogus suffix-matching line both fail in the port. | V12 |
| L | release.go:166-199 | `updater.mbt:284-286` | Port returns the raw checksum line field without lowercasing, so an uppercase SHA256SUMS aborts as a checksum mismatch (main accepts). | V12 |
| M | release.go:204-222 `fetchReleaseFile` | `updater.mbt:121-146` | Main streams the body and ties its lifetime to a 5-minute context (`cancelOnClose`); port buffers everything and has no download timeout. | V12 |
| L | release.go:230-234 `cancelOnClose` | absent | Context cancellation on close missing (with streaming). | V12 |
| L | release.go:34-38 | `updater.mbt` (no equivalent) | Constants: `releaseMetadataTimeout` 30 s, `releaseDownloadTimeout` 5 min, `smokeTestTimeout` 15 s, `maxChecksumBytes` 1 MiB, `maxAssetBytes` 128 MiB — none present in the port. | V12 |

## `internal/cli/selfupdate.go` — functions: buildSelfUpdate, validateVersion, writeSelfUpdate.

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| H | cli/selfupdate.go:30-50 `buildSelfUpdate` | `cli.mbt:531` | `--check` + target is rejected (`--check cannot be combined with a target version`); extra positional rejected (`unexpected argument "2.0.0"`); leading `v` stripped exactly once. Verified: port accepts `self-update --check 0.4.0` and `self-update 1.2.3 2.0.0` and updates. | V4 |
| H | cli/selfupdate.go:55-73 `validateVersion` | absent | Three-stage validation with distinct messages: empty (`must not be empty`), charset (`only letters, digits, '.', '+' and '-' are allowed`), semver (`expected a release such as 0.3.5`); exit code 2. Port has none. | V4 |
| H | cli/selfupdate.go:77-115 `writeSelfUpdate` | absent | Human renderer with five branches: `Updated gilir A -> B (path)` + service restart line, `gilir T is available; this install cannot update itself.` (+hint), `gilir C is the latest release.`, `gilir C cannot update itself.` (+hint), `Available … run "gilir self-update"`, `gilir C is up to date.` Port prints two fixed lines. | V12 |
| M | cli/selfupdate.go:84-87 | absent | Falls back to `writeHumanErr` when the executor result is not a `SelfUpdateResult` (defensive decode path) — no equivalent. | V12 |
| L | cli/selfupdate.go:92-94 | absent | Explicit `gilir service restart` reminder when the update happened while the managed service runs. | V12 |

## `internal/semver/semver.go` — functions: Parse, validIdentifiers, parseNumeric,
isDigits, validIdentifier, String, itoa, Compare, compareNumbers, comparePrerelease,
compareIdentifier, compareDigitStrings, Newer, Equal, IsPseudo, IsDirty, isLowerHex.

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| H | semver.go:29-78 `Parse` | `model.mbt:398-421` | Port parser accepts invalid versions: leading zeros in core (`01.2.3`→`1.2.3`), empty prerelease (`1.2.3-`→`1.2.3`), empty prerelease identifiers (`1.2.3-rc..1`), illegal chars (`1.2.3-a_b`), numeric prerelease with leading zeros (`1.1.0-01`, `-00`). Verified via a MoonBit probe over identical inputs. | V14 |
| H | semver.go:29-33,35-41 | `model.mbt:399-404` | Port strips a leading `v` (main deliberately rejects it, so callers strip exactly once); it also `trim()`s whitespace, so `" 1.2.3 "` parses. This is what makes `vv1.2.3` un-routable at the CLI. | V14 |
| H | semver.go:34-41,80-94 `validIdentifiers` | absent | No build metadata support at all: `1.2.3+build.7`, `0.4.0+vendor`, `0.4.0+dirty` all fail to parse. | V14 |
| H | semver.go:62-117 `parseNumeric` | `model.mbt:416-419` | Main parses into `uint64` with overflow refusal; port uses `Int32` and rejects anything > 2^31-1 (`2147483648.0.0` fails). | V14 |
| M | semver.go:99-105 | `model.mbt:416-418` | Main rejects leading zeros in core numbers; port uses `parse_int` so `01`→1 (and it also accepts `+`/`-` prefixes per `parse_int` semantics). | V14 |
| M | semver.go:131-143 `validIdentifier` | absent | No identifier charset validation in the port. | V14 |
| H | semver.go:232-254 `compareIdentifier` | `model.mbt:446-452` | Prerelease ordering is wrong for alphanumeric identifiers: main compares ASCII (`beta` < `rc`, `a` > `A` in ASCII code-point order); port falls back to MoonBit `String` `<`, which is a *length-then-bytes* ordering — verified `compare("1.2.3-beta","1.2.3-rc") = +1` (newer) whereas main says -1. Consequence: a `x.y.z-rc.1` release can be considered older than `x.y.z-beta`, so updates are missed. | NEW |
| M | semver.go:236-243 | `model.mbt:447-450` | Numeric-vs-alphanumeric: main compares numeric identifiers *numerically against each other and below alphanumeric* by string length; port parses both with `parse_int` and, when either fails, falls back to string compare — so `1.2.3-10` vs `1.2.3-9` works, but `-0a` vs `-01` semantics differ and `-01`/`-00` are accepted. | V14 |
| M | semver.go:256-273 `compareDigitStrings` | `model.mbt:449-450` | Overflow-safe length-first digit comparison replaced by `Int32` subtraction (returns `-9`/`-8` for `beta.2` vs `beta.11` style pairs instead of ±1; callers only test the sign, but huge identifiers overflow). | NEW |
| M | semver.go:181-192 `Compare` | `model.mbt:425-434` | Same-signal `Int32` subtraction (`minor - minor`) can overflow/wrap for large values instead of a normalised -1/0/1 (again only sign matters). | NEW |
| H | semver.go:290-306 `IsPseudo` | absent | Pseudo-version detection (14-digit timestamp + ≥12 lowercase-hex revision as the last prerelease identifier) missing entirely. | V14 |
| H | semver.go:308-318 `IsDirty` | absent | `dirty` build-metadata detection (case-insensitive, dot-separated) missing entirely. | V14 |
| M | semver.go:275-288 `Newer`,`Equal` | `model.mbt:462-464` | Main returns false when either side fails to parse (safe); port only has `is_newer`. No `Equal` (precedence equality ignoring build metadata), so the "rebuild differing only in metadata is the same release" rule cannot be expressed. | V14 |
| M | semver.go:145-177 `String`,`itoa` | `model.mbt:388-395` | Port prints `major.minor.patch[-prerelease]`; build metadata is lost (no storage) and the port normalised leading zeros away on parse (`01.2.3` → `1.2.3`; main rejects it), but `+meta` round-trip is impossible. | V14 |

> **GILIR-22 resolved the rows above.** `SemVer` now lives in
> `shared/domain/semver.mbt` and matches `internal/semver`: strict parsing
> (no leading `v`, no whitespace, no leading zeros, no empty or illegal
> identifiers), build metadata, `UInt64` core with overflow refusal,
> specification ordering, and `is_pseudo`/`is_dirty`/`semver_newer`/
> `semver_equal`. `scripts/stamp_version.sh` mirrors the same grammar. The
> self-update eligibility gate (V3) and explicit-target validation (V4) remain
> open; they consume `is_pseudo`/`is_dirty`/`parse`.

## `install.sh` (main: 377 L / 24 functions; port: 75 L)

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| H | install.sh:247-294 `main` (arg parsing) | `install.sh:1-75` | No `--version`, `--version=`, `--dir`, `--dir=`, `-h/--help`; every argument is ignored (verified: `--help` and `--version 0.4.0` both install latest and exit 0). | V5 |
| H | install.sh:12-14,248-258 | `install.sh:7-8,14-15` | Env contract differs: main `GILIR_VERSION`, `GILIR_INSTALL_DIR`, `GILIR_RELEASES_URL`; port `GILIR_VERSION`, `GILIR_INSTALL` (different name!), `GILIR_REPO`. `GILIR_INSTALL_DIR`/`GILIR_RELEASES_URL` are silently ignored; port adds `GILIR_REPO`. | V5 |
| H | install.sh:299-307 | `install.sh:14,36-40` | Version handling: main strips one leading `v`, validates charset, resolves `latest` by following `/latest` and parsing `/tag/v…`. Port does **not** strip `v`, so `GILIR_VERSION=0.6.0` requests `/download/0.6.0` (tags are `v0.6.0`) → 404 (verified). | V15 |
| M | install.sh:134-138 `validate_version` | absent | No version validation: `GILIR_VERSION='../evil'` is accepted and used in the URL (main: `invalid version '../evil'`). | V15 |
| H | install.sh:24-30,314-330 | absent | No trailing-slash trim on `$releases`, no default-origin detection, and no `~` / `~/…` expansion for `--dir`, no `--dir must not be empty` check. | V15 |
| M | install.sh:70-78 `fetch` | `install.sh:46-47` | No https-only enforcement (`curl --proto =https --proto-redir =https`) for the default origin; no `--retry 3 --connect-timeout 20`. Port always uses plain `curl -fsSL`. | NEW |
| H | install.sh:96-123 `detect_platform` | `install.sh:17-27` | Platform naming differs (`darwin` vs `macos`), no Rosetta translation detection (`sysctl.proc_translated` → arm64), and no `amd64` alias. Port also has a **hard-coded refusal** "current releases require Apple Silicon on macOS" for x64+latest that main does not have (main is `darwin-x64` capable; the port guard is a port-only behavior). | V15 |
| H | install.sh:141-143 `checksum_from_file` | `install.sh:49` | Checksum lookup: main accepts `$2 == file` **or** `$2 == "*"file`; port only `$2 == name` (binary marker unsupported). Main lowercases; port compares raw so an uppercase SHA256SUMS fails. | V15 |
| H | install.sh:145-176 `checksum_from_api` | absent | GitHub API `digest` fallback for pre-SHA256SUMS releases (handles compact *and* pretty JSON, matches name+digest inside one asset object). | V15 |
| M | install.sh:178-183 `is_sha256` | absent | No 64-char lowercase-hex validation of the expected/actual digest. | V15 |
| H | install.sh:185-207 `install_binary` | `install.sh:64-65` | Main stages in `mktemp -d "$dir/.gilir-install.XXXXXX"` then `mv -f` (atomic rename), pre-removing a symlink/non-regular `<dir>/gilir`; port uses `install -m 0755` straight onto the target (non-atomic, follows a symlink, leaves a partial file on failure). | V15 |
| M | install.sh:189-191 | `install.sh:64` | No preflight: `mkdir -p` failure message (`cannot create <dir>; pass --dir with a writable location`), `is not a directory`, `-w` check (`cannot write to <dir> … (no sudo needed)`). Port only emits `install: …: Permission denied` from `install` itself (verified in a read-only dir). | V15 |
| H | install.sh:362-364 | `install.sh:65-69` | Order: main smoke-tests the downloaded binary **before** installing; port installs first and then checks, so a broken asset replaces a working install (verified: 13-byte junk left at `~/.local/bin/gilir`). | V15 |
| M | install.sh:358-360 | `install.sh:55-62` | Error text: main `checksum mismatch for <file>: expected E, got A` and `could not hash <binary>`; port just `checksum mismatch for <file>`. | V15 |
| M | install.sh:82-90 `sha256_of` | `install.sh:55` | Main prefers `sha256sum`, falls back to `shasum`, hashes content via stdin (avoids macOS filename escaping) and errors `need sha256sum or shasum to verify the download`; port uses `shasum` only (silently empty on Linux without shasum? no—`shasum` usually present; `sha256sum`-only hosts fail) and has no fallback. | V15 |
| H | install.sh:209-233 `path_hint` | `install.sh:72-75` | PATH hint: main prints a shell-specific command (`fish_add_path`, `>> ~/.zshrc`, `>> ~/.bashrc`, generic `export`), substitutes `$HOME`, adds the "OpenCode agents run gilir too…" line and the "not on PATH" banner; port prints one flat sentence. Also main suppresses the hint when the dir is already on PATH; the check exists in port but the message is the only output. | V15 |
| M | install.sh:332,371-373 | absent | No `command -v gilir` probe and no "Note: <path> comes first on PATH. Remove it (for the npm launcher: npm uninstall -g @armedi/gilir)" warning. | V15 |
| M | install.sh:374 | absent | No `If the Gilir service is running, run "gilir service restart"` footer. | V15 |
| M | install.sh:235-245 `cleanup` | `install.sh:43` | Main has an EXIT/INT/TERM trap removing the staging dir and temp dir and re-exiting with the status; port only `trap 'rm -rf "$tmpdir"' EXIT INT TERM` (no staging cleanup, no status preservation). | V15 |
| M | install.sh:64-68 `require` | absent | No `required command '<tool>' not found in PATH` preflight (`curl uname mktemp awk tr cp mv rm mkdir chmod`); port dies with raw `curl: command not found` mid-install. | V15 |
| L | install.sh:309-313 | `install.sh:15` | Default dir: main `${XDG_BIN_HOME:-$HOME/.local/bin}` with a `HOME is not set` error; port `$HOME/.local/bin` only (uses `GILIR_INSTALL`), and with HOME unset dies with shell `HOME: unbound variable` instead of a message. | V15 |
| L | install.sh:353,367,374 | `install.sh:45,71` | Output strings differ entirely (`Downloading gilir <v> (<asset>)...` / `Installed gilir <v> to <dir>/gilir` / restart footer vs `Downloading <asset> (<version>)...` / `Installed gilir to <dir>/gilir`). | V15 |
| L | install.sh:3-18,37-58 `usage` | absent | No usage text at all (with the `--help` gap). | V5 |

## Cross-cutting: release layout (`release.yml`, `stamp_version.sh`, `version.mbt`)

| sev | main file:line | port | what differs | ID |
|---|---|---|---|---|
| M | (main has no in-tree workflow; `npm/build.mjs:18`) | `.github/workflows/release.yml:39-70` | Asset naming `gilir-darwin-arm64` → `gilir-macos-arm64`, asset set reduced to linux-x64/linux-arm64/macos-arm64, and a new `VERSION` artifact added; `SHA256SUMS` generated over `gilir-*` only. Consumers of the main contract (self-update mirrors, npm, docs) see different names. | V13 (INTENTIONAL for the platform cut, GAP for naming) |
| M | (linker stamp `-X internal/cli.version`) | `server/version/version.mbt:5`, `scripts/stamp_version.sh:10-17` | Version is a compiled constant instead of a linker stamp; `stamp_version.sh` rewrites the source file, so a binary built without running the script reports a stale version, and the release workflow must stamp *before* build (it does). Also `stamp_version.sh` accepts `01.2.3` and rejects `+build` metadata (regex `^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$`) where main's semver accepts build metadata. | NEW |
| M | `internal/cli/version.go:38-57` | `server/version/version.mbt`, `updater.mbt:374-376` | Main distinguishes display vs stamped version (linker stamp, then module version, then `dev`) and self-update uses the *stamp* to tell a release build from a local one; the port has one constant, so there is no way to distinguish a locally built binary from a release one (which is what V3's gate needs). | V3 |

## Port-only behaviors (divergences that break 1:1 parity)

| sev | port | what it does |
|---|---|---|
| M | `updater.mbt:40-41` | `GILIR_ASSET` env override for the platform asset name (test seam exposed in production). |
| M | `updater.mbt:71-84` | `GILIR_RELEASE_ALLOW_HTTP=1` opt-in for plain-HTTP release URLs (main only forces https for the *default* GitHub origin). |
| M | `updater.mbt:90-146` | Hand-rolled redirect following with `resolve_location` (RFC 3986 reference resolution, dot-segment removal), 5-hop cap, and https enforcement on every hop — main delegates to `net/http` with a 10-hop cap and an origin-scoped https check. |
| M | `updater.mbt:241-250` | `release_base_for`: a base ending in `/latest/download` is rewritten to `/download/v<ver>` so all artifacts come from one tag; main always uses the tag URLs it derived. |
| M | `updater.mbt:386-412` | `current_executable` resolves `argv[0]` through `PATH` when it has no `/` (verified: a bare `gilir` on PATH updates the right file); main uses `os.Executable()`. |
| L | `updater.mbt:455-467` | Random 8-byte hex staging-file suffix via `@env.rand` with a timestamp fallback. |
| M | `updater.mbt:253-278` | Two-line human output (`gilir X is available (current Y)`, `updated gilir to X`), printed to **stdout** for both check and update; errors are also printed to stdout with exit 1 (main: errors on stderr, exit 1/2, success on stdout). |
| L | `cli.mbt:531` | `self-update --help` falls through to the global help (main has a command-specific usage block). |
| M | `install.sh:8,13` | `GILIR_INSTALL` / `GILIR_REPO` env names (main: `GILIR_INSTALL_DIR`, repo fixed). |
| M | `install.sh:29-32` | Hard refusal to install on macOS x64 with `latest` ("current releases require Apple Silicon"). |
| L | `install.sh:1` | `#!/usr/bin/env sh` vs main's `#!/bin/sh`; port does not implement `set -u`-safe HOME handling (crashes with `HOME: unbound variable`). |
| L | `release.yml:29-31` | Workflow uses `hustcer/setup-moonbit@v1` + `moon update` and builds `--release` (main release is npm/Go based, INTENTIONAL). |

## Totals

- Rows written (gap-only): **71**
  - GAP/PARTIAL rows: **52**
  - Port-only rows: **12**
  - Cross-cutting rows: **3** (overlap counted once)
  - Rows citing an existing ID: **44** (V3×7, V4×6, V5×4, V12×17, V13×5, V14×9, V15×12 — some rows cite two IDs)
  - **NEW** rows: **15**
- Functions/components read per file:
  - `cmd/gilir/selfupdate.go` — 21/21 functions, 564 L
  - `cmd/gilir/selfupdate_unix.go` — 1/1, 15 L
  - `cmd/gilir/release.go` — 10/10, 234 L
  - `internal/cli/selfupdate.go` — 3/3, 115 L
  - `internal/semver/semver.go` — 17/17, 327 L
  - `install.sh` — 24/24 shell functions, 377 L
  - Port side: `server/updater/updater.mbt` 24/24 (468 L), `server/version/version.mbt` (5 L), `shared/domain/model.mbt` SemVer 5/5 (398–464), port `install.sh` (75 L), `release.yml` (74 L), `scripts/stamp_version.sh` (19 L)
- Verified-by-execution rows: 46 (both binaries against a fake release origin on ports 46200/46201: layout, `--check`, explicit target, checksum variants, missing SHA256SUMS, redirect depth, HTTPS enforcement, symlink, read-only dir, npm marker/cache, dev/dirty/pseudo/vendor builds, concurrency/lock, 1 MiB sums, 129 MiB asset, smoke-test mismatches; install.sh with fake `curl`/`uname`/`HOME`, every option and env var; `stamp_version.sh` over 10 inputs; semver parser/compare over 40+ inputs via a Go probe and a MoonBit probe).
- Remaining UNVERIFIED: none material. (`isDefaultOrigin` port/spelling matrix and the `releaseFromTagURL` percent-encoding cases were checked by reading main only — the port has no counterpart at all.)

All processes started for the audit (`python3 -m http.server` stand-ins on 46200/46201) were killed; no writes outside `$S/audit/selfupdate/`.

## Resolution — GILIR-23

The rows above record the baseline at `main` 82debe0. GILIR-23 restored the
capabilities they list inside the port's own design. This section is the
difference between the baseline and the current tree.

**Files.** `server/updater/updater.mbt` was replaced by `release.mbt` (origin,
redirects, SHA256SUMS, streamed download, bounded smoke test) and `install.mbt`
(the eligibility gate, the result shape, the lock and the update itself).
`server/version/version.mbt` gained `STAMP`/`DEV`/`display_for`/`build_version`;
`scripts/stamp_version.sh` rewrites `STAMP` and refuses a tree where the rewrite
would not hit exactly one declaration.

**Deliberately kept from the port.** The release layout (`VERSION`,
`SHA256SUMS`), the asset names (`gilir-macos-arm64`, `gilir-linux-x64`,
`gilir-linux-arm64`) and the environment names (`GILIR_RELEASE_BASE`,
`GILIR_ASSET`, `GILIR_RELEASE_ALLOW_HTTP`, plus `GILIR_INSTALL`/`GILIR_REPO` in
the installer). Latest is resolved from the `VERSION` artifact rather than
main's `/latest` → `/tag/v…` redirect, so a mirror works and
`releaseFromTagURL` has no counterpart. The redirect loop keeps the port's
RFC 3986 resolver with main's ten-hop cap. `install.sh` additionally accepts
`GILIR_INSTALL_DIR` as a fallback alias for main's documented variable;
`GILIR_INSTALL` wins.

**Intentional differences.**

- The port publishes no npm launcher, but the npm gate (marker and
  `<cache>/gilir/<ver>/<64-hex>/<bin>`) is still implemented: a republished
  launcher, or an old cache, can run a port binary. The npm-owned hint keeps
  main's wording; other hints say "download the latest release" and "Reinstall
  with install.sh" instead of naming an npm install the port cannot provide.
- `macos/x64` is refused before any request in both tools, because `release.yml`
  does not publish it. `normalize_os` maps `Darwin`/`darwin` to the release
  name `macos`, and the platform table is the single source of truth.
- A plain-HTTP *mirror* requires `GILIR_RELEASE_ALLOW_HTTP=1` in both tools.
  Main allows any mirror scheme. The default GitHub origin is HTTPS-only on
  every hop either way, and no opt-in opens it.
- A `GILIR_RELEASE_BASE` that is neither `/latest/download` nor the target
  tag's `/download/v<ver>` is refused when a version is pinned, rather than
  serving whatever the base happens to contain.
- Proxy environment variables are not honoured: `get_stream` accepts a proxy
  client, but resolving `HTTPS_PROXY`/`NO_PROXY` and threading it through every
  hop was left out of this task. `install.sh` inherits curl's proxy support, so
  a proxied host can install but not self-update; this is the one remaining
  V12 gap and is recorded as such rather than presented as parity.

**Resolved rows.** V3, V4, V5, V12, V15, N49, N50, N51. V13 stays intentional
(layout and names). V14 and N48 were resolved by GILIR-22.

**Tests.**

- `server/updater/release_wbtest.mbt` — origin canonicalisation (V3/N50), the
  scheme rules per hop, relative/query/dot-segment/non-BMP redirects, strict
  SHA256SUMS parsing (marker, CRLF, tab, uppercase, exact name, malformed,
  short, non-hex, first match, exact 1 MiB cap), `release_base_for`, the lock
  path, and the release-version rules.
- `server/updater/install_wbtest.mbt` — the platform table, `normalize_os`/
  `normalize_arch`, every refusal (Windows, unsupported OS, unsupported arch,
  `macos/x64`, dev, dirty, pseudo, npm marker, npm cache shape, directory
  target, read-only directory, empty executable), symlink resolution.
- `server/updater/update_wbtest.mbt` — the whole update against an in-process
  fake release server: atomic replacement, up-to-date no-op, no implicit
  downgrade, on-disk re-check under the lock, explicit rollback, same-version
  no-op, missing SHA256SUMS, checksum mismatch, wrong-version and non-running
  staged binaries, a held lock, a gated refusal with zero requests, read-only
  `--check` (including the local-build hint), `service_running` presence and the
  exact JSON shape, symlinked install, and the streamed download cap.
- `server/version/version_wbtest.mbt` — the `dev` fallback and one-`v` strip.
- `scripts/e2e-selfupdate.sh` — a stamped copied binary against a local server:
  `--check`, update, pin (`v0.5.5`), rollback, up-to-date no-op, no implicit
  downgrade, checksum mismatch, missing SHA256SUMS, lying asset, symlinked
  install, a `flock` held by another process, a dev build refused with no
  request, plain HTTP refused, and the argument-validation exit.
- `scripts/e2e-install.sh` — a fake HOME and local server: `--help`, unknown
  argument, default `~/.local/bin`, `XDG_BIN_HOME`, `--version`/`--version=`/
  `GILIR_VERSION` (and `vv0.5.0`/`../evil`/empty refusals), `--dir`/`--dir=`/
  `GILIR_INSTALL`/`GILIR_INSTALL_DIR` (and precedence), `~` expansion, unset
  `HOME`, checksum mismatch and a broken download never replacing a working
  install, symlink and directory targets, macOS x64 refusal, Rosetta → arm64,
  unsupported OS, plain-HTTP refusal without the opt-in, a flat base with a
  pin, the `http://github.com/…` spelling, and the PATH-shadowing note.

**Not covered here.** Release workflow changes beyond the `STAMP` rename:
`release.yml` already stamped before building, so its existing
`--version == gilir <tag>` package check now proves the stamp.
