# ==================== DIVE-11840: a stop that really stops ====================
# A carried motion used to be applied the moment its vote returned, two seconds after the owner was
# told "execution holds until T". Nothing but the veto verb read executeAfter, so a tap inside the
# window sealed a veto beside a change that had already happened.
#
# Now a carried motion (promote / demote / expel / amend / gate-clear) whose vote made a veto offer is
# sealed into the chain as `motion-pending` and changes NOTHING. `council settle` applies it once
# executeAfter has passed and no veto chains to its receipt. A veto that lands after it was applied
# puts the earlier roster or constitution back as a new sealed record, or says what is left to undo.
#
# WHO RUNS settle: a one-minute root line in /etc/cron.d, there only while something waits. It
# survives a reboot and a dead session, which a sleeping convene or a one-shot timer would not. Every
# motion verb also settles first, so an overdue one is never voted past.
COUNCIL_PROPOSED="${COUNCIL_DIR}/proposed"           # bytes of amendments still waiting, by sha256
COUNCIL_CONSTITUTIONS="${COUNCIL_DIR}/constitutions" # bytes of replaced constitutions, by sha256
COUNCIL_SETTLE_CRON="/etc/cron.d/5dive-council-settle"

# The clock. COUNCIL_NOW_EPOCH is an offline-test seam, honoured only under COUNCIL_MOCK.
_council_now() {
  if [[ -n "${COUNCIL_MOCK:-}" && "${COUNCIL_NOW_EPOCH:-}" =~ ^[0-9]+$ ]]; then printf '%s' "$COUNCIL_NOW_EPOCH"
  else date -u +%s; fi
}
# An empty or unreadable time is 0, never "today" (what `date -d ''` answers).
_council_epoch() { [[ -n "${1:-}" ]] || { echo 0; return 0; }; date -u -d "$1" +%s 2>/dev/null || echo 0; }

# One writer at a time: settle, a veto and a motion all read the chain head and then append to it.
# Re-entrant within a process. $1=try gives up at once instead of waiting.
_council_lock() {
  [[ -z "${_COUNCIL_LOCKED:-}" ]] || return 0
  exec 8>>"${COUNCIL_DIR}/.lock" || return 1
  if [[ "${1:-}" == try ]]; then flock -n 8 || return 1; else flock -w 60 8 || return 1; fi
  _COUNCIL_LOCKED=1
}
_council_unlock() { [[ -n "${_COUNCIL_LOCKED:-}" ]] || return 0; flock -u 8; exec 8>&-; _COUNCIL_LOCKED=""; }

# The current roster = the newest record that carries seats. NOT the chain tail: a veto or a pending
# record carries none, and reading the tail made every motion after a veto die "cannot read the roster".
_council_current_seats() {
  jq -sc 'map(select((.record.seats // []) | length > 0)) | last | .record.seats // []' "$COUNCIL_LINEAGE" 2>/dev/null
}
_council_head_digest() { tail -n1 "$COUNCIL_LINEAGE" 2>/dev/null | jq -r '.digest // ""'; }
_council_next_seq() { tail -n1 "$COUNCIL_LINEAGE" 2>/dev/null | jq -r '((.seq // -1) | tonumber) + 1'; }

# Every vote a stop names: the vetoes in the chain, and the veto receipts, because the veto verb's
# append to the chain is best-effort and a stop must hold either way.
_council_stopped_digests() {
  local f
  { jq -r 'select(.kind=="veto") | .origDigest // .record.origDigest // empty' "$COUNCIL_LINEAGE" 2>/dev/null || true
    for f in "$COUNCIL_RECEIPTS"/veto-*.json; do
      if [[ -f "$f" ]]; then jq -r '.prevDigest // empty' "$f" 2>/dev/null || true; fi
    done
  } | sort -u
}
_council_is_stopped() { grep -qxF -- "$1" <<<"$(_council_stopped_digests)"; }

