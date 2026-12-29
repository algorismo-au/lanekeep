#!/usr/bin/env bats
# A decision setting holding a word LaneKeep does not know must deny,
# as the rule engine already does.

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
  HANDLER="$LANEKEEP_DIR/bin/lanekeep-handler"
}

teardown() {
  rm -rf "$TEST_TMP"
}

# Args: jq filter applied to the default config
_config() {
  jq "$1" "$LANEKEEP_DIR/defaults/lanekeep.json" > "$LANEKEEP_CONFIG_FILE"
}

# Args: command
_hook() {
  jq -nc --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}, session_id: "s1"}' \
    | "$HANDLER" 2>/dev/null
}

# Args: command expected_decision
_expect() {
  run _hook "$1"
  [ "$(printf '%s' "$output" | jq -r .decision)" = "$2" ]
}

_hidden_text() {
  _config ".evaluators.hidden_text.ansi = {enabled: true, decision: $1, patterns: [\"probe-hidden\"]}"
}

@test "unknown decision: a misspelled evaluator decision denies" {
  _hidden_text '"denny"'
  _expect "echo probe-hidden" deny
  [[ "$output" == *"Unrecognized decision 'denny'"* ]]
}

@test "unknown decision: an empty evaluator decision denies" {
  _hidden_text '""'
  _expect "echo probe-hidden" deny
}

@test "unknown decision: known evaluator decisions are unchanged" {
  local d
  for d in deny ask warn allow; do
    _hidden_text "\"$d\""
    _expect "echo probe-hidden" "$d"
  done
}

@test "unknown decision: a misspelled PII setting denies" {
  _config '.evaluators.input_pii.on_detect = "denny"'
  _expect "echo 123-45-6789" deny
}

@test "unknown decision: the PII setting 'allow' still asks" {
  _config '.evaluators.input_pii.on_detect = "allow"'
  _expect "echo 123-45-6789" ask
}

@test "unknown decision: a misspelled context budget decision denies" {
  _config '.budget.action_count_warn = 1 | .evaluators.context_budget.enabled = true | .evaluators.context_budget.decision = "denny"'
  _hook ls > /dev/null
  _expect ls deny
}

@test "unknown decision: a misspelled semantic error setting denies" {
  _config '.evaluators.semantic = {enabled: true, on_error: "alow"}'
  _expect ls deny
}

@test "unknown decision: the semantic error setting 'allow' still allows" {
  _config '.evaluators.semantic = {enabled: true, on_error: "allow"}'
  _expect ls allow
}

# Args: the plugin's decision as JSON. Runs a copy of LaneKeep holding one plugin.
_plugin() {
  mkdir -p "$TEST_TMP/lk/plugins.d"
  cp -r "$LANEKEEP_DIR/bin" "$LANEKEEP_DIR/lib" "$LANEKEEP_DIR/defaults" "$TEST_TMP/lk/"
  printf '#!/usr/bin/env bash\ncat >/dev/null\necho %q\n' \
    "{\"passed\":false,\"reason\":\"probe\",\"decision\":$1}" > "$TEST_TMP/lk/plugins.d/probe.plugin"
  chmod +x "$TEST_TMP/lk/plugins.d/probe.plugin"
  _config '.'
  export LANEKEEP_DIR="$TEST_TMP/lk"
  HANDLER="$TEST_TMP/lk/bin/lanekeep-handler"
}

@test "unknown decision: a misspelled plugin decision denies" {
  _plugin '"denny"'
  _expect ls deny
}

@test "unknown decision: a list as a plugin decision denies" {
  _plugin '["deny"]'
  _expect ls deny
}

@test "unknown decision: a plugin warning still warns" {
  _plugin '"warn"'
  _expect ls warn
}

