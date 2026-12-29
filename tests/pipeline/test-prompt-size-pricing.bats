#!/usr/bin/env bats
# Models priced by prompt length (claude-haiku-5-5: over 100,000 tokens)

setup() {
  LANEKEEP_DIR="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export LANEKEEP_DIR
  TEST_TMP="$(mktemp -d)"
  PRICING="$LANEKEEP_DIR/data/pricing.json"
  source "$LANEKEEP_DIR/lib/cumulative.sh"
}

teardown() {
  rm -rf "$TEST_TMP" ; return 0
}

_cost() {
  eval "$(cumulative::_calc_cost_jq claude-haiku-5-5 "$1" 0 0 "$2" "$PRICING" "${3:-}")"
  printf '%s' "$session_cost"
}

@test "prompt-size: a prompt of exactly 100000 tokens pays the lower rate" {
  [ "$(_cost 100000 1000000)" = "0.51" ]
}

@test "prompt-size: a longer prompt pays the higher rate for input and output" {
  [ "$(_cost 200000 1000000)" = "2.6" ]
}

@test "prompt-size: a user override wins over both rates" {
  echo '{"budget":{"pricing_overrides":{"claude-haiku-5-5":{"input_per_mtok":1,"output_per_mtok":1}}}}' > "$TEST_TMP/c.json"
  [ "$(_cost 200000 1000000 "$TEST_TMP/c.json")" = "1.2" ]
}

@test "prompt-size: the session cost limit uses the higher rate for a long prompt" {
  export PROJECT_DIR="$TEST_TMP" LANEKEEP_CONFIG_FILE="$TEST_TMP/lanekeep.json"
  export LANEKEEP_STATE_FILE="$TEST_TMP/state.json" LANEKEEP_TASKSPEC_FILE="$TEST_TMP/taskspec.json"
  export LANEKEEP_TRACE_FILE="$TEST_TMP/trace.jsonl" LANEKEEP_SESSION_ID=t
  export LANEKEEP_CUMULATIVE_FILE="$TEST_TMP/cumulative.json"
  unset LANEKEEP_TASK_ID LANEKEEP_MAX_COST LANEKEEP_MAX_TOTAL_COST
  # 200k tokens cost $0.10 at the higher rate and $0.02 at the lower one
  jq '.budget.max_cost = 0.05' "$LANEKEEP_DIR/defaults/lanekeep.json" > "$LANEKEEP_CONFIG_FILE"
  echo '{"type":"assistant","message":{"model":"claude-haiku-5-5","usage":{"input_tokens":200000,"output_tokens":10}}}' > "$TEST_TMP/t.jsonl"
  run bash -c 'echo "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"x\"},\"session_id\":\"s1\",\"transcript_path\":\"$1\"}" | "$2/bin/lanekeep-handler"' _ "$TEST_TMP/t.jsonl" "$LANEKEEP_DIR"
  [ "$(printf '%s' "$output" | jq -r .decision)" = "deny" ]
  [[ "$output" == *"Session cost budget exceeded"* ]]
}
