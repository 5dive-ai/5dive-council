#!/usr/bin/env bash
# DIVE-11840 — the owner's stop must really stop a passed vote. Before this, a carried motion was
# applied about two seconds after the owner was told "execution holds until T", so a tap inside the
# window sealed a veto beside a change that had already happened.
#
# Drives the real bundle: a short REAL hold for the wait itself, then the MOCK-only clock seam
# (COUNCIL_NOW_EPOCH) for the arms that only need time to have passed. Independent parts run side by
# side, each in its own STATE_DIR. Needs root (the seal), like council_veto_e2e.sh.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -z "${TMP:-}" ]] || rm -rf "${TMP:?}"; echo "HARNESS-RC=$rc"' EXIT
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT"
FIVE="$ROOT/5dive"
for b in node jq openssl sha256sum flock setsid sqlite3; do command -v "$b" >/dev/null 2>&1 || { echo "SKIP: $b not on PATH"; exit 0; }; done
[[ -x "$FIVE" ]] || { echo "SKIP: built ./5dive not found"; exit 0; }
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  if sudo -n true 2>/dev/null; then exec sudo -n env PATH="$PATH" bash "$0" "$@"; fi
  echo "SKIP: needs root (the gate-proof seal)"; exit 0
fi
TMP="$(mktemp -d)"; chmod 755 "$TMP"
export COUNCIL_MOCK=1 COUNCIL_5DIVE_BIN="$FIVE"
ok(){ echo "  ok:   $1"; }
no(){ echo "  FAIL: $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (want '$2', got '$3')"; fi; }

seed() { # <name> <hold secs> : a fresh council of three
  export STATE_DIR="$TMP/$1"; mkdir -p "$STATE_DIR"
  printf 'council:\n  bench: council\nveto:\n  hold_secs: %s\n  posthoc_secs: 172800\n' "$2" > "$STATE_DIR/constitution.yaml"
  "$FIVE" council init --seats="main:chair,theo,olivia" --threshold=majority --veto="tg:1234567890" >/dev/null 2>&1 || no "init $1"
  LIN="$STATE_DIR/council/lineage.jsonl"; export COUNCIL_VETO_NONCE_SINK="$STATE_DIR/nonce"
}
seats() { "$FIVE" council roster --json 2>/dev/null | jq -r '[.data.seats[].id]|sort|join(",")'; }
motion() { "$FIVE" council "$@" --mode=quick --json 2>/dev/null; }
later() { COUNCIL_NOW_EPOCH="$(date -d "+${1:-1 hour}" +%s)" "$FIVE" council "${@:2}"; }
tap() { "$FIVE" council veto exercise --receipt="${1:0:12}" --nonce="$(cat "$COUNCIL_VETO_NONCE_SINK")" 2>&1; }
verify() { "$FIVE" council verify >/dev/null 2>&1 && echo clean || echo red; }
digest() { sha256sum < "$1" | awk '{print $1}'; }