# Args: decision. A bash plugin whose reason spans two lines.
_bash_plugin() {
  _plugin '"warn"'
  rm "$TEST_TMP/lk/plugins.d/probe.plugin"
  cat > "$TEST_TMP/lk/plugins.d/probe.plugin.sh" <<PLUGIN
PROBE_PASSED=true
PROBE_REASON=""
PROBE_DECISION="deny"
probe_eval() {
  PROBE_PASSED=false
  PROBE_REASON=\$'first line\\nsecond line'
  PROBE_DECISION="$1"
  return 1
}
LANEKEEP_PLUGIN_EVALS="\${LANEKEEP_PLUGIN_EVALS:-} probe_eval"
PLUGIN
}

@test "unknown decision: a plugin warning with a two-line reason still warns" {
  _bash_plugin warn
  _expect ls warn
  [[ "$output" == *"first line second line"* ]]
}

@test "unknown decision: a plugin denial with a two-line reason keeps its reason" {
  _bash_plugin deny
  _expect ls deny
  [[ "$output" == *"first line second line"* ]]
  [[ "$output" != *"Unrecognized"* ]]
}

@test "unknown decision: a plugin with an empty name still denies" {
  _plugin '"deny","name":""'
  _expect ls deny
}

# Args: the whole JSON a non-bash plugin prints
_plugin_output() {
  _plugin '"deny"'
  printf '#!/usr/bin/env bash\ncat >/dev/null\necho %q\n' "$1" > "$TEST_TMP/lk/plugins.d/probe.plugin"
}

@test "unknown decision: a plugin with an empty decision denies" {
  _plugin '""'
  _expect ls deny
}

@test "unknown decision: a plugin whose 'passed' is a string denies" {
  _plugin_output '{"passed":"false","reason":"probe","decision":"deny"}'
  _expect ls deny
}

@test "unknown decision: a plugin that passes is still allowed" {
  _plugin_output '{"passed":true,"reason":""}'
  _expect ls allow
}

@test "unknown decision: a bash plugin that prints output still denies" {
  _bash_plugin deny
  sed -i 's/^probe_eval() {$/probe_eval() {\n  echo debug output/' "$TEST_TMP/lk/plugins.d/probe.plugin.sh"
  _expect ls deny
}

@test "unknown decision: a bash plugin whose 'passed' is not true denies" {
  _bash_plugin deny
  sed -i 's/PROBE_PASSED=false/PROBE_PASSED=no/' "$TEST_TMP/lk/plugins.d/probe.plugin.sh"
  _expect ls deny
}

@test "unknown decision: a plugin with a denial but no 'passed' denies" {
  _plugin_output '{"reason":"probe","decision":"deny"}'
  _expect ls deny
}

@test "unknown decision: a plugin reporting nothing to say is allowed" {
  _plugin_output '{}'
  _expect ls allow
}

@test "unknown decision: a bash plugin that fails without setting 'passed' denies" {
  _bash_plugin deny
  sed -i 's/PROBE_PASSED=false/return 2/; s/^PROBE_PASSED=true$//' "$TEST_TMP/lk/plugins.d/probe.plugin.sh"
  _expect ls deny
}

@test "unknown decision: a bash plugin whose check does not exist denies" {
  _bash_plugin deny
  sed -i 's/^probe_eval() {$/unused() {/' "$TEST_TMP/lk/plugins.d/probe.plugin.sh"
  _expect ls deny
}

# Args: crash_policy. A bash plugin with one check that denies and one that fails.
_two_checks() {
  _bash_plugin deny
  cat >> "$TEST_TMP/lk/plugins.d/probe.plugin.sh" <<'PLUGIN'
broken_eval() { return 2; }
LANEKEEP_PLUGIN_EVALS="$LANEKEEP_PLUGIN_EVALS broken_eval"
PLUGIN
  _config ".plugins.crash_policy = \"$1\""
}

@test "unknown decision: a crashed check does not drop another check's denial" {
  _two_checks allow
  _expect ls deny
  [[ "$output" == *"first line second line"* ]]
}

@test "unknown decision: a crashed check follows crash_policy deny" {
  _two_checks deny
  _expect ls deny
  [[ "$output" == *"Plugin crashed"* ]]
}
