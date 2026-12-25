#!/usr/bin/env bash
# Refuse a release that is not exactly the tagged, tested master commit (release.yml's guard job;
# every publishing job waits for it). Published versions cannot be taken back. Requires that:
#   1. the run is for a tag vX.Y.Z, and X.Y.Z is the version in mops.toml and in both published
#      package.json files (a package.json left behind reads as "already on npm - skipping": the
#      release goes green and that package never ships);
#      CHANGELOG.md has a section for it, which becomes the release notes;
#   2. the commit is on master;
#   3. CI passed on that commit. CI still running is waited for, so the tag may be pushed together
#      with master. After a failed CI run, re-run CI, then this job: no new tag is needed.
#
# Needs GH_TOKEN with contents: read and actions: read, GITHUB_REF and GITHUB_REPOSITORY.
# --dry-run (ci.yml): the version check, and both GitHub questions asked about master's tip, so a
#   missing permission or a changed answer shows on a pull request and not on a tag.
# --self-test: every rule against a stub `gh`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ "${1:-}" = "--self-test" ]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  mkdir -p "$TMP/bin" "$TMP/tree/scripts" "$TMP/tree/packages/client" "$TMP/tree/integrations/mcp"
  cp "$0" "$TMP/tree/scripts/release-guard.sh"
  # Stub gh: `compare` answers $COMPARE; the CI question answers line N of $PLAN (N = call count,
  # the last line repeats).
  cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */compare/*) echo "$COMPARE" ;;
  */runs\?*)
    n=$(( $(cat "$TMP/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$TMP/calls"
    line="$(sed -n "${n}p" "$TMP/plan")"; [ -n "$line" ] || line="$(tail -1 "$TMP/plan")"
    [ "$line" = none ] || echo "$line" ;;
  *) echo "stub gh: unsupported $*" >&2; exit 2 ;;
esac
STUB
  chmod +x "$TMP/bin/gh"
  export TMP
  git -C "$TMP/tree" init -q
  git -C "$TMP/tree" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m t
  fail=0
  # case_ <name> <expected exit> <expected text> <ref> <mops> <client> <mcp> <compare> <CI answers...>
  case_() {
    local name="$1" want="$2" text="$3" ref="$4"
    printf '[package]\nname = "ic402"\nversion = "%s"\n' "$5" > "$TMP/tree/mops.toml"
    echo "{\"version\":\"$6\"}" > "$TMP/tree/packages/client/package.json"
    echo "{\"version\":\"$7\"}" > "$TMP/tree/integrations/mcp/package.json"
    printf '# Changelog\n\n## v%s — a title\n' "${NOTED:-$5}" > "$TMP/tree/CHANGELOG.md"
    export COMPARE="$8"; shift 8
    printf '%s\n' "$@" > "$TMP/plan"; rm -f "$TMP/calls"
    local out rc=0
    out="$(PATH="$TMP/bin:$PATH" GITHUB_REF="$ref" GITHUB_REPOSITORY=o/r CI_POLLS=3 CI_POLL_SECONDS=0 \
      bash "$TMP/tree/scripts/release-guard.sh" 2>&1)" || rc=$?
    if [ "$rc" = "$want" ] && [[ "$out" == *"$text"* ]]; then
      echo "  ok   $name (exit $rc)"
    else
      echo "  FAIL $name: exit $rc (want $want, saying '$text')"; echo "$out" | sed 's/^/       /'; fail=1
    fi
  }
  echo "release-guard.sh self-test:"
  T=refs/tags/v1.2.3
  case_ releasable        0 'may be published'  $T 1.2.3 1.2.3 1.2.3 identical success
  case_ master-moved-on   0 'may be published'  $T 1.2.3 1.2.3 1.2.3 behind success
  case_ waits-for-ci      0 'may be published'  $T 1.2.3 1.2.3 1.2.3 behind none in_progress success
  case_ rerun-passed      0 'may be published'  $T 1.2.3 1.2.3 1.2.3 behind 'failure success'
  case_ branch-ref        1 'not a release tag' refs/heads/master 1.2.3 1.2.3 1.2.3 identical success
  case_ prerelease-tag    1 'not a release tag' refs/tags/v1.2.3-rc.1 1.2.3 1.2.3 1.2.3 identical success
  case_ mops-differs      1 'mops.toml'         $T 1.2.4 1.2.3 1.2.3 identical success
  case_ client-left-behind 1 'packages/client'  $T 1.2.3 1.2.2 1.2.3 identical success
  case_ mcp-left-behind   1 'integrations/mcp'  $T 1.2.3 1.2.3 1.2.2 identical success
  NOTED=1.2.30 case_ no-changelog 1 'CHANGELOG.md'  $T 1.2.3 1.2.3 1.2.3 identical success
  case_ not-on-master     1 'not on master'     $T 1.2.3 1.2.3 1.2.3 ahead success
  case_ diverged          1 'not on master'     $T 1.2.3 1.2.3 1.2.3 diverged success
  case_ ci-failed         1 'CI did not pass'   $T 1.2.3 1.2.3 1.2.3 behind failure
  case_ ci-cancelled      1 'CI did not pass'   $T 1.2.3 1.2.3 1.2.3 behind in_progress cancelled
  case_ ci-never-ran      1 'has not finished'  $T 1.2.3 1.2.3 1.2.3 behind none
  case_ ci-never-ends     1 'has not finished'  $T 1.2.3 1.2.3 1.2.3 behind queued
  [ "$fail" -eq 0 ] && echo "self-test passed" || { echo "self-test FAILED"; exit 1; }
  exit 0
fi

cd "$ROOT"
die() { echo "::error::$1" >&2; exit 1; }
: "${GITHUB_REPOSITORY:?}"

VER="$(grep '^version' mops.toml | head -1 | sed 's/.*= *"\(.*\)"/\1/')"
if [ "${1:-}" = "--dry-run" ]; then
  WANT="$VER"
  SHA="$(gh api "repos/$GITHUB_REPOSITORY/commits/master" --jq .sha)"
else
  [[ "${GITHUB_REF:-}" =~ ^refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$ ]] \
    || die "'${GITHUB_REF:-}' is not a release tag (vX.Y.Z): only a tag is ever published"
  WANT="${BASH_REMATCH[1]}"
  SHA="$(git rev-parse HEAD)"
fi

[ "$VER" = "$WANT" ] || die "the tag says $WANT, mops.toml says $VER"
for pkg in packages/client integrations/mcp; do
  got="$(node -p "require('./$pkg/package.json').version")"
  [ "$got" = "$WANT" ] || die "$pkg/package.json says $got, not $WANT (scripts/version.sh sets them all)"
done
awk -v h="## v$WANT " 'index($0,h)==1{f=1} END{exit !f}' CHANGELOG.md \
  || die "CHANGELOG.md has no section '## v$WANT ' (the release notes are taken from it)"

# How the commit relates to master: "identical" is its tip, "behind" is in its history.
relation="$(gh api "repos/$GITHUB_REPOSITORY/compare/master...$SHA" --jq .status)"
case "$relation" in
  identical | behind) ;;
  *) die "$SHA is not on master (compared with it: '$relation')" ;;
