#!/bin/bash
# The single-quoted `bash -c` bodies expand in the child shell, which is the intent.
# shellcheck disable=SC2016
# The local gate every change passes before it is committed: the engine tests, an iOS build of
# the app, the documentation rules, a secret scan and the workflow linters. It replaces macOS CI,
# which the owner turned down on cost (2026-11-17). Run it outside the agent sandbox (AGENTS.md).
#
#   scripts/check.sh            every check
#   scripts/check.sh --fast     skip the iOS build
set -u
cd "$(dirname "$0")/.." || exit 1
gates=${GATES_DIR:-$HOME/Developer/gates}
repo_standard=${REPO_STANDARD:-$HOME/Developer/automation/system-maintenance/github/repo-standard/repo-standard}
fast=0
[ "${1:-}" = "--fast" ] && fast=1

failed=()
skipped=()
step() {
  local name=$1
  shift
  printf '== %s\n' "$name"
  if "$@"; then
    printf 'ok   %s\n' "$name"
  else
    printf 'FAIL %s\n' "$name"
    failed+=("$name")
  fi
}
skip() {
  printf 'skip %s: %s\n' "$1" "$2"
  skipped+=("$1")
}

# libtorrent is built, not committed; a fresh clone builds it once, about 4 minutes.
if [ ! -d FerryKit/Vendor/FerryLT.xcframework ]; then
  step "libtorrent build" scripts/build-libtorrent.sh
fi

# Each failing test and error by name, then the totals: the totals alone hid which test failed.
if [ ! -d Vendor/python ]; then
  step "python fetch" scripts/build-python.sh
fi
# Media links' Python on this Mac's CPython 3.14, the version Ferry embeds (PLAN.md Phase 4b).
if command -v python3.14 >/dev/null; then
  step "media tests" python3.14 -I Python/test_ferry_media.py
else
  skip "media tests" "python3.14 not installed"
fi
step "engine tests" bash -c 'cd FerryKit && swift test 2>&1 | grep -E "✘ Test|error:|Test run with|Executed .* tests" | tail -40; exit ${PIPESTATUS[0]}'

if [ $fast -eq 1 ]; then
  skip "iOS build" "--fast"
else
  # Compiles and links for a device without signing; signing is proved by installing on one.
  build_dir=$(mktemp -d "${TMPDIR:-/tmp}/ferry-check.XXXXXX")
  step "iOS build" bash -c "xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath '$build_dir' CODE_SIGNING_ALLOWED=NO build -quiet 2>&1 | tail -5; exit \${PIPESTATUS[0]}"
  # Best effort: the build directory is scratch, and a leftover is only disk space.
  rm -rf "$build_dir"
fi

if [ -x "$repo_standard" ]; then
  step "repo-standard" env GATES_DIR="$gates" "$repo_standard" check .
else
  skip "repo-standard" "not found at $repo_standard"
fi
if [ -f "$gates/run/docs-truth.py" ]; then
  step "docs shape" python3 "$gates/run/docs-truth.py" shape .
else
  skip "docs shape" "no gates checkout at $gates"
fi
if [ -f "$HOME/.claude/skills/md/scripts/mdcheck.py" ]; then
  step "markdown" python3 "$HOME/.claude/skills/md/scripts/mdcheck.py" README.md AGENTS.md PLAN.md docs spikes/bgthroughput/README.md
else
  skip "markdown" "mdcheck.py not installed"
fi

if command -v gitleaks >/dev/null; then
  base=$(git merge-base HEAD origin/main 2>/dev/null || true)
  if [ -n "$base" ] && [ "$base" != "$(git rev-parse HEAD)" ]; then
    step "secrets (commits)" gitleaks git --no-banner --log-opts="$base..HEAD" .
  fi
  # Tracked and staged files only: build output under .build holds dependency fixtures.
  step "secrets (tree)" bash -c 'git ls-files -z | xargs -0 cat | gitleaks stdin --no-banner'
else
  skip "secrets" "gitleaks not installed"
fi

if command -v zizmor >/dev/null; then
  step "workflows (zizmor)" zizmor --offline --quiet .github/workflows
else
  skip "workflows (zizmor)" "zizmor not installed"
fi
if command -v shellcheck >/dev/null; then
  step "shell" shellcheck scripts/check.sh scripts/build-python.sh spikes/libtorrent/build.sh
else
  skip "shell" "shellcheck not installed"
fi
step "zsh syntax" bash -c 'for f in scripts/acceptance.sh spikes/bgthroughput/tools/*.sh; do zsh -n "$f" || exit 1; done'

echo
if [ ${#failed[@]} -gt 0 ]; then
  echo "FAIL: ${failed[*]}"
  exit 1
fi
echo "PASS${skipped[*]:+ (skipped: ${skipped[*]})}"