# Where each pending motion stands, oldest first: [{seq,digest,canonical,record,state}] with state
# waiting | stopped | applied | lapsed.
_council_pending_states() {
  [[ -f "$COUNCIL_LINEAGE" ]] || { echo '[]'; return 0; }
  local stopped; stopped="$(_council_stopped_digests | jq -Rsc 'split("\n") | map(select(length>0))')"
  jq -sc --argjson stopped "${stopped:-[]}" '
    . as $all
    | [ $all[] | select(.kind=="motion-pending") | . as $p | .record.receiptDigest as $r
        | ([ $all[] | select(.seq > $p.seq and .record.receiptDigest == $r and (.kind | IN("motion","motion-applied","motion-lapsed"))) | .kind ] | first) as $end
        | {seq, digest, canonical, record, state:
            (if $end == "motion-lapsed" then "lapsed"
             elif $end != null then "applied"
             elif ($stopped | index($r)) != null then "stopped"
             else "waiting" end)} ]' "$COUNCIL_LINEAGE" 2>/dev/null
}
_council_waiting() { _council_pending_states | jq -c '[.[] | select(.state=="waiting")]'; }
# When a carried vote on the SAME thing is still waiting, the end of its window; else nothing. A second
# one must never join it: the owner's stop names one vote, and the other would still be applied.
_council_waits_until() { # <motion kind> <subject>
  _council_waiting | jq -r --arg k "$1" --arg s "${2:-}" '
    def group: if IN("amend","gate-clear") then . else "seat" end;
    first(.[] | .record | select((.motion.kind|group) == ($k|group) and ($k == "amend" or .motion.subject == $s)) | .executeAfter) // empty'
}

# Store one receipt under a name of its own and never over another. The name used to be the vote's
# start second alone, so two votes started in one second left one file, and the owner's stop of the
# other found nothing to stop. Readers go by what is IN the file, so the old names still work.
# rc 1 = this receipt is not on disk.
_council_receipt_store() { # <"" | veto-> <stampedAt> <sealed digest> <json>
  local f="${COUNCIL_RECEIPTS}/${1}${2//:/-}-${3}.json"
  [[ -n "$3" && -n "$4" ]] || return 1
  if ( set -C; printf '%s\n' "$4" > "$f" ) 2>/dev/null; then return 0; fi
  # Taken: only this same receipt may already be there. A file cut short by a full disk goes away.
  [[ "$(jq -r '.sealedDigest // empty' "$f" 2>/dev/null)" != "$3" ]] || return 0
  jq -e . "$f" >/dev/null 2>&1 || rm -f "${f:?}" 2>/dev/null || true
  return 1
}
_council_receipt_file() { # <full sealed digest> -> path
  local f
  for f in "$COUNCIL_RECEIPTS"/*.json; do
    [[ -f "$f" && "$f" != */veto-* ]] || continue
    if [[ "$(jq -r '.sealedDigest // empty' "$f" 2>/dev/null)" == "$1" ]]; then printf '%s' "$f"; return 0; fi
  done
  return 1
}

# When may this vote's result be acted on? Read from the SEALED bytes of its receipt, never the
# wrapper. Prints nothing when the vote made no veto offer (there is no stop to wait for). rc 1 = an
# offer was made and its deadline cannot be read: the caller must not apply anything.
_council_hold_until() { # <dir> <verdict json> <receipt digest>
  local rf canon ea
  [[ -n "$(jq -r '.vetoOffer.resolved // empty' <<<"$2")" ]] || return 0
  rf="$(_council_receipt_file "$3")" || return 1
  canon="$(jq -r '.canonical // empty' "$rf")"
  [[ -n "$canon" && "$(printf '%s' "$canon" | _council_seal_stdin)" == "$3" ]] || return 1
  ea="$(printf '%s' "$canon" | node "$1/cli.mjs" read-binding --canonical=- | jq -r '.executeAfter // empty')"
  (( $(_council_epoch "$ea") > 0 )) || return 1
  printf '%s' "$ea"
}

# Could the owner still have stopped this vote? The veto verb needs the vote's own receipt, so a
# change whose receipt is gone or altered must not take effect. rc 0 = yes; rc 1 = no, _CA_WHY says
# why; rc 2 = the seal cannot be reached, try again later.
_council_stoppable() { # <receipt digest>
  local rf canon seal
  _CA_WHY="the record of this vote is missing, so the owner could not have stopped it; vote again if it is still wanted"
  rf="$(_council_receipt_file "$1")" || return 1
  canon="$(jq -r '.canonical // empty' "$rf" 2>/dev/null)" || canon=""
  _CA_WHY="the record of this vote was changed, so the owner could not have stopped it; vote again if it is still wanted"
  [[ -n "$canon" ]] || return 1
  seal="$(printf '%s' "$canon" | _council_seal_stdin)" || seal=""
  [[ -n "$seal" ]] || return 2
  [[ "$seal" == "$1" ]] || return 1
  _CA_WHY=""
}

