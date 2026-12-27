#!/usr/bin/env bash
# DIVE-11877 — the owner's Telegram message and button, word for word. The REAL functions from the
# built council/bin/council run through the real ping, under the dry-run guard: nothing is sent.
# Offline: no key, no network, no root.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; SRC="$ROOT/council/bin/council"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP:?}"' EXIT
pass=0; fail=0
is(){ if [[ "$2" == "$3" ]]; then echo "  ok:   $1"; pass=$((pass+1)); else printf '  FAIL: %s\n    want: %s\n    got:  %s\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }

for fn in _council_offer_what _council_offer_count _council_offer_wait _council_veto_offer_header _tg_veto_offer _council_veto_ping; do
  body="$(sed -n "/^$fn() {/,/^}/p" "$SRC")"
  [[ -n "$body" ]] || { echo "FAIL: could not extract $fn"; exit 1; }
  printf '%s\n' "$body"
done > "$TMP/fns.sh"
# shellcheck disable=SC1091
source "$TMP/fns.sh"
unset COUNCIL_MOCK
export COUNCIL_DIR="$TMP/council"
_council_sha256(){ printf '%s' "$1" | sha256sum | awk '{print $1}'; }
_council_caller_agent(){ printf main; }
_council_agent_bot_token(){ printf testtoken; }
_council_task_json(){ [[ "$1" == DIVE-7 ]] && printf '{"title":"Fence the lower field"}'; }
_mirror_send(){ printf '%s' "$4" > "$TMP/text"; printf '%s' "$5" > "$TMP/markup"; }

DIG="dQtU1Z_iCpWuT3Ggu6RyV3TnwDkWb_YdtmS1n6qXL10"; NONCE="0123456789abcdef0123456789abcdef"
offer(){ # <convene json> <subject> [hold secs] [motion kind] [motion subject] -> the message
  rm -f "$TMP/text" "$TMP/markup"
  _council_veto_ping 1234567890 "$DIG" "$(date -u -d "+${3:-900} seconds" +%Y-%m-%dT%H:%M:%SZ)" "$NONCE" \
    "$(_council_offer_what "$(jq -r .question <<<"$1")" "${4:-}" "${5:-}")" "$(_council_offer_count <<<"$1")" "$2"
  cat "$TMP/text" 2>/dev/null
}
vote(){ # <question> <approve> <reject seats csv> <escalate seats csv>
  jq -nc --arg q "$1" --argjson a "$2" --arg r "${3:-}" --arg e "${4:-}" '
    ($r|split(",")|map(select(.!=""))) as $r | ($e|split(",")|map(select(.!=""))) as $e
    | {question:$q, votes:([range($a)|{seat:"s\(.)",vote:"approve"}] + ($r|map({seat:.,vote:"reject",rationale:"SECRET-WHY"})) + ($e|map({seat:.,vote:"escalate"}))),
       verdict:{tally:{approve:$a, reject:($r|length), escalate:($e|length)}}}'
}

echo "--- the three messages the owner can get"
is "a normal vote" $'Your AI employees voted: Paint the barn red?\n5 for, none against.\nIt goes ahead in 15 minutes unless you tap Stop.' \
  "$(offer "$(vote 'Paint the barn red?' 5)" 'Paint the barn red?')"
is "a vote with one against names them" $'Your AI employees voted: Chickens instead of horses?\n4 for, 1 against (Anton).\nIt goes ahead in 15 minutes unless you tap Stop.' \
  "$(offer "$(vote 'Chickens instead of horses?' 4 anton)" 'chickens instead of horses')"
long="$(printf 'the new feeding plan for every animal on the farm %.0s' {1..12})"
got="$(offer "$(vote 'Ship it?' 3 '' theo)" "$long")"
is "a long subject is cut at a word" "yes" "$([[ "$got" == *$'\nAbout: the new feeding plan'*$'…\n3 for, none against, 1 wanted you to decide (Theo).\nIt goes ahead'* ]] && echo yes || echo "$got")"
is "...and stays short" "yes" "$( (( ${#got} < 400 )) && echo yes || echo "${#got}")"

echo "--- the button: new word, same data"
is "the button" '{"inline_keyboard":[[{"text":"🛑 Stop","callback_data":"veto:dQtU1Z_iCpWu:0123456789abcdef0123456789abcdef"}]]}' "$(cat "$TMP/markup")"

echo "--- the minutes are the real window"
for c in "900|in 15 minutes" "300|in 5 minutes" "60|in 1 minute" "30|in less than a minute" "3600|in 60 minutes" "86400|in 24 hours"; do
  is "a ${c%%|*}s window" "It goes ahead ${c#*|} unless you tap Stop." "$(offer "$(vote 'Go?' 3)" 'Go?' "${c%%|*}" | tail -1)"
done

echo "--- votes whose question we wrote for the seats"
seats='[{"id":"main","chair":true},{"id":"olivia"},{"id":"dev"}]'
plan(){ node "$ROOT/council/src/council/cli.mjs" "$@" | jq -r .question; }
q="$(plan motion-plan --kind=demote --subject=olivia --seats-json="$seats")"
is "the seats' text is really there" yes "$([[ "$q" == *supermajority* ]] && echo yes)"
is "taking a seat away" 'Your AI employees voted: Take Olivia off the council?' "$(offer "$(vote "$q" 2)" olivia 900 demote olivia | head -1)"
is "...says it once" 3 "$(offer "$(vote "$q" 2)" olivia 900 demote olivia | grep -c '')"
is "giving a seat" 'Your AI employees voted: Give Theo a seat on the council?' "$(offer "$(vote 'Council membership motion (promote): …' 3)" theo 900 promote theo | head -1)"
is "changing the rules" $'Your AI employees voted: Change the rules your council works by?\n3 for, none against.' "$(offer "$(vote 'Constitution amendment motion (sha256 abc), founder-veto-able' 3)" motion:amend 900 amend | head -2)"
q="$(plan gate-map --gate='{"ident":"DIVE-7","ask":"Fence it with wire or wood?","type":"decision","tier":1,"recommend":"wood","options":"wire|wood","live":1}')"
is "a waiting question: the ask, their answer, the task by title" $'Your AI employees voted: Fence it with wire or wood? Their answer: wood\nAbout: Fence the lower field' "$(offer "$(vote "$q" 3)" DIVE-7 | head -2)"
q="$(plan gate-map --triage --gate='{"ident":"DIVE-7","ask":"Sell the horse?","type":"decision","tier":2,"live":1}')"
is "an old question to the owner" 'Your AI employees voted: Make this question to you clearer? Sell the horse?' "$(offer "$(vote "$q" 3)" DIVE-7 | head -1)"

echo "--- none of our own words, codes or clock times reach the owner"
all="$(for k in demote:olivia promote:theo amend: ; do offer "$(vote 'Council membership motion' 3 anton)" "motion:x" 900 "${k%%:*}" "${k#*:}"; echo; done; offer "$(vote 'Go?' 3 anton)" DIVE-7)"
is "no jargon" "" "$(grep -oiE "veto|\\bpass|seal|receipt|dQtU|${NONCE:0:8}|[0-9]{2}:[0-9]{2}|SECRET-WHY|motion|approve|reject" <<<"$all" | sort -u)"
is "a seat held by a person has no id in it" '3 for, 1 against (a person)' "$(_council_offer_count <<<"$(vote 'Go?' 3 'tg:12345')")"

echo; echo "council_owner_message_unit: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
