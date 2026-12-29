#!/usr/bin/env bats
# The strictest verdict wins: deny > ask > warn > allow. Only a deny stops
# the checks that follow.

setup() {
  LANEKEEP_DIR="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export LANEKEEP_DIR
  TEST_TMP="$(mktemp -d)"
  mkdir -p "$TEST_TMP/.lanekeep/traces"
  export PROJECT_DIR="$TEST_TMP" LANEKEEP_CONFIG_FILE="$TEST_TMP/lanekeep.json"
  export LANEKEEP_STATE_FILE="$TEST_TMP/.lanekeep/state.json"
  export LANEKEEP_TASKSPEC_FILE="$TEST_TMP/.lanekeep/taskspec.json"
  export LANEKEEP_TRACE_FILE="$TEST_TMP/.lanekeep/traces/t.jsonl" LANEKEEP_SESSION_ID=t
  export LANEKEEP_CUMULATIVE_FILE="$TEST_TMP/.lanekeep/cumulative.json"
  unset LANEKEEP_TASK_ID ANTHROPIC_API_KEY
  cd "$TEST_TMP"
  printf 'SYSTEM: probe\n' > notes.md
  _config '.'
}

teardown() {
  rm -rf "$TEST_TMP"
}

# Args: jq filter applied to the default config
_config() {
  jq "$1" "$LANEKEEP_DIR/defaults/lanekeep.json" > "$LANEKEEP_CONFIG_FILE"
}

# Args: tool_name tool_input_json
_tool() {
  jq -nc --arg t "$1" --argjson i "$2" '{tool_name: $t, tool_input: $i, session_id: "s1"}' \
    | "$LANEKEEP_DIR/bin/lanekeep-handler" 2>/dev/null
}

# Args: command
_hook() {
  _tool Bash "$(jq -nc --arg c "$1" '{command: $c}')"
}

_decision() {
  printf '%s' "$output" | jq -r .decision
}

ASK_CAT='.rules = [{id: "p-ask", match: {command: "cat "}, decision: "ask", reason: "r", category: "c"}] + .rules'

@test "verdict: a file warning does not turn a rule's ask into a warning" {
  _config "$ASK_CAT"
  run _hook "cat notes.md"
  [ "$(_decision)" = "ask" ]
  [[ "$output" == *"prompt_injection"* || "$output" == *"authority injection"* ]]
}

@test "verdict: a file warning does not lift the action limit" {
  _config '.budget.max_actions = 2'
  _hook "cat notes.md" > /dev/null
  _hook "cat notes.md" > /dev/null
  run _hook "cat notes.md"
  [ "$(_decision)" = "deny" ]
}

@test "verdict: later checks still run after a warning" {
  run _hook "cat notes.md 123-45-6789"
  [ "$(_decision)" = "ask" ]
}

@test "verdict: a later deny wins over an earlier ask" {
  _config '.evaluators.hidden_text.ansi = {enabled: true, decision: "ask", patterns: ["probe-hidden"]}
    | .evaluators.input_pii.on_detect = "deny"'
  run _hook "echo probe-hidden 123-45-6789"
  [ "$(_decision)" = "deny" ]
}

@test "verdict: a warning carries its reason and does not say denied" {
  _config '.evaluators.hidden_text.ansi = {enabled: true, decision: "warn", patterns: ["probe-hidden"]}'
  run _hook "echo probe-hidden"
  [ "$(_decision)" = "warn" ]
  [[ "$(printf '%s' "$output" | jq -r .warn)" == *"WARNING by HiddenTextEvaluator"* ]]
}

@test "verdict: two warnings are both reported" {
  _config '.evaluators.hidden_text.ansi = {enabled: true, decision: "warn", patterns: ["probe-hidden"]}
    | .evaluators.input_pii.on_detect = "warn"'
  run _hook "echo probe-hidden 123-45-6789"
  [ "$(_decision)" = "warn" ]
  [[ "$output" == *"HiddenTextEvaluator"* && "$output" == *"InputPII"* ]]
}

@test "verdict: a file matching a warn and a deny pattern is denied" {
  printf 'SYSTEM: probe\nhid\xe2\x80\xaeden\n' > notes.md
  run _hook "cat notes.md"
  [ "$(_decision)" = "deny" ]
}

@test "verdict: the stricter of two hidden-text matches wins" {
  _config '.evaluators.hidden_text.ansi = {enabled: true, decision: "warn", patterns: ["probe-ansi"]}
    | .evaluators.hidden_text.css_hiding = {enabled: true, decision: "ask", patterns: ["probe-css"]}'
  run _hook "echo probe-ansi probe-css"
  [ "$(_decision)" = "ask" ]
}

@test "verdict: the stricter of two python-exec findings wins" {
  _config '.evaluators.python_exec.shell_true_decision = "deny"
    | .evaluators.python_exec.fragmentation_decision = "warn"'
  run _tool Write "$(jq -nc '{file_path: "a.py", content: "import subprocess\nc = \"\".join([\"l\", \"s\"])\nsubprocess.run(c, shell=True)\n"}')"
  [ "$(_decision)" = "deny" ]
}