# Seal a built {record, canonical} and append it. Under the lock. Prints the digest.
_council_chain_append() { # <kind> <{record,canonical} json> <prev digest>
  local digest
  digest="$(jq -j '.canonical' <<<"$2" | _council_seal_stdin)" || digest=""
  [[ -n "$digest" ]] || return 1
  jq -c --arg k "$1" --arg d "$digest" --arg p "$3" \
    '{seq:.record.seq, kind:$k, stampedAt:.record.stampedAt, digest:$d, prevDigest:$p, canonical, record}' \
    <<<"$2" >> "$COUNCIL_LINEAGE" || return 1
  printf '%s' "$digest"
}
# Build + seal + append one settlement record from a spec; seq, prevDigest and the stamp are filled
# here so they always describe the head we append to.
_council_settlement_append() { # <dir> <spec json>
  local prev full built
  prev="$(_council_head_digest)"
  full="$(jq -c --arg p "$prev" --argjson q "$(_council_next_seq)" --arg s "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '. + {prevDigest:$p, seq:$q, stampedAt:$s}' <<<"$2")" || return 1
  built="$(node "$1/cli.mjs" settlement --spec="$full")" || return 1
  _council_chain_append "$(jq -r '.kind' <<<"$2")" "$built" "$prev"
}

# Turn the settle line on / off. Never from a harness: only for the box's real store, and never under
# MOCK, so no test can write to a developer's /etc.
_council_settle_owns_cron() { [[ -z "${COUNCIL_MOCK:-}" && "$STATE_DIR" == /var/lib/5dive && "$(id -u)" -eq 0 ]]; }
_council_settle_arm() {
  _council_settle_owns_cron || return 0
  if [[ -d /etc/cron.d ]]; then
    if printf '%s\n' "# 5dive council: applies a passed motion once the owner's stop window is over. Removes itself." \
         'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
         '* * * * * root 5dive council settle --no-wait >/dev/null 2>&1' > "$COUNCIL_SETTLE_CRON" 2>/dev/null; then
      chmod 0644 "$COUNCIL_SETTLE_CRON" 2>/dev/null || true
      return 0
    fi
  fi
  warn "nothing on this server will apply this by itself (cannot write /etc/cron.d). After the window, run: sudo 5dive council settle"
}
_council_settle_disarm() {
  _council_settle_owns_cron || return 0
  rm -f /etc/cron.d/5dive-council-settle 2>/dev/null || true
}

# Write the motion-governed bench after its record is sealed. DIVE-3729: stage beside the registry
# (atomic rename) and keep its owner+mode, or a carried motion locks non-root seats out of it.
_council_bench_write() {
  local seats="$1" tmpreg=""
  tmpreg="$(mktemp "${COUNCIL_REGISTRY}.XXXXXX" 2>/dev/null)" || tmpreg=""
  if [[ -z "$tmpreg" ]]; then
    warn "motion sealed into the chain but the bench registry rewrite could not be staged beside ${COUNCIL_REGISTRY} — the new roster is NOT persisted; re-run under sudo or fix ${COUNCIL_DIR} permissions"
    return 0
  fi
  chown --reference="$COUNCIL_REGISTRY" "$tmpreg" 2>/dev/null || chown root:claude "$tmpreg" 2>/dev/null || true
  chmod --reference="$COUNCIL_REGISTRY" "$tmpreg" 2>/dev/null || chmod 0644 "$tmpreg" 2>/dev/null || true
  if jq --argjson seats "$seats" '(.council.seats)=$seats | (.council.genesis)=true' "$COUNCIL_REGISTRY" > "$tmpreg" 2>/dev/null \
     && mv "$tmpreg" "$COUNCIL_REGISTRY"; then return 0; fi
  rm -f "${tmpreg:?}" 2>/dev/null || true
  warn "motion sealed into the chain but ${COUNCIL_REGISTRY} could not be rewritten — the new roster is NOT persisted; council roster will keep showing the old bench until it is"
}

_council_file_digest() { if [[ -f "$1" ]]; then sha256sum < "$1" 2>/dev/null | awk '{print $1}'; fi; }
_council_store_bytes() { # <src> <store dir> <expected digest>
  local t
  mkdir -p "$2" 2>/dev/null && t="$(mktemp "$2/.new.XXXXXX")" || return 1
  cat "$1" > "$t" 2>/dev/null || true
  if [[ "$(_council_file_digest "$t")" == "$3" ]]; then chmod 0644 "$t"; mv "$t" "$2/$3.yaml"
  else rm -f "${t:?}"; return 1; fi
}
# Forget the stored text of an amendment that is no longer waiting. Only ever a sha256-named file, and
# never one a later vote on the same text still waits on.
_council_drop_proposed() {
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 0
  [[ "$(_council_waiting | jq --arg d "$1" 'any(.[]; .record.candidateDigest==$d)')" == false ]] || return 0
  rm -f "${COUNCIL_PROPOSED:?}/${1:?}.yaml" 2>/dev/null || true
}

