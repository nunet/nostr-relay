#!/usr/bin/env bash
# scripts/sync-allowlist on a fixture config.toml and keys directory: it reads the public
# keys from KEYS_DIR, rewrites only the block, and refuses to drop a key it was not told to.
#
#   tests/sync-allowlist.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SA="$HERE/scripts/sync-allowlist"

pass=0; failn=0
check() { # <name> <expected> <actual>
    if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "ok   $1"
    else failn=$((failn+1)); printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"; fi
}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

A=$(printf 'a%063x' 1); B=$(printf 'b%063x' 2); C=$(printf 'c%063x' 3); D=$(printf 'd%063x' 4)
key() { mkdir -p "$T/keys/$1"; printf '%s\n' "$2" > "$T/keys/$1/nostr-pubkey-hex"; }
key alpha "$A"; key beta "$B"; key gamma "$C"; key delta "$D"
fixture() {
    cat > "$T/config.toml" <<CONF
[authorization]
pubkey_whitelist = [
  "$A",  # alpha
  "$B",  # beta
]
# kept = "after the block"
CONF
}
run() { CONF="$T/config.toml" KEYS_DIR="$T/keys" "$SA" "$@" >"$T/out" 2>&1; echo $?; }

fixture
check "same set: written"                   0 "$(run alpha beta)"
check "adding a key: written"               0 "$(run alpha beta gamma)"
check "  the new key is in the block"       0 "$(grep -qx "  \"$C\",  # gamma" "$T/config.toml"; echo $?)"
check "  the rest of the file is kept"      0 "$(grep -qx '# kept = "after the block"' "$T/config.toml"; echo $?)"

fixture
check "leaving a key out: refused"          1 "$(run alpha)"
check "  and it names the key it would drop" 0 "$(grep -q 'drop beta' "$T/out"; echo $?)"
check "  and the file is untouched"         0 "$(grep -qx "  \"$B\",  # beta" "$T/config.toml"; echo $?)"
check "--drop beta: written"                0 "$(run --drop beta alpha)"
check "  beta is gone"                      1 "$(grep -q "$B" "$T/config.toml"; echo $?)"
check "listed and dropped: refused"         1 "$(run --drop alpha alpha)"

fixture
key beta "$D"
check "a rotated key (same name, new key): written" 0 "$(run alpha beta)"
check "  the new key replaced the old"      0 "$(grep -qx "  \"$D\",  # beta" "$T/config.toml" && ! grep -q "$B" "$T/config.toml"; echo $?)"
key beta "$B"

fixture
sed -i "s/  # beta//" "$T/config.toml"
check "an uncommented key cannot be dropped by name" 1 "$(run --drop beta alpha)"

E=$(printf 'e%063x' 5)
fixture
sed -i "/# beta/a\\  \"$E\",  # external: epsilon -- operator X, source <link>" "$T/config.toml"
check "an external key: written"            0 "$(run alpha beta gamma)"
check "  the external line is kept as it is" 0 "$(grep -qx "  \"$E\",  # external: epsilon -- operator X, source <link>" "$T/config.toml"; echo $?)"
check "  once"                              1 "$(grep -c "$E" "$T/config.toml")"
check "  leaving a fleet key out: still refused" 1 "$(run alpha gamma)"
check "  --drop epsilon does not drop it"   0 "$(run --drop epsilon alpha beta gamma >/dev/null; grep -q "$E" "$T/config.toml"; echo $?)"
sed -i "s/\"$E\"/\"e123\"/" "$T/config.toml"
check "a malformed external key: refused"   1 "$(run alpha beta gamma)"
sed -i "s/\"e123\"/\"$(printf 'E%063X' 5)\"/" "$T/config.toml"
check "an upper-case external key: refused" 1 "$(run alpha beta gamma)"
check "  the line is still there"          0 "$(grep -q '# external: epsilon' "$T/config.toml"; echo $?)"
sed -i "s/\"E[0-9A-F]*\"/\"npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq\"/" "$T/config.toml"
check "an npub external key: refused"      1 "$(run alpha beta gamma)"

