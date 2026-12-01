#!/bin/bash
# Test suite for `lease` — plain bash (bats is not required).
#   tests/run.sh            run everything
#   tests/run.sh steal      run tests whose name matches "steal"
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LEASE="$ROOT/bin/lease"
HOOK="$ROOT/hooks/lease-heartbeat.sh"
FILTER=${1-}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/lease-tests.XXXXXX")
trap 'jobs -p | xargs kill 2>/dev/null; rm -rf "$TMP"' EXIT

# Hermetic environment: never inherit the real agent identity.
unset CLAUDE_PID ORCA_PANE_KEY ORCA_TERMINAL_HANDLE CLAUDE_CODE_SESSION_ID ORCA_WORKTREE_ID \
      LEASE_HOLDER LEASE_PID LEASE_LABEL LEASE_TTL LEASE_DB
export LEASE_AGENT_PROCS=__no_such_agent__

pass=0 fail=0 failed=()
CUR=''

ok()   { :; }
bad()  { echo "    ✗ $*"; CUR_FAILED=1; }
eq()   { [ "$1" = "$2" ] || bad "${3:-assert}: expected [$2] got [$1]"; }
has()  { case "$1" in *"$2"*) ;; *) bad "${3:-assert}: [$1] does not contain [$2]";; esac; }
rc()   { "$@" >/dev/null 2>&1; echo $?; }

# Run lease as holder $1 (with LEASE_PID=0 unless overridden) — prints stdout.
as() { local h=$1; shift; LEASE_HOLDER=$h LEASE_PID=${LEASE_PID:-0} LEASE_LABEL=$h "$LEASE" "$@"; }
q()  { sqlite3 -batch -noheader "$LEASE_DB" "$1"; }

run_test() {
  local name=$1
  [ -n "$FILTER" ] && case "$name" in *"$FILTER"*) ;; *) return;; esac
  export LEASE_DB="$TMP/$name.db"
  CUR_FAILED=0
  ( set +e; "test_$name"; exit 0 ) > "$TMP/$name.out" 2>&1
  local r=$?
  if [ $r -eq 0 ] && ! grep -q '✗' "$TMP/$name.out"; then
    pass=$((pass+1)); echo "ok   $name"
  else
    fail=$((fail+1)); failed+=("$name"); echo "FAIL $name"; sed 's/^/    /' "$TMP/$name.out"
  fi
}

# ------------------------------------------------------------------ tests ---

test_acquire_release() {
  local out tok slot
  out=$(as A acquire db); eq $? 0 "acquire rc"
  read -r tok slot <<<"$out"
  eq ${#tok} 24 "token length"; eq "$slot" 0 "slot"
  eq "$(q "SELECT holder FROM leases WHERE resource='db'")" A "row holder"
  out=$(as A release db "$tok"); eq $? 0 "release rc"; has "$out" "RELEASED db slot 0"
  eq "$(q "SELECT count(*) FROM leases")" 0 "no leases after release"
  # release without token uses the holder's own lease
  as A acquire db >/dev/null; eq "$(rc as A release db)" 0 "release w/o token"
}

test_busy() {
  as A acquire db >/dev/null
  local err; err=$(as B acquire db 2>&1 >/dev/null); local r=$?
  eq $r 2 "busy exit code"
  has "$err" "BUSY db: 1/1 slots held"; has "$err" "slot 0: A"
  has "$err" "lease wait db"; has "$err" "do not raise it yourself"
  as X capacity db 2 >/dev/null; as B acquire db >/dev/null
  err=$(as C acquire db 2>&1 >/dev/null); has "$err" "BUSY db: 2/2 slots held"
}

test_idempotent_same_holder() {
  local t1 t2 e1 e2
  t1=$(as A acquire db --ttl 100s | cut -d' ' -f1)
  e1=$(q "SELECT expires_at FROM leases"); sleep 1
  t2=$(as A acquire db --ttl 100s | cut -d' ' -f1)
  e2=$(q "SELECT expires_at FROM leases")
  eq "$t2" "$t1" "same token"
  [ "$e2" -gt "$e1" ] || bad "expires_at not extended ($e1 -> $e2)"
  eq "$(q "SELECT count(*) FROM leases")" 1 "one row"
  has "$(as A log db)" "re-acquire (idempotent)"
}

test_ttl_expiry_and_steal() {
  local told tnew
  told=$(as A acquire db --ttl 3s | cut -d' ' -f1)
  eq "$(rc as B acquire db)" 2 "busy before expiry"
  sleep 5
  has "$(as A ls)" "expired" "ls shows expired"
  tnew=$(as B acquire db | cut -d' ' -f1); eq $? 0 "steal after ttl"
  [ "$tnew" != "$told" ] || bad "steal must mint a new token"
  local log; log=$(as B log db)
  has "$log" "steal"; has "$log" "from A (ttl)"
  # fencing: the old token is LOST everywhere
  eq "$(rc as A renew db "$told")" 3 "renew stale token -> LOST"
  eq "$(rc as A release db "$told")" 3 "release stale token -> LOST"
  eq "$(rc as A meta db "$told")" 3 "meta stale token -> LOST"
  has "$(as A renew db "$told" 2>&1)" "LOST"
  eq "$(q "SELECT holder FROM leases")" B "B still holds it"
}

test_expired_kept_without_contention() {
  local ta tb
  as X capacity db 2 >/dev/null
  ta=$(as A acquire db --ttl 1s | cut -d' ' -f1)
  sleep 3
  # a free slot exists: B takes it and A's expired lease is left alone
  eq "$(as B acquire db --ttl 1s | cut -d' ' -f2)" 1 "B gets the free slot"
  eq "$(q "SELECT holder FROM leases WHERE slot=0")" A "A keeps slot 0"
  eq "$(rc as A renew db "$ta")" 0 "A renews its expired lease fine"
  # no free slot, both expired: C reaps only one, the least recently renewed (B)
  sleep 3
  as A renew db "$ta" --ttl 1s >/dev/null; sleep 2
  eq "$(as C acquire db | cut -d' ' -f2)" 1 "C takes B's slot"
  eq "$(q "SELECT holder FROM leases WHERE slot=0")" A "A untouched"
  eq "$(q "SELECT count(*) FROM leases")" 2 "only one reaped"
  has "$(as C log db)" "from B (ttl)"
  # re-acquire by an existing holder never reaps anyone
  sleep 2
  as C acquire db >/dev/null
  eq "$(q "SELECT holder FROM leases WHERE slot=0")" A "idempotent re-acquire reaps nobody"
}

test_dead_pid() {
  sleep 300 & local p=$!
  LEASE_PID=$p as A acquire db --ttl 1h >/dev/null
  eq "$(rc as B acquire db)" 2 "busy while owner alive"
  kill $p; wait $p 2>/dev/null
  has "$(as B ls)" "dead" "ls shows dead"
  eq "$(rc as B acquire db)" 0 "steal after owner died (ttl not expired)"
  has "$(as B log db)" "from A (pid)"
}

test_pid_reuse_guard() {
  sleep 300 & local p=$!
  LEASE_PID=$p as A acquire db --ttl 1h >/dev/null
  # simulate PID reuse: same pid, different process start time
  q "UPDATE leases SET pid_start='Thu Jan  1 00:00:00 1970'"
  eq "$(rc as B acquire db)" 0 "start-time mismatch counts as dead"
  kill $p
}

test_single_digit_day() {
  # ps -o lstart pads days 1-9 with two spaces ("Tue Dec  1 ..."). Stored and
  # live start times must compare equal, or every owner looks dead.
  mkdir -p "$TMP/ps-bin"
  cat > "$TMP/ps-bin/ps" <<'STUB'
#!/bin/bash
case "$*" in
  *lstart*) /bin/ps "$@" | sed -E 's/[A-Z][a-z]{2} [A-Z][a-z]{2} +[0-9]+ /Tue Dec  1 /';;
  *) exec /bin/ps "$@";;
