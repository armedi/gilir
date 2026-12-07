///|
test "draft keys match the original dashboard" {
  // Values produced by `draftKey(...)` from main's `web/src/drafts.js`.
  assert_eq(new_task_draft_key(), "gilir:draft:v2:new-task")
  assert_eq(
    task_body_draft_key(@domain.TaskId::new(3).unwrap()),
    "gilir:draft:v2:task-body:GILIR-3",
  )
  assert_eq(
    comment_draft_key(@domain.TaskId::new(12).unwrap()),
    "gilir:draft:v2:comment:GILIR-12",
  )
  assert_eq(add_repo_draft_key(), "gilir:draft:v2:add-repo")
  assert_eq(new_project_draft_key(), "gilir:draft:v2:new-project")
}

///|
test "draft key parts are encoded like encodeURIComponent" {
  // encodeURIComponent leaves A-Za-z0-9 - _ . ! ~ * ' ( ) alone and escapes
  // everything else, so the key is byte-identical to the original's.
  assert_eq(
    draft_key(["a b!*'()~-_.:/é日本"]),
    "gilir:draft:v2:a%20b!*'()~-_.%3A%2F%C3%A9%E6%97%A5%E6%9C%AC",
  )
  assert_eq(draft_key(["GILIR-3"]), "gilir:draft:v2:GILIR-3")
}

///|
test "a string draft round-trips and clears" {
  let store = DraftStore::memory()
  let key = new_project_draft_key()
  assert_eq(store.load_text(key), None)
  store.save_text(key, "Payments")
  assert_eq(store.load_text(key), Some("Payments"))
  // The stored payload is a bare JSON string, exactly like the original's
  // `JSON.stringify('Payments')`.
  assert_eq(store.read(key), Some("\"Payments\""))
  store.clear_draft(key)
  assert_eq(store.load_text(key), None)
}

///|
test "a corrupt draft reads as absent" {
  let store = DraftStore::memory()
  let key = new_task_draft_key()
  store.write(key, "{not json")
  assert_true(store.load_draft(key) is None)
  // Valid JSON of the wrong shape is still a missing draft.
  store.write(key, "\"just a string\"")
  assert_true(NewTaskDraft::from_json(store.load_draft(key).unwrap()) is None)
  store.write(key, "null")
  assert_true(store.load_draft(key) is None)
  // A non-string value is not a text draft.
  store.write(key, "{\"title\":\"x\"}")
  assert_true(store.load_text(key) is None)
  store.write(key, "42")
  assert_true(store.load_text(key) is None)
}

///|
test "the new-task draft round-trips and tolerates main's numeric ids" {
  let draft : NewTaskDraft = {
    title: Some("Ship it"),
    body: Some("details"),
    status: Some("in-review"),
    priority: Some("urgent"),
    repo_id: Some("2"),
    project_id: Some("7"),
  }
  let encoded = draft.to_json().stringify()
  let decoded = NewTaskDraft::from_json(@json.parse(encoded) catch {
    _ => fail("the draft must encode to valid JSON")
  })
  match decoded {
    Some(value) => {
      assert_eq(value.title, Some("Ship it"))
      assert_eq(value.body, Some("details"))
      assert_eq(value.status, Some("in-review"))
      assert_eq(value.priority, Some("urgent"))
      assert_eq(value.repo_id, Some("2"))
      assert_eq(value.project_id, Some("7"))
    }
    None => fail("the draft must decode")
  }
  // The original stores `Number(form.project_id)` after a select change.
  let numeric = NewTaskDraft::from_json(@json.parse(
    "{\"repo_id\":3,\"project_id\":9}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  match numeric {
    Some(value) => {
      assert_eq(value.repo_id, Some("3"))
      assert_eq(value.project_id, Some("9"))
    }
    None => fail("a numeric id must decode")
  }
}

///|
test "the new-task draft always writes every form field" {
  // `snapshot(draft)` from the original stores the whole form, with the
  // select's empty string for an unchosen id.
  let draft : NewTaskDraft = {
    title: None,
    body: None,
    status: Some("todo"),
    priority: Some("medium"),
    repo_id: Some("1"),
    project_id: None,
  }
  assert_eq(
    draft.to_json().stringify(),
    "{\"title\":\"\",\"body\":\"\",\"status\":\"todo\",\"priority\":\"medium\",\"repo_id\":\"1\",\"project_id\":\"\"}",
  )
}

///|
test "the add-repo draft round-trips and tolerates junk" {
  let draft : AddRepoDraft = { path: "/srv/app", project_id: "4" }
  let decoded = AddRepoDraft::from_json(draft.to_json())
  assert_eq(decoded.path, "/srv/app")
  assert_eq(decoded.project_id, "4")
  assert_eq(
    draft.to_json().stringify(),
    "{\"path\":\"/srv/app\",\"project_id\":\"4\"}",
  )
  // A non-object or a non-string field reads as the empty select values.
  let junk = AddRepoDraft::from_json(@json.Json::array([]))
  assert_eq(junk.path, "")
  assert_eq(junk.project_id, "")
  let wrong = AddRepoDraft::from_json(@json.parse(
    "{\"path\":3,\"project_id\":null}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  assert_eq(wrong.path, "")
  assert_eq(wrong.project_id, "")
}
