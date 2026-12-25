#!/usr/bin/env bash
#
# Which versions main and a hotfix line build, and which one a release from the line drafts.
#
# Runs the scripts of canary.yml and release-start.yml as they are written there, against a
# throwaway repository whose origin is a local bare one. Nothing leaves the machine: the GitHub
# plugin is dropped, prepare and publish do nothing, and `gh` is a stub.
#
#   tests/version-lines.test.sh
#
# Needs git, node, npm and ruby (YAML). SR_MODULES=<node_modules> reuses an installed
# semantic-release instead of installing it.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.invalid

step() { # <workflow> <job> <part of the step name>: that step's script
  ruby -ryaml -e '
    step = YAML.load_file(ARGV[0])["jobs"][ARGV[1]]["steps"].find { |s| s["name"].to_s.include?(ARGV[2]) }
    abort "no step \"#{ARGV[2]}\" in #{ARGV[0]}" unless step
    puts step["run"]' "$root/.github/workflows/$1" "$2" "$3"
}

mkdir -p "$work/bin"
if [ -n "${SR_MODULES:-}" ]; then
  printf '#!/bin/sh\nln -sfn "%s" node_modules\n' "$SR_MODULES" >"$work/bin/npm"
  chmod +x "$work/bin/npm"
fi
step canary.yml pipeline "Install semantic-release" >"$work/install.sh"
step release-start.yml draft "Create draft release" >"$work/draft.sh"
RUNNER_TEMP="$work" PATH="$work/bin:$PATH" bash -e "$work/install.sh"
cat >>"$work/release-config/release.config.cjs" <<'JS'
module.exports.plugins = module.exports.plugins
  .filter((p) => p[0] !== "@semantic-release/github")
  .map((p) => (p[0] === "@semantic-release/exec" ? [p[0], { prepareCmd: "true", publishCmd: "true" }] : p));
JS
cat >"$work/bin/gh" <<'GH'
#!/usr/bin/env bash
[ "$2" = view ] && exit 1 # no such draft
echo "$*" >"$GH_LOG"
echo https://example.invalid/draft
GH
chmod +x "$work/bin/gh"

new_repo() { # <name>: a clone of a new origin, with v0.9.5 and one canary after it
  mkdir "$work/$1"
  cd "$work/$1"
  git init -q --bare -b main origin.git
  git clone -q "file://$work/$1/origin.git" clone 2>/dev/null
  cd clone
  git commit -q --allow-empty -m "feat: start"
  git push -q origin main main:refs/heads/stable
  git tag v0.9.5
  git push -q origin v0.9.5
  commit main "feat: one"
  check "main after a stable" 0.9.6-canary.1 "$(build main)"
}

commit() { # <branch> <subject>
  git checkout -q "$1"
  git commit -q --allow-empty -m "$2"
  git push -q origin "$1"
}
cut_line() { # <branch> <start>
  git push -q origin "$2:refs/heads/$1"
  git fetch -q origin
  git branch -q "$1" "origin/$1"
}
build() { # <branch>: the version a push to it publishes, "none", or the error
  git checkout -q "$1"
  if ! env -u CI -u GITHUB_ACTIONS -u GITHUB_TOKEN -u GH_TOKEN GITHUB_REF_NAME="$1" \
    "$work/release-config/node_modules/.bin/semantic-release" --no-ci \
    --extends "$work/release-config/release.config.cjs" >"$PWD.log" 2>&1; then
    echo "error: $(grep -m1 -oE 'EPRERELEASEBRANCHES|tag .* already exists' "$PWD.log" || tail -1 "$PWD.log")"
    return 0
  fi
  sed -nE 's/.*Published release ([^ ]+) on .*/\1/p' "$PWD.log" | grep . || echo none
}
release() { # <ref, or empty for the newest canary> <bump>: draft, then publish (create the tag)
  local target
  PATH="$work/bin:$PATH" GH_LOG="$PWD.gh" GITHUB_REPOSITORY=test/test GITHUB_STEP_SUMMARY=/dev/null \
    REF_INPUT="$1" CANARY_INPUT="" BUMP="$2" bash -e "$work/draft.sh" >"$PWD.log" 2>&1 || {
    echo "error: $(tail -1 "$PWD.log")"
    return 0
  }
  rm -f notes.md
  read -r _ _ version _ <"$PWD.gh"
  target=$(sed -E 's/.*--target ([0-9a-f]+).*/\1/' "$PWD.gh")
  git tag "$version" "$target"
  git push -q origin "$version"
  echo "$version $(grep -oE -- '--latest(=false)?' "$PWD.gh")"
}

check() { # <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "ok   $1: $3"; else echo "FAIL $1: expected $2, got $3"; fi
}

# The line is cut before 0.9.6 exists, at a commit that has a canary.
early_cut() {
  new_repo early_cut
  cut_line hotfix/0.9.x main
  check "cutting the line builds nothing" none "$(build hotfix/0.9.x)"
  commit hotfix/0.9.x "fix: a"
  check "first fix on the line" 0.9.6-hotfix.1 "$(build hotfix/0.9.x)"
  commit hotfix/0.9.x "fix: b"
  check "second fix on the line" 0.9.6-hotfix.2 "$(build hotfix/0.9.x)"
  commit main "feat: two"
  check "main leaves 0.9 to the line" 0.10.0-canary.1 "$(build main)"
  check "a re-run on the same commit" none "$(build main)"
  check "Start Hotfix Release" "v0.9.6 --latest" "$(release hotfix/0.9.x patch)"
  commit hotfix/0.9.x "fix: c"
  check "the line after 0.9.6" 0.9.7-hotfix.1 "$(build hotfix/0.9.x)"
  commit main "feat: three"
  check "main after 0.9.6" 0.10.0-canary.2 "$(build main)"
  check "Start Hotfix Release again" "v0.9.7 --latest" "$(release hotfix/0.9.x patch)"
}

# main is released while the 0.9 line lives on, and gets a line of its own.
two_lines() {
  new_repo two_lines
  cut_line hotfix/0.9.x v0.9.5
  check "Start Stable Release" "v0.10.0 --latest" "$(release "" minor)"
  commit main "feat: two"
  check "main after 0.10.0, no 0.10 line yet" 0.10.1-canary.1 "$(build main)"
  commit hotfix/0.9.x "fix: a"
  check "the old line goes on" 0.9.6-hotfix.1 "$(build hotfix/0.9.x)"
  check "an old line's release is not Latest" "v0.9.6 --latest=false" "$(release hotfix/0.9.x patch)"
  cut_line hotfix/0.10.x v0.10.0
  commit main "feat: three"
  check "main with two lines" 0.11.0-canary.1 "$(build main)"
  commit hotfix/0.10.x "fix: b"
  check "the second line" 0.10.1-hotfix.1 "$(build hotfix/0.10.x)"
  cut_line hotfix/login hotfix/0.10.x
  commit hotfix/login "fix: c"
  check "a hotfix/<name> branch is no line" none "$(build hotfix/login)"
  commit hotfix/0.10.x "fix: d"
  check "and leaves the line its number" 0.10.1-hotfix.2 "$(build hotfix/0.10.x)"
}

early_cut >"$work/early_cut.out" 2>&1 &
two_lines >"$work/two_lines.out" 2>&1 &
for job in %1 %2; do wait "$job" || echo "FAIL $job stopped early" >>"$work/early_cut.out"; done
cat "$work/early_cut.out" "$work/two_lines.out"
! grep -q '^FAIL' "$work"/*.out