esac
STUB
  chmod +x "$TMP/ps-bin/ps"
  sleep 300 & local p=$!
  PATH="$TMP/ps-bin:$PATH" LEASE_PID=$p as A acquire db --ttl 1h >/dev/null
  case "$(q "SELECT pid_start FROM leases")" in *'  '*|'') bad "stored start time not normalised";; esac
  has "$(PATH="$TMP/ps-bin:$PATH" as B ls)" "held" "owner alive on day 1"
  eq "$(PATH="$TMP/ps-bin:$PATH" rc as B acquire db)" 2 "not stealable on day 1"
  # rows written before the fix kept the double space: still alive
  q "UPDATE leases SET pid_start = replace(pid_start, 'Dec 1', 'Dec  1')"
  eq "$(PATH="$TMP/ps-bin:$PATH" rc as B acquire db)" 2 "legacy padded row still alive"
  kill $p
}

test_steal_says_why() {
  sleep 300 & local p=$!
  LEASE_PID=$p as A acquire db --ttl 1h >/dev/null
  q "UPDATE leases SET pid_start='Thu Jan 1 00:00:00 1970'"
  local err; err=$(as B acquire db 2>&1 >/dev/null)
  has "$err" "took db slot 0 from A because owner pid $p was reused"
  has "$err" "'Thu Jan 1 00:00:00 1970'"
  has "$(as B log db)" "owner pid $p was reused"
  has "$(q "SELECT detail FROM lost")" "lease taken by B because owner pid $p was reused"
  as B release db >/dev/null; kill $p; wait $p 2>/dev/null
  # expired with the owner alive: says so
  LEASE_PID=$$ as A acquire db --ttl 1s >/dev/null; sleep 2
  err=$(as B acquire db 2>&1 >/dev/null)
  has "$err" "not renewed for"; has "$err" "owner pid $$ still alive"
}

test_same_holder_reacquire_after_death() {
  # A restarted agent in the same pane (same holder) re-acquires its lease:
  # same token, owner pid updated.
  sleep 300 & local p1=$!
  local t1 t2
  t1=$(LEASE_PID=$p1 as A acquire db | cut -d' ' -f1)
  kill $p1; wait $p1 2>/dev/null
  sleep 300 & local p2=$!
  t2=$(LEASE_PID=$p2 as A acquire db | cut -d' ' -f1)
  eq "$t2" "$t1" "same token"
  eq "$(q "SELECT pid FROM leases")" "$p2" "pid updated"
  kill $p2
}

test_renew() {
  local tok; tok=$(as A acquire db --ttl 10s | cut -d' ' -f1)
  local out; out=$(as A renew db "$tok" --ttl 1h); eq $? 0 "renew rc"; has "$out" "OK db slot 0"
  eq "$(q "SELECT ttl FROM leases")" 3600 "ttl updated"
  eq "$(rc as A renew db nonsense)" 3 "bogus token LOST"
  eq "$(rc as B renew db)" 3 "renew without lease LOST"
}

test_capacity_slots() {
  as A capacity db 3 >/dev/null
  eq "$(as A capacity db)" 3 "capacity read"
  eq "$(as A acquire db | cut -d' ' -f2)" 0 "A slot 0"
  eq "$(as B acquire db | cut -d' ' -f2)" 1 "B slot 1"
  eq "$(as C acquire db | cut -d' ' -f2)" 2 "C slot 2"
  eq "$(rc as D acquire db)" 2 "D busy"
  as B release db >/dev/null
  eq "$(as D acquire db | cut -d' ' -f2)" 1 "D gets lowest free slot (1)"
  # shrink capacity: held slots >= N survive, but no new slot >= N is handed out
  local err; err=$(as A capacity db 1 2>&1); has "$err" "slots 1,2 are >= new capacity"
  as A release db >/dev/null
  eq "$(as E acquire db | cut -d' ' -f2)" 0 "E gets slot 0"
  eq "$(rc as F acquire db)" 2 "F busy (capacity 1)"
  has "$(as A ls db)" "held*" "over-capacity slot flagged"
}

