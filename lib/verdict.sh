#!/usr/bin/env bash
# How the checks' verdicts combine: deny > ask > warn > allow.

# Sets VERDICT_RANK. A word we don't know counts as deny.
# shellcheck disable=SC2034  # read by the evaluators
verdict::rank() {
  case "$1" in
    allow) VERDICT_RANK=0 ;;
    warn)  VERDICT_RANK=1 ;;
    ask)   VERDICT_RANK=2 ;;
    *)     VERDICT_RANK=3 ;;
  esac
}

# Add one check's verdict to those before it. Only a deny sets BLOCKED, which
# stops the checks that follow. Updates the caller's BLOCKED, BLOCK_DECISION,
# BLOCK_REASON, BLOCK_HINT and WARN_REASON.
# Args: decision reason [hint]
verdict::add() {
  local decision="$1" reason="$2" hint="${3:-}"
  case "$decision" in
    allow) ;;
    warn)
      reason="${reason/\[LaneKeep\] DENIED/[LaneKeep] WARNING}"
      WARN_REASON="${WARN_REASON:+${WARN_REASON}; }${reason}"
      ;;
    ask)
      [ "$BLOCKED" != true ] || return 0
      if [ "$BLOCK_DECISION" = "ask" ]; then
        BLOCK_REASON="${BLOCK_REASON}; ${reason}"
      else
        BLOCK_DECISION="ask"
        BLOCK_REASON="$reason"
      fi
      [ -n "$BLOCK_HINT" ] || BLOCK_HINT="$hint"
      ;;
    *)
      [ "$decision" = "deny" ] \
        || reason="${reason}\nUnrecognized decision '${decision}', so the call is denied"
      BLOCKED=true
      BLOCK_DECISION="deny"
      BLOCK_REASON="$reason"
      BLOCK_HINT="$hint"
      ;;
  esac
}
