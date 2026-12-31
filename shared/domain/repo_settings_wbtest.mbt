///|
/// Repository settings validation and encoding: path normalization, positive
/// minimums, patch normalization and the content-free change event.

///|
fn patch(
  setup : FieldChange[String],
  cpu : FieldChange[Double],
  env_files : Array[EnvFile],
  remove_env_files : Array[String],
) -> RepoSettingsPatch {
  {
    setup,
    cpu,
    memory: Keep,
    disk: Keep,
    env_files,
    remove_env_files,
  }
}

///|
test "env file paths normalize and reject leaving the repository" {
  for entry in [
    (".env", Some(".env")),
    ("apps/api/.env", Some("apps/api/.env")),
    ("./apps//api/../api/.env", Some("apps/api/.env")),
    ("  .env  ", Some(".env")),
    ("/etc/passwd", None),
    ("//host/share/.env", None),
    ("../outside.env", None),
    ("a/../../outside.env", None),
    ("C:/env", None),
    ("a\\b.env", None),
    (".", None),
    ("", None),
    ("   ", None),
    ("dir/", None),
    ("dir/.", None),
    ("dir/..", None),
    ("a/b/..", None),
    ("a/b/./..", None),
    ("🚀.env", Some("🚀.env")),
    ("😀/api/.env", Some("😀/api/.env")),
    ("nul\u{00}byte.env", None),
    ("a/../../..", None),
  ] {
    let (input, expected) = entry
    assert_eq(normalize_env_path(input), expected)
  }
}

///|
test "repo settings minimums must be positive and finite" {
  assert_true(valid_minimum(0.5))
  assert_true(valid_minimum(2.0))
  assert_false(valid_minimum(0.0))
  assert_false(valid_minimum(-1.0))
  let zero = 0.0
  let nan = zero / zero
  let inf = 1.0e308 * 10.0
  assert_false(valid_minimum(nan))
  assert_false(valid_minimum(inf))
}

///|
test "repo settings patches normalize and reject invalid combinations" {
  let normalized = match normalize_repo_settings_patch(patch(
    SetTo("   "),
    SetTo(1.5),
    [{ path: "./.env", content: "A=1\n" }],
    [],
  )) {
    Ok(value) => value
    Err(message) => fail("valid patch rejected: " + message)
  }
  assert_eq(normalized.setup, Clear)
  assert_eq(normalized.cpu, SetTo(1.5))
  assert_eq(normalized.env_files.length(), 1)
  assert_eq(normalized.env_files[0].path, ".env")
  assert_eq(normalized.env_files[0].content, "A=1\n")

  let keep = match normalize_repo_settings_patch(patch(
    SetTo("  make dev  "),
    Keep,
    [],
    [],
  )) {
    Ok(value) => value
    Err(message) => fail("valid patch rejected: " + message)
  }
  assert_eq(keep.setup, SetTo("  make dev  "))
  assert_eq(keep.cpu, Keep)

  for change in [SetTo(0.0), SetTo(-1.0)] {
    assert_true(
      normalize_repo_settings_patch(patch(Keep, change, [], [])) is Err(_),
    )
  }
  assert_true(
    normalize_repo_settings_patch(patch(
      Keep,
      Keep,
      [{ path: "../x", content: "" }],
      [],
    ))
    is Err(_),
  )
  assert_true(
    normalize_repo_settings_patch(patch(
      Keep,
      Keep,
      [{ path: ".env", content: "A=1" }, { path: "./.env", content: "A=2" }],
      [],
    ))
    is Err(_),
  )
  assert_true(
    normalize_repo_settings_patch(patch(
      Keep,
      Keep,
      [{ path: ".env", content: "A=1" }],
      ["./.env"],
    ))
    is Err(_),
  )
}

///|
test "repo settings json and change events carry the right fields" {
  let empty = empty_repo_settings(7L)
  assert_eq(
    repo_settings_json(empty).stringify(),
    "{\"repo_id\":7,\"env_files\":[]}",
  )
  let settings : RepoSettings = {
    repo_id: 7L,
    setup: "make dev",
    cpu: Some(2.0),
    memory: Some(4.5),
    disk: None,
    env_files: [{ path: ".env", content: "API_KEY=secret\n" }],
  }
  let json = repo_settings_json(settings).stringify()
  assert_true(json.contains("\"setup\":\"make dev\""))
  assert_true(json.contains("\"cpu\":2"))
  assert_true(json.contains("\"memory\":4.5"))
  assert_false(json.contains("\"disk\""))
  assert_true(json.contains("API_KEY=secret"))

  let event : DomainEvent = RepoSettingsChanged(
    repo_id=7L,
    fields=["cpu", "env_files", "setup"],
    env_paths=[".env", "apps/api/.env"],
  )
  let data = event.data_json().stringify()
  assert_true(data.contains("\"repo_id\":7"))
  assert_true(data.contains("\"env_paths\":[\".env\",\"apps/api/.env\"]"))
  assert_true(data.contains("\"fields\":[\"cpu\",\"env_files\",\"setup\"]"))
  assert_false(data.contains("API_KEY"))
  assert_eq(event.kind(), "repo.settings_changed")
}
