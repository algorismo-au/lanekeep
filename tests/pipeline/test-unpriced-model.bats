#!/usr/bin/env bats
# A model with no pricing is reported as unknown, never as $0.00

setup() {
  LANEKEEP_DIR="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export LANEKEEP_DIR
  TEST_TMP="$(mktemp -d)"
  export PROJECT_DIR="$TEST_TMP"
  export LANEKEEP_CONFIG_FILE="$TEST_TMP/lanekeep.json"
  export LANEKEEP_STATE_FILE="$TEST_TMP/state.json"
  export LANEKEEP_TASKSPEC_FILE="$TEST_TMP/taskspec.json"
  export LANEKEEP_TRACE_FILE="$TEST_TMP/.lanekeep/traces/test.jsonl"
  export LANEKEEP_CUMULATIVE_FILE="$TEST_TMP/.lanekeep/cumulative.json"
  export LANEKEEP_SESSIONS_DIR="$TEST_TMP/.lanekeep/sessions"
  export LANEKEEP_SESSION_ID="test-unpriced"
  unset LANEKEEP_TASK_ID LANEKEEP_MAX_COST LANEKEEP_MAX_TOTAL_COST
  mkdir -p "$TEST_TMP/.lanekeep/traces"
  cp "$LANEKEEP_DIR/defaults/lanekeep.json" "$LANEKEEP_CONFIG_FILE"
  PRICING="$LANEKEEP_DIR/data/pricing.json"
  source "$LANEKEEP_DIR/lib/cost-line.sh"
}

teardown() {
  rm -rf "$TEST_TMP" ; return 0
}

_set_config() {
  jq "$1" "$LANEKEEP_CONFIG_FILE" > "$TEST_TMP/c" && mv "$TEST_TMP/c" "$LANEKEEP_CONFIG_FILE"
}

_hook() {
  local model="$1"
  printf '{"type":"assistant","message":{"model":"%s","usage":{"input_tokens":1000,"output_tokens":10}}}\n' \
    "$model" > "$TEST_TMP/transcript.jsonl"
  echo "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"x\"},\"session_id\":\"s1\",\"transcript_path\":\"$TEST_TMP/transcript.jsonl\"}" \
    | "$LANEKEEP_DIR/bin/lanekeep-handler"
}

_state() {
  jq -n --arg m "$1" '{action_count:1,input_tokens:1000,output_tokens:100,token_count:1100,
    start_epoch:1700000000,session_id:"s1",model:$m}' > "$LANEKEEP_STATE_FILE"
}

@test "unpriced: calculation flags an unknown model" {
  eval "$(cumulative::_calc_cost_jq claude-example-9 1000 0 0 100 "$PRICING" "")"
  [ "$session_unpriced" = "true" ]
}

@test "unpriced: a listed model is not flagged" {
  eval "$(cumulative::_calc_cost_jq claude-opus-5-6 1000 0 0 100 "$PRICING" "")"
  [ "$session_unpriced" = "false" ]
}

@test "unpriced: complete overrides price an unlisted model" {
  _set_config '.budget.pricing_overrides."claude-example-9" = {input_per_mtok:1,output_per_mtok:2,cache_write_per_mtok:1,cache_read_per_mtok:1}'
  eval "$(cumulative::_calc_cost_jq claude-example-9 1000000 0 0 1000000 "$PRICING" "$LANEKEEP_CONFIG_FILE")"
  [ "$session_unpriced" = "false" ]
  [ "$session_cost" = "3" ]
}

@test "unpriced: partial overrides leave an unlisted model unpriced" {
  _set_config '.budget.pricing_overrides."claude-example-9" = {input_per_mtok:1}'
  eval "$(cumulative::_calc_cost_jq claude-example-9 1000 0 0 100 "$PRICING" "$LANEKEEP_CONFIG_FILE")"
  [ "$session_unpriced" = "true" ]
}

@test "unpriced: cost line says unknown" {
  _state claude-example-9
  run cost_line::emit_cost_line session "" 0
  [[ "$output" == "unknown · 1 attempt"* ]]
  run cost_line::emit_json session ""
  [ "$(printf '%s' "$output" | jq -c '[.cost, .cost_incomplete]')" = '[null,true]' ]
}

@test "unpriced: finalized session is recorded and totals marked incomplete" {
  _state claude-example-9
  cumulative_init
  [ "$(jq .cost_unknown "$LANEKEEP_SESSIONS_DIR/s1.summary.json")" = "true" ]
  [ "$(jq .unpriced_sessions "$LANEKEEP_CUMULATIVE_FILE")" = "1" ]
}

@test "unpriced: task total mixing priced and unpriced is marked incomplete" {
  mkdir -p "$LANEKEEP_SESSIONS_DIR"
  echo '{"session_id":"a","task_id":"T","model":"claude-opus-5-6","cost":0.5}' > "$LANEKEEP_SESSIONS_DIR/a.summary.json"
  echo '{"session_id":"b","task_id":"T","model":"claude-example-9","cost":0,"cost_unknown":true}' > "$LANEKEEP_SESSIONS_DIR/b.summary.json"
  run cost_line::emit_cost_line task T 0
  [[ "$output" == '$0.50 (incomplete) · 2 attempts'* ]]
}

@test "unpriced: warns once per session when a cost limit is set, without blocking" {
  _set_config '.budget.max_cost = 5'
  run _hook claude-example-9
  [ "$(printf '%s' "$output" | jq -r .decision)" = "warn" ]
  [[ "$(printf '%s' "$output" | jq -r .warn)" == *"cost limits cannot be checked"* ]]
  run _hook claude-example-9
  [ "$(printf '%s' "$output" | jq -r .decision)" = "allow" ]
}

@test "unpriced: no warning without a cost limit" {
  _set_config 'del(.budget.max_cost, .budget.max_total_cost, .budget.max_task_cost)'
  run _hook claude-example-9
  [ "$(printf '%s' "$output" | jq -r .decision)" = "allow" ]
}

@test "unpriced: no warning for a listed model" {
  _set_config '.budget.max_cost = 5'
  run _hook claude-opus-5-6
  [ "$(printf '%s' "$output" | jq -r .decision)" = "allow" ]
}