# Carry out ONE motion on the CURRENT state. Under the lock. rc 0 = done, _CA holds the result;
# rc 1 = it can never be applied, _CA_WHY says why; rc 2 = nothing changed, try again later.
_council_apply_motion() { # <dir> <pending record json>
  local dir="$1" rec="$2" kind subject lens seats verdict receipt prev seq stamped th veto apply digest
  _CA=""; _CA_WHY=""
  kind="$(jq -r '.motion.kind' <<<"$rec")"; subject="$(jq -r '.motion.subject // ""' <<<"$rec")"; lens="$(jq -r '.motion.lens // ""' <<<"$rec")"
  receipt="$(jq -r '.receiptDigest' <<<"$rec")"
  verdict="$(jq -c '{recommendation:.voted, tally, recused}' <<<"$rec")"
  if [[ "$kind" == gate-clear ]]; then _council_apply_gate "$dir" "$subject" "$verdict"; return $?; fi
  seats="$(_council_current_seats)"; prev="$(_council_head_digest)"; seq="$(_council_next_seq)"
  stamped="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  th="$(jq -c '.threshold // {rule:"majority"}' "$COUNCIL_GENESIS" 2>/dev/null)"; veto="$(jq -c '.veto // null' "$COUNCIL_GENESIS" 2>/dev/null)"
  local -a common=(--seats-json="$seats" --verdict="$verdict" --threshold-json="$th" --veto-json="$veto"
    --prev-digest="$prev" --seq="$seq" --stamped-at="$stamped" --receipt-digest="$receipt")

  if [[ "$kind" == amend ]]; then
    local new base cpath src
    new="$(jq -r '.candidateDigest' <<<"$rec")"; base="$(jq -r '.baseDigest' <<<"$rec")"
    cpath="$(_council_constitution_path)"; src="${COUNCIL_PROPOSED}/${new}.yaml"
    [[ "$(_council_file_digest "$src")" == "$new" ]] || { _CA_WHY="the proposed text is missing or was changed after the vote"; return 1; }
    [[ "$(_council_live_constitution_digest)" == "$base" ]] || { _CA_WHY="the constitution changed while this waited, so the council voted on an old text"; return 1; }
    [[ -z "$base" ]] || _council_store_bytes "$cpath" "$COUNCIL_CONSTITUTIONS" "$base" || { warn "could not keep a copy of the current constitution, so it is not replaced"; return 2; }
    apply="$(node "$dir/cli.mjs" amend-apply "${common[@]}" --constitution-digest="$new")" || { _CA_WHY="the sealed vote does not carry this amendment"; return 1; }
    # Seal FIRST, then swap the file: a failed seal never changes the enforced constitution.
    digest="$(_council_chain_append motion "$apply" "$prev")" || return 2
    ( umask 022; cat "$src" > "$cpath" ) || true
    if [[ "$(_council_live_constitution_digest)" == "$new" ]]; then _council_drop_proposed "$new"
    else warn "amendment sealed into the chain but the on-disk $cpath could not be updated — restore it from $src; verify will flag drift until then"; fi
    _CA="$(jq -c --arg d "$digest" --arg nd "$new" '{motion:"constitutional", constitutionDigest:$nd, sealedDigest:$d, receiptDigest:.record.receiptDigest, seq:.record.seq, appliedAt:.record.stampedAt}' <<<"$apply")"
    return 0
  fi

  local held; held="$(jq -r --arg s "$subject" 'any(.[]; .id==$s)' <<<"$seats")"
  if [[ "$kind" == promote && "$held" == true ]]; then _CA_WHY="$subject already holds a seat"; return 1; fi
  if [[ "$kind" != promote && "$held" != true ]]; then _CA_WHY="$subject no longer holds a seat"; return 1; fi
  if [[ "$kind" != promote && "$(jq 'length' <<<"$seats")" == 1 ]]; then _CA_WHY="it would leave the council with no seats"; return 1; fi
  apply="$(node "$dir/cli.mjs" motion-apply --kind="$kind" --subject="$subject" ${lens:+--lens="$lens"} --registry="$COUNCIL_REGISTRY" "${common[@]}")" \
    || { _CA_WHY="the sealed vote does not carry this motion"; return 1; }
  digest="$(_council_chain_append motion "$apply" "$prev")" || return 2
  _council_bench_write "$(jq -c '.benchSeats' <<<"$apply")"
  _CA="$(jq -c --arg d "$digest" '{motion:.class, subject:.record.motion.subject, seats, sealedDigest:$d, receiptDigest:.record.receiptDigest, seq:.record.seq, appliedAt:.record.stampedAt}' <<<"$apply")"
}

