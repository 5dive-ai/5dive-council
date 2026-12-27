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
for b in node jq openssl sha256sum flock setsid; do command -v "$b" >/dev/null 2>&1 || { echo "SKIP: $b not on PATH"; exit 0; }; done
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
part_refuse() { # ACCEPT: a vote that cannot be sealed is refused in plain words, before any seat votes
  seed rf 900; local out rc=0
  mkdir -p "$TMP/bin"; printf '#!/usr/bin/env bash\n[[ "$1 $2" == "gate-proof sign" ]] && exit 1\nexec "%s" "$@"\n' "$FIVE" > "$TMP/bin/noseal"; chmod 755 "$TMP/bin/noseal"
  out="$(COUNCIL_5DIVE_BIN="$TMP/bin/noseal" "$ROOT/council/bin/council" convene "ship?" --subject=x --mode=quick 2>&1)" || rc=$?
  is "refuse: exit is a permission refusal" 10 "$rc"
  grep -q 'was not started' <<<"$out" && grep -q 'admin rights' <<<"$out" && ok "refuse: says so, and who can do it" || no "refuse: unclear ($out)"
  ! grep -q disposition <<<"$out" && ok "refuse: prints no result to act on" || no "refuse: still printed a result"
}

parts=(promote_stopped promote_untouched amend late plain lapse refuse)
# Three at a time: every seal starts the whole CLI, and seven at once swamps a small shared box.
for p in "${parts[@]}"; do
  while (( $(jobs -rp | wc -l) >= 3 )); do wait -n; done
  ( "part_$p" ) > "$TMP/$p.out" 2>&1 &
done; wait
for p in "${parts[@]}"; do cat "$TMP/$p.out"; done > "$TMP/all.out"; cat "$TMP/all.out"
pass="$(grep -c '^  ok: ' "$TMP/all.out")"; fail="$(grep -c '^  FAIL: ' "$TMP/all.out")"
echo "DIVE-11840 stop window e2e: $pass passed, $fail failed"
# A part that dies early prints fewer arms, not a failure: hold the count too.
[[ "$fail" -eq 0 && "$pass" -ge 50 ]]