fixture
check "an avatar with no key file: refused" 1 "$(run alpha beta nobody)"
printf 'not-a-key\n' > "$T/keys/delta/nostr-pubkey-hex"
check "a malformed key file: refused"       1 "$(run alpha beta delta)"
check "no KEYS_DIR: refused"                1 "$(CONF="$T/config.toml" "$SA" alpha >/dev/null 2>&1; echo $?)"

# No avatar listed: accepted only when every key the block would lose is named with --drop.
fixture
cp "$T/config.toml" "$T/before"
check "no avatar and no --drop: usage"      2 "$(run)"
check "  and the file is untouched"         0 "$(cmp -s "$T/before" "$T/config.toml"; echo $?)"
check "no avatar, one of two keys dropped: refused" 1 "$(run --drop alpha)"
check "  and it names the key it would drop" 0 "$(grep -q 'drop beta' "$T/out"; echo $?)"
check "  and the file is untouched"         0 "$(cmp -s "$T/before" "$T/config.toml"; echo $?)"
check "no avatar, a --drop the block does not hold: refused" 1 "$(run --drop zeta)"
check "  and the file is untouched"         0 "$(cmp -s "$T/before" "$T/config.toml"; echo $?)"
check "no avatar, every key dropped: written" 0 "$(run --drop alpha --drop beta)"
check "  it says the list is empty"         0 "$(grep -q 'the list is now EMPTY' "$T/out"; echo $?)"
check "  and that the relay re-reads the file" 0 "$(grep -q 're-reads the file' "$T/out"; echo $?)"
check "  no key is left"                    1 "$(grep -qE '"[0-9a-f]{64}"' "$T/config.toml"; echo $?)"
check "  the empty block is still a block"  0 "$(grep -A1 '^pubkey_whitelist = \[$' "$T/config.toml" | tail -1 | grep -qx ']'; echo $?)"
check "  the rest of the file is kept"      0 "$(grep -qx '# kept = "after the block"' "$T/config.toml"; echo $?)"
check "  again on the empty block: written" 0 "$(run --drop alpha --drop beta)"

fixture
sed -i "s/  # beta//" "$T/config.toml"
check "no avatar, an uncommented key in the block: refused" 1 "$(run --drop alpha --drop beta)"

fixture
sed -i "/# beta/a\\  \"$E\",  # external: epsilon -- operator X, source <link>" "$T/config.toml"
check "no avatar, every fleet key dropped, an external key: written" 0 "$(run --drop alpha --drop beta)"
check "  the external line is kept as it is" 0 "$(grep -qx "  \"$E\",  # external: epsilon -- operator X, source <link>" "$T/config.toml"; echo $?)"
check "  it does not say the list is empty" 1 "$(grep -q 'EMPTY' "$T/out"; echo $?)"
check "  the fleet keys are gone"           1 "$(grep -qE "$A|$B" "$T/config.toml"; echo $?)"