part_promote_stopped() { # ACCEPT 1: tap inside the window, never seated, before or after it ends
  seed ps 900
  local m r; m="$(motion promote --subject=codex)"; r="$(jq -r .data.receiptDigest <<<"$m")"
  is "stop/promote: the verb says waiting, not done" "true false waiting" "$(jq -r '.data|"\(.carried) \(.applied) \(.state)"' <<<"$m")"
  is "stop/promote: nobody is seated while it waits" "main,olivia,theo" "$(seats)"
  is "stop/promote: the roster names what waits" "promote codex" "$(jq -r '.data.pending[]|"\(.motion) \(.subject)"' <<<"$("$FIVE" council roster --json)")"
  "$FIVE" council settle >/dev/null; is "stop/promote: settle inside the window applies nothing" "main,olivia,theo" "$(seats)"
  "$FIVE" council promote --subject=codex --mode=quick >/dev/null 2>&1; is "stop/promote: a second vote on the same seat is refused while one waits" 5 $?
  tap "$r" >/dev/null; is "stop/promote: the tap is recorded" "hold" "$(tail -n1 "$LIN" | jq -r .record.tier)"
  is "stop/promote: not seated right after the stop" "main,olivia,theo" "$(seats)"
  later "1 hour" settle >/dev/null; is "stop/promote: not seated after the window ends" "main,olivia,theo" "$(seats)"
  later "3 days" settle >/dev/null; is "stop/promote: nor three days on" "main,olivia,theo" "$(seats)"
  is "stop/promote: verify" clean "$(verify)"
  grep -q $'promote codex\tSTOPPED by the owner, never applied' <<<"$("$FIVE" council log)" && ok "stop/promote: the log says it was stopped" || no "stop/promote: the log does not say stopped"
  # A veto used to be the last word in more ways than one: the next motion read the roster off the
  # chain tail, found none, and died.
  is "stop/promote: the council can still vote after a stop" waiting "$(jq -r .data.state <<<"$(motion promote --subject=dev)")"
}
part_promote_untouched() { # ACCEPT 2: no tap, seated only after a REAL wait, with the time
  seed pu 25   # real seconds: the vote itself takes a few on a busy runner
  local m ea at; m="$(motion promote --subject=codex --lens=rigor)"; ea="$(jq -r .data.executeAfter <<<"$m")"
  "$FIVE" council settle >/dev/null; is "wait/promote: still waiting inside the real window" "main,olivia,theo" "$(seats)"
  while (( $(date +%s) < $(date -d "$ea" +%s) )); do sleep 0.5; done
  "$FIVE" council settle >/dev/null; is "wait/promote: seated once the window is over" "codex,main,olivia,theo" "$(seats)"
  at="$(tail -n1 "$LIN" | jq -r .stampedAt)"
  [[ ! "$at" < "$ea" ]] && ok "wait/promote: the record's time ($at) is not before the window's end ($ea)" || no "wait/promote: applied at $at, before $ea"
  "$FIVE" council settle >/dev/null; is "wait/promote: settling twice applies once" 3 "$(grep -c . "$LIN")"
  is "wait/promote: the lens survived the wait" rigor "$(tail -n1 "$LIN" | jq -r '.record.seats[]|select(.id=="codex").lens')"
  is "wait/promote: verify" clean "$(verify)"
}
part_amend() { # ACCEPT 3: the same two arms for the constitution, plus a stop after it was applied
  seed am 900
  local c="$STATE_DIR/constitution.yaml" old new m r; old="$(digest "$c")"
  sed 's/hold_secs: 900/hold_secs: 1800/' "$c" > "$TMP/am-new.yaml"; new="$(digest "$TMP/am-new.yaml")"
  m="$(motion amend --file="$TMP/am-new.yaml")"; r="$(jq -r .data.receiptDigest <<<"$m")"
  is "stop/amend: the text in force is unchanged while it waits" "$old" "$(digest "$c")"; is "stop/amend: verify while waiting" clean "$(verify)"
  "$FIVE" council amend --file="$TMP/am-new.yaml" --mode=quick >/dev/null 2>&1; is "stop/amend: a second amendment is refused while one waits" 5 $?
  tap "$r" >/dev/null; later "1 hour" settle >/dev/null
  is "stop/amend: a stopped amendment never lands" "$old" "$(digest "$c")"; is "stop/amend: verify" clean "$(verify)"
  # untouched. The proposed FILE is edited after the vote: the bytes voted on are what lands.
  m="$(motion amend --file="$TMP/am-new.yaml")"; r="$(jq -r .data.receiptDigest <<<"$m")"; echo '# edited later' >> "$TMP/am-new.yaml"
  later "1 hour" settle >/dev/null; is "wait/amend: applied after the window, byte for byte" "$new" "$(digest "$c")"; is "wait/amend: verify" clean "$(verify)"
  # late
  COUNCIL_NOW_EPOCH="$(date -d '+2 hours' +%s)" tap "$r" >/dev/null
  is "late/amend: the earlier constitution is back" "$old" "$(digest "$c")"; is "late/amend: as a new sealed record" motion-reversed "$(tail -n1 "$LIN" | jq -r .kind)"; is "late/amend: verify" clean "$(verify)"
}
part_late() { # a stop after the seat change was applied undoes that change and only that one
  seed lt 900
  local m r1 n1; m="$(motion promote --subject=codex)"; r1="$(jq -r .data.receiptDigest <<<"$m")"; n1="$(cat "$COUNCIL_VETO_NONCE_SINK")"
  later "1 hour" settle >/dev/null
  motion promote --subject=dev >/dev/null; later "1 hour" settle >/dev/null
  is "late: both seated" "codex,dev,main,olivia,theo" "$(seats)"
  printf '%s' "$n1" > "$COUNCIL_VETO_NONCE_SINK"; COUNCIL_NOW_EPOCH="$(date -d '+2 hours' +%s)" tap "$r1" >/dev/null
  is "late: the stopped one is out, the later vote stands" "dev,main,olivia,theo" "$(seats)"
  local n; n="$(grep -c . "$LIN")"; COUNCIL_NOW_EPOCH="$(date -d '+2 hours' +%s)" tap "$r1" >/dev/null; is "late: a second tap adds nothing" "$n" "$(grep -c . "$LIN")"
  is "late: verify" clean "$(verify)"
  m="$(motion demote --subject=main)"; later "1 hour" settle >/dev/null; is "late: the chair is out" "dev,olivia,theo" "$(seats)"
  COUNCIL_NOW_EPOCH="$(date -d '+2 hours' +%s)" tap "$(jq -r .data.receiptDigest <<<"$m")" >/dev/null
  is "late: a demoted chair gets the seat AND the chair back" "main" "$("$FIVE" council roster --json | jq -r '.data.seats[]|select(.chair).id')"
  m="$(motion expel --subject=theo)"; later "1 hour" settle >/dev/null
  COUNCIL_NOW_EPOCH="$(date -d '+3 days' +%s)" tap "$(jq -r .data.receiptDigest <<<"$m")" >/dev/null 2>&1
  is "late: past 48 hours the stop is refused and the change stands" "dev,main,olivia" "$(seats)"
}
part_plain() { # ACCEPT: a stopped plain vote — the one who asked is told, the log and the file say so
  seed pl 900
  local tell="$TMP/tell" out r rf; mkdir -p "$tell"
  cat > "$tell/five" <<STUB
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") echo '{"ok":true,"data":[{"name":"main"},{"name":"theo"},{"name":"olivia"},{"name":"marketing"}]}' ;;
  "agent send") [[ "\$3" == dev && -e "$tell/deaf" ]] && exit 1; printf '%s\t%s\n' "\$3" "\$*" >> "$tell/sent" ;;
  "task add") printf '%s\n' "\$*" >> "$tell/tasks" ;;
