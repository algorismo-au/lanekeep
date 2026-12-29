#!/usr/bin/env bats
# Values read from JSON files reach bash through `eval "$(jq ... @sh)"`.
# jq's @sh turns a list into several shell words, so every value must be one
# string before it is quoted.

setup() {
  LANEKEEP_DIR="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export LANEKEEP_DIR
  TEST_TMP="$(mktemp -d)"
  export PROJECT_DIR="$TEST_TMP" LANEKEEP_CONFIG_FILE="$TEST_TMP/lanekeep.json"
  export LANEKEEP_STATE_FILE="$TEST_TMP/state.json" LANEKEEP_TASKSPEC_FILE="$TEST_TMP/taskspec.json"
  export LANEKEEP_TRACE_FILE="$TEST_TMP/trace.jsonl" LANEKEEP_SESSION_ID=t
  export LANEKEEP_CUMULATIVE_FILE="$TEST_TMP/cumulative.json"
  unset LANEKEEP_TASK_ID
  MARK="$TEST_TMP/ran"
  cp "$LANEKEEP_DIR/defaults/lanekeep.json" "$LANEKEEP_CONFIG_FILE"
}

teardown() {
  rm -rf "$TEST_TMP"
}

# Args: jq filter; $list in it is a value that runs `touch` if split into words
_config() {
  jq --arg mark "$MARK" '["x", "touch", $mark] as $list | '"$1" \
    "$LANEKEEP_DIR/defaults/lanekeep.json" > "$LANEKEEP_CONFIG_FILE"
}

# Args: command
_hook() {
  jq -nc --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}, session_id: "s1"}' \
    | "$LANEKEEP_DIR/bin/lanekeep-handler"
}

@test "eval quoting: every @sh is given a single string" {
  cd "$LANEKEEP_DIR"
  run bash -c "grep -rn '@sh' bin lib hooks | grep -vE '(tostring|tojson|dec|join\\(\"[^\"]*\"\\)) \\| @sh'"
  [ "$output" = "" ]
}

@test "eval quoting: a list in the state file does not run" {
  jq -n --arg mark "$MARK" \
    '{action_count: 1, session_id: "s1", model: ["x", "touch", $mark]}' > "$LANEKEEP_STATE_FILE"
  _hook ls > /dev/null
  [ ! -e "$MARK" ]
}

@test "eval quoting: a list in a rule does not run" {
  _config '.rules = [{id: "p-1", match: {command: "probe-cmd"}, decision: "deny", reason: $list}] + .rules'
  run _hook probe-cmd
  [ ! -e "$MARK" ]
  [ "$(printf '%s' "$output" | jq -r .decision)" = "deny" ]
}

@test "eval quoting: a list as a rule decision is denied" {
  _config '.rules = [{id: "p-1", match: {command: "probe-cmd"}, decision: $list, reason: "r"}] + .rules'
  run _hook probe-cmd
  [ ! -e "$MARK" ]
  [ "$(printf '%s' "$output" | jq -r .decision)" = "deny" ]
}

@test "eval quoting: a list in an evaluator setting does not run" {
  _config '.evaluators.context_budget.decision = $list'
  _hook ls > /dev/null
  [ ! -e "$MARK" ]
}

@test "eval quoting: a list as an evaluator decision still blocks" {
  _config '.evaluators.hidden_text.ansi = {enabled: true, decision: ["deny"], patterns: ["probe-hidden"]}'
  run _hook "echo probe-hidden"
  [ "$(printf '%s' "$output" | jq -r .decision)" = "deny" ]
}

@test "eval quoting: a list as the semantic error setting still denies" {
  _config '.evaluators.semantic = {enabled: true, on_error: ["deny"], api_key_env: "LANEKEEP_TEST_NO_KEY"}'
  run _hook ls
  [ "$(printf '%s' "$output" | jq -r .decision)" = "deny" ]
}