# A gate the council voted to clear. It may have been answered while it waited: that answer wins.
_council_apply_gate() { # <dir> <task ident> <verdict>
  local gate plan cmd
  gate="$(_council_gate_json "$1" "$2")" || { _CA_WHY="$2 is not on the board any more"; return 1; }
  [[ "$(jq -r '.live' <<<"$gate")" == 1 ]] || { _CA_WHY="$2 was already answered"; return 1; }
  plan="$(node "$1/cli.mjs" gate-map --gate="$gate" --verdict="$3")" || { _CA_WHY="$2 cannot be cleared by the council"; return 1; }
  cmd="$(jq -r '.command' <<<"$plan")"
  bash -c "${cmd//5dive /$(_council_bin) }" >/dev/null 2>&1 8>&- || return 2
  _CA="$(jq -c --arg s "$2" '{motion:"gate-clear", subject:$s, action}' <<<"$plan")"
}

# Put back what a late stop overruled. Under the lock, and at most once per vote. Prints one plain
# sentence saying what happened. rc 2 = could not seal it; settle will try again.
_council_reverse() { # <dir> <receipt digest of the stopped vote>
  local dir="$1" r="$2" applied cls subject spec why="" done_line=""
  if jq -se --arg r "$r" 'any(.[]; .record.receiptDigest==$r and (.kind=="motion-reversed" or .kind=="motion-unwind-needed"))' "$COUNCIL_LINEAGE" >/dev/null; then
    return 0
  fi
  applied="$(jq -sc --arg r "$r" 'map(select((.kind=="motion" or .kind=="motion-applied") and .record.receiptDigest==$r)) | last // empty' "$COUNCIL_LINEAGE")"
  [[ -n "$applied" ]] || return 0
  cls="$(jq -r '.record.motion.class' <<<"$applied")"; subject="$(jq -r '.record.motion.subject // ""' <<<"$applied")"
  local current before at res="" bench="" cdig="" cpath=""
  current="$(_council_current_seats)"; at="$(jq '.seq' <<<"$applied")"
  if [[ "$cls" == gate-clear ]]; then
    why="the council's answer was already given on $subject; give a new answer there"
  elif [[ "$cls" == constitutional ]]; then
    # What it replaced: the newest constitution sealed BEFORE its own record.
    cdig="$(jq -sr --argjson q "$at" 'map(select(.seq < $q and (.record.constitutionDigest // "") != "")) | last | .record.constitutionDigest // ""' "$COUNCIL_LINEAGE")"
    cpath="$(_council_constitution_path)"
    if [[ "$(_council_sealed_constitution_digest)" != "$(jq -r '.record.constitutionDigest' <<<"$applied")" ]]; then
      why="the constitution was amended again since, so this one cannot be taken out by itself; propose the text you want with: sudo 5dive council amend"
    elif [[ -z "$cdig" || "$(_council_file_digest "${COUNCIL_CONSTITUTIONS}/${cdig}.yaml")" != "$cdig" ]]; then
      why="no copy of the earlier constitution was kept on this server; propose it again with: sudo 5dive council amend"
    else res="$(jq -nc --argjson s "$current" '{seats:$s}')"; done_line="The earlier constitution is back in force."; fi
  else
    before="$(jq -sc --argjson q "$at" 'map(select(.seq < $q and ((.record.seats // []) | length > 0))) | last | .record.seats // []' "$COUNCIL_LINEAGE")"
    res="$(node "$dir/cli.mjs" reverse-seats --class="$cls" --subject="$subject" --seats-json="$current" --before-json="$before")" || return 2
    why="$(jq -r '.reason // empty' <<<"$res")"; bench="$(jq -c '.benchSeats // empty' <<<"$res")"
    if [[ "$cls" == promote ]]; then done_line="$subject no longer holds a seat."; else done_line="$subject has the seat back."; fi
  fi
  spec="$(jq -c --arg r "$r" '{receiptDigest:$r, motion:{kind:(if .record.motion.class=="constitutional" then "amend" else .record.motion.class end), subject:.record.motion.subject}, verdict:{recommendation:"approve", tally:.record.tally, recused:.record.recused}}' <<<"$applied")"
  if [[ -n "$why" ]]; then
    _council_settlement_append "$dir" "$(jq -c --arg w "$why" '. + {kind:"motion-unwind-needed", reason:$w}' <<<"$spec")" >/dev/null || return 2
    printf 'Left to undo by hand: %s.' "$why"; return 0
  fi
  spec="$(jq -c --argjson s "$(jq -c '.seats' <<<"$res")" --arg c "$cdig" --argjson t "$(jq -c '.threshold // {rule:"majority"}' "$COUNCIL_GENESIS")" --argjson v "$(jq -c '.veto // null' "$COUNCIL_GENESIS")" \
    '. + {kind:"motion-reversed", reason:"stopped by the owner after it was applied", seats:$s, threshold:$t, veto:$v} + (if $c != "" then {constitutionDigest:$c} else {} end)' <<<"$spec")"
  _council_settlement_append "$dir" "$spec" >/dev/null || return 2
  if [[ -n "$cdig" ]]; then
    ( umask 022; cat "${COUNCIL_CONSTITUTIONS}/${cdig}.yaml" > "$cpath" ) \
      || warn "the earlier constitution is sealed but $cpath could not be written — restore it from ${COUNCIL_CONSTITUTIONS}/${cdig}.yaml"
  else _council_bench_write "$bench"; fi
  printf '%s' "$done_line"
}

