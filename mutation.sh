#!/usr/bin/env bash
# PR mutation gate, run from the repo root: mutates the lines changed since
# BASE (default origin/main) in the root module with gooze (https://gooze.dev)
# and fails when the tests kill less than 80% of those mutants.
#
# With --gomutants it runs gomutants instead, against its own floor: root's
# efficacy on the first full run (2026-10-20); raise it by hand as tests
# improve, never lower it.
#
# internal/site (the docs site) and vtbrowser (a test harness) are left out:
# ci.sh tests both, and mutating them bought noise, not confidence. They are
# nested modules, so ./... already skips them.
set -euo pipefail

GO="${GO:-go}"
floor=76     # gomutants: efficacy floor in percent
threshold=80 # gooze: share of the changed lines' mutants the tests must kill

tool=gooze
if [ "${1:-}" = "--gomutants" ]; then
	tool=gomutants
	shift
fi
if [ $# -gt 1 ]; then
	echo "usage: mutation.sh [--gomutants] [BASE] (the git ref the PR merges into, default origin/main)" >&2
	exit 2
fi
base="${1:-origin/main}"
out="$(mktemp -d /tmp/mutation.XXXXXX)"
trap 'rm -rf "$out"' EXIT

if [ "$tool" = gooze ]; then
	# gooze needs a newer Go than setup-go's GOTOOLCHAIN=local may have; auto
	# fetches it for the install only.
	GOTOOLCHAIN=auto GOBIN="$out" $GO install gooze.dev/pkg/gooze@v1.8.0
	# The same settings as gomutants below: 4 workers (a GitHub runner's CPUs)
	# and -short. --arid leaves out mutants only a test of a log line, a
	# timeout or a flag default could kill. Exit code 3: under the threshold.
	rc=0
	"$out/gooze" run --no-update-check -p 4 --test-flags -short --arid \
		--diff "$base" --threshold-total "$threshold" ./... || rc=$?
	if [ -n "${GITHUB_ACTIONS:-}" ]; then
		"$out/gooze" report view --no-update-check -o .gooze-reports/run --format github || true
	fi
	if [ "$rc" -eq 3 ]; then
		echo "under ${threshold}%: write a test that fails on each survivor above" >&2
	fi
	exit "$rc"
fi
json="$out/root.json"

# Built, not go run: go run reports the tool's exit 10 (under the floor) as 1.
GOBIN="$out" $GO install github.com/gomutants/gomutants@v0.7.4-rc0

# --integration runs the tests of every package that imports the mutated one;
# without it a package counts only its own tests. --cache=off keeps
# .gomutants-cache.json out of the tree. --detect-equivalent drops mutants the
# compiler folds away, which no test can kill; a mutant it misses gets a
# "// gomutants:disable-next-line <MUTATOR> reason=..." line. The 2s default
# timeout floor times mutants out on a loaded machine. 4 workers match a GitHub
# runner's CPUs. A 20-worker run has failed via's tests together. In a
# standalone repro ephemeral ports never ran out; a full nf_conntrack table
# stalled connects instead, at 4 workers as at 20.
#
# GOMUTANTS_TEST_SHORT=1 passes -short, which skips the deadcode lint; see
# TestSources_holdNoDeadCode for why.
export GOMUTANTS_TEST_SHORT=1
flags=(--integration --cache=off --detect-equivalent --timeout-min 30s --workers 4
	--changed-since "$base" --threshold-efficacy "$floor" -o "$json")
if [ -n "${GITHUB_ACTIONS:-}" ]; then
	flags+=(--annotations github)
fi
rc=0
"$out/gomutants" "${flags[@]}" ./... || rc=$?

# The threshold is skipped when nothing was judged, so a run where every
# mutant timed out would pass. The report can leave out a zero count.
if [ "$rc" -eq 0 ] && [ -s "$json" ] &&
	[ "$(jq '(.mutants_killed // 0) + (.mutants_lived // 0)' "$json")" -eq 0 ] &&
	[ "$(jq '.mutants_timed_out // 0' "$json")" -gt 0 ]; then
	echo "mutation.sh: every mutant timed out, so none was judged" >&2
	exit 1
fi
if [ "$rc" -eq 10 ]; then
	echo "lived (write a test that fails on each):"
	jq -r '.files[] | .file_name as $f | .mutations[] | select(.status == "LIVED") | "  \($f):\(.line):\(.column) \(.type)"' "$json"
fi
exit "$rc"
