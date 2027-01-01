#!/usr/bin/env bash
# Language-level replay oracle. Record a run to a tape with EIGS_TRACE, replay it
# with EIGS_REPLAY, and require byte-for-byte identical stdout.
#
# The tape includes args (and thus the original store path), module sources,
# file reads and write results. Remove the recorded store before strict replay.
# A live rerun creates it even at zero operations. Replaying the writes must
# leave it absent. This checks the store side effect, not unrelated file I/O.
#
# Equal stdout alone is not a verdict: two runs that die the same way (a crash at
# line 1, a throw mid-digest, a missing runtime) print equal — possibly empty —
# output. So both runs must exit 0, the record run must print a complete digest
# (first line `version N`, last line `log <hex>`), and the tape must carry at
# least one `N` record. A failed recording stops before replay.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
EIGS="${EIGS:-./eigs}"
SEED="${1:-12345}"
OPS="${2:-80}"

work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
tape="$work/tape"; first="$work/first"; second="$work/second"
err1="$work/record.err"; err2="$work/replay.err"; store="$work/store"
rc2="not run"

unset EIGS_TRACE EIGS_REPLAY
args=(tidelog.eigs --seed "$SEED" --ops "$OPS" --path "$store")
EIGS_TRACE="$tape" "$EIGS" "${args[@]}" 2>"$err1" > "$first"
rc1=$?

fail () { # reason
  echo "replay: FAILED — $1 (seed=$SEED ops=$OPS; record rc=$rc1, replay rc=$rc2)"
  if [ -s "$err1" ]; then echo "  record stderr:"; tail -n 8 "$err1" | sed 's/^/    /'; fi
  if [ -s "$err2" ]; then echo "  replay stderr:"; tail -n 8 "$err2" | sed 's/^/    /'; fi
  exit 1
}

[ "$rc1" -eq 0 ] || fail "record run exited nonzero"
head -n 1 "$first" | grep -qE '^version [0-9]+$' || fail "record output does not start with a 'version N' line"
# Every operation appends a log record, so the digest's hex is non-empty unless
# the workload ran zero operations: then the store is empty and the line is `log `.
if [ "$OPS" = 0 ]; then logre='^log $'; else logre='^log [0-9a-f]+$'; fi
tail -n 1 "$first" | grep -qE "$logre" || fail "record output does not end with a 'log <hex>' line (digest incomplete)"

nrec="$(grep -c '^N ' "$tape" 2>/dev/null)" || fail "tape has no N records"
[ -f "$store" ] || fail "record did not create the store"
rm "$store" || fail "cannot remove the recorded store"
EIGS_REPLAY_STRICT=1 EIGS_REPLAY="$tape" "$EIGS" "${args[@]}" 2>"$err2" > "$second"
rc2=$?
[ "$rc2" -eq 0 ] || fail "replay run exited nonzero"
[ ! -e "$store" ] || fail "replay recreated the store instead of using the tape"

if ! diff -q "$first" "$second" >/dev/null; then
  echo "replay: FAILED — record vs replay output differs (seed=$SEED ops=$OPS)"
  diff "$first" "$second" | head
  exit 1
fi

echo "replay: byte-for-byte identical (seed=$SEED ops=$OPS); tape N-records=${nrec} (strict replay left the store absent)"
