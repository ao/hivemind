#!/usr/bin/env bash
# Runs the module's fuzz targets, each for FUZZTIME (60s), one after another,
# with go test -fuzz. The targets are found by grep, so a new one is fuzzed
# without a change here:
#
#   ./scripts/fuzz.sh                  every target
#   ./scripts/fuzz.sh -list            list them, PACKAGE TARGET, one a line
#                                      (with SHARD or names, those selected)
#   ./scripts/fuzz.sh FuzzParseImage   only the named ones
#   SHARD=2/4 ./scripts/fuzz.sh        the second of four shards: every
#                                      fourth target of the sorted list
#   FUZZTIME=10s FUZZ_JOBS=4 ./scripts/fuzz.sh
#                                      a quick pass, four targets at a time
#
# Each target runs on its own, with go test's default -parallel (GOMAXPROCS
# workers), unless FUZZ_JOBS runs several at once; then each gets
# GOMAXPROCS/FUZZ_JOBS workers. A target that fails does not stop the
# others: the script runs them all, lists the failures, and exits 1. Run
# from anywhere in the repository.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
FUZZTIME=${FUZZTIME:-60s}
FUZZ_JOBS=${FUZZ_JOBS:-1}

# targets prints "PACKAGE TARGET" for each fuzz target, sorted.
targets() {
	grep -rH --include='*_test.go' -E '^func Fuzz[A-Za-z0-9_]*\(' . |
		sed -E 's#^\./(.*)/[^/]*_test\.go:func (Fuzz[A-Za-z0-9_]*)\(.*#./\1 \2#' | sort -u
}

list=$(targets)
[ -n "$list" ] || {
	echo "fuzz: no fuzz targets found" >&2
	exit 1
}
only_list=""
if [ "${1:-}" = -list ]; then
	only_list=1
	shift
fi
if [ $# -gt 0 ]; then
	want=" $* "
	list=$(awk -v w="$want" 'index(w, " " $2 " ")' <<<"$list")
	for t in "$@"; do
		awk -v t="$t" '$2 == t { f = 1 } END { exit !f }' <<<"$list" || {
			echo "fuzz: no fuzz target $t (see ./scripts/fuzz.sh -list)" >&2
			exit 2
		}
	done
fi
if [ -n "${SHARD:-}" ]; then
	k=${SHARD%/*} n=${SHARD#*/}
	case "$k/$n" in
	[0-9]*/[0-9]*) ;;
	*)
		echo "fuzz: SHARD must be K/N, got '$SHARD'" >&2
		exit 2
		;;
	esac
	[ "$k" -ge 1 ] && [ "$k" -le "$n" ] || {
		echo "fuzz: SHARD $SHARD: K must be from 1 to N" >&2
		exit 2
	}
	list=$(awk -v k="$k" -v n="$n" '(NR - 1) % n == k - 1' <<<"$list")
fi
[ -n "$list" ] || {
	echo "fuzz: no targets in shard ${SHARD:-}" >&2
	exit 0
}
if [ -n "$only_list" ]; then
	echo "$list"
	exit 0
fi

parallel=()
if [ "$FUZZ_JOBS" -gt 1 ]; then
	procs=$(go env GOMAXPROCS 2>/dev/null || true)
	[ -n "$procs" ] || procs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)
	per=$((procs / FUZZ_JOBS))
	[ "$per" -ge 1 ] || per=1
	parallel=(-parallel "$per")
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
echo "fuzz: $(wc -l <<<"$list" | tr -d ' ') targets for $FUZZTIME each, $FUZZ_JOBS at a time: $(awk '{ print $2 }' <<<"$list" | tr '\n' ' ')"

# The test binaries are built first, in parallel, so that the fuzzing time
# of one target does not include the build of the next.
while read -r pkg; do
	go test -run='^$' -fuzz='^$' "$pkg" >/dev/null 2>&1 &
done <<<"$(awk '{ print $1 }' <<<"$list" | sort -u)"
wait

failed=()
running=0
i=0
pids=()
names=()
while read -r pkg target; do
	i=$((i + 1))
	(
		start=$(date +%s)
		if go test -run='^$' -fuzz="^${target}\$" -fuzztime="$FUZZTIME" ${parallel[@]+"${parallel[@]}"} "$pkg" >"$out/$target.log" 2>&1; then
			echo "fuzz: ok   $target ($pkg) in $(($(date +%s) - start)) s"
		else
			echo "fuzz: FAIL $target ($pkg)"
			cat "$out/$target.log"
			exit 1
		fi
	) &
	pids+=($!)
	names+=("$target")
	running=$((running + 1))
	if [ "$running" -ge "$FUZZ_JOBS" ]; then
		wait "${pids[0]}" || failed+=("${names[0]}")
		pids=("${pids[@]:1}")
		names=("${names[@]:1}")
		running=$((running - 1))
	fi
done <<<"$list"
for ((j = 0; j < ${#pids[@]}; j++)); do
	wait "${pids[$j]}" || failed+=("${names[$j]}")
done

if [ "${#failed[@]}" -gt 0 ]; then
	echo "fuzz: ${#failed[@]} failed: ${failed[*]}" >&2
	exit 1
fi
echo "fuzz: all $i passed"