esac
STUB
  chmod 755 "$tell/five"
  local uid; uid="$(getent passwd | awk -F: '$1 ~ /^agent-/{print $3":"$1; exit}')"   # a real seat, if this host has one
  out="$(SUDO_UID="${uid%%:*}" "$FIVE" council convene "write notes in three lines?" --subject=notes --mode=quick 2>/dev/null)"
  grep -q '^WAIT: .*do not act on this before' <<<"$out" && ok "plain: the one who asked is told to wait" || no "plain: no wait line"
  rf="$(ls "$STATE_DIR/council/receipts/"2*.json)"; r="$(jq -r .sealedDigest "$rf")"
  [[ -z "$uid" ]] || is "plain: the receipt names who asked" "${uid#*:agent-}" "$(jq -r .convenedBy "$rf")"
  jq '.convenedBy="dev"' "$rf" > "$TMP/pl.json" && cat "$TMP/pl.json" > "$rf"; touch "$tell/deaf"
  local canon; canon="$(jq -r .canonical "$rf")"
  COUNCIL_TELL_BIN="$tell/five" tap "$r" >/dev/null
  for _ in $(seq 60); do [[ "$(cut -f1 "$tell/sent" 2>/dev/null | sort | paste -sd,)" == main,olivia,theo ]] && break; sleep 0.25; done
  is "plain: every seat is told (and Theo is Theo)" "main,olivia,theo" "$(cut -f1 "$tell/sent" 2>/dev/null | sort | paste -sd,)"
  grep -q 'STOPPED a council vote.*three lines' "$tell/sent" && ok "plain: the message says what was stopped" || no "plain: the message does not name the vote"
  grep -q -- '--assignee=dev' "$tell/tasks" 2>/dev/null && ok "plain: an asker who cannot be messaged gets a task" || no "plain: the asker got neither"
  ! grep -q 1234567890 "$tell/sent" "$tell/tasks" && ok "plain: no private number in what is sent" || no "plain: leaked the owner's number"
  grep -q 'STOPPED by the owner: notes — write notes in three lines?' <<<"$("$FIVE" council log)" && ok "plain: the log names the stopped vote" || no "plain: the log does not name it"
  is "plain: the receipt file no longer reads pass" blocked "$(jq -r .disposition "$rf")"
  is "plain: its sealed bytes are untouched" "$canon" "$(jq -r .canonical "$rf")"; is "plain: and it still verifies" 0 "$("$FIVE" council verify "$r" >/dev/null 2>&1; echo $?)"
  out="$("$FIVE" council convene "write notes in three lines again?" --subject=n2 --mode=quick --json 2>/dev/null)"
  is "plain: a later vote cites it as stopped" stopped "$(jq -r '.data.precedents[0].priorRecommendation // .data.precedentCitation[0].priorRecommendation // .data.verdict.precedents[0].recommendation // "absent"' <<<"$out")"
}
part_lapse() { # what must NOT be applied when its time comes
  seed lp 900
  motion promote --subject=codex >/dev/null
  cp "$LIN" "$TMP/lp.bak"; jq -c 'if .kind=="motion-pending" then .record.motion.subject="mallory" else . end' "$TMP/lp.bak" > "$LIN"
  later "1 hour" settle >/dev/null 2>&1; is "lapse: a pending record edited after sealing is dropped, not applied" "main,olivia,theo" "$(seats)"
  cp "$TMP/lp.bak" "$LIN"
  "$FIVE" council init --force --yes --seats="main:chair,theo" --threshold=majority --veto="tg:1234567890" >/dev/null 2>&1
  is "lapse: council set up again" "main,theo" "$(seats)"
  later "1 hour" settle >/dev/null; is "lapse: a motion of the old council is not applied to the new one" "main,theo" "$(seats)"
  is "lapse: verify" clean "$(verify)"
}
part_same_second() { # two votes started in one second: each keeps its record, and the stop on each works
  seed ss 900; local m r1 n1 r2 n2 d="$TMP/ss-bin" rc
  mkdir -p "$d"   # pins the second a vote or a stop is stamped with, and nothing else
  printf '#!/usr/bin/env bash\n[[ "$*" == "-u +%%Y-%%m-%%dT%%H:%%M:%%SZ" ]] && { echo "%s"; exit 0; }\nexec "%s" "$@"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(command -v date)" > "$d/date"; chmod 755 "$d/date"
  local PATH="$d:$PATH"
  m="$(motion promote --subject=codex)"; r1="$(jq -r .data.receiptDigest <<<"$m")"; n1="$(cat "$COUNCIL_VETO_NONCE_SINK")"
  r2="$("$FIVE" council convene "something else?" --subject=other --mode=quick --json 2>/dev/null | jq -r .data.sealedDigest)"; n2="$(cat "$COUNCIL_VETO_NONCE_SINK")"
  is "same second: the fixture works, both are stamped alike" 1 "$(jq -r .stampedAt "$STATE_DIR"/council/receipts/2*.json | sort -u | grep -c .)"
  is "same second: two votes, two receipts" "$(printf '%s\n' "$r1" "$r2" | sort)" "$(jq -r .sealedDigest "$STATE_DIR"/council/receipts/2*.json | sort)"
  rc=0; printf '%s' "$n1" > "$COUNCIL_VETO_NONCE_SINK"; tap "$r1" >/dev/null || rc=$?; is "same second: the stop on the first is taken" 0 "$rc"
  rc=0; printf '%s' "$n2" > "$COUNCIL_VETO_NONCE_SINK"; tap "$r2" >/dev/null || rc=$?; is "same second: and the stop on the second" 0 "$rc"
  is "same second: two stops, two receipts" "$(printf '%s\n' "$r1" "$r2" | sort)" "$(jq -r .prevDigest "$STATE_DIR"/council/receipts/veto-*.json | sort)"
  later "1 hour" settle >/dev/null; is "same second: the stopped motion is never applied" "main,olivia,theo" "$(seats)"
  is "same second: verify" clean "$(verify)"
}
part_lost_receipt() { # the stop needs the vote's receipt: without it nothing may take effect
  seed lr 900; local m r rf out rcpts="$STATE_DIR/council/receipts" tell="$TMP/lr-tell"
  m="$(motion promote --subject=codex)"; r="$(jq -r .data.receiptDigest <<<"$m")"; rf="$(ls "$rcpts"/2*.json)"; mv "$rf" "$TMP/lr.json"
  printf '#!/usr/bin/env bash\n[[ "$1 $2" == "agent list" ]] && echo '"'"'{"ok":true,"data":[{"name":"main"},{"name":"theo"},{"name":"olivia"}]}'"'"'\n[[ "$1 $2" == "agent send" ]] && printf "%%s\\t%%s\\n" "$3" "$*" >> "%s.sent"\nexit 0\n' "$tell" > "$tell"; chmod 755 "$tell"
  out="$(COUNCIL_TELL_BIN="$tell" later "1 hour" settle)"
  is "lost receipt: the motion is not applied" "main,olivia,theo" "$(seats)"
  grep -q 'not applied: promote codex (the record of this vote is missing' <<<"$out" && ok "lost receipt: settle says why" || no "lost receipt: settle said '$out'"
  is "lost receipt: sealed as not applied" motion-lapsed "$(tail -n1 "$LIN" | jq -r .kind)"; is "lost receipt: verify" clean "$(verify)"
  for _ in $(seq 60); do [[ "$(cut -f1 "$tell.sent" 2>/dev/null | sort | paste -sd,)" == main,olivia,theo ]] && break; sleep 0.25; done
  is "lost receipt: every seat is told which motion" 3 "$(grep -c 'NOT applied.*promote codex' "$tell.sent" 2>/dev/null)"
  # altered instead of gone
  motion promote --subject=dev >/dev/null; rf="$(ls "$rcpts"/2*.json)"; jq '.canonical += " "' "$rf" > "$TMP/lr2.json"; cat "$TMP/lr2.json" > "$rf"
  out="$(later "1 hour" settle)"; is "lost receipt: an altered one does not count either" "main,olivia,theo" "$(seats)"; rm -f "$rf"
  # a receipt under the old name (the start second alone) is still found, by the stop and by settle
  m="$(motion promote --subject=dev)"; r="$(jq -r .data.receiptDigest <<<"$m")"; rf="$(ls "$rcpts"/2*.json)"; mv "$rf" "$rcpts/$(jq -r '.stampedAt|gsub(":";"-")' "$rf").json"
  later "1 hour" settle >/dev/null; is "old name: settle finds the receipt" "dev,main,olivia,theo" "$(seats)"
  COUNCIL_NOW_EPOCH="$(date -d '+2 hours' +%s)" tap "$r" >/dev/null; is "old name: so does the stop" "main,olivia,theo" "$(seats)"
}
part_refuse() { # ACCEPT: a vote that cannot be sealed is refused in plain words, before any seat votes
  seed rf 900; local out rc=0
  mkdir -p "$TMP/bin"; printf '#!/usr/bin/env bash\n[[ "$1 $2" == "gate-proof sign" ]] && exit 1\nexec "%s" "$@"\n' "$FIVE" > "$TMP/bin/noseal"; chmod 755 "$TMP/bin/noseal"
  out="$(COUNCIL_5DIVE_BIN="$TMP/bin/noseal" "$ROOT/council/bin/council" convene "ship?" --subject=x --mode=quick 2>&1)" || rc=$?
  is "refuse: exit is a permission refusal" 10 "$rc"
  grep -q 'was not started' <<<"$out" && grep -q 'admin rights' <<<"$out" && ok "refuse: says so, and who can do it" || no "refuse: unclear ($out)"
  ! grep -q disposition <<<"$out" && ok "refuse: prints no result to act on" || no "refuse: still printed a result"
}