esac

# The state of every CI run that pushing this commit to master started, e.g. "success".
ci_state() {
  gh api "repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs?head_sha=$SHA&event=push&branch=master" \
    --jq '[.workflow_runs[] | .conclusion // .status] | join(" ")'
}

if [ "${1:-}" = "--dry-run" ]; then
  state="$(ci_state)"
  [ -n "$state" ] || die "GitHub lists no CI run for master's tip $SHA: the guard could never pass"
  echo "OK (dry run): every version is $VER; master's tip is '$relation', its CI '$state'"
  exit 0
fi

# CI takes under 10 minutes; wait up to 45.
for ((poll = ${CI_POLLS:-90}; poll > 0; poll--)); do
  state="$(ci_state)" || state=pending # one failed request is not an answer: ask again
  case " $state " in
    *" success "*) echo "OK: v$WANT is $SHA, on master, and CI passed: it may be published"; exit 0 ;;
    *" in_progress "* | *" queued "* | *" waiting "* | *" pending "* | *" requested "* | "  ") ;;
    *) die "CI did not pass on $SHA ($state). Re-run it, then re-run this job" ;;
  esac
  echo "waiting for CI on $SHA (${state:-no run yet})"
  sleep "${CI_POLL_SECONDS:-30}"
done
die "CI on $SHA has not finished (${state:-no run found}). Re-run this job once it has passed"