# council settle — apply what has waited long enough, drop what was stopped, finish a late stop that
# was cut short. Idempotent.
_council_settle() {
  local dir="$1"; shift
  local quiet=0 try="" a; for a in "$@"; do case "$a" in --quiet) quiet=1 ;; --no-wait) try=try ;; esac; done
  [[ -w "$COUNCIL_DIR" ]] || fail "$E_PERMISSION" "council settle changes the sealed council — run: sudo 5dive council settle"
  [[ -f "$COUNCIL_LINEAGE" ]] || return 0
  _council_lock $try || { (( quiet )) || warn "another council command is running; nothing settled"; return 0; }
  local now waiting=0 out='[]' p rec state why rc digest r lapsed='[]'
  now="$(_council_now)"
  while IFS= read -r p <&9; do
    [[ -n "$p" ]] || continue
    state="$(jq -r '.state' <<<"$p")"; rec="$(jq -c '.record' <<<"$p")"; r="$(jq -r '.receiptDigest' <<<"$rec")"
    if [[ "$state" == applied ]]; then
      # A late stop whose undo was cut short. Only votes made under this rule are finished here; an
      # older applied motion is never touched without a tap.
      if _council_is_stopped "$r"; then _council_reverse "$dir" "$r" >/dev/null || waiting=$((waiting+1)); fi
      continue
    fi
    if [[ "$state" != waiting ]]; then _council_drop_proposed "$(jq -r '.candidateDigest // ""' <<<"$rec")"; continue; fi
    if (( now < $(_council_epoch "$(jq -r '.executeAfter' <<<"$rec")") )); then waiting=$((waiting+1)); continue; fi
    # Act only on sealed fields: the record must re-derive its canonical, and that must re-seal.
    digest="$(jq -j '.canonical' <<<"$p" | _council_seal_stdin)" || digest=""
    if [[ -z "$digest" ]]; then waiting=$((waiting+1)); warn "cannot reach the seal; nothing applied"; continue; fi
    rc=0; why=""
    if [[ "$digest" != "$(jq -r '.digest' <<<"$p")" || "$(node "$dir/cli.mjs" settlement --check --spec="$rec")" != "$(jq -r '.canonical' <<<"$p")" ]]; then
      rc=1; why="its record was changed after it was sealed"; _council_veto_audit "pending-tampered" "$(jq -r '.digest' <<<"$p")"
    elif jq -se --argjson q "$(jq '.seq' <<<"$p")" 'any(.[]; .kind=="genesis" and .seq > $q)' "$COUNCIL_LINEAGE" >/dev/null; then
      rc=1; why="the council was set up again while this waited"
    else
      _council_stoppable "$r" || rc=$?
      if (( rc == 0 )); then _council_apply_motion "$dir" "$rec" || rc=$?; fi
      why="$_CA_WHY"
    fi
    if (( rc > 1 )); then waiting=$((waiting+1)); warn "could not apply $(jq -r '.motion.kind' <<<"$rec") yet; it stays pending"; continue; fi
    local kind=""
    if (( rc == 1 )); then kind=motion-lapsed
    elif [[ "$(jq -r '.motion.kind' <<<"$rec")" == gate-clear ]]; then kind=motion-applied; fi
    if [[ -n "$kind" ]]; then
      _council_settlement_append "$dir" "$(jq -c --arg k "$kind" --arg w "$why" '{kind:$k, motion, receiptDigest, candidateDigest, baseDigest, executeAfter, reason:$w, verdict:{recommendation:.voted, tally, recused}}' <<<"$rec")" >/dev/null \
        || { waiting=$((waiting+1)); continue; }
    fi
    out="$(jq -c --argjson r "$rec" --arg why "$why" --argjson rc "$rc" '. + [{motion:$r.motion.kind, subject:$r.motion.subject, receiptDigest:$r.receiptDigest, applied:($rc==0)} + (if $rc==0 then {} else {reason:$why} end)]' <<<"$out")"
    if (( rc == 1 )); then _council_drop_proposed "$(jq -r '.candidateDigest // ""' <<<"$rec")"; lapsed="$(jq -c --arg r "$r" --arg w "$why" '. + [{r:$r,w:$w}]' <<<"$lapsed")"; fi
  done 9< <(_council_pending_states | jq -c '.[]')
  if (( waiting )); then _council_settle_arm; else _council_settle_disarm; fi
  _council_unlock
  while IFS=$'\t' read -r r why; do if [[ -n "$r" ]]; then _council_tell_async "$r" lapsed "$why"; fi; done < <(jq -r '.[] | [.r,.w] | @tsv' <<<"$lapsed")
  if (( quiet )); then return 0; fi
  if (( JSON_MODE )); then jq -nc --argjson o "$out" --argjson w "$waiting" '{ok:true,data:{settled:$o,waiting:$w}}'
  else
    jq -r '.[] | if .applied then "applied: \(.motion) \(.subject // "")" else "not applied: \(.motion) \(.subject // "") (\(.reason))" end' <<<"$out"
    echo "council settle: $(jq length <<<"$out") settled, $waiting waiting"
  fi
}