# A block this script cannot read line by line is refused before anything is written.
shape() { # <name> <sed expression on the fixture> <args...>
    local name="$1" expr="$2"; shift 2
    fixture; sed -i "$expr" "$T/config.toml"; cp "$T/config.toml" "$T/before"
    check "$name: refused"                  1 "$(run "$@")"
    check "  it says it cannot read the block" 0 "$(grep -q 'cannot read the pubkey_whitelist block' "$T/out"; echo $?)"
    check "  and how to write it"           0 "$(grep -q "write it as 'pubkey_whitelist = \['" "$T/out"; echo $?)"
    check "  and the file is untouched"     0 "$(cmp -s "$T/before" "$T/config.toml"; echo $?)"
}
oneline='/^pubkey_whitelist/,/^\]/c\pubkey_whitelist = ["'$A'", "'$B'"]'
shape "a one-line block, no avatar"         "$oneline" --drop alpha
shape "a one-line block, avatars listed"    "$oneline" alpha beta
shape "an empty one-line block"             '/^pubkey_whitelist/,/^\]/c\pubkey_whitelist = []' alpha
shape "a key on the opening line"           's/^pubkey_whitelist = \[$/pubkey_whitelist = [ "'$C'",  # gamma/' --drop beta
shape "a block closed by an indented ]"     's/^\]$/  ]/' --drop alpha
shape "two keys on one line"                's/^  "'$A'",  # alpha$/  "'$A'", "'$C'",  # alpha/' --drop alpha --drop beta
shape "no block at all"                     '/^pubkey_whitelist/,/^\]/d' alpha
# Inside the block only a blank line, a comment line or one double-quoted key is read.
later='$a\[limits]\nmessages_per_sec = 50\nkinds = [\n  1,\n  4,\n]\n[options]\nreject_future_seconds = 1800'
shape "an indented ], a later array's ] after it" 's/^\]$/  ]/; '"$later" --drop alpha --drop beta
check "  the later table is still there"    0 "$(grep -qx 'messages_per_sec = 50' "$T/config.toml"; echo $?)"
shape "an indented ], a later ], avatars listed" 's/^\]$/  ]/; '"$later" alpha beta
shape "a single-quoted key, no avatar"      "/# beta/a\\  '$E',  # epsilon" --drop alpha --drop beta
shape "a single-quoted key, avatars listed" "/# beta/a\\  '$E',  # epsilon" alpha beta
shape "a single-quoted key after a key"     's/^  "'$A'",  # alpha$/  "'$A'", '"'$E'"',  # alpha/' --drop alpha --drop beta
shape "a table header in the block"         '/# alpha/a\[limits]' alpha beta
shape "a setting in the block"              '/# alpha/a\address = "0.0.0.0"' alpha beta
shape "a lone comma in the block"           '/# alpha/a\  ,' alpha beta
shape "a # inside the quotes, a second key" 's/^  "'$B'",  # beta$/  "#alpha ", "'$B'",/' --drop alpha
shape "a bare word in the block"            '/# alpha/a\  '$C',  # gamma' alpha beta

fixture
sed -i '/# alpha/a\\n  # a comment line\n\t' "$T/config.toml"; sed -i 's/^  "'$B'",  # beta$/  "'$B'"  # beta/' "$T/config.toml"
check "a blank line, a comment line, a tab line, a key with no comma: written" 0 "$(run alpha --drop beta)"
check "  beta is gone, alpha is kept"       0 "$(grep -qx "  \"$A\",  # alpha" "$T/config.toml" && ! grep -q "$B" "$T/config.toml"; echo $?)"

fixture
sed -i 's/^pubkey_whitelist = \[$/pubkey_whitelist=[   # the fleet/; s/# alpha$/# alpha "the first"/' "$T/config.toml"
check "a comment after the bracket, a quote in a comment: written" 0 "$(run alpha beta)"
check "  the comment after the bracket is kept" 0 "$(grep -qx 'pubkey_whitelist=\[   # the fleet' "$T/config.toml"; echo $?)"

# A --drop name must look like an avatar name, so it cannot name an external line.
fixture
sed -i "/# beta/a\\  \"$(printf 'E%063X' 5)\",  # external: epsilon" "$T/config.toml"
cp "$T/config.toml" "$T/before"
check "--drop external: on an upper-case external key: refused" 1 "$(run --drop external: --drop alpha --drop beta)"
check "  and the file is untouched"         0 "$(cmp -s "$T/before" "$T/config.toml"; echo $?)"
# On the plain fixture each of these would be written if the name rule let it through.
fixture; cp "$T/config.toml" "$T/before"
for bad in --drop -x .hidden _x a/b 'a b' 'alpha:' 'alpha#'; do
    check "--drop '$bad': refused"          1 "$(run --drop "$bad" alpha beta)"
    check "  as not an avatar name"         0 "$(grep -q "is not an avatar name" "$T/out"; echo $?)"
    check "  and the file is untouched"     0 "$(cmp -s "$T/before" "$T/config.toml"; echo $?)"
done

echo; echo "$pass passed, $failn failed"
[ "$failn" = 0 ]
