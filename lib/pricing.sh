#!/usr/bin/env bash
# Rate lookup shared by the cost calculations

# jq: lk_rates($models; $ovr; $model) is the model's rates with overrides
# applied, or null when any of the four is missing (unpriced).
LANEKEEP_RATES_JQ='
def lk_rates($models; $ovr; $model):
  ($model | sub("-[0-9]{8}$"; "")) as $short
  | (($models[$model] // $models[$short]) // {}) + (($ovr[$model] // $ovr[$short]) // {})
  | if has("input_per_mtok") and has("output_per_mtok")
       and has("cache_write_per_mtok") and has("cache_read_per_mtok")
    then . else null end;
'

# Args: model pricing_file overrides_json. Returns 0 when the model has rates.
pricing::is_priced() {
  jq -e --arg model "$1" --argjson overrides "${3:-{\}}" \
    "$LANEKEEP_RATES_JQ"'lk_rates(.models; $overrides; $model) != null' \
    "$2" >/dev/null 2>&1
}