# Take a carried motion from the vote to either pending (an owner may still stop it) or applied (no
# offer was made, or the hold is zero). Prints the verb's result.
_council_carry() { # <dir> <label> <spec json: motion,verdict,receiptDigest,...>
  local dir="$1" label="$2" spec="$3" ea receipt rc=0 digest
  receipt="$(jq -r '.receiptDigest' <<<"$spec")"
  ea="$(_council_hold_until "$dir" "$(jq -c '.verdict' <<<"$spec")" "$receipt")" \
    || fail "$E_GENERIC" "$label passed, but the record of the owner's stop window cannot be read — nothing was changed"
  _council_lock || fail "$E_CONFLICT" "$label passed, but another council command is holding the record — nothing was changed; vote again"
  # Again, now under the lock: two votes started together both saw nothing waiting.
  local waits; waits="$(_council_waits_until "$(jq -r '.motion.kind' <<<"$spec")" "$(jq -r '.motion.subject // ""' <<<"$spec")")"
  if [[ -n "$waits" ]]; then
    _council_drop_proposed "$(jq -r '.candidateDigest // ""' <<<"$spec")"
    fail "$E_CONFLICT" "$label passed, but an earlier vote on the same thing is already waiting until $waits — this one changes nothing"
  fi
  if (( $(_council_epoch "$ea") > $(_council_now) )); then
    digest="$(_council_settlement_append "$dir" "$(jq -c --arg ea "$ea" '. + {kind:"motion-pending", executeAfter:$ea}' <<<"$spec")")" \
      || fail "$E_GENERIC" "could not seal the pending motion on the gate-proof rail (need root + an enforce key) — nothing was changed"
    _council_settle_arm; _council_unlock
    if (( JSON_MODE )); then
      jq -c --arg ea "$ea" --arg d "$digest" '{ok:true,data:{motion:(if .motion.kind=="amend" then "constitutional" else .motion.kind end), carried:true, applied:false, state:"waiting", executeAfter:$ea, subject:(.motion.subject // null), sealedDigest:$d, receiptDigest}}' <<<"$spec"
    else
      echo "$label: PASSED, NOT IN FORCE YET"
      echo "waits:    until ${ea}. The owner can stop it until then. If nobody does, it is applied by itself."
      echo "so:       do not act on it before that time. Check: 5dive council log"
      echo "receipt:  convene ${receipt:0:16}…"
    fi
    return 0
  fi
  _council_apply_motion "$dir" "$(jq -c '. + {voted:.verdict.recommendation, tally:.verdict.tally, recused:(.verdict.recused // [])}' <<<"$spec")" || rc=$?
  _council_unlock
  (( rc != 1 )) || fail "$E_CONFLICT" "$label passed but was not applied: $_CA_WHY"
  (( rc == 0 )) || fail "$E_GENERIC" "$label passed but could not be sealed or carried out (need root + an enforce key) — nothing was changed"
  if (( JSON_MODE )); then jq -c '{ok:true, data:({carried:true, applied:true, state:"applied"} + .)}' <<<"$_CA"
  else
    echo "$label: CARRIED — in force now"
    jq -r '(if .seats then "roster:   \(.seats|join(", "))" else empty end), (if .constitutionDigest then "const:    \(.constitutionDigest[0:16])…" else empty end), (if .sealedDigest then "motion:   sealed (\(.sealedDigest[0:16])…) + hash-chained into lineage (seq \(.seq))" else empty end)' <<<"$_CA"
    echo "receipt:  convene ${receipt:0:16}…"
  fi
}