test_concurrency_capacity_1() { concurrency 1 20; }
test_concurrency_capacity_3() { concurrency 3 24; }
concurrency() {
  local cap=$1 n=$2 i
  as X capacity db "$cap" >/dev/null
  mkdir -p "$TMP/race$cap"
  for i in $(seq 1 "$n"); do
    ( out=$(as "P$i" acquire db 2>/dev/null); echo "$? $out" > "$TMP/race$cap/$i" ) &
  done
  wait
  local wins slots
  wins=$(cat "$TMP/race$cap"/* | awk '$1==0' | wc -l | tr -d ' ')
  eq "$wins" "$cap" "exactly capacity winners"
  eq "$(cat "$TMP/race$cap"/* | awk '$1==2' | wc -l | tr -d ' ')" $((n - cap)) "the rest busy (exit 2)"
  slots=$(cat "$TMP/race$cap"/* | awk '$1==0{print $3}' | sort -n | paste -sd, -)
  eq "$slots" "$(seq 0 $((cap-1)) | paste -sd, -)" "distinct slots 0..N-1"
  eq "$(q "SELECT count(*) FROM leases")" "$cap" "rows in db"
}

test_concurrency_mixed_ops() {
  # acquire/renew/release storm on capacity 2: invariants must hold throughout
  as X capacity db 2 >/dev/null
  local i
  for i in $(seq 1 12); do
    ( for k in 1 2 3; do
        if as "W$i" acquire db --ttl 30s >/dev/null 2>&1; then
          as "W$i" renew db >/dev/null 2>&1; as "W$i" release db >/dev/null 2>&1
        fi
      done ) &
  done
  wait
  eq "$(q "SELECT count(*) FROM leases")" 0 "all released"
  eq "$(q "SELECT count(*) FROM log WHERE action='acquire'")" \
     "$(q "SELECT count(*) FROM log WHERE action='release'")" "acquires == releases"
  # never more than 2 holders at once: replay the log
  local maxheld
  maxheld=$(q "SELECT action FROM log WHERE action IN ('acquire','release') ORDER BY id" |
    awk '/acquire/{c++; if(c>m)m=c} /release/{c--} END{print m}')
  [ "$maxheld" -le 2 ] || bad "more than capacity held at once: $maxheld"
}

test_wait() {
  as A acquire db --ttl 2s >/dev/null
  local t0 out; t0=$(date +%s)
  out=$(as B wait db --timeout 15s --interval 1s 2>/dev/null); eq $? 0 "wait succeeds after expiry"
  [ $(( $(date +%s) - t0 )) -ge 1 ] || bad "wait returned too early"
  eq "$(q "SELECT holder FROM leases")" B "B holds it"
  eq "$(rc as C wait db --timeout 2s --interval 1s)" 4 "timeout exit 4"
}

test_hold_pid() {
  as A acquire db --ttl 2s >/dev/null
  sleep 300 & local p=$!
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --pid $p --interval 1s & local h=$!
  sleep 4
  eq "$(rc as B acquire db)" 2 "still held thanks to hold (ttl 2s, 4s elapsed)"
  kill $p; wait $p 2>/dev/null
  wait $h; eq $? 0 "hold exits 0 when pid dies"
  sleep 3
  eq "$(rc as B acquire db)" 0 "expires after hold stops"
}

test_hold_cmd_and_lost() {
  as A acquire db --ttl 2s >/dev/null
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 1s -- sh -c 'sleep 3; exit 7'
  eq $? 7 "hold -- cmd propagates exit code"
  # LOST while holding: the command is killed, exit 3
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 1s -- sleep 30 & local h=$!
  sleep 1
  q "DELETE FROM leases"   # simulate a steal
  wait $h; eq $? 3 "hold exits 3 on LOST"
}

test_hold_records_command() {
  as A acquire db >/dev/null
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 1s -- sleep 3 & local h=$!
  sleep 1
  has "$(LEASE_TOP_PANELS= "$LEASE" top --once)" "running: sleep 3" "top shows it"
  has "$(q "SELECT meta FROM leases")" '"holds":{' "hold recorded in meta"
  has "$(as B acquire db 2>&1)" "running: sleep 3 (pid " "BUSY shows what holds it"
  wait $h
  eq "$(q "SELECT json_extract(meta,'\$.holds') FROM leases")" "{}" "cleared when the command ends"
  case "$(as B acquire db 2>&1)" in *running:*) bad "no command after hold ended";; esac
}

test_hold_lost_kills_the_tree() {
  as A acquire db >/dev/null
  local mark="$TMP/grandchild-$$"
  # a wrapper whose real work runs in a grandchild (like pnpm → next dev)
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 1s -- \
    sh -c "sh -c 'sleep 30; touch $mark' & wait" & local h=$!
  sleep 1.5
  q "DELETE FROM leases"
  wait $h; eq $? 3 "exit 3 on LOST"
  sleep 0.5
  pgrep -f "sleep 30; touch $mark" >/dev/null && bad "grandchild survived the LOST"
  pkill -f "sleep 30; touch $mark" 2>/dev/null; true
}

test_notify_on_reap() {
  local orca="$TMP/orca-stub" calls="$TMP/orca-calls"
  cat > "$orca" <<STUB
#!/bin/bash
echo "\$*" >> "$calls"
[ "\$1 \$2" = "terminal list" ] && echo '{"ok":true,"result":{"terminals":[{"handle":"term_other","tabId":"T9","leafId":"P9"},{"handle":"term_x","tabId":"T1","leafId":"P1"}]}}'
exit 0
STUB
  chmod +x "$orca"; : > "$calls"
  export LEASE_ORCA_BIN=$orca
  as orca:T1:P1 acquire db --ttl 1s >/dev/null
  sleep 2
  as B acquire db >/dev/null; eq $? 0 "B steals the expired lease"
  local i=0; while [ $i -lt 30 ] && ! grep -q 'orchestration send' "$calls"; do sleep 0.2; i=$((i+1)); done
  grep -q -- '--to term_x ' "$calls" || { bad "previous holder not notified"; cat "$calls"; }
  has "$(cat "$calls")" "you LOST db slot 0"
  # dead agents (why=pid) and non-Orca holders are not notified; LEASE_NOTIFY=0 disables
  : > "$calls"; as B release db >/dev/null
  as plain acquire db --ttl 1s >/dev/null; sleep 2; as C acquire db >/dev/null; sleep 1
  grep -q 'orchestration send' "$calls" && bad "non-orca holder notified"
  as C release db >/dev/null; : > "$calls"
  as orca:T1:P1 acquire db --ttl 1s >/dev/null; sleep 2
  LEASE_NOTIFY=0 as D acquire db >/dev/null; sleep 1
  [ -s "$calls" ] && bad "LEASE_NOTIFY=0 must not call orca"
  unset LEASE_ORCA_BIN
}

test_release_stops_holds() {
  as A acquire db >/dev/null
  local mark="$TMP/rel-$$"
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 30s -- sh -c "sleep 40; touch $mark" & local h=$!
  sleep 1
  local hp; hp=$(q "SELECT key FROM leases, json_each(json_extract(meta,'\$.holds'))")
  eq "$hp" "$h" "holds keyed by the hold's own pid"
  local t0; t0=$(date +%s)
  as A release db >/dev/null; eq $? 0 "release rc"
  wait $h; eq $? 0 "hold exits 0 when its own holder releases"
  [ $(( $(date +%s) - t0 )) -le 3 ] || bad "release must stop the hold right away (not at the next renew)"
  pgrep -f "sleep 40; touch $mark" >/dev/null && bad "command survived the release"
  # a stale pid in holds that is not a lease hold is never signalled
  as A acquire db >/dev/null
  sleep 60 & local other=$!
  as A meta db --set "{\"holds\":{\"$other\":\"x\"}}" >/dev/null
  as A release db >/dev/null
  kill -0 $other 2>/dev/null || bad "signalled a process that is not a lease hold"
  kill $other 2>/dev/null; true
}

test_hold_max() {
  as A acquire db --ttl 2s >/dev/null
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 1s --max 3s -- sleep 30 2>"$TMP/max.err" & local h=$!
  sleep 2.5
  eq "$(rc as B acquire db)" 2 "renewed within --max"
  sleep 4
  has "$(cat "$TMP/max.err")" "no longer renewing"
  has "$(q "SELECT meta FROM leases")" "max 3s reached"
  eq "$(q "SELECT holder FROM leases")" A "expired but kept: nobody needed it"
  kill -0 $h 2>/dev/null || bad "hold must keep running after --max"
  as B acquire db >/dev/null; eq $? 0 "taken on contention"
  wait $h; eq $? 3 "then the hold stops its command: LOST"
  # --max 0: no limit
  as B release db >/dev/null; as A acquire db --ttl 2s >/dev/null
  LEASE_HOLDER=A LEASE_PID=0 "$LEASE" hold db --interval 1s --max 0 -- sleep 5 & h=$!
  sleep 4; eq "$(rc as B acquire db)" 2 "--max 0 renews without limit"
  wait $h
}

test_renew_mine() {
  sleep 300 & local me=$!
  sleep 300 & local other=$!
  as Z capacity r2 2 >/dev/null
  LEASE_PID=$me as A acquire r1 --ttl 3s >/dev/null
  LEASE_PID=$me as A acquire r2 --ttl 3s >/dev/null
  LEASE_PID=$other as B acquire r2 --ttl 3s >/dev/null
  # a stale lease from a *previous* agent in the same pane (same holder, other pid)
  q "INSERT INTO leases(resource,slot,holder,token,pid,ttl,acquired_at,renewed_at,expires_at) VALUES ('r3',0,'A','oldtok',$other,3,0,0,$(( $(date +%s) + 3 )))"
  local before; before=$(q "SELECT expires_at FROM leases WHERE resource='r1'")
  sleep 1.5
  LEASE_HOLDER=A LEASE_PID=$me "$LEASE" renew-mine; eq $? 0 "renew-mine rc"
  [ "$(q "SELECT expires_at FROM leases WHERE resource='r1'")" -gt "$before" ] || bad "r1 not renewed"
  eq "$(q "SELECT expires_at - renewed_at FROM leases WHERE resource='r2' AND holder='A'")" 3 "r2 renewed with its ttl"
  eq "$(q "SELECT renewed_at FROM leases WHERE resource='r3'")" 0 "other agent's lease (same holder, other pid) untouched"
  eq "$(q "SELECT renewed_at > acquired_at FROM leases WHERE resource='r2' AND holder='B'")" 0 "other holder untouched"
  # no DB at all: silent success
  LEASE_DB="$TMP/none/x.db" LEASE_HOLDER=A "$LEASE" renew-mine; eq $? 0 "no db -> 0"
  kill $me $other
}

test_lost_notice_via_hook() {
  sleep 300 & local me=$!
  LEASE_PID=$me as A acquire db --ttl 1s >/dev/null
  sleep 2
  as B acquire db >/dev/null   # steals from A
  local out
  out=$(echo '{"hook_event_name":"PostToolUse"}' | LEASE_HOLDER=A LEASE_PID=$me "$HOOK"); eq $? 0 "hook rc 0"
  has "$out" '"hookEventName":"PostToolUse"'
  has "$out" '"additionalContext":"lease: you LOST'
  has "$out" "db slot 0"
  [ "$(sqlite3 :memory: "SELECT json_valid('$(printf '%s' "$out" | sed "s/'/''/g")')")" = 1 ] || bad "hook output is not valid JSON"
  # delivered once
  out=$(echo '{}' | LEASE_HOLDER=A LEASE_PID=$me "$HOOK"); eq "$out" "" "notice delivered only once"
  # the event name follows the payload
  LEASE_PID=$me as A acquire x --ttl 1s >/dev/null; sleep 2; as B acquire x >/dev/null
  out=$(echo '{"hook_event_name": "PreToolUse"}' | LEASE_HOLDER=A LEASE_PID=$me "$HOOK")
  has "$out" '"hookEventName":"PreToolUse"'
  kill $me
}

test_hook_never_fails() {
  local out
  out=$(echo '{}' | LEASE_DB=/nonexistent/dir/x.db "$HOOK"); eq $? 0 "missing db"
  eq "$out" "" "silent"
  echo garbage > "$LEASE_DB"
  out=$(echo '{}' | LEASE_HOLDER=A "$HOOK" 2>&1); eq $? 0 "corrupt db"
  eq "$out" "" "silent on corrupt db"
  out=$(LEASE_BIN=/nonexistent "$HOOK" </dev/null); eq $? 0 "missing binary"
}

test_meta_and_slot_meta() {
  as A capacity db 2 >/dev/null
  as A acquire db --meta '{"repo":"r","n":1}' >/dev/null
  eq "$(as A meta db --set '{"n":2,"x":true}')" '{"repo":"r","n":2,"x":true}' "lease meta merge"
  eq "$(rc as A meta db --set 'not json')" 1 "invalid json rejected"
  eq "$(rc as A acquire y --meta '{bad')" 1 "invalid --meta rejected"
  eq "$(as A slot-meta db 0 --set '{"project_id":"p0"}')" '{"project_id":"p0"}' "slot-meta set"
  eq "$(rc as B slot-meta db 0 --set '{"project_id":"evil"}')" 3 "cannot set meta on a slot you don't hold"
  eq "$(rc as A slot-meta db 1 --set '{}')" 3 "nor on a free slot"
  as A release db >/dev/null
  eq "$(as B slot-meta db 0)" '{"project_id":"p0"}' "slot meta survives release"
  eq "$(as B slot-meta db 1)" '{}' "empty slot meta"
  has "$(as B ls db)" '(last: {"project_id":"p0"})' "ls shows last slot meta"
}

test_ls_json() {
  as A capacity db 2 >/dev/null
  as A acquire db --meta '{"k":"v"}' >/dev/null
  local j; j=$(as A ls --json)
  eq "$(sqlite3 :memory: "SELECT json_valid('$j')")" 1 "valid json"
  eq "$(sqlite3 :memory: "SELECT json_array_length('$j')")" 2 "two slots"
  eq "$(sqlite3 :memory: "SELECT json_extract('$j','\$[0].state') || json_extract('$j','\$[1].state')")" "heldfree" "states"
  eq "$(sqlite3 :memory: "SELECT json_array_length('$(as A ls --mine --json)')")" 1 "--mine"
  eq "$(LEASE_DB="$TMP/empty.db" "$LEASE" ls --json)" "[]" "no db -> []"
}

test_holder_inference() {
  local w
  w=$(ORCA_PANE_KEY=tab:pane CLAUDE_CODE_SESSION_ID=s "$LEASE" whoami | head -1)
  has "$w" "orca:tab:pane"; has "$w" "ORCA_PANE_KEY"
  w=$(ORCA_TERMINAL_HANDLE=term_1 "$LEASE" whoami | head -1); has "$w" "orca:term_1"
  w=$(CLAUDE_CODE_SESSION_ID=s1 "$LEASE" whoami | head -1); has "$w" "claude:s1"
  w=$(LEASE_HOLDER=me ORCA_PANE_KEY=x "$LEASE" whoami | head -1); has "$w" "me	(from LEASE_HOLDER)"
  w=$("$LEASE" whoami | head -1); has "$w" "pid:"
}

test_owner_pid_inference() {
  local w
  w=$(LEASE_PID=0 "$LEASE" whoami | sed -n 2p); has "$w" "0	(from LEASE_PID)"
  sleep 300 & local p=$!
  w=$(CLAUDE_PID=$p "$LEASE" whoami | sed -n 2p); has "$w" "$p	(from CLAUDE_PID)"
  kill $p; wait $p 2>/dev/null
  w=$(CLAUDE_PID=$p "$LEASE" whoami | sed -n 2p); has "$w" "(from PPID)" "dead CLAUDE_PID ignored"
  # ancestor walk: run through a process literally named "fakeagent"
  ln -s /bin/bash "$TMP/fakeagent"
  w=$(LEASE_AGENT_PROCS=fakeagent "$TMP/fakeagent" -c "'$LEASE' whoami | sed -n 2p; true")
  has "$w" "(from ancestor)"
}

test_usage_errors() {
  eq "$(rc "$LEASE")" 1 "no args"
  eq "$(rc "$LEASE" bogus)" 1 "unknown cmd"
  eq "$(rc as A acquire)" 1 "missing resource"
  eq "$(rc as A acquire 'bad name')" 1 "bad resource name"
  eq "$(rc as A acquire db --ttl 5x)" 1 "bad ttl"
  eq "$(rc as A capacity db 0)" 1 "capacity 0"
  eq "$(rc as A token db)" 3 "token without lease"
  as A acquire db >/dev/null; eq "$(as A token db | cut -d' ' -f2)" 0 "token prints slot"
  has "$(as A acquire "it's" 2>&1)" "invalid resource name"
}

test_top() {
  LEASE_HOLDER=orca:pane-1 LEASE_PID=0 LEASE_LABEL='Repo@feature-x' "$LEASE" acquire db >/dev/null
  as B acquire ci --ttl 1s >/dev/null
  as C capacity db 2 >/dev/null
  sleep 2
  local o; o=$(LEASE_TOP_PANELS= "$LEASE" top --once)
  has "$o" "RESOURCE"; has "$o" "Repo@feature-x"
  has "$o" "|____\\___\\__,_/__/\\___|" "banner"
  case "$(LEASE_TOP_PANELS= "$LEASE" top --once --no-banner)" in *"|____"*) bad "--no-banner";; esac
  has "$o" "expired: taken only if someone needs the slot"
  has "$o" "RECENT ACTIVITY"; has "$o" "acquire  db#0"
  case "$o" in *orca:pane-1*) bad "log must show the label, not the holder id";; esac
  case "$o" in *$'\033'*) bad "no colours when not a tty";; esac
  # steal shows labels too
  LEASE_HOLDER=orca:pane-2 LEASE_PID=0 LEASE_LABEL='Repo@other' "$LEASE" acquire ci >/dev/null
  has "$(LEASE_TOP_PANELS= "$LEASE" top --once)" "from B (ttl)"
  # panels: output shown, failing / silent panels skipped
  printf '#!/bin/sh\n[ "$1" = panel ] && echo "MY PANEL" && echo "  line"\n' > "$TMP/p1"
  printf '#!/bin/sh\nexit 1\n' > "$TMP/p2"; chmod +x "$TMP/p1" "$TMP/p2"
  o=$(LEASE_TOP_PANELS="$TMP/p1:$TMP/p2" "$LEASE" top --once -n 0)
  has "$o" "MY PANEL"; has "$o" "  line"
  case "$o" in *"RECENT ACTIVITY"*) bad "-n 0 hides the log";; esac
  # empty db
  has "$(LEASE_DB=$TMP/none.db LEASE_TOP_PANELS= "$LEASE" top --once)" "(no leases yet)"
  # read-only: a frame does not create a db
  [ -e "$TMP/none.db" ] && bad "top must not create the db"
  eq "$(rc "$LEASE" top --bogus)" 1 "bad option"
}

test_schema_upgrade_v1() {
  as A acquire db >/dev/null
  q "DROP TABLE holders; PRAGMA user_version=1;"
  eq "$(rc as B acquire other)" 0 "acquire on a v1 db"
  eq "$(q "PRAGMA user_version")" 2 "upgraded"
  eq "$(q "SELECT label FROM holders WHERE holder='B'")" B "holders filled"
  eq "$(rc as A renew db)" 0 "old lease still valid"
}

# ------------------------------------------------- lease-supabase (stubbed) ---
# docker / lsof / supabase are replaced by stubs that record every call, so
# these tests never touch real containers.
LSB="$ROOT/bin/lease-supabase"

sb_setup() {
  FAKE="$TMP/fake-$1"; export FAKE
  mkdir -p "$FAKE/bin"; : > "$FAKE/calls"; : > "$FAKE/running"; : > "$FAKE/busy"; : > "$FAKE/published"
  cat > "$FAKE/bin/docker" <<'STUB'
#!/bin/bash
echo "docker $*" >> "$FAKE/calls"
case "$1" in
  info|network) exit 0;;
  volume) [ -f "$FAKE/vol_$3" ]; exit $?;;
  ps) case "$*" in
        *publish=*) a="$*"; p=${a##*publish=}; p=${p%% *}; awk -v p="$p" '$1==p{ $1=""; sub(/^ /,""); print }' "$FAKE/published";;
        *) cat "$FAKE/running";;
      esac;;
esac
exit 0
STUB
  cat > "$FAKE/bin/lsof" <<'STUB'
#!/bin/bash
p=$(printf '%s\n' "$@" | sed -n 's/^-iTCP:\([0-9]*\)$/\1/p')
grep -qx "$p" "$FAKE/busy"
STUB
  cat > "$FAKE/bin/supabase" <<'STUB'
#!/bin/bash
echo "supabase $* | pid=${SUPABASE_PROJECT_ID-} api=${SUPABASE_API_PORT-} db=${SUPABASE_DB_PORT-} net=${SUPABASE_NETWORK_ID-} cwd=$PWD jwt=${SUPABASE_AUTH_JWT_SECRET-} url=${SUPABASE_URL-}" >> "$FAKE/calls"
case "$1" in
  start)  # $FAKE/broken: a half-migrated DB that fails the health checks
          [ -f "$FAKE/broken" ] && [ -f "$FAKE/vol_supabase_db_$SUPABASE_PROJECT_ID" ] && exit 1
          printf '%s\t%s\n' "$SUPABASE_PROJECT_ID" "$PWD" >> "$FAKE/running"; touch "$FAKE/vol_supabase_db_$SUPABASE_PROJECT_ID";;
  db)     [ "$2" = reset ] && [ -f "$FAKE/fail_reset" ] && exit 1;;
  stop)   grep -v "^$3	" "$FAKE/running" > "$FAKE/r.tmp"; mv "$FAKE/r.tmp" "$FAKE/running"
          case "$*" in *--no-backup*) rm -f "$FAKE/vol_supabase_db_$3";; esac;;
  status) echo "API_URL=\"http://127.0.0.1:$SUPABASE_API_PORT\""; echo 'ANON_KEY="k e y"'
          echo "GRAPHQL_URL=\"http://127.0.0.1:$SUPABASE_API_PORT/graphql/v1\""
          echo "JWT_SECRET=\"${SUPABASE_AUTH_JWT_SECRET:-demo-secret}\"";;
esac
exit 0
STUB
  chmod +x "$FAKE/bin/"*
  export PATH="$FAKE/bin:$PATH" LEASE_SUPABASE_BIN="$FAKE/bin/supabase"
  # a toy project (custom ports, legacy [inbucket] section)
  mkdir -p "$TMP/proj-$1/supabase/migrations"; PROJ=$(cd "$TMP/proj-$1" && pwd -P)
  cat > "$PROJ/supabase/config.toml" <<'TOML'
project_id = "toy"   # comment
[api]
port = 60000
[db]
port = 60001
shadow_port = 60002
[db.pooler]
enabled = false
[studio]
port = 60003
[inbucket]
port = 60004
# smtp_port = 60005
[analytics]
port = 60007
TOML
  echo 'create table a(id int);' > "$PROJ/supabase/migrations/001_a.sql"
}
sbx() { ( cd "${SBDIR:-$PROJ}" && LEASE_HOLDER=${H:-A} LEASE_PID=0 "$LSB" "$@" ); }

test_sb_ports() {
  sb_setup ports
  local p; p=$(sbx ports 2)
  has "$p" "SUPABASE_PROJECT_ID=toy_lease2"
  has "$p" "SUPABASE_API_PORT=60200"; has "$p" "SUPABASE_DB_PORT=60201"
  has "$p" "SUPABASE_DB_SHADOW_PORT=60202"; has "$p" "SUPABASE_DB_POOLER_PORT=54529"
  has "$p" "SUPABASE_STUDIO_PORT=60203"
  has "$p" "SUPABASE_LOCAL_SMTP_PORT=60204"; has "$p" "SUPABASE_INBUCKET_PORT=60204"
  has "$p" "SUPABASE_ANALYTICS_PORT=60207"; has "$p" "SUPABASE_EDGE_RUNTIME_INSPECTOR_PORT=8283"
  has "$p" "SUPABASE_NETWORK_ID=lease-supabase"
  case "$p" in *SMTP_SMTP_PORT=*|*INBUCKET_SMTP_PORT=*) bad "commented smtp_port must not be offset";; esac
  p=$(LEASE_SUPABASE_PORT_STEP=10 LEASE_SUPABASE_SLOT_OFFSET=1 sbx ports 0)
  has "$p" "SUPABASE_API_PORT=60010"
  p=$(LEASE_SUPABASE_NETWORK= sbx ports 0); case "$p" in *NETWORK*) bad "network disabled";; esac
  # shared config in the DB, env still wins
  eq "$(as A resource-meta supabase --set '{"slot_offset":1,"port_step":50}')" '{"slot_offset":1,"port_step":50}' "resource-meta set"
  has "$(sbx ports 0)" "SUPABASE_API_PORT=60050" "resource meta applies"
  has "$(LEASE_SUPABASE_SLOT_OFFSET=0 sbx ports 1)" "SUPABASE_API_PORT=60050" "env overrides offset"
  eq "$(rc as A resource-meta supabase --set 'nope')" 1 "invalid json"
  as A resource-meta supabase --set '{"slot_offset":"x"}' >/dev/null
  eq "$(rc sbx ports 0)" 1 "non-integer offset rejected"
}

test_sb_refuses_foreign_stack_on_ports() {
  sb_setup foreign
  echo 60000 > "$FAKE/busy"; echo '60000 supabase_kong_other (other)' > "$FAKE/published"
  printf 'other\t/somewhere\n' > "$FAKE/running"
  local err; err=$(sbx up 2>&1); eq $? 1 "up fails"
  has "$err" "not touching it"; has "$err" "supabase_kong_other"
  grep -q 'supabase stop' "$FAKE/calls" && bad "must never stop a foreign stack"
  grep -q 'supabase start' "$FAKE/calls" && bad "must not start"
  eq "$(rc as A token supabase)" 3 "lease released after failure"
}

test_sb_never_writes_to_the_repo() {
  sb_setup clean
  ( cd "$PROJ" && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm init )
  local before; before=$(shasum "$PROJ/supabase/config.toml")
  sbx up >/dev/null 2>&1; sbx env >/dev/null; sbx env --dotenv >/dev/null
  sbx exec -- true; sbx status >/dev/null; sbx down --stop >/dev/null
  H=B sbx up --reset >/dev/null 2>&1; H=B sbx down --purge >/dev/null
  eq "$(shasum "$PROJ/supabase/config.toml")" "$before" "config.toml untouched"
  eq "$(cd "$PROJ" && git status --porcelain)" "" "no changes in the worktree"
}

test_sb_handoff_stops_only_its_slot() {
  sb_setup handoff
  printf 'toy_lease0\t/other/worktree\ntoy_lease1\t/x\nunrelated\t/y\nother_lease0\t/z\n' > "$FAKE/running"
  local out; out=$(sbx up 2>&1); eq $? 0 "up rc"; has "$out" "slot=0 project_id=toy_lease0"
  grep -q 'supabase stop --project-id toy_lease0 ' "$FAKE/calls" || bad "previous stack of slot 0 not stopped"
  # other_lease0 = another repo on the SAME slot: one stack per slot, so it must go too
  grep -q 'supabase stop --project-id other_lease0 ' "$FAKE/calls" || bad "other repo on same slot not stopped"
  grep -E 'supabase stop --project-id (toy_lease1|unrelated) ' "$FAKE/calls" && bad "stopped a stack of another slot or an unmanaged one"
  grep -q "supabase start | pid=toy_lease0 api=60000 db=60001 net=lease-supabase cwd=$PROJ" "$FAKE/calls" ||
    { bad "start not called with slot env"; cat "$FAKE/calls"; }
  has "$(as A ls supabase)" "held"
  # second up from the same worktree reuses the running stack
  : > "$FAKE/calls"
  out=$(sbx up 2>&1); has "$out" "reusing it"
  grep -qE 'supabase (start|stop)' "$FAKE/calls" && bad "reuse must not restart"
}

test_sb_migration_drift() {
  sb_setup drift
  sbx up >/dev/null 2>&1                       # fresh volumes: no reset
  grep -q 'supabase db reset' "$FAKE/calls" && bad "fresh start must not reset"
  sbx down >/dev/null
  # another worktree of the repo with one more migration
  local WT2="$TMP/wt2-drift"; cp -R "$PROJ" "$WT2"; WT2=$(cd "$WT2" && pwd -P)
  echo 'create table b(id int);' > "$WT2/supabase/migrations/002_b.sql"
  : > "$FAKE/calls"
  local out; out=$(SBDIR=$WT2 H=B sbx up 2>&1); eq $? 0 "wt2 up"
  has "$out" "→ supabase db reset"
  grep -q 'supabase stop --project-id toy_lease0' "$FAKE/calls" || bad "wt1 stack not stopped"
  grep -q "supabase db reset | pid=toy_lease0" "$FAKE/calls" || bad "reset not run in slot env"
  SBDIR=$WT2 H=B sbx down >/dev/null
  # back to wt1 with --no-reset: only a warning
  : > "$FAKE/calls"
  out=$(sbx up --no-reset 2>&1); has "$out" "WARNING"
  grep -q 'db reset' "$FAKE/calls" && bad "--no-reset must not reset"
  # same worktree adds a migration: suggest migration up, no reset
  sbx down >/dev/null
  echo 'create table c(id int);' > "$PROJ/supabase/migrations/003_c.sql"
  printf 'toy_lease0\t%s\n' "$PROJ" > "$FAKE/running"
  : > "$FAKE/calls"
  out=$(sbx up 2>&1)
  # the DB is still wt2's (no reset happened): drift from another worktree -> auto reset
  has "$out" "→ supabase db reset"; sbx down >/dev/null
  # now record wt1 properly, then change a migration in wt1 only
  sbx up --reset >/dev/null 2>&1; sbx down >/dev/null
  echo 'create table d(id int);' > "$PROJ/supabase/migrations/004_d.sql"
  : > "$FAKE/calls"
  out=$(sbx up 2>&1); has "$out" "supabase migration up"
  grep -q 'db reset' "$FAKE/calls" && bad "own new migration must not trigger reset"
}

test_sb_interrupted_reset() {
  sb_setup interrupted
  sbx up >/dev/null 2>&1
  # a reset cut halfway (here: it fails) leaves the slot marked
  touch "$FAKE/fail_reset"
  eq "$(rc sbx exec -- supabase db reset)" 1 "failed reset rc"
  has "$(as A slot-meta supabase 0)" "reset_started" "mark left"
  rm "$FAKE/fail_reset"; sbx down >/dev/null
  # the next one to take the slot recreates the volumes before starting
  touch "$FAKE/broken"; : > "$FAKE/calls"
  local out; out=$(H=B sbx up 2>&1); eq $? 0 "up after interrupted reset"
  has "$out" "never finished"
  grep -q 'supabase stop --project-id toy_lease0 --no-backup' "$FAKE/calls" || bad "volumes not purged"
  case "$(as A slot-meta supabase 0)" in *reset_started*) bad "mark not cleared";; esac
  H=B sbx down >/dev/null; rm "$FAKE/broken"
  # a successful reset through exec leaves no mark
  sbx up >/dev/null 2>&1; sbx exec -- supabase db reset >/dev/null 2>&1
  case "$(as A slot-meta supabase 0)" in *reset_started*) bad "mark after successful reset";; esac
}

test_sb_broken_slot_recovery() {
  sb_setup broken
  sbx up >/dev/null 2>&1; sbx down --stop >/dev/null
  touch "$FAKE/broken"
  # plain up fails, says how to recover, releases the slot
  local out; out=$(sbx up 2>&1); eq $? 1 "plain up fails"
  has "$out" "lease-supabase up --purge"
  eq "$(rc as A token supabase)" 3 "slot released"
  # --reset falls back to fresh volumes when the stack does not start
  : > "$FAKE/calls"
  out=$(sbx up --reset 2>&1); eq $? 0 "--reset recovers"
  has "$out" "deleting the volumes"
  grep -q 'no-backup' "$FAKE/calls" || bad "not purged"
  sbx down --stop >/dev/null
  # --purge recreates them up front
  : > "$FAKE/calls"
  out=$(sbx up --purge 2>&1); eq $? 0 "--purge"
  grep -q 'supabase stop --project-id toy_lease0 --no-backup' "$FAKE/calls" || bad "--purge did not purge"
  grep -q 'supabase db reset' "$FAKE/calls" && bad "fresh volumes need no reset"
}

test_sb_env_exec_down() {
  sb_setup env
  eq "$(rc sbx env)" 3 "env without lease -> 3"
  eq "$(rc sbx exec -- true)" 3 "exec without lease -> 3"
  sbx up >/dev/null 2>&1
  local e; e=$(sbx env)
  has "$e" "export SUPABASE_PROJECT_ID=toy_lease0"; has "$e" "export API_URL=http://127.0.0.1:60000"
  has "$e" 'export ANON_KEY=k\ e\ y'
  has "$(sbx env --dotenv)" 'ANON_KEY="k e y"'
  eq "$(sqlite3 :memory: "SELECT json_extract('$(sbx env --json)', '\$.API_URL')")" "http://127.0.0.1:60000" "json"
  eq "$(sbx exec -- sh -c 'echo $SUPABASE_PROJECT_ID $SUPABASE_DB_PORT $API_URL')" "toy_lease0 60001 http://127.0.0.1:60000" "exec env"
  sbx exec -- supabase migration up >/dev/null
  grep -q 'supabase migration up | pid=toy_lease0' "$FAKE/calls" || bad "bare supabase resolves to project CLI with env"
  : > "$FAKE/calls"
  sbx down --stop >/dev/null
  grep -q 'supabase stop --project-id toy_lease0' "$FAKE/calls" || bad "down --stop"
  grep -q -- '--no-backup' "$FAKE/calls" && bad "--stop must keep volumes"
  sbx up >/dev/null 2>&1; : > "$FAKE/calls"; sbx down --purge >/dev/null
  grep -q 'supabase stop --project-id toy_lease0 --no-backup' "$FAKE/calls" || bad "down --purge deletes volumes"
  eq "$(rc as A token supabase)" 3 "released"
  eq "$(rc sbx down)" 3 "down without lease -> 3"
}

test_sb_per_project_jwt() {
  sb_setup jwt
  local want; want=$(printf 'lease-supabase:toy_lease0' | shasum -a 256 | cut -c1-64)
  sbx up >/dev/null 2>&1                                   # fresh volumes
  grep -q "supabase start .*jwt=$want" "$FAKE/calls" || { bad "fresh stack not started with the per-project secret"; cat "$FAKE/calls"; }
  has "$(sbx env)" "export SUPABASE_AUTH_JWT_SECRET=$want"
  has "$(sbx env)" "export JWT_SECRET=$want" "status (keys) computed with it"
  # another repo on the same slot gets another secret
  [ "$(printf 'lease-supabase:other_lease0' | shasum -a 256 | cut -c1-64)" != "$want" ] || bad "secrets must differ"
  sbx down --stop >/dev/null; : > "$FAKE/calls"
  sbx up >/dev/null 2>&1                                   # warm restart: same secret
  grep -q "supabase start .*jwt=$want" "$FAKE/calls" || bad "restart keeps the secret"
  sbx down >/dev/null
  # volumes that predate per-project keys keep the CLI default, with a note
  sb_setup jwt-legacy
  q "DELETE FROM slots"
  touch "$FAKE/vol_supabase_db_toy_lease0"
  local out; out=$(sbx up 2>&1)
  has "$out" "shared demo JWT secret"
  grep -q 'supabase start .*jwt= ' "$FAKE/calls" || bad "legacy volumes must keep the default secret"
  case "$(sbx env)" in *SUPABASE_AUTH_JWT_SECRET*) bad "legacy: no secret in env";; esac
  sbx down >/dev/null
  # opt-out, and a secret set by the project itself, win
  sb_setup jwt-off
  LEASE_SUPABASE_PER_PROJECT_JWT=0 sbx up >/dev/null 2>&1
  grep -q 'supabase start .*jwt= ' "$FAKE/calls" || bad "opt-out"
  sbx down --purge >/dev/null
  printf '[auth]\njwt_secret = "env(MY_SECRET)"\n' >> "$PROJ/supabase/config.toml"; : > "$FAKE/calls"
  sbx up >/dev/null 2>&1
  grep -q 'supabase start .*jwt= ' "$FAKE/calls" || bad "config.toml jwt_secret must win"
}

test_sb_aliases() {
  sb_setup aliases
  sbx up >/dev/null 2>&1
  local d; d=$(sbx env --dotenv)
  has "$d" 'NEXT_PUBLIC_SUPABASE_URL="http://127.0.0.1:60000"'
  has "$d" 'SUPABASE_URL="http://127.0.0.1:60000"'
  has "$d" 'VITE_SUPABASE_ANON_KEY="k e y"'
  has "$d" 'NEXT_PUBLIC_SUPABASE_GRAPHQL_URL="http://127.0.0.1:60000/graphql/v1"'
  case "$d" in *PUBLISHABLE*) bad "no alias when the source is missing";; esac
  d=$(LEASE_SUPABASE_ALIASES='NEXT_PUBLIC_GRAPHQL_URL=GRAPHQL_URL,SUPABASE_URL=GRAPHQL_URL' sbx env --dotenv)
  has "$d" 'NEXT_PUBLIC_GRAPHQL_URL="http://127.0.0.1:60000/graphql/v1"' "custom alias"
  eq "$(printf '%s\n' "$d" | grep -c '^SUPABASE_URL=')" 1 "one SUPABASE_URL"
  has "$d" 'SUPABASE_URL="http://127.0.0.1:60000/graphql/v1"' "user alias redefines a default"
  d=$(LEASE_SUPABASE_DEFAULT_ALIASES=0 sbx env --dotenv)
  case "$d" in *NEXT_PUBLIC*) bad "defaults off";; esac
  eq "$(sbx exec -- sh -c 'echo $NEXT_PUBLIC_SUPABASE_URL')" "http://127.0.0.1:60000" "exec exports aliases"
  : > "$FAKE/calls"; sbx exec -- supabase migration up >/dev/null
  grep -q 'supabase migration up .*url= *$' "$FAKE/calls" || { bad "the supabase CLI must not get app aliases"; cat "$FAKE/calls"; }
}

test_sb_test_db_network() {
  sb_setup testdb
  sbx up >/dev/null 2>&1; : > "$FAKE/calls"
  sbx exec -- supabase test db >/dev/null
  grep -q 'supabase test db --network-id lease-supabase |' "$FAKE/calls" || { bad "test db gets the shared network"; cat "$FAKE/calls"; }
  : > "$FAKE/calls"; sbx exec -- supabase test db --network-id mine >/dev/null
  grep -q 'network-id lease-supabase' "$FAKE/calls" && bad "explicit --network-id wins"
  : > "$FAKE/calls"; sbx exec -- supabase test db --db-url postgres://x >/dev/null
  grep -q 'network-id' "$FAKE/calls" && bad "not for --db-url"
  : > "$FAKE/calls"; sbx exec -- supabase gen types --local >/dev/null
  grep -q 'network-id' "$FAKE/calls" && bad "only test db"
  : > "$FAKE/calls"; LEASE_SUPABASE_NETWORK= sbx exec -- supabase test db >/dev/null
  grep -q 'network-id' "$FAKE/calls" && bad "no shared network, no flag"
  true
}

test_sb_exec_holds() {
  sb_setup hold
  sbx up --ttl 2s >/dev/null 2>&1
  sbx exec -- sleep 4 & local e=$!
  sleep 3
  has "$(q "SELECT meta FROM leases")" '"holds":{' "exec runs under hold"
  eq "$(rc as B acquire supabase)" 2 "renewed past its 2s ttl while the command runs"
  wait $e; eq $? 0 "exit code passes through"
  eq "$(sbx exec -- sh -c 'exit 5'; echo $?)" 5 "non-zero exit code passes through"
  # down stops what runs through exec
  sbx exec -- sleep 30 & e=$!
  sleep 1.5; sbx down >/dev/null
  wait $e; eq $? 0 "exec'd command stopped (exit 0, not LOST) when its own holder releases"
  # --no-hold: plain exec
  sbx up >/dev/null 2>&1
  eq "$(sbx exec --hold -- sh -c 'echo ok')" ok "--hold accepted"
  eq "$(sbx exec --no-hold -- sh -c 'echo $SUPABASE_PROJECT_ID')" toy_lease0 "--no-hold"
}

test_sb_panel() {
  sb_setup panel
  as X capacity supabase 3 >/dev/null
  ( cd "$PROJ" && LEASE_LABEL=agentA H=A sbx up >/dev/null 2>&1 )   # slot 0 held + running
  printf 'myapp\t/w/exp-main\nold_lease2\t/w/old\n' >> "$FAKE/running"   # unmanaged + warm free slot
  LEASE_HOLDER=Z LEASE_PID=0 LEASE_LABEL=Z "$LEASE" acquire supabase >/dev/null   # slot 1, no stack
  : > "$FAKE/calls"
  local o; o=$("$LSB" panel)
  has "$o" "SUPABASE STACKS"
  has "$o" "toy_lease0"; has "$o" "slot 0 · held by agentA"
  has "$o" "myapp"; has "$o" "unmanaged (no lease)"
  has "$o" "slot 2 · free (warm"
  has "$o" "(slot 1)"; has "$o" "held by Z but no stack running"
  # panel never stops anything
  eq "$(grep -cv '^docker ps ' "$FAKE/calls")" 0 "panel only runs docker ps"
  # CLI without the workdir label: worktree comes from the slot meta
  perl -pi -e 's/^(toy_lease0)\t.*/$1\t/' "$FAKE/running"
  eq "$("$LSB" panel | grep toy_lease0 | awk "{print \$NF}")" "proj-panel" "workdir fallback"
  # wired into lease top through LEASE_TOP_PANELS
  has "$(LEASE_TOP_PANELS="$LSB" "$LEASE" top --once)" "unmanaged (no lease)"
}

# ------------------------------------------------------------------- main ---
for t in $(declare -F | awk '{print $3}' | grep '^test_' | sed 's/^test_//'); do
  run_test "$t"
done
echo
echo "$pass passed, $fail failed"
[ $fail -eq 0 ] || { echo "failed: ${failed[*]}"; exit 1; }
