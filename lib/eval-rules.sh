#!/usr/bin/env bash
# shellcheck disable=SC2034  # RULES_* globals set here, read externally via indirection
# Rule engine evaluator: processes unified decision table from lanekeep.json .rules[]
# First-match-wins, replaces hardblock + codediff when rules are present.

RULES_PASSED=true
RULES_REASON=""
RULES_HINT=""
RULES_DECISION="allow"
RULES_COMPLIANCE="[]"
RULES_COMPLIANCE_TAGS="[]"
RULES_INTENT=""

# Verify Ed25519 signature on a Pro compliance pack's rules file.
# Free/community packs pass without check. Pro packs require valid signature.
# Supports key rotation: if no explicit pubkey given, tries all *.pub files in
# keys/ directory — first valid match wins.
# Returns: 0 = valid (or free), 1 = invalid/tampered, 2 = unsigned or no pubkey
verify_pack_rules() {
  local rules_file="$1"
  local pubkey_pem="${2:-}"

  [ -f "$rules_file" ] || return 2

  local content
  content=$(cat "$rules_file") || return 2

  # Free/community packs don't need signatures
  local tier
  tier=$(printf '%s' "$content" | jq -r '.tier // "free"' 2>/dev/null) || tier="free"
  case "$tier" in
    free|community) return 0 ;;
  esac

  # Source signing module if not already loaded
  if ! declare -f verify_inline_sig >/dev/null 2>&1; then
    [ -f "${LANEKEEP_DIR:-}/lib/signing.sh" ] || return 2
    source "${LANEKEEP_DIR}/lib/signing.sh"
  fi

  # Explicit key: argument or config override — skip rotation
  if [ -z "$pubkey_pem" ]; then
    pubkey_pem=$(jq -r '.signing.pack_pubkey_path // .signing.pubkey_path // ""' \
      "${LANEKEEP_CONFIG_FILE:-/dev/null}" 2>/dev/null) || pubkey_pem=""
  fi
  if [ -n "$pubkey_pem" ]; then
    verify_inline_sig "$content" "$pubkey_pem"
    return
  fi

  # Key rotation: try all *.pub files in keys/ (first valid match wins)
  # Return codes from verify_inline_sig:
  #   0 = valid signature
  #   1 = signature present but invalid for this key
  #   2 = unsigned (no _signature field) or no tools/pubkey
  local keys_dir="${LANEKEEP_DIR:-}/keys"
  local any_key=false found_sig=false rc=0
  for pub in "$keys_dir"/*.pub; do
    [ -f "$pub" ] || continue
    any_key=true
    rc=0
    verify_inline_sig "$content" "$pub" || rc=$?
    case "$rc" in
      0) return 0 ;;        # valid — matched this key
      1) found_sig=true ;;  # signature present, wrong for this key — keep trying
      # 2 = unsigned or tools unavailable — keep trying
    esac
  done

  if [ "$any_key" = "false" ]; then
    return 2  # no public keys configured
  fi
  if [ "$found_sig" = "false" ]; then
    return 2  # pack has no _signature field
  fi
  return 1  # signature present but no key matched (tampered or old key)
}

rules_enabled() {
  [ "${_CFG_RULES_COUNT:-0}" -gt 0 ]
}

validate_patterns() {
  local config="${1:-$LANEKEEP_CONFIG_FILE}"
  [ -f "$config" ] || return 0
  local issues
  # shellcheck disable=SC2016  # single-quoted jq program — $ is jq syntax, not shell expansion
  issues=$(timeout 3 jq -r '
    def safe_test(pat; flags): try test(pat; flags) catch "invalid";

    # Collect all regex patterns from rules and policies
    [
      (.rules // [] | .[] | .match // {} |
        ([.pattern, .target, .tool] | map(select(. != null and . != "")) | .[])
      ),
      (.policies // {} | to_entries[] | .value |
        ((.denied // []) + (.allowed // []) | .[])
      )
    ] |
    map(select(. != null and . != "")) | unique | .[] |
    . as $pat |
    # Test 1: is the regex valid?
    if ("" | safe_test($pat; "i")) == "invalid" then
      "WARN: invalid regex: " + $pat
    # Test 2: nested quantifiers (ReDoS indicator)
    elif ($pat | test("\\([^)]*[+*]\\)[+*]")) then
      "WARN: nested quantifiers (ReDoS risk): " + $pat
    else empty end
  ' "$config" 2>/dev/null) || true
  if [ -n "$issues" ]; then
    printf '%s\n' "$issues" | while IFS= read -r line; do
      echo "[LaneKeep] $line" >&2
    done
    return 1
  fi
  return 0
}

policies_check() {
  local tool_name="$1"
  local tool_input="$2"
  local config="$LANEKEEP_CONFIG_FILE"

  # Skip if no policies section exists (use pre-extracted flag when available)
  local has_policies
  if [ -n "${_CFG_HAS_POLICIES+x}" ]; then
    has_policies="$_CFG_HAS_POLICIES"
  else
    has_policies=$(jq 'has("policies") and (.policies | length > 0)' "$config" 2>/dev/null) || return 0
  fi
  [ "$has_policies" = "true" ] || return 0

  # Distinct mcp__* tool count for policies.mcp_inventory count ceiling.
  # Cheap path: when mcp_inventory is disabled (default), stay at 0 and skip the
  # trace scan entirely. When enabled but no trace file exists yet, the current
  # event still counts if it's an mcp__* tool. Trace write happens AFTER this
  # check (see lanekeep-handler), so the current tool_name must be OR'd in.
  local tool_count=0
  local _mi_enabled="${_CFG_MCP_INVENTORY_ENABLED:-}"
  if [ -z "$_mi_enabled" ]; then
    _mi_enabled=$(jq -r '.policies.mcp_inventory.enabled // false' "$config" 2>/dev/null) || _mi_enabled=false
  fi
  if [ "$_mi_enabled" = "true" ]; then
    if [ -n "${LANEKEEP_TRACE_FILE:-}" ] && [ -f "$LANEKEEP_TRACE_FILE" ]; then
      tool_count=$(jq -s --arg cur "$tool_name" '
        ([.[] | .tool_name // empty] + [$cur])
        | map(select(startswith("mcp__")))
        | unique | length' "$LANEKEEP_TRACE_FILE" 2>/dev/null) || tool_count=0
      [ -z "$tool_count" ] && tool_count=0
    elif [[ "$tool_name" == mcp__* ]]; then
      tool_count=1
    fi
  fi

  local result
  # shellcheck disable=SC2016  # single-quoted jq program — $ is jq syntax, not shell expansion
  result=$(timeout 5 jq -c --arg tool "$tool_name" --arg input "$tool_input" --argjson tool_count "$tool_count" '
    # VULN-07: safe_test wraps test() in try-catch to prevent regex injection crashes
    def safe_test(pat; flags): try test(pat; flags) catch false;
    def safe_test(pat): try test(pat) catch false;

    def is_glob:
      (test("\\\\") | not) and test("[*?]");

    def glob_to_regex:
      gsub("\\?"; "\u0002") |
      gsub("\\*\\*"; "\u0001") |
      gsub("\\."; "\\.") |
      gsub("\\+"; "\\+") | gsub("\\^"; "\\^") | gsub("\\$"; "\\$") |
      gsub("\\{"; "\\{") | gsub("\\}"; "\\}") |
      gsub("\\("; "\\(") | gsub("\\)"; "\\)") |
      gsub("\\|"; "\\|") | gsub("\\["; "\\[") | gsub("\\]"; "\\]") |
      gsub("\\*"; "[^/]*") |
      gsub("\u0001/"; "(.*/)?") |
      gsub("\u0001"; ".*") |
      gsub("\u0002"; "[^/]");

    def glob_anchored:
      . as $orig | glob_to_regex |
      if ($orig | contains("/")) then "^" + . + "$"
      else "(^|/)" + . + "$" end;

    def path_match($path):
      . as $pat |
      if ($pat | is_glob) then ($pat | glob_anchored as $re | $path | safe_test($re; "i"))
      else ($path | safe_test($pat; "i")) end;

    .policies as $raw_p |

    # Phase 0: Auto-migrate old format to symmetric model
    ($raw_p |
      if has("allowed_extensions") or has("allowed_repos") or has("denied_domains") or has("denied_ips") then
        (if has("allowed_extensions") then {extensions: {default: "deny", allowed: .allowed_extensions, denied: []}} else {} end) +
        (if has("allowed_repos") then {repos: {default: "deny", allowed: .allowed_repos, denied: []}} else {} end) +
        (if has("denied_domains") then {domains: {default: "allow", allowed: [], denied: .denied_domains}} else {} end) +
        (if has("denied_ips") then {ips: {default: "allow", allowed: [], denied: .denied_ips}} else {} end)
      else . end
    ) as $p |

    ($input | ascii_downcase) as $lower_input |
    ($tool | ascii_downcase) as $lower_tool |

    # Extract file extension from tool_input (for Write/Edit/Read)
    (try ($input | fromjson | .file_path // "") catch "") as $file_path |
    ($file_path | if . != "" then (. | split(".") | if length > 1 then "." + last else "" end) else "" end) as $ext |

    # Extract command string from tool_input (for Bash)
    (try ($input | fromjson | .command // "") catch "") as $cmd_str |

    # Quote-stripped command for evasion detection
    ($cmd_str | gsub("[\u0027\u0022]"; "")) as $cmd_clean |

    # --- Network surface: tool-type-aware string for network policies ---
    (if $lower_tool == "bash" then $cmd_str
     elif ($lower_tool | test("^(write|edit|read)$")) then $file_path
     else $lower_input end) as $network_surface |

    # --- Extract domains from URLs + bare domain patterns ---
    (if $network_surface == "" then []
     else
       (try ([($network_surface | match("(https?|ftp|ssh|telnet)://([^/:\"\\s]+)"; "gi"))] | map(.captures[1].string)) catch []) +
       (try ([($network_surface | match("\\b([a-zA-Z0-9][-a-zA-Z0-9]*\\.(com|net|org|io|dev|co|edu|gov|mil|int|info|biz|xyz|app|cloud|ai))\\b"; "gi"))] | map(.captures[0].string)) catch [])
       | unique | map(ascii_downcase)
     end) as $extracted_domains |

    # --- Extract IPs (N.N.N.N) from network surface ---
    (if $network_surface == "" then []
     else try ([($network_surface | match("\\b([0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3})\\b"; "g"))] | map(.captures[0].string) | unique) catch []
     end) as $extracted_ips |

    # --- Extract ports from URL-like patterns ---
    (if $network_surface == "" then []
     else
       (try ([($network_surface | match("://[^/:]+:([0-9]+)"; "g"))] | map(.captures[0].string)) catch []) +
       (try ([($network_surface | match("@[^/:]+:([0-9]+)"; "g"))] | map(.captures[0].string)) catch [])
       | unique
     end) as $extracted_ports |

    # --- Extract protocol schemes ---
    (if $network_surface == "" then []
     else try ([($network_surface | match("([a-zA-Z][a-zA-Z0-9+.-]*)://"; "g"))] | map(.captures[0].string | ascii_downcase) | unique) catch []
     end) as $extracted_protocols |

    # --- Extract git branch ref (positional parsing) ---
    (if ($lower_tool == "bash") and ($cmd_str | test("git\\s+(push|checkout|switch|merge|branch|rebase)"; "i")) then
      if ($cmd_str | test("git\\s+push"; "i")) then
        try ([($cmd_str | match("git\\s+push\\s+(.+)$"; "i") | .captures[0].string) |
          split(" ") | map(select(length > 0)) | .[] | select(test("^-") | not)] |
          if length >= 2 then
            if (.[1] | contains(":")) then (.[1] | split(":") | last)
            else .[1] end
          else null end) catch null
      elif ($cmd_str | test("git\\s+(checkout|switch|merge|rebase)"; "i")) then
        try ([($cmd_str | match("git\\s+(?:checkout|switch|merge|rebase)\\s+(.+)$"; "i") | .captures[0].string) |
          split(" ") | map(select(length > 0)) | .[] | select(test("^-") | not)] |
          if length >= 1 then last else null end) catch null
      elif ($cmd_str | test("git\\s+branch"; "i")) then
        try ([($cmd_str | match("git\\s+branch\\s+(.+)$"; "i") | .captures[0].string) |
          split(" ") | map(select(length > 0)) | .[] | select(test("^-") | not)] |
          if length >= 1 then last else null end) catch null
      else null end
    else null end) as $extracted_branch |

    # Phase 1: Evaluate each category — denied[] wins > allowed[] > default
    # Each category can be disabled with "enabled": false — skip silently

    # tools: all tools, regex match on tool name
    (if ($p | has("tools")) and (if ($p.tools | has("enabled")) then $p.tools.enabled else true end) then
      ($p.tools) as $cat |
      ($cat.default // "allow") as $def |
      ($cat.denied // [] | map(select(. as $pat | $tool | safe_test($pat; "i"))) | first // null) as $matched_denied |
      if $matched_denied != null then
        {ok: false, reason: ("[LaneKeep] DENIED by Policy (tools)\nTool \"" + $tool + "\" is in the denied list"), policy: "tools"}
      elif ($cat.allowed // [] | any(. as $pat | $tool | safe_test($pat; "i"))) then
        {ok: true}
      elif $def == "deny" then
        {ok: false, reason: ("[LaneKeep] DENIED by Policy (tools)\nTool \"" + $tool + "\" is not in the allowed list"), policy: "tools"}
      else {ok: true} end
    else {ok: true} end) |

    # extensions: Write/Edit/Read only, exact string match
    if .ok then
    (if ($p | has("extensions")) and (if ($p.extensions | has("enabled")) then $p.extensions.enabled else true end) and ($lower_tool | test("^(write|edit|read)$")) and $ext != "" then
      ($p.extensions) as $cat |
      ($cat.default // "allow") as $def |
      if ($cat.denied // [] | any(. == $ext)) then
        {ok: false, reason: ("[LaneKeep] DENIED by Policy (extensions)\nFile extension \"" + $ext + "\" is in the denied list"), policy: "extensions"}
      elif ($cat.allowed // [] | any(. == $ext)) then
        {ok: true}
      elif $def == "deny" then
        {ok: false, reason: ("[LaneKeep] DENIED by Policy (extensions)\nFile extension \"" + $ext + "\" is not in the allowed list"), policy: "extensions"}
      else {ok: true} end
    else {ok: true} end)
    else . end |

    # paths: Write/Edit/Read only, regex match on file_path
    if .ok then
      if ($p | has("paths")) and (if ($p.paths | has("enabled")) then $p.paths.enabled else true end) and ($lower_tool | test("^(write|edit|read)$")) and $file_path != "" then
        ($p.paths) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $pat | path_match($file_path))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (paths)\nPath \"" + $file_path + "\" is in the denied list"), policy: "paths"}
        elif ($cat.allowed // [] | any(. as $pat | $pat | path_match($file_path))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (paths)\nPath \"" + $file_path + "\" is not in the allowed list"), policy: "paths"}
        else {ok: true} end
      else . end
    else . end |

    # commands: Bash only, regex match on command string (+ quote-stripped variant)
    if .ok then
      if ($p | has("commands")) and (if ($p.commands | has("enabled")) then $p.commands.enabled else true end) and ($lower_tool == "bash") and $cmd_str != "" then
        ($p.commands) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat |
          ($cmd_str | safe_test($pat; "i")) or ($cmd_clean | safe_test($pat; "i"))
        )) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (commands)\nCommand is in the denied list"), policy: "commands"}
        elif ($cat.allowed // [] | any(. as $pat |
          ($cmd_str | safe_test($pat; "i")) or ($cmd_clean | safe_test($pat; "i"))
        )) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (commands)\nCommand is not in the allowed list"), policy: "commands"}
        else {ok: true} end
      else . end
    else . end |

    # arguments: Bash only, regex match on command string flags (+ quote-stripped variant)
    if .ok then
      if ($p | has("arguments")) and (if ($p.arguments | has("enabled")) then $p.arguments.enabled else true end) and ($lower_tool == "bash") and $cmd_str != "" then
        ($p.arguments) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat |
          ($cmd_str | safe_test($pat; "i")) or ($cmd_clean | safe_test($pat; "i"))
        )) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (arguments)\nArgument pattern is in the denied list"), policy: "arguments"}
        elif ($cat.allowed // [] | any(. as $pat |
          ($cmd_str | safe_test($pat; "i")) or ($cmd_clean | safe_test($pat; "i"))
        )) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (arguments)\nArgument pattern is not in the allowed list"), policy: "arguments"}
        else {ok: true} end
      else . end
    else . end |

    # repos: Bash only, git commands, regex match
    if .ok then
      if ($p | has("repos")) and (if ($p.repos | has("enabled")) then $p.repos.enabled else true end) and ($lower_tool == "bash") and ($lower_input | test("git\\s+(clone|push|pull|fetch|remote)")) then
        ($p.repos) as $cat |
        ($cat.default // "allow") as $def |
        if ($cat.denied // [] | any(. as $pat | $lower_input | safe_test($pat; "i"))) then
          {ok: false, reason: "[LaneKeep] DENIED by Policy (repos)\nRepository is in the denied list", policy: "repos"}
        elif ($cat.allowed // [] | any(. as $pat | $lower_input | safe_test($pat; "i"))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: "[LaneKeep] DENIED by Policy (repos)\nRepository not in the allowed list", policy: "repos"}
        else {ok: true} end
      else . end
    else . end |

    # branches: Bash only, git branch-related commands, regex match on extracted branch
    if .ok then
      if ($p | has("branches")) and (if ($p.branches | has("enabled")) then $p.branches.enabled else true end) and ($lower_tool == "bash") and ($extracted_branch != null) then
        ($p.branches) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $extracted_branch | safe_test($pat; "i"))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (branches)\nBranch pattern is in the denied list"), policy: "branches"}
        elif ($cat.allowed // [] | any(. as $pat | $extracted_branch | safe_test($pat; "i"))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (branches)\nBranch pattern is not in the allowed list"), policy: "branches"}
        else {ok: true} end
      else . end
    else . end |

    # registries: Bash only, package install commands, regex match on command string
    if .ok then
      if ($p | has("registries")) and (if ($p.registries | has("enabled")) then $p.registries.enabled else true end) and ($lower_tool == "bash") and ($cmd_str | test("(npm|pip|cargo|gem|yarn|pnpm)\\s+install"; "i")) then
        ($p.registries) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $cmd_str | safe_test($pat; "i"))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (registries)\nRegistry pattern is in the denied list"), policy: "registries"}
        elif ($cat.allowed // [] | any(. as $pat | $cmd_str | safe_test($pat; "i"))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (registries)\nRegistry pattern is not in the allowed list"), policy: "registries"}
        else {ok: true} end
      else . end
    else . end |

    # packages: Bash only, package install commands, regex match on package names
    if .ok then
      if ($p | has("packages")) and (if ($p.packages | has("enabled")) then $p.packages.enabled else true end) and ($lower_tool == "bash") and ($cmd_str | test("(npm|pip|cargo|gem|yarn|pnpm)\\s+install"; "i")) then
        ($p.packages) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $cmd_str | safe_test($pat; "i"))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (packages)\nPackage pattern is in the denied list"), policy: "packages"}
        elif ($cat.allowed // [] | any(. as $pat | $cmd_str | safe_test($pat; "i"))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (packages)\nPackage pattern is not in the allowed list"), policy: "packages"}
        else {ok: true} end
      else . end
    else . end |

    # docker: Bash only, docker commands, regex match on command string
    if .ok then
      if ($p | has("docker")) and (if ($p.docker | has("enabled")) then $p.docker.enabled else true end) and ($lower_tool == "bash") and ($cmd_str | test("docker\\s+(run|exec|pull|build|push|compose)"; "i")) then
        ($p.docker) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $cmd_str | safe_test($pat; "i"))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (docker)\nDocker pattern is in the denied list"), policy: "docker"}
        elif ($cat.allowed // [] | any(. as $pat | $cmd_str | safe_test($pat; "i"))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (docker)\nDocker pattern is not in the allowed list"), policy: "docker"}
        else {ok: true} end
      else . end
    else . end |

    # domains: all tools, regex match against extracted domains
    if .ok then
      if ($p | has("domains")) and (if ($p.domains | has("enabled")) then $p.domains.enabled else true end) and ($extracted_domains | length > 0) then
        ($p.domains) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | ($extracted_domains | any(safe_test($pat; "i"))))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (domains)\nBlocked domain pattern: " + $matched_denied), policy: "domains"}
        elif ($cat.allowed // [] | any(. as $pat | ($extracted_domains | any(safe_test($pat; "i"))))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: "[LaneKeep] DENIED by Policy (domains)\nDomain not in the allowed list", policy: "domains"}
        else {ok: true} end
      else . end
    else . end |

    # ips: all tools, regex match against extracted IPs
    if .ok then
      if ($p | has("ips")) and (if ($p.ips | has("enabled")) then $p.ips.enabled else true end) and ($extracted_ips | length > 0) then
        ($p.ips) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | ($extracted_ips | any(safe_test($pat; "i"))))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (ips)\nBlocked IP pattern: " + $matched_denied), policy: "ips"}
        elif ($cat.allowed // [] | any(. as $pat | ($extracted_ips | any(safe_test($pat; "i"))))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: "[LaneKeep] DENIED by Policy (ips)\nIP not in the allowed list", policy: "ips"}
        else {ok: true} end
      else . end
    else . end |

    # ports: all tools, regex match against extracted ports
    if .ok then
      if ($p | has("ports")) and (if ($p.ports | has("enabled")) then $p.ports.enabled else true end) and ($extracted_ports | length > 0) then
        ($p.ports) as $cat |
        ($cat.default // "allow") as $def |
        ($extracted_ports | map(":" + .)) as $port_strings |
        ($cat.denied // [] | map(select(. as $pat | ($port_strings | any(safe_test($pat; "i"))))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (ports)\nPort pattern is in the denied list"), policy: "ports"}
        elif ($cat.allowed // [] | any(. as $pat | ($port_strings | any(safe_test($pat; "i"))))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (ports)\nPort pattern is not in the allowed list"), policy: "ports"}
        else {ok: true} end
      else . end
    else . end |

    # protocols: all tools, regex match against extracted protocols
    if .ok then
      if ($p | has("protocols")) and (if ($p.protocols | has("enabled")) then $p.protocols.enabled else true end) and ($extracted_protocols | length > 0) then
        ($p.protocols) as $cat |
        ($cat.default // "allow") as $def |
        ($extracted_protocols | map(. + "://")) as $proto_strings |
        ($cat.denied // [] | map(select(. as $pat | ($proto_strings | any(safe_test($pat; "i"))))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (protocols)\nProtocol pattern is in the denied list"), policy: "protocols"}
        elif ($cat.allowed // [] | any(. as $pat | ($proto_strings | any(safe_test($pat; "i"))))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (protocols)\nProtocol pattern is not in the allowed list"), policy: "protocols"}
        else {ok: true} end
      else . end
    else . end |

    # env_vars: Bash only, regex match on command string
    if .ok then
      if ($p | has("env_vars")) and (if ($p.env_vars | has("enabled")) then $p.env_vars.enabled else true end) and ($lower_tool == "bash") then
        ($p.env_vars) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $cmd_str | safe_test($pat; "i"))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (env_vars)\nEnv var pattern is in the denied list"), policy: "env_vars"}
        elif ($cat.allowed // [] | any(. as $pat | $cmd_str | safe_test($pat; "i"))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (env_vars)\nEnv var pattern is not in the allowed list"), policy: "env_vars"}
        else {ok: true} end
      else . end
    else . end |

    # governance_paths: Write/Edit/Read, regex match on file_path
    if .ok then
      if ($p | has("governance_paths")) and (if ($p.governance_paths | has("enabled")) then $p.governance_paths.enabled else true end) and ($lower_tool | test("^(write|edit|read)$")) and $file_path != "" then
        ($p.governance_paths) as $cat |
        ($cat.default // "allow") as $def |
        ($cat.denied // [] | map(select(. as $pat | $pat | path_match($file_path))) | first // null) as $matched_denied |
        if $matched_denied != null then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (governance_paths)\nPath \"" + $file_path + "\" is in the denied list"), policy: "governance_paths"}
        elif ($cat.allowed // [] | any(. as $pat | $pat | path_match($file_path))) then
          {ok: true}
        elif $def == "deny" then
          {ok: false, reason: ("[LaneKeep] DENIED by Policy (governance_paths)\nPath \"" + $file_path + "\" is not in the allowed list"), policy: "governance_paths"}
        else {ok: true} end
      else . end
    else . end |

    # shell_configs: Write/Edit/Read/Bash, regex match on file_path or command string
    if .ok then
      if ($p | has("shell_configs")) and (if ($p.shell_configs | has("enabled")) then $p.shell_configs.enabled else true end) and ($lower_tool | test("^(write|edit|read|bash)$")) then
        ($p.shell_configs) as $cat |
        ($cat.default // "allow") as $def |
        if $file_path != "" then
          ($cat.denied // [] | map(select(. as $pat | $pat | path_match($file_path))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (shell_configs)\nShell config pattern is in the denied list"), policy: "shell_configs"}
          elif ($cat.allowed // [] | any(. as $pat | $pat | path_match($file_path))) then
            {ok: true}
          elif $def == "deny" then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (shell_configs)\nShell config pattern is not in the allowed list"), policy: "shell_configs"}
          else {ok: true} end
        elif $cmd_str != "" then
          ($cat.denied // [] | map(select(. as $pat | $cmd_str | safe_test($pat; "i"))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (shell_configs)\nShell config pattern is in the denied list"), policy: "shell_configs"}
          elif ($cat.allowed // [] | any(. as $pat | $cmd_str | safe_test($pat; "i"))) then
            {ok: true}
          elif $def == "deny" then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (shell_configs)\nShell config pattern is not in the allowed list"), policy: "shell_configs"}
          else {ok: true} end
        else . end
      else . end
    else . end |

    # registry_configs: Write/Edit/Read/Bash, glob match on file_path, regex on command string
    if .ok then
      if ($p | has("registry_configs")) and (if ($p.registry_configs | has("enabled")) then $p.registry_configs.enabled else true end) and ($lower_tool | test("^(write|edit|read|bash)$")) then
        ($p.registry_configs) as $cat |
        ($cat.default // "allow") as $def |
        if $file_path != "" then
          ($cat.denied // [] | map(select(. as $pat | $pat | path_match($file_path))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (registry_configs)\nRegistry config pattern is in the denied list"), policy: "registry_configs"}
          elif ($cat.allowed // [] | any(. as $pat | $pat | path_match($file_path))) then
            {ok: true}
          elif $def == "deny" then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (registry_configs)\nRegistry config pattern is not in the allowed list"), policy: "registry_configs"}
          else {ok: true} end
        elif $cmd_str != "" then
          ($cat.denied // [] | map(select(. as $pat | $cmd_str | safe_test($pat; "i"))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (registry_configs)\nRegistry config pattern is in the denied list"), policy: "registry_configs"}
          elif ($cat.allowed // [] | any(. as $pat | $cmd_str | safe_test($pat; "i"))) then
            {ok: true}
          elif $def == "deny" then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (registry_configs)\nRegistry config pattern is not in the allowed list"), policy: "registry_configs"}
          else {ok: true} end
        else . end
      else . end
    else . end |

    # mcp_servers: any tool starting with mcp__, extract server name
    if .ok then
      if ($p | has("mcp_servers")) and (if ($p.mcp_servers | has("enabled")) then $p.mcp_servers.enabled else true end) and ($lower_tool | test("^mcp__")) then
        ($lower_tool | split("__") | if length >= 2 then .[1] else "" end) as $server |
        if $server != "" then
          ($p.mcp_servers) as $cat |
          ($cat.default // "allow") as $def |
          ($cat.denied // [] | map(select(. as $pat | $server | safe_test($pat; "i"))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (mcp_servers)\nMCP server \"" + $server + "\" is in the denied list"), policy: "mcp_servers"}
          elif ($cat.allowed // [] | any(. as $pat | $server | safe_test($pat; "i"))) then
            {ok: true}
          elif $def == "deny" then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (mcp_servers)\nMCP server \"" + $server + "\" is not in the allowed list"), policy: "mcp_servers"}
          else {ok: true} end
        else . end
      else . end
    else . end |

    # mcp_inventory: declared-set match (per-call) + distinct-tool count ceiling.
    # Disabled by default. Tri-state decision: each enforcement mode has its
    # own on_* field producing warn|ask|deny. First match wins, in this order:
    # undeclared_server > undeclared_tool > over_count. Only applies to
    # mcp__*-prefixed tools (non-MCP tools are governed by policies.tools).
    if .ok then
      if ($p | has("mcp_inventory")) and (($p.mcp_inventory.enabled // false) == true) and ($lower_tool | test("^mcp__")) then
        ($p.mcp_inventory) as $cat |
        ($lower_tool | split("__") | if length >= 2 then .[1] else "" end) as $server |
        # Declared servers / tools normalized to lowercase for case-insensitive match
        (($cat.declared_servers // []) | map(ascii_downcase)) as $decl_srv |
        (($cat.declared_tools // []) | map(ascii_downcase)) as $decl_tool |
        ($cat.max_tool_count // 25) as $max |
        if ($decl_srv | length) > 0 and $server != "" and (($decl_srv | index($server)) == null) then
          {ok: false,
           decision: ($cat.on_undeclared_server // "ask"),
           reason: ("[LaneKeep] Policy (mcp_inventory)\nMCP server \"" + $server + "\" is not in declared_servers"),
           policy: "mcp_inventory",
           subreason: "undeclared_server"}
        elif ($decl_tool | length) > 0 and (($decl_tool | index($lower_tool)) == null) then
          {ok: false,
           decision: ($cat.on_undeclared_tool // "ask"),
           reason: ("[LaneKeep] Policy (mcp_inventory)\nTool \"" + $lower_tool + "\" is not in declared_tools"),
           policy: "mcp_inventory",
           subreason: "undeclared_tool"}
        elif $tool_count > $max then
          {ok: false,
           decision: ($cat.on_excess // "warn"),
           reason: ("[LaneKeep] Policy (mcp_inventory)\nDistinct MCP tool count " + ($tool_count | tostring) + " exceeds max_tool_count " + ($max | tostring)),
           policy: "mcp_inventory",
           subreason: "over_count"}
        else . end
      else . end
    else . end |

    # hidden_chars: Write/Edit only, scan tool_input for invisible Unicode codepoints
    if .ok then
      if ($p | has("hidden_chars")) and (if ($p.hidden_chars | has("enabled")) then $p.hidden_chars.enabled else true end) and ($lower_tool | test("^(write|edit)$")) then
        ($p.hidden_chars) as $cat |
        ($cat.default // "deny") as $def |
        # Check allowed patterns first (exceptions like ZWJ for emoji)
        if ($cat.allowed // [] | length) > 0 then
          # Remove allowed chars from input, then check denied on remainder
          (reduce ($cat.allowed // [])[] as $allow_pat ($input; gsub($allow_pat; ""))) as $filtered_input |
          ($cat.denied // [] | map(select(. as $pat | $filtered_input | safe_test($pat))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (hidden_chars)\nHidden Unicode character detected matching pattern: " + $matched_denied + "\nThese characters can be used for trojan-source or content-smuggling attacks"), policy: "hidden_chars"}
          elif $def == "deny" then
            {ok: true}
          else {ok: true} end
        else
          ($cat.denied // [] | map(select(. as $pat | $input | safe_test($pat))) | first // null) as $matched_denied |
          if $matched_denied != null then
            {ok: false, reason: ("[LaneKeep] DENIED by Policy (hidden_chars)\nHidden Unicode character detected matching pattern: " + $matched_denied + "\nThese characters can be used for trojan-source or content-smuggling attacks"), policy: "hidden_chars"}
          else {ok: true} end
        end
      else . end
    else . end
  ' "$config" 2>/dev/null)
  local jq_exit=$?
  if [ "$jq_exit" -eq 124 ]; then
    RULES_PASSED=false; RULES_DECISION="deny"
    RULES_REASON="[LaneKeep] DENIED: Policy evaluation timed out (possible ReDoS)"
    RULES_HINT="DENIED: Policy evaluation timed out. Simplify the request and retry."
    return 1
  fi

  if [ -z "$result" ]; then
    return 0
  fi

  local ok decision policy subreason raw_reason
  ok=$(printf '%s' "$result" | jq -r '.ok')
  if [ "$ok" = "false" ]; then
    decision=$(printf '%s' "$result" | jq -r '.decision // "deny"')
    policy=$(printf '%s' "$result" | jq -r '.policy // empty')
    subreason=$(printf '%s' "$result" | jq -r '.subreason // empty')
    raw_reason=$(printf '%s' "$result" | jq -r '.reason')
    local _short="${raw_reason//$'\n'/ }"
    _short="${_short:0:120}"
    case "$decision" in
      ask)
        RULES_PASSED=false
        RULES_DECISION="ask"
        RULES_REASON="[LaneKeep] NEEDS APPROVAL (Policy ${policy})"$'\n'"${raw_reason}"
        if [ "$policy" = "mcp_inventory" ]; then
          case "$subreason" in
            undeclared_server)
              local _server
              _server=$(printf '%s' "$tool_name" | awk -F '__' '{print tolower($2)}')
              RULES_HINT="APPROVAL NEEDED: Tool from undeclared server '${_server}'. Confirm this server is expected." ;;
            undeclared_tool)
              RULES_HINT="APPROVAL NEEDED: Tool '${tool_name}' is not in declared_tools. Confirm and add if expected." ;;
            *)
              RULES_HINT="APPROVAL NEEDED: ${_short}. Confirm with the user in chat before continuing." ;;
          esac
        elif [ "$policy" = "mcp_servers" ]; then
          local _server
          _server=$(printf '%s' "$tool_name" | awk -F '__' '{print tolower($2)}')
          RULES_HINT="APPROVAL NEEDED: Tool from undeclared server '${_server}'. Confirm this server is expected."
        else
          RULES_HINT="APPROVAL NEEDED: ${_short}. Confirm with the user in chat before continuing."
        fi
        return 1
        ;;
      warn)
        RULES_PASSED=true
        RULES_DECISION="warn"
        RULES_REASON="[LaneKeep] WARNING (Policy ${policy})"$'\n'"${raw_reason}"
        RULES_HINT=""
        return 2
        ;;
      *)
        RULES_PASSED=false
        RULES_DECISION="deny"
        RULES_REASON="$raw_reason"
        # Detect mcp_servers policy denial — give an mcp-targeted hint per
        # the agent_hint catalog (undeclared MCP server bucket).
        if [ "$policy" = "mcp_servers" ]; then
          local _server
          _server=$(printf '%s' "$tool_name" | awk -F '__' '{print tolower($2)}')
          RULES_HINT="DENIED: Tool from undeclared server '${_server}'. This server is not in declared_servers."
        elif [ "$policy" = "mcp_inventory" ]; then
          RULES_HINT="DENIED: ${_short}."
        else
          RULES_HINT="DENIED: ${_short}."
        fi
        return 1
        ;;
    esac
  fi
  return 0
}

rules_eval() {
  local tool_name="$1"
  local tool_input="$2"
  RULES_PASSED=true
  RULES_REASON="No rule matched"
  RULES_HINT=""
  RULES_DECISION="allow"
  RULES_COMPLIANCE="[]"
  RULES_COMPLIANCE_TAGS="[]"
  RULES_INTENT=""

  local config="$LANEKEEP_CONFIG_FILE"

  # Check policies before rules.
  # Three exit codes: 0=pass, 1=deny/ask (RULES_* set, propagate fail), 2=warn
  # (RULES_DECISION="warn" set; skip rules-jq to preserve the warn).
  # The `|| _p_rc=$?` idiom is required because the handler runs under `set -e`.
  local _p_rc=0
  policies_check "$tool_name" "$tool_input" || _p_rc=$?
  case $_p_rc in
    0) ;;
    1) return 1 ;;
    2) return 0 ;;
  esac

  # Single jq call: find first matching enabled rule (first-match-wins)
  local result
  # shellcheck disable=SC2016  # single-quoted jq program — $ is jq syntax, not shell expansion
  result=$(timeout 5 jq -c --arg tool "$tool_name" --arg input "$tool_input" --arg env "${LANEKEEP_ENV:-}" --arg tier "${LANEKEEP_LICENSE_TIER:-community}" '
    # VULN-07: safe_test wraps test() in try-catch to prevent regex injection crashes
    def safe_test(pat; flags): try test(pat; flags) catch false;

    ($input | ascii_downcase) as $lower_input |
    ($lower_input | gsub("[\u0027\u0022\\\\]"; "")) as $lower_input_clean |
    ($tool | ascii_downcase) as $lower_tool |
    [.rules // [] | to_entries[] |
      select(.value.enabled != false) |
      # Tier filtering: skip rules whose type exceeds current license tier
      select(
        (.value.type // "free") as $t |
        if $tier == "enterprise" then true
        elif $tier == "pro" then ($t != "enterprise")
        else ($t == "free" or $t == null)
        end
      ) |
      .key as $idx | .value as $r |
      select(
        (($r.match.command // "") as $c |
          if $c == "" then true
          else (($lower_input | contains($c | ascii_downcase)) or
                ($lower_input_clean | contains($c | ascii_downcase)))
          end) and
        (($r.match.target // "") as $t |
          if $t == "" then true
          else (($lower_input | safe_test($t; "i")) or
                ($lower_input_clean | safe_test($t; "i")))
          end) and
        (($r.match.tool // "") as $tl |
          if $tl == "" then true
          else ($lower_tool | safe_test($tl; "i"))
          end) and
        (($r.match.pattern // "") as $p |
         ($r.match.pattern_cs // "") as $pcs |
          if $p == "" and $pcs == "" then true
          else
            (if $p == "" then false
             else (($lower_input | safe_test($p; "i")) or
                   ($lower_input_clean | safe_test($p; "i")))
             end)
            or
            (if $pcs == "" then false
             else ($input | safe_test($pcs; ""))
             end)
          end) and
        (($r.match.env // "") as $e |
          if $e == "" then true
          elif $env == "" then false
          else ($env | safe_test($e; "i"))
          end)
      ) |
      {index: $idx, decision: ($r.decision // "deny"),
       reason: ($r.reason // "Matched rule"),
       intent: ($r.intent // ""),
       rule_id: ($r.id // ""),
       category: ($r.category // ""),
       source: ($r.source // "default"),
       compliance: (($r.compliance // []) | join(", ")),
       compliance_arr: ($r.compliance // []),
       compliance_tags: ($r.compliance_tags // [])}
    ] | first // empty
  ' "$config" 2>/dev/null)
  local jq_exit=$?
  if [ "$jq_exit" -eq 124 ]; then
    RULES_PASSED=false; RULES_DECISION="deny"
    RULES_REASON="[LaneKeep] DENIED: Pattern evaluation timed out (possible ReDoS)"
    RULES_HINT="DENIED: Pattern evaluation timed out. Simplify the request and retry."
    return 1
  fi

  # No rule matched — allow
  if [ -z "$result" ]; then
    return 0
  fi

  # Extract all matched rule fields in a single jq call (7→1 subprocess)
  local decision reason intent index rule_id category compliance source
  eval "$(printf '%s' "$result" | jq -r '
    "decision=" + (.decision | tostring | @sh),
    "reason=" + (.reason | tostring | @sh),
    "intent=" + (.intent // "" | tostring | @sh),
    "index=" + (.index | tostring | @sh),
    "rule_id=" + (.rule_id // "" | tostring | @sh),
    "category=" + (.category | tostring | @sh),
    "source=" + (.source // "default" | tostring | @sh),
    "compliance=" + (.compliance // "" | tostring | @sh),
    "RULES_COMPLIANCE=" + (.compliance_arr // [] | tojson | @sh),
    "RULES_COMPLIANCE_TAGS=" + (.compliance_tags // [] | tojson | @sh)')"
  RULES_INTENT="$intent"

  RULES_DECISION="$decision"

  # Build tag suffix: "category [PCI-DSS 3.5.1, GDPR Art.32]" or "category, custom"
  local tag="$category"
  if [ "$source" = "custom" ]; then
    tag="${category:+${category}, }custom"
  fi
  if [ -n "$compliance" ]; then
    tag="${tag:+${tag} }[${compliance}]"
  fi

  # Rule identifier: prefer stable id (e.g. "sec-005") so traces survive
  # config/profile changes. Fall back to legacy 1-based array index.
  local rule_ref
  if [ -n "$rule_id" ]; then
    rule_ref="$rule_id"
  else
    rule_ref="#$((index+1))"
  fi

  # Append intent (the "why") when present
  local intent_line=""
  if [ -n "$intent" ]; then
    intent_line="\nWhy: ${intent}"
  fi

  case "$decision" in
    allow)
      RULES_PASSED=true
      RULES_REASON="$reason"
      return 0
      ;;
    warn)
      RULES_PASSED=true
      RULES_REASON="[LaneKeep] WARNING (Rule ${rule_ref}, ${tag}): ${reason}${intent_line}"
      return 0
      ;;
    deny)
      RULES_PASSED=false
      RULES_REASON="[LaneKeep] DENIED by RuleEngine (Rule ${rule_ref}, ${tag})\n${reason}${intent_line}"
      # agent_hint: prefix + verbatim rule reason (single line, ≤120 chars)
      local _r_short="${reason//$'\n'/ }"
      _r_short="${_r_short:0:120}"
      RULES_HINT="DENIED: ${_r_short}."
      return 1
      ;;
    ask)
      RULES_PASSED=false
      RULES_REASON="[LaneKeep] NEEDS APPROVAL (Rule ${rule_ref}, ${tag})\n${reason}${intent_line}"
      local _r_short="${reason//$'\n'/ }"
      _r_short="${_r_short:0:120}"
      RULES_HINT="APPROVAL NEEDED: ${_r_short}. Confirm with the user in chat before continuing."
      return 1
      ;;
  esac

  # Unrecognized decision value — fail-closed
  RULES_PASSED=false; RULES_DECISION="deny"
  RULES_REASON="[LaneKeep] DENIED by RuleEngine: unrecognized decision '$decision'"
  RULES_HINT="DENIED: Rule engine returned an unrecognized decision. Stop and report."
  return 1
}

# Layer 2: Cross-invocation write-then-execute detection
# Reads the current session's JSONL trace to find files written via Write/Edit,
# then checks if the Bash command references any of them.
# Sets SESSION_WRITE_EXEC_MATCHED=true and SESSION_WRITE_EXEC_FILE if found.
SESSION_WRITE_EXEC_MATCHED=false
SESSION_WRITE_EXEC_FILE=""

check_session_written_file() {
  local tool_name="$1"
  local tool_input="$2"
  SESSION_WRITE_EXEC_MATCHED=false
  SESSION_WRITE_EXEC_FILE=""

  # Only applies to Bash tool
  case "$tool_name" in
    Bash) ;;
    *) return 0 ;;
  esac

  # Need a trace file to check
  local trace="${LANEKEEP_TRACE_FILE:-}"
  [ -f "$trace" ] || return 0

  # Extract command string from tool_input
  local cmd
  cmd=$(printf '%s' "$tool_input" | jq -r '.command // ""' 2>/dev/null) || return 0
  [ -n "$cmd" ] || return 0

  # Extract all file_path values from Write/Edit trace entries in this session
  # Use jq streaming to handle potentially large trace files efficiently
  local written_files
  written_files=$(jq -r '
    select(.tool_name == "Write" or .tool_name == "Edit") |
    select(.decision == "allow" or .decision == "ask") |
    .file_path // (.tool_input.file_path // empty)
  ' "$trace" 2>/dev/null) || return 0
  [ -n "$written_files" ] || return 0

  # Excluded extensions: docs/data files referenced by Bash (e.g. cat, jq, yq)
  # are not "executing a script". Read once from env, lowercased, space-separated.
  local exclude_exts_lc
  exclude_exts_lc="${SESSION_WRITE_EXEC_EXCLUDE_EXTS:-}"
  exclude_exts_lc="${exclude_exts_lc,,}"

  # Project root for in-tree suppression: in-project session-written files are
  # part of normal AI dev flow (agent writes its own code, then runs it).
  # Only files written OUTSIDE the project root should warn.
  local project_root
  project_root="${PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || printf '%s' "$PWD")}"
  project_root="${project_root%/}"

  # Check if command references any written file (by basename or full path)
  local fpath basename ext_lc skip ex resolved
  while IFS= read -r fpath; do
    [ -n "$fpath" ] || continue
    basename="${fpath##*/}"
    # Match full path or basename in the command string
    if [[ "$cmd" == *"$fpath"* ]] || [[ "$cmd" == *"$basename"* ]]; then
      # Skip if this file's extension is in the exclusion list (case-insensitive).
      # Keep scanning — another written file in the session may still match.
      if [ -n "$exclude_exts_lc" ]; then
        ext_lc=".${basename##*.}"
        ext_lc="${ext_lc,,}"
        skip=false
        if [[ "$basename" == *.* ]]; then
          for ex in $exclude_exts_lc; do
            if [ "$ext_lc" = "$ex" ]; then
              skip=true
              break
            fi
          done
        fi
        if [ "$skip" = true ]; then
          continue
        fi
      fi
      # Suppress when the executed file resolves inside the project root.
      # The real threat is exec of files written to /tmp, ~/.cache, etc.
      if [ -n "$project_root" ]; then
        resolved=$(realpath -m -- "$fpath" 2>/dev/null || printf '%s' "$fpath")
        case "$resolved" in
          "$project_root"|"$project_root"/*) continue ;;
        esac
      fi
      SESSION_WRITE_EXEC_MATCHED=true
      SESSION_WRITE_EXEC_FILE="$fpath"
      return 0
    fi
  done <<< "$written_files"

  return 0
}