# ---- telling people ----
# Detached: the owner's tap waits ten seconds for the veto verb, and a message to each seat is slower.
_council_tell_async() { # <receipt digest> stopped|lapsed [detail]
  if [[ -n "${COUNCIL_MOCK:-}" && -z "${COUNCIL_TELL_BIN:-}" ]]; then return 0; fi
  # The tap runs as the seat whose bot carried it. Drop that identity: this message is the council's.
  env -u SUDO_USER -u SUDO_UID -u SUDO_GID -u SUDO_COMMAND STATE_DIR="$STATE_DIR" \
    setsid -f "$COUNCIL_SELF" stop-notify --receipt="$1" --event="$2" --detail="${3:-}" </dev/null >/dev/null 2>&1 8>&- || true
}
# council stop-notify (internal) — message the employee who asked, and every seat. The one who asked
# must not miss it: if the message cannot be delivered, they get a task instead.
_council_stop_notify() {
  local dir="$1"; shift
  local receipt="" event=stopped detail="" a
  for a in "$@"; do case "$a" in --receipt=*) receipt="${a#--receipt=}" ;; --event=*) event="${a#--event=}" ;; --detail=*) detail="${a#--detail=}" ;; esac; done
  [[ "$(id -u)" -eq 0 ]] || fail "$E_PERMISSION" "council stop-notify is run by the council itself"
  local rf what asker seats agents msg bin title
  # A motion dropped because its receipt is gone is still named, from the chain. Who asked is not in there.
  rf="$(_council_receipt_file "$receipt")" || rf=""
  [[ -n "$rf" || "$event" == lapsed ]] || fail "$E_NOT_FOUND" "no such council receipt"
  bin="$(_council_bin)"
  # Offline-test capture only, double-gated like the other seams.
  if [[ -n "${COUNCIL_MOCK:-}" && -n "${COUNCIL_TELL_BIN:-}" ]]; then bin="$COUNCIL_TELL_BIN"; fi
  if [[ -n "$rf" ]]; then
    what="$(jq -r '.question // "" | gsub("\\s+";" ") | .[0:300]' "$rf")"
    asker="$(jq -r '.convenedBy // empty' "$rf")"; seats="$(jq -c '.seats // empty' "$rf")"
  else
    what="$(jq -r --arg r "$receipt" 'select(.kind=="motion-pending" and .record.receiptDigest==$r) | "\(.record.motion.kind) \(.record.motion.subject // "")"' "$COUNCIL_LINEAGE" | head -n1)"
    asker=""; seats=""
  fi
  [[ -n "$seats" ]] || seats="$(_council_current_seats)"
  agents="$(COUNCIL_5DIVE_BIN="$bin" node "$dir/cli.mjs" seat-agents --seats-json="$seats" | jq -r '.[]')" || agents=""
  if [[ "$event" == lapsed ]]; then
    title="A council vote you asked for passed but was not applied"
    msg="A council vote that passed was NOT applied: ${detail}. Vote: \"${what}\". Do not act on it. If it is still wanted, call a new vote."
  else
    title="The owner stopped a council vote you asked for"
    msg="The owner STOPPED a council vote that had passed. Vote: \"${what}\". Do not carry it out, and stop any work already started on it.${detail:+ ${detail}} Do not vote on the same thing again unless the owner asks."
  fi
  _council_tell_one() { _5DIVE_A2A_NOTIFY=1 timeout 60 "$bin" agent send "$1" --from=council --message="$msg" >/dev/null 2>&1; }
  if [[ -n "$asker" ]] && ! _council_tell_one "$asker"; then
    timeout 60 "$bin" task add "$title" --body="$msg" --assignee="$asker" --from=council --priority=high --no-verify --json >/dev/null 2>&1 || true
  fi
  while IFS= read -r a; do if [[ -n "$a" && "$a" != "$asker" ]]; then _council_tell_one "$a" || true; fi; done <<<"$agents"
  return 0
}
