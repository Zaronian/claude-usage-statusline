#!/bin/bash
input=$(cat)

# Persist the status JSON — OPT-IN: create ~/.claude/usage-data/statusline to
# enable. Lets the MAIN session read its own context fill and the account
# rate-limit meters. Subagents share the parent's session id
# (CLAUDE_CODE_CHILD_SESSION=1) and must not pace on this file. Values are as
# of the session's most recent API response; `written_at` is the write time.
# Private files (umask 077), atomic writes, sanitised id, non-object input
# skipped, prune once per session (>30 days), all errors silent.
(
  D="$HOME/.claude/usage-data/statusline"
  if [ -d "$D" ] && SID=$(printf '%s' "$input" | jq -er 'objects | .session_id // "unknown"'); then
    case "$SID" in *[!A-Za-z0-9._-]*|'') SID=unknown;; esac
    umask 077
    mkdir -p "$D/sessions"
    [ -f "$D/sessions/$SID.json" ] || find "$D" \( -name '*.json' -mtime +30 -o -name '*.tmp.*' -mtime +1 \) -delete
    printf '%s' "$input" | jq --arg t "$(date +%s)" '. + {written_at: ($t|tonumber)}' > "$D/sessions/$SID.json.tmp.$$" \
      && mv -f "$D/sessions/$SID.json.tmp.$$" "$D/sessions/$SID.json" \
      && cp "$D/sessions/$SID.json" "$D/latest.json.tmp.$$" && mv -f "$D/latest.json.tmp.$$" "$D/latest.json"
  fi
) 2>/dev/null

MODEL=$(echo "$input" | jq -r '.model.display_name')
DIR=$(echo "$input" | jq -r '.workspace.current_dir')
COST=$(echo "$input" | jq -r '.cost.total_cost_usd // 0')
PCT=$(echo "$input" | jq -r '.context_window.used_percentage // 0' | cut -d. -f1)
case "$PCT" in ''|*[!0-9]*) PCT=0 ;; esac   # digits only: PCT is used in shell arithmetic below
case "$PCT" in ????*) PCT=100 ;; esac; [ "$PCT" -gt 100 ] && PCT=100
DURATION_MS=$(echo "$input" | jq -r '.cost.total_duration_ms // 0' | cut -d. -f1)
case "$DURATION_MS" in ''|*[!0-9]*|????????????????*) DURATION_MS=0 ;; esac

CYAN='\033[36m'; GREEN='\033[32m'; YELLOW='\033[33m'; RED='\033[31m'; DIM='\033[2m'; RESET='\033[0m'

# Pick bar color based on context usage. PCT is a percent of the auto-compact
# window (Claude Code >= 2.1.336), and compaction runs near 92%, so warn earlier
# than the limit meters do.
if [ "$PCT" -ge 80 ]; then BAR_COLOR="$RED"
elif [ "$PCT" -ge 60 ]; then BAR_COLOR="$YELLOW"
else BAR_COLOR="$GREEN"; fi

# Tokens beside the percent, e.g. "206K/400K". The window is not in the JSON, so
# derive it from tokens and the unrounded percent. Skip it below 20%, where an
# integer percent is too coarse; round to 50K (100K for windows over 500K).
CTX_TXT=$(echo "$input" | jq -r '
  (.context_window // {}) as $c
  | (($c.current_usage // {}) | if type == "object" then . else {} end) as $u
  | ([$u.input_tokens, $u.cache_creation_input_tokens, $u.cache_read_input_tokens]
     | map(if type == "number" and . > 0 then . else 0 end) | add) as $t
  | ($c.used_percentage | if type == "number" then . else 0 end) as $p
  | if $t <= 0 or $t > 1e9 then ""
    else " · \(($t / 1000) | round)K"
      + (if $p >= 20 and $p <= 100 then
           ($t * 100 / $p) as $w
           | (if $w > 500000 then 100000 else 50000 end) as $g
           | "/\((($w / $g) | round) * $g / 1000)K"
         else "" end)
    end' 2>/dev/null)

FILLED=$((PCT / 10)); EMPTY=$((10 - FILLED))
BAR=$(printf "%${FILLED}s" | tr ' ' '█')$(printf "%${EMPTY}s" | tr ' ' '░')

MINS=$((DURATION_MS / 60000)); SECS=$(((DURATION_MS % 60000) / 1000))

# Account rate limits (5-hour window + weekly), provided by Claude Code in stdin JSON
FIVE=$(echo "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty' | cut -d. -f1)
WEEK=$(echo "$input" | jq -r '.rate_limits.seven_day.used_percentage // empty' | cut -d. -f1)
case "$FIVE" in *[!0-9]*|????*) FIVE="" ;; esac
case "$WEEK" in *[!0-9]*|????*) WEEK="" ;; esac
RESET5=$(echo "$input" | jq -r '.rate_limits.five_hour.resets_at // empty')
RESETW=$(echo "$input" | jq -r '.rate_limits.seven_day.resets_at // empty')

to_epoch() {  # ISO-8601 UTC string or epoch seconds -> epoch seconds
  local t="$1"
  case "$t" in
    ''|null) return ;;
    *[!0-9]*) date -ju -f '%Y-%m-%dT%H:%M:%S' "$(echo "$t" | cut -c1-19)" +%s 2>/dev/null ;;
    *) echo "$t" ;;
  esac
}
fmt_time() { date -r "$1" '+%l:%M%p' 2>/dev/null | tr -d ' ' | tr 'APM' 'apm'; }
fmt_day_time() {  # time only if today, else "Thu 7:00am"
  local e="$1"
  if [ "$(date -r "$e" '+%Y%j' 2>/dev/null)" = "$(date '+%Y%j')" ]; then fmt_time "$e"
  else echo "$(date -r "$e" '+%a' 2>/dev/null) $(fmt_time "$e")"; fi
}

LIMITS=""
if [ -n "$FIVE" ]; then
  C5=$GREEN; [ "$FIVE" -ge 70 ] && C5=$YELLOW; [ "$FIVE" -ge 90 ] && C5=$RED
  LIMITS=" | ${C5}5h:${FIVE}%${RESET}"
  E5=$(to_epoch "$RESET5")
  [ -n "$E5" ] && LIMITS="$LIMITS ${DIM}↻ $(fmt_time "$E5")${RESET}"
fi
if [ -n "$WEEK" ]; then
  CW=$GREEN; [ "$WEEK" -ge 70 ] && CW=$YELLOW; [ "$WEEK" -ge 90 ] && CW=$RED
  LIMITS="$LIMITS   ${CW}wk:${WEEK}%${RESET}"
  EW=$(to_epoch "$RESETW")
  [ -n "$EW" ] && LIMITS="$LIMITS ${DIM}↻ $(fmt_day_time "$EW")${RESET}"
fi

BRANCH=""
git -C "$DIR" rev-parse --git-dir > /dev/null 2>&1 && BRANCH=" | 🌿 $(git -C "$DIR" branch --show-current 2>/dev/null)"

echo -e "${CYAN}[$MODEL]${RESET} 📁 ${DIR##*/}$BRANCH"
COST_FMT=$(printf '$%.2f' "$COST")
echo -e "${BAR_COLOR}${BAR}${RESET} ${PCT}%${CTX_TXT} | ${YELLOW}${COST_FMT}${RESET} | ⏱️ ${MINS}m ${SECS}s${LIMITS}"
