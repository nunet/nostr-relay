#!/usr/bin/env bash
# gated-relay, driven by a real Nostr client (nak) over a real websocket.
#
#   tests/gated-relay.sh
#
# Needs: nak, curl, jq, and a python with the relay's two dependencies
# (RELAY_PYTHON, default python3; see relay/requirements.txt). If MAILBOX is set to
# a nostr-mailbox `mailbox` script, it also runs the real mailbox end to end.
# The relay from before NIP-40 is taken from git (cea4987), or from the path in RELAY_OLD.
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
PY="${RELAY_PYTHON:-python3}"
PORT="${RELAY_TEST_PORT:-17448}"
URL="ws://127.0.0.1:$PORT"
T="$(mktemp -d)"
DB="$T/db/relay.sqlite3"
OPTIONS=""                                # the lines under [options]
export HOME="$T/home"; mkdir -p "$HOME"   # nak keeps state in ~/.config/nak: never share the caller's
cleanup() { [[ -n "${RPID:-}" ]] && kill "$RPID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

key() { printf '%064x' "$1"; }
KA=$(key 1); KB=$(key 2); KC=$(key 3); KX=$(key 9)       # a, b, c members; x an outsider
PA=$(nak key public "$KA"); PB=$(nak key public "$KB"); PC=$(nak key public "$KC"); PX=$(nak key public "$KX")

write_conf() { # <relay_urls toml list> <member hex...>
    local urls="$1"; shift
    { printf '[network]\naddress = "127.0.0.1"\nport = %s\n[gate]\nrelay_urls = %s\n' "$PORT" "$urls"
      printf '[options]\n%s\n' "$OPTIONS"
      printf '[authorization]\npubkey_whitelist = [\n'; printf '  "%s",\n' "$@"; printf ']\n'; } > "$T/config.toml.new"
    mv "$T/config.toml.new" "$T/config.toml"
}
write_conf "[\"$URL\"]" "$PA" "$PB" "$PC"

start() { # <program> <seconds between two sweeps>: a relay on $PORT and $DB, in place of the one before
    [[ -n "${RPID:-}" ]] && { kill "$RPID"; wait "$RPID"; } 2>/dev/null
    RELAY_CONFIG="$T/config.toml" RELAY_DB="$DB" RELAY_SWEEP="$2" "$PY" -I "$1" >> "$T/relay.log" 2>&1 &
    RPID=$!
    for _ in $(seq 50); do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.1; done
    # Up AND ours: a stale relay already on the port would answer the health check while
    # this one died on bind -- and every check below would test the wrong process.
    curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && kill -0 "$RPID" 2>/dev/null \
        || { echo "relay did not start (port $PORT taken?):"; cat "$T/relay.log"; exit 1; }
}
NEW="$HERE/relay/gated_relay.py"
start "$NEW" 3600                         # no sweep but the one at the start, until a row wants it

as()  { local k="$1"; shift; NOSTR_SECRET_KEY="$k" timeout 15 nak "$@" 2>&1; }
pub() { as "$1" event --auth "${@:2}" "$URL"; }           # <key> <event args...>
req() { as "$1" req --auth "${@:2}" "$URL" | grep '^{' ; }  # <key> <filter args...>

fails=0
check() { if (( $2 )); then printf '  FAIL  %s\n' "$1"; fails=$((fails+1)); else printf '  ok    %s\n' "$1"; fi; }
echo ""

# --- the HTTP side ------------------------------------------------------------
info="$(curl -sf -H 'Accept: application/nostr+json' "http://127.0.0.1:$PORT/")"
check "NIP-11 says auth is required"            "$([[ "$(jq -r .limitation.auth_required <<<"$info")" == true ]]; echo $?)"

# --- publishing ---------------------------------------------------------------
out="$(as "$KA" event -k 3838 -c nope "$URL")"
check "no sign-in: publishing refused"          "$(grep -q 'auth-required' <<<"$out"; echo $?)"
out="$(pub "$KX" -k 3838 -c intruder --tag "p=$PB")"
check "an outsider cannot publish"              "$(! grep -q 'success' <<<"$out"; echo $?)"
out="$(pub "$KA" -k 3838 -c "a to b" --tag "p=$PB")"
check "a member publishes, signed in"           "$(grep -q 'success' <<<"$out"; echo $?)"
ID_AB="$(grep '^{' <<<"$out" | jq -r .id)"
pub "$KC" -k 3838 -c "c to a" --tag "p=$PA" >/dev/null
# A member relaying someone else's (validly signed) event: refused.
ev_b="$(NOSTR_SECRET_KEY="$KB" nak event -k 3838 -c "b's own" --tag "p=$PC" 2>/dev/null)"
out="$(echo "$ev_b" | NOSTR_SECRET_KEY="$KA" timeout 15 nak event --auth "$URL" 2>&1)"
check "a member cannot publish another's event" "$(! grep -q 'success' <<<"$out"; echo $?)"

# --- an event that cannot be stored ---------------------------------------------
# nak makes none like these. <key> <kind> <created_at>, both as JSON: signs in, sends it, prints the relay's answer.
odd() { timeout 15 "$PY" -I -c '
import hashlib, json, sys, time
from coincurve import PrivateKey
from websockets.exceptions import ConnectionClosed
from websockets.sync.client import connect
url, key = sys.argv[1], PrivateKey(bytes.fromhex(sys.argv[2]))
def event(kind, at, tags):
    ev = {"pubkey": key.public_key.format()[1:].hex(), "created_at": at, "kind": kind, "tags": tags, "content": ""}
    ser = json.dumps([0, ev["pubkey"], at, kind, tags, ""], separators=(",", ":")).encode()
    return ev | {"id": hashlib.sha256(ser).hexdigest(), "sig": key.sign_schnorr(hashlib.sha256(ser).digest()).hex()}
with connect(url) as ws:
    def said(what):
        while (msg := json.loads(ws.recv(timeout=10)))[0] != what: pass
        return msg
    ws.send(json.dumps(["AUTH", event(22242, int(time.time()), [["relay", url], ["challenge", said("AUTH")[1]]])]))
    assert said("OK")[2], "not signed in"
    ws.send(json.dumps(["EVENT", event(json.loads(sys.argv[3]), json.loads(sys.argv[4]), [["p", sys.argv[5]]])]))
    try: print(said("OK")[2:])
    except ConnectionClosed as e: print("closed", e.rcvd and e.rcvd.code)
' "$URL" "$1" "$2" "$3" "$PB" 2>&1; }
NOW="$(date +%s)"; HUGE=1180591620717411303424             # 2^70
check "the client for odd events: a good one is taken" "$([[ "$(odd "$KC" 3842 "$NOW")" == "[True, "* ]]; echo $?)"   # not 3838: C reads its own, below
for bad in "$HUGE $NOW" "65536 $NOW" "-1 $NOW" "true $NOW" "3838 -$HUGE" "3838 true"; do
    check "kind and time $bad: refused"         "$([[ "$(odd "$KC" $bad)" == "[False, 'invalid: created_at or kind']" ]]; echo $?)"
done
check "the last kind there is: taken"           "$([[ "$(odd "$KC" 65535 "$NOW")" == "[True, "* ]]; echo $?)"
check "... and what another one sends is stored" "$(pub "$KA" -k 3841 -c "after it" --tag "p=$PB" | grep -q success && [[ "$(req "$KB" -k 3841 | jq -r .content)" == "after it" ]]; echo $?)"
# Should a step fail for any other reason (a full disk): nothing of it stays, and the next one goes.
said="$("$PY" -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("relay", sys.argv[1]); relay = importlib.util.module_from_spec(spec); spec.loader.exec_module(relay)
store = relay.Store(sys.argv[2])
def event(n): return {"id": n * 64, "pubkey": "a" * 64, "kind": 1, "created_at": 1, "tags": [["p", "b"], ["expiration", "9"]], "content": ""}
def fails(what, *args):
    try: what(*args)
    except Exception: return True
def rows(n): return [store.db.execute(f"SELECT count(*) FROM {t} WHERE id=?", (n * 64,)).fetchone()[0] for t in ("events", "tags", "expirations")]
no = "CREATE TRIGGER no BEFORE {} ON expirations BEGIN SELECT RAISE(ABORT, \"no\"); END"
store.db.execute(no.format("INSERT")); print(fails(store.put, event("1")), rows("1")); store.db.execute("DROP TRIGGER no")
print(fails(store.put, event("2")), rows("2"))
store.db.execute(no.format("DELETE")); print(fails(store.delete_by, ["2" * 64], "a" * 64), rows("2")); store.db.execute("DROP TRIGGER no")
print(fails(store.put, event("3")), rows("3"), store.delete_by(["2" * 64, "3" * 64], "a" * 64), rows("2"), rows("3"))
' "$NEW" "$T/store/relay.sqlite3" 2>&1)"
row() { check "$1" "$([[ "$(sed -n "$2p" <<<"$said")" == "$3" ]]; echo $?)"; }
row "a step of storing fails: nothing of it stays" 1 "True [0, 0, 0]"
row "... and the next one is stored"            2 "None [1, 1, 1]"
row "a step of deleting fails: all of it stays" 3 "True [1, 1, 1]"
row "... and the next ones are stored, and deleted" 4 "None [1, 1, 1] 2 [0, 0, 0] [0, 0, 0]"

# --- reading: only what you wrote, or what names you ---------------------------
check "the addressee reads it"                  "$(req "$KB" -k 3838 --tag "p=$PB" | jq -r .content | grep -qx 'a to b'; echo $?)"
check "the author reads it, by id"              "$([[ "$(req "$KA" -i "$ID_AB" | jq -r .id)" == "$ID_AB" ]]; echo $?)"
check "a member not named reads nothing"        "$([[ -z "$(req "$KC" -k 3838 --tag "p=$PB")" ]]; echo $?)"
check "an unfiltered read is still scoped"      "$([[ "$(req "$KC" -k 3838 | jq -r .content | sort | tr '\n' '|')" == "c to a|" ]]; echo $?)"
check "an outsider reads nothing"               "$([[ -z "$(req "$KX" -k 3838)" ]]; echo $?)"
out="$(as "$KX" req -k 3838 "$URL")"
check "no sign-in: the read is CLOSED, not empty-handed silently" "$([[ -z "$(grep '^{' <<<"$out")" ]]; echo $?)"

# --- deletion (the mailbox's unsend) ---------------------------------------------
pub "$KC" -k 5 --tag "e=$ID_AB" >/dev/null
check "a non-author's deletion is ignored"      "$([[ -n "$(req "$KB" -i "$ID_AB")" ]]; echo $?)"
pub "$KA" -k 5 --tag "e=$ID_AB" >/dev/null
check "the author's deletion removes it"        "$([[ -z "$(req "$KB" -i "$ID_AB")" ]]; echo $?)"

# --- the allowlist reloads without a restart --------------------------------------
sleep 1; write_conf "[\"$URL\"]" "$PA" "$PB" "$PC" "$PX"
check "an added key is accepted, no restart"    "$(pub "$KX" -k 3838 -c joined --tag "p=$PA" | grep -q success; echo $?)"
sleep 1; write_conf "[\"$URL\"]" "$PA" "$PB"
check "a revoked key is refused, no restart"    "$(! pub "$KC" -k 3838 -c gone --tag "p=$PA" | grep -q success; echo $?)"
check "the relay is the same process"           "$(kill -0 "$RPID"; echo $?)"

# --- AUTH must name this relay ------------------------------------------------------
sleep 1; write_conf '["wss://relay.example.org"]' "$PA" "$PB"
check "AUTH naming another relay is refused"    "$(! pub "$KA" -k 3838 -c wrongurl --tag "p=$PB" | grep -q success; echo $?)"
sleep 1; write_conf "[\"$URL\"]" "$PA" "$PB"

# --- the real mailbox, end to end -------------------------------------------------
if [[ -n "${MAILBOX:-}" ]]; then
    for n in a b; do
        mkdir -p "$T/$n/tools/nostr-mailbox" "$T/$n/harness"
        echo "AVATAR_NAME=$n" > "$T/$n/harness/config"
        jq -n --arg a "$(nak encode npub "$PA")" --arg ah "$PA" --arg b "$(nak encode npub "$PB")" --arg bh "$PB" \
            '{a:{npub:$a,pubkey_hex:$ah,display:"a"}, b:{npub:$b,pubkey_hex:$bh,display:"b"}}' \
            > "$T/$n/tools/nostr-mailbox/registry.json"
    done
    mb() { local n="$1" k="$2"; shift 2; AVATAR_ROOT="$T/$n" NOSTR_MAILBOX_NSEC="$k" NOSTR_MAILBOX_RELAY="$URL" "$MAILBOX" "$@" 2>&1; }
    out="$(mb a "$KA" send b --subject "hello over the gate" "the body")"
    check "mailbox: a sends to b"               "$(grep -qiE 'sent|published' <<<"$out"; echo $?)"
    out="$(mb b "$KB" fetch)"
    check "mailbox: b fetches it"               "$(grep -q 'claimed 1 new' <<<"$out"; echo $?)"
    check "mailbox: b reads the body"           "$(mb b "$KB" list | grep -q 'hello over the gate'; echo $?)"
    (( fails )) && sed 's/^/        | /' <<<"$out"
fi

# --- events that end by themselves (NIP-40) -----------------------------------------
nips()  { curl -sf -H 'Accept: application/nostr+json' "http://127.0.0.1:$PORT/" | jq -c .supported_nips; }
ends()  { echo $(( $(date +%s) + $1 )); }
# nak now and then does not answer the relay's AUTH in time, and the call fails: ask again.
tries() { for _ in 1 2 3; do "$@" && return; done; return 1; }
send_() { local out; out="$(pub "$KA" -k 3838 --tag "p=$PB" "$@")"; grep -q success <<<"$out" && grep '^{' <<<"$out" | jq -r .id; }
send()  { tries send_ "$@"; }                                                    # a to b, prints the id
says_() { local out; out="$(pub "$KA" -k 3838 --tag "p=$PB" "${@:2}")"; grep -q "$1" <<<"$out"; }
says()  { tries says_ "$@"; echo $?; }                                           # <the relay's words> <event args...>
there_() { [[ -n "$1" && -n "$(req "$KB" -i "$1")" ]]; }
there() { tries there_ "$1"; }                                                   # <id>: b is handed it
both_() { ANSWER="$(req "$KB" -i "$1" -i "$2" | jq -r .id)"; [[ -n "$1" && -n "$2" ]] && grep -q "$2" <<<"$ANSWER"; }
hidden() { tries both_ "$1" "$2" && ! grep -q "$1" <<<"$ANSWER"; }               # <id> <another>: b is handed only the other
rows()  { "$PY" -I -c 'import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
print(*[db.execute(f"SELECT count(*) FROM {t} WHERE id=?", sys.argv[2:]).fetchone()[0] for t in ("events", "tags", "expirations")])' "$DB" "$1"; }
until_() { local stop=$((SECONDS + 15)); while ! "$@"; do (( SECONDS < stop )) || return 1; sleep 0.1; done; }
gone()  { [[ "$(rows "$1")" == "0 0 0" ]]; }                                     # <id>: from every table
setting() { OPTIONS="$1"; write_conf "[\"$URL\"]" "$PA" "$PB"; }

# Off, as when the setting is missing: nothing is different.
check "NIP-40 off: not among the supported"     "$([[ "$(nips)" == "[1,9,11,42]" ]]; echo $?)"
OVER="$(send -c over --tag "expiration=$(ends -10)")"
check "NIP-40 off: an expired event is taken and handed out" "$(there "$OVER"; echo $?)"
ODD="$(send -c odd --tag expiration=soon)"
check "NIP-40 off: so is one with an odd tag"   "$(there "$ODD"; echo $?)"

# On, in the same process, and no sweep comes.
setting 'expiration = true'
check "NIP-40 on: among the supported"          "$([[ "$(nips)" == "[1,9,11,40,42]" ]]; echo $?)"
check "an expired event is not handed out"      "$(hidden "$OVER" "$ODD"; echo $?)"
check "... though it still lies there"          "$([[ "$(rows "$OVER")" == "1 1 1" ]]; echo $?)"
check "an expired event is refused"             "$(says 'has expired' -c x --tag "expiration=$(ends -10)")"
check "... of an ephemeral kind too"            "$(says 'has expired' -c x -k 20001 --tag "expiration=$(ends -10)")"
check "an expiration that is no number is refused" "$(says 'not a time' -c x --tag expiration=soon)"
check "... one without a value too"             "$(says 'not a time' -c x --tag expiration)"
check "... one that is too large too"           "$(says 'not a time' -c x --tag expiration=9223372036854775808)"
check "two expirations are refused"             "$(says 'more than one' -c x --tag "expiration=$(ends 90)" --tag "expiration=$(ends 90)")"
STAYS="$(send -c stays -k 3840 --ts "$(ends -100)")"
# An end is fixed before the first try to send: far enough away for a slow machine, and within the 15 s of until_.
END="$(ends 12)"; SHORT="$(send -c short -k 3840 --tag "expiration=$END")"
newest() { [[ "$(req "$KB" -k 3840 -l 1 | jq -r .content)" == "$1" ]]; }
check "an event with an end is handed out before it" "$(tries newest short; echo $?)"
check "... and not after it: a limit counts the older one" "$(until_ newest stays && (( $(date +%s) >= END )); echo $?)"
check "... nor by its id"                       "$(hidden "$SHORT" "$STAYS"; echo $?)"
check "... though it still lies there"          "$([[ "$(rows "$SHORT")" == "1 1 1" ]]; echo $?)"

# Sweeps: at the start, then again and again, and only with the setting on.
setting ''; start "$NEW" 3600
check "off again: a start deletes nothing"      "$([[ "$(rows "$OVER") $(rows "$SHORT")" == "1 1 1 1 1 1" ]]; echo $?)"
setting 'expiration = true'; start "$NEW" 3600
check "a start deletes what is over, from every table" "$(until_ gone "$OVER" && gone "$SHORT"; echo $?)"
check "... and says how many"                   "$(grep -q ' 2 expired event(s) deleted' "$T/relay.log"; echo $?)"
check "... what has no end stays"               "$([[ "$(rows "$STAYS") $(rows "$ODD")" == "1 1 0 1 1 0" ]] && there "$STAYS"; echo $?)"
LONG="$(send -c long --tag "expiration=$(ends 9000)")"
check "an event with an end is noted"           "$([[ "$(rows "$LONG")" == "1 1 1" ]]; echo $?)"
unsend() { pub "$KA" -k 5 --tag "e=$1" >/dev/null; gone "$1"; }
check "the author's deletion takes the note too" "$(tries unsend "$LONG"; echo $?)"
setting ''; start "$NEW" 1
OVER="$(send -c over --tag "expiration=$(ends -10)")"; WAS="$(rows "$OVER")"
setting 'expiration = true'                      # nobody asks the relay anything from here on
check "switched on while it runs: the next sweep deletes" "$([[ "$WAS" == "1 1 1" ]] && until_ gone "$OVER"; echo $?)"
SHORT="$(send -c short --tag "expiration=$(ends 12)")"; WAS="$(rows "$SHORT")"
check "what ends while it runs is deleted"      "$([[ "$WAS" == "1 1 1" ]] && until_ gone "$SHORT"; echo $?)"
check "a sweep that deletes nothing says nothing" "$(! grep -q ' 0 expired' "$T/relay.log"; echo $?)"

# A database of the relay from before, and back to that relay.
OLD="${RELAY_OLD:-$T/old_relay.py}"
[[ -n "${RELAY_OLD:-}" ]] || git -C "$HERE" show cea4987:relay/gated_relay.py > "$OLD" 2>/dev/null
check "the relay from before is at hand"        "$([[ -s "$OLD" ]] && ! grep -q expirations "$OLD"; echo $?)"
DB="$T/before/relay.sqlite3"; start "$OLD" 0
FIRST="$(send -c first)"; OVER="$(send -c over --tag "expiration=$(ends -10)")"
start "$NEW" 1
check "its events are all there"                "$(there "$FIRST" && there "$OVER"; echo $?)"
SHORT="$(send -c short --tag "expiration=$(ends 12)")"; WAS="$(rows "$SHORT")"
check "a new one with an end is deleted in time" "$([[ "$WAS" == "1 1 1" ]] && until_ gone "$SHORT"; echo $?)"
start "$OLD" 0
AGAIN="$(send -c again)"
check "the relay from before reads and writes it again" "$(there "$FIRST" && there "$AGAIN"; echo $?)"

echo ""
if (( fails )); then echo "  --- relay log ---"; sed 's/^/  | /' "$T/relay.log"; echo "  $fails check(s) failed"; exit 1; fi
echo "  all checks passed"