# gate-clear on the PRIMARY council (no --seats: an ad-hoc vote makes no stop offer and never waits).
mkgate() { # an open tier-1 gate on this part's own board -> its ident
  local i; i="$("$FIVE" task add "rename a helper" --json 2>/dev/null | jq -r '.data.ident // .data.id // empty')"
  "$FIVE" task need "$i" --type=decision --tier=1 --ask="Rename the internal helper fn from foo to bar?" --recommend=yes --options="yes|no" \
    --ask-ok="fixture grades council routing, not capability classification" >/dev/null 2>&1
  printf '%s' "$i"
}
gseed() { seed "$1" 900; export TASKS_DB="$STATE_DIR/tasks.db"; fixture_box_verify_policy always || no "$1: board fixture"; G="$(mkgate)"; [[ -n "$G" ]] || no "$1: no gate"; }
answer() { sqlite3 "$TASKS_DB" "SELECT CASE WHEN need_answered_at IS NULL THEN 'open' ELSE COALESCE(need_answer,'') END FROM tasks WHERE ident='$G';"; }
kinds() { jq -r .kind "$LIN" | paste -sd,; }
receipts() { ls "$STATE_DIR/council/receipts/" | grep -vc '^veto-'; }

part_gate_stopped() { # a stop holds for a gate, and no second vote can get around it
  gseed gs; local m r n
  m="$(motion gate-clear "$G")"; r="$(jq -r .data.receiptDigest <<<"$m")"
  is "stop/gate: the verb says waiting" "false waiting" "$(jq -r '.data|"\(.applied) \(.state)"' <<<"$m")"
  "$FIVE" council settle >/dev/null; is "stop/gate: not answered while it waits" open "$(answer)"
  n="$(receipts)"
  "$FIVE" council gate-clear "$G" --mode=quick >/dev/null 2>&1; is "stop/gate: a second vote is refused while one waits" 5 $?
  "$FIVE" council gate-clear "${G##*-}" --mode=quick >/dev/null 2>&1; is "stop/gate: also under the gate's bare number" 5 $?
  "$FIVE" council gate-clear "$G" --seats="main:chair,theo,olivia" --mode=quick >/dev/null 2>&1; is "stop/gate: and as an ad-hoc vote, which nobody could stop" 5 $?
  is "stop/gate: refused before any seat is asked" "$n" "$(receipts)"
  tap "$r" >/dev/null; later "1 hour" settle >/dev/null; later "3 days" settle >/dev/null
  is "stop/gate: a stopped vote never answers the gate" open "$(answer)"
  is "stop/gate: the record holds one vote and one stop" "genesis,motion-pending,veto" "$(kinds)"; is "stop/gate: verify" clean "$(verify)"
}
part_gate_applied() { # untouched: answered once, after the window. A human who answers first wins.
  gseed ga; motion gate-clear "$G" >/dev/null
  later "1 hour" settle >/dev/null
  [[ "$(answer)" == "[council] yes"* ]] && ok "wait/gate: answered by the council after the window" || no "wait/gate: answer is '$(answer)'"
  later "1 hour" settle >/dev/null; is "wait/gate: applied once" "genesis,motion-pending,motion-applied" "$(kinds)"; is "wait/gate: verify" clean "$(verify)"
  G="$(mkgate)"; motion gate-clear "$G" >/dev/null; "$FIVE" task answer "$G" --value=no >/dev/null 2>&1
  is "lapse/gate: a human answers while it waits" no "$(answer)"
  local out; out="$(later "1 hour" settle)"; is "lapse/gate: the human's answer stands" no "$(answer)"
  grep -q "not applied: gate-clear $G ($G was already answered)" <<<"$out" && ok "lapse/gate: settle says why" || no "lapse/gate: settle said '$out'"
  is "lapse/gate: sealed as lapsed" motion-lapsed "$(tail -n1 "$LIN" | jq -r .kind)"; is "lapse/gate: verify" clean "$(verify)"
}
part_gate_race() { # two votes started together: a whole other vote on the gate passes while ours is out with the seats
  gseed gr; local stub="$TMP/race" a rc
  for a in "" "--seats=main:chair,theo,olivia"; do
    [[ -z "$a" ]] || { G="$(mkgate)"; rm -f "$stub.done"; }
    printf '#!/usr/bin/env bash\nif [[ "$1 $2" == "council convene" && ! -e "%s.done" ]]; then : > "%s.done"; COUNCIL_5DIVE_BIN="%s" "%s" council gate-clear "%s" --mode=quick >/dev/null 2>&1; fi\nexec "%s" "$@"\n' \
      "$stub" "$stub" "$FIVE" "$FIVE" "$G" "$FIVE" > "$stub"; chmod 755 "$stub"
    rc=0; COUNCIL_5DIVE_BIN="$stub" "$ROOT/council/bin/council" gate-clear "$G" --mode=quick ${a:+"$a"} >/dev/null 2>&1 || rc=$?
    is "race/gate${a:+ (ad-hoc)}: the vote that finishes second is refused" 5 "$rc"
    is "race/gate${a:+ (ad-hoc)}: the gate is still open" open "$(answer)"
    is "race/gate${a:+ (ad-hoc)}: exactly one vote waits for it" 1 "$(jq -r --arg g "$G" 'select(.kind=="motion-pending" and .record.motion.subject==$g).kind' "$LIN" | grep -c .)"
  done
  is "race/gate: verify" clean "$(verify)"
}

parts=(promote_stopped promote_untouched amend late plain lapse same_second lost_receipt refuse gate_stopped gate_applied gate_race)
floor=91
# PARTS="gate_race late" runs only those, for a quick local look; the arm-count floor is for the whole file.
if [[ -n "${PARTS:-}" ]]; then read -ra parts <<<"$PARTS"; floor=1; fi
# Three at a time: every seal starts the whole CLI, and seven at once swamps a small shared box.
for p in "${parts[@]}"; do
  while (( $(jobs -rp | wc -l) >= 3 )); do wait -n; done
  ( "part_$p" ) > "$TMP/$p.out" 2>&1 &
done; wait
for p in "${parts[@]}"; do cat "$TMP/$p.out"; done > "$TMP/all.out"; cat "$TMP/all.out"
pass="$(grep -c '^  ok: ' "$TMP/all.out")"; fail="$(grep -c '^  FAIL: ' "$TMP/all.out")"
echo "DIVE-11840 stop window e2e: $pass passed, $fail failed"
# A part that dies early prints fewer arms, not a failure: hold the count too.
[[ "$fail" -eq 0 && "$pass" -ge "$floor" ]]
