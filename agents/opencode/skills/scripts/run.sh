#!/bin/sh
# Starts one gilir:run worker: a top-level session in an existing worktree, with the brief on stdin.
# Prints the session ID. Success confirms that the brief was submitted, not that the work is done.
set -eu

usage() {
  cat >&2 <<'EOF'
usage: run.sh --worktree <dir> --title <title> --task <GILIR-n> [--orchestrator <session-id>]
              [--model <provider/model#variant>] <<'BRIEF'
EOF
  exit 2
}

die() {
  echo "run.sh: $*" >&2
  exit 1
}

worktree=
title=
task=
orchestrator=${OPENCODE_SESSION_ID:-}
model=
while [ $# -gt 0 ]; do
  case $1 in
    --worktree=*|--title=*|--task=*|--orchestrator=*|--model=*)
      name=${1%%=*}
      value=${1#*=} ;;
    --worktree|--title|--task|--orchestrator|--model)
      [ $# -ge 2 ] || usage
      name=$1
      value=$2
      shift ;;
    *) usage ;;
  esac
  case $name in
    --worktree) worktree=$value ;;
    --title) title=$value ;;
    --task) task=$value ;;
    --orchestrator) orchestrator=$value ;;
    --model)
      [ -n "$value" ] || usage
      model=$value ;;
  esac
  shift
done
[ -n "$worktree" ] && [ -n "$title" ] && [ -n "$task" ] && [ -n "$orchestrator" ] && [ ! -t 0 ] || usage

command -v jq >/dev/null 2>&1 || die "jq is required"
[ -d "$worktree" ] || die "worktree $worktree does not exist"
worktree=$(CDPATH='' cd -- "$worktree" && pwd)

prompt=$(jq -Rsc '{text: sub("\n+$"; "")} | select(.text | test("\\S"))')
[ -n "$prompt" ] || die "the brief on stdin is empty"

# Without --model the session stores none, and OpenCode resolves its default when the prompt runs.
model_json=null
if [ -n "$model" ]; then
  provider=${model%%/*}
  ref=${model#*/}
  model_id=${ref%%#*}
  variant=
  [ "$model_id" = "$ref" ] || variant=${ref#*#}
  [ "$provider" != "$model" ] && [ -n "$provider" ] && [ -n "$model_id" ] || usage

  # Validate first: a wrong model otherwise fails only after the session has started.
  # A location that was just loaded, as a new worktree is, can answer before its providers are ready.
  tries=5
  while :; do
    models=$(opencode api model.list --param "location[directory]=$worktree") || die "model.list failed"
    match=$(printf '%s' "$models" | jq -c --arg provider "$provider" --arg model "$model_id" '
      first(.data[]? | select(.providerID == $provider and .id == $model)) // empty
    ')
    tries=$((tries - 1))
    [ -z "$match" ] && [ "$tries" -gt 0 ] || break
    sleep 1
  done
  [ -n "$match" ] || die "model $provider/$model_id is not in the catalog; see \`opencode models\`"
  model_json=$(printf '%s' "$match" | jq -c --arg variant "$variant" '
    [(.variants // [])[] | .id] as $variants
    | if $variant != "" and ($variants | index($variant)) == null then
        "run.sh: \(.providerID)/\(.id) has no variant \($variant); it has: \(if $variants | length > 0 then $variants | join(" ") else "none" end)\n"
        | halt_error(1)
      else
        {providerID, id} + (if $variant == "" then {} else {variant: $variant} end)
      end
  ') || exit 1
fi

# The plugin's watcher finds workers by metadata.gilirRun. No parentID: a worker is not a subagent.
request=$(jq -cn --arg title "$title" --arg directory "$worktree" --arg orchestrator "$orchestrator" \
  --arg task "$task" --argjson model "$model_json" '
  {title: $title, location: {directory: $directory}, metadata: {gilirRun: {orchestrator: $orchestrator, task: $task}}}
  + (if $model == null then {} else {model: $model} end)
')
response=$(opencode api session.create -d "$request") || die "session.create failed${response:+: $response}"
session=$(printf '%s' "$response" | jq -r '(.data // .).id // empty' 2>/dev/null) || session=
[ -n "$session" ] || die "session.create returned no session${response:+: $response}"

if ! opencode api session.prompt --param "sessionID=$session" -d "$prompt" >/dev/null; then
  opencode api session.remove --param "sessionID=$session" >/dev/null 2>&1 ||
    die "prompt failed, and session $session could not be removed"
  die "prompt failed; removed session $session"
fi

echo "$session"
