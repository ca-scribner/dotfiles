#!/usr/bin/env bash
# Tests for git-wt-clean. These guard its one promise: it frees the disk that
# finished work holds, and it never deletes work that exists nowhere else.
# Every "kept" case below is a way a worktree can still hold the only copy of
# something, or still be in use.
#
# Real git repos in a temp dir stand in for ~/code, laid out the operator's way:
# a bare repo per project with worktrees as its children. A fake `gh` prints
# $FAKE_PRS (one "branch<TAB>state<TAB>number<TAB>headOid" line per PR), so no
# network is touched. Run: bash tests/git-wt-clean_test.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

failures=0
fail() { echo "  FAIL: $*" >&2; failures=$((failures + 1)); }

setup() {
  T="$(mktemp -d)"
  export HOME="$T/home" GH_CALLS="$T/gh-calls" FAKE_PRS=""
  export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME/bin" "$HOME/code"
  git config --global user.name test
  git config --global user.email test@example.com
  git config --global init.defaultBranch main
  install -m 755 "$SRC/private_dot_local/bin/executable_git-wt-clean" "$HOME/bin/git-wt-clean"
  cat >"$HOME/bin/gh" <<'EOF'
#!/bin/sh
echo "gh $*" >>"$GH_CALLS"
[ -n "$FAKE_PRS" ] && printf '%s\n' "$FAKE_PRS"
exit 0
EOF
  chmod +x "$HOME/bin/gh"
  export PATH="$HOME/bin:$PATH"
  : >"$GH_CALLS"
}
teardown() { rm -rf "$T"; }

# make_repo NAME: a GitHub-looking origin backed by a local bare repo, cloned
# bare into ~/code/NAME with a main worktree.
make_repo() {
  local name="$1" remote="$T/remotes/$1.git" url="https://github.com/acme/$1.git"
  git init -q --bare "$remote"
  # Git rewrites the GitHub URL to the local remote, so the script still sees a
  # GitHub slug in remote.origin.url while pushes and fetches stay offline.
  git config --global "url.$remote.insteadOf" "$url"
  local seed="$T/seed-$name"
  git init -q "$seed"
  echo "build/" >"$seed/.gitignore"
  git -C "$seed" add .gitignore
  git -C "$seed" commit -qm init
  git -C "$seed" push -q "$remote" main
  git clone -q --bare "$url" "$HOME/code/$name"
  git -C "$HOME/code/$name" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
  git -C "$HOME/code/$name" fetch -q origin
  git -C "$HOME/code/$name" worktree add -q main main
}

# add_wt REPO BRANCH [--no-push]: a worktree on a new branch with one commit,
# pushed to origin unless told otherwise.
add_wt() {
  local repo="$HOME/code/$1" branch="$2"
  git -C "$repo" worktree add -q -b "$branch" "$branch" origin/main
  echo "$branch" >"$repo/$branch/file-$branch"
  git -C "$repo/$branch" add .
  git -C "$repo/$branch" commit -qm "$branch"
  if [[ "${3:-}" != --no-push ]]; then
    git -C "$repo/$branch" push -q -u origin "$branch"
  fi
}

head_of() { git -C "$HOME/code/$1/$2" rev-parse HEAD; }
pr() { FAKE_PRS+="${FAKE_PRS:+$'\n'}$1"$'\t'"$2"$'\t'"$3"$'\t'"${4:-0000}"; }

run_clean() { (cd "$HOME/code/$1" && shift && git-wt-clean "$@") >"$T/out" 2>&1; }

gone()    { [[ ! -e "$HOME/code/$1/$2" ]] || fail "$3: worktree $1/$2 was kept"; }
present() { [[ -d "$HOME/code/$1/$2" ]] || fail "$3: worktree $1/$2 was removed"; }

test_done_prs_are_removed_with_their_branches() {
  # Merged and closed PRs are the disk the script exists to reclaim.
  setup; make_repo widget
  add_wt widget merged; pr merged MERGED 1
  add_wt widget closed; pr closed CLOSED 2
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  gone widget merged "merged PR"
  gone widget closed "closed PR"
  if git -C "$HOME/code/widget" show-ref --verify --quiet refs/heads/merged; then
    fail "local branch 'merged' survived, so its commits keep the repo from shrinking"
  fi
  teardown
}

test_live_or_unique_work_is_kept() {
  # Each of these still holds the only copy of something, or is still in use.
  setup; make_repo widget
  add_wt widget open; pr open OPEN 1
  add_wt widget nopr
  add_wt widget dirty; pr dirty MERGED 2
  echo change >>"$HOME/code/widget/dirty/file-dirty"
  add_wt widget untracked; pr untracked MERGED 3
  echo scratch >"$HOME/code/widget/untracked/notes.txt"
  add_wt widget unpushed; pr unpushed MERGED 4
  echo more >>"$HOME/code/widget/unpushed/file-unpushed"
  git -C "$HOME/code/widget/unpushed" commit -qam "after merge"
  pr main MERGED 5
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  present widget open "open PR"
  present widget nopr "branch with no PR"
  present widget dirty "uncommitted changes"
  present widget untracked "untracked file"
  present widget unpushed "commit made after the merge"
  present widget main "main worktree"
  teardown
}

test_merged_branch_deleted_upstream_is_removed() {
  # After a squash merge the head branch is often deleted and pruned, so no
  # remote ref holds the commits. GitHub keeps the PR head, so matching it is
  # enough proof that nothing is lost.
  setup; make_repo widget
  add_wt widget squashed; pr squashed MERGED 1 "$(head_of widget squashed)"
  git -C "$HOME/code/widget" push -q origin --delete squashed
  git -C "$HOME/code/widget" fetch -q --prune origin
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  gone widget squashed "merged PR whose branch was deleted upstream"
  teardown
}

test_ignored_build_output_does_not_block_removal() {
  # Build output is the bulk of a worktree's size and is always regenerable.
  setup; make_repo widget
  add_wt widget built; pr built MERGED 1
  mkdir -p "$HOME/code/widget/built/build"
  echo binary >"$HOME/code/widget/built/build/out"
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  gone widget built "merged PR with ignored build output"
  teardown
}

# age_wt REPO NAME DAYS: backdate a worktree's creation, which git records
# once in the worktree's gitdir file.
age_wt() {
  local admin
  admin="$(git -C "$HOME/code/$1/$2" rev-parse --absolute-git-dir)"
  touch -d "$3 days ago" "$admin/gitdir"
}

test_worktrees_holding_nothing_new_are_removed_once_old() {
  # A worktree whose tip is already in origin/main holds nothing that would be
  # lost, PR or not. Most leftovers look like this: never used, or detached.
  setup; make_repo widget
  git -C "$HOME/code/widget" worktree add -q -b idle idle origin/main
  age_wt widget idle 10
  git -C "$HOME/code/widget" worktree add -q --detach detached origin/main
  age_wt widget detached 10
  add_wt widget pushedwork
  age_wt widget pushedwork 10
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  gone widget idle "idle branch already in main"
  gone widget detached "detached HEAD already in main"
  present widget pushedwork "pushed work with no PR, not in main"
  teardown
}

test_new_empty_worktrees_are_kept() {
  # A worktree made minutes ago for a new task looks exactly like an idle
  # leftover. Waiting a few days keeps the script from deleting fresh work.
  setup; make_repo widget
  git -C "$HOME/code/widget" worktree add -q -b fresh fresh origin/main
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  present widget fresh "worktree created today"
  teardown
}

test_worktrees_in_use_are_kept() {
  # A session or shell still inside a worktree would lose its directory, even
  # when the PR is done.
  setup; make_repo widget
  add_wt widget merged; pr merged MERGED 1
  (cd "$HOME/code/widget/merged/" && exec sleep 60) &
  local pid=$!
  run_clean widget --yes || fail "exited non-zero: $(cat "$T/out")"
  kill "$pid" 2>/dev/null || true
  present widget merged "merged PR with a process inside"
  grep -q "in use" "$T/out" || fail "kept worktree not reported as in use: $(cat "$T/out")"
  teardown
}

test_nothing_is_removed_without_consent() {
  # Removal is irreversible for anything ignored, so the default asks first.
  setup; make_repo widget
  add_wt widget merged; pr merged MERGED 1
  run_clean widget --dry-run || fail "dry run exited non-zero: $(cat "$T/out")"
  present widget merged "--dry-run"
  grep -q merged "$T/out" || fail "--dry-run did not list the worktree it would remove"
  (cd "$HOME/code/widget" && echo n | git-wt-clean) >"$T/out" 2>&1 || true
  present widget merged "answering no"
  (cd "$HOME/code/widget" && git-wt-clean </dev/null) >"$T/out" 2>&1 || true
  present widget merged "no answer at all"
  teardown
}

test_prs_are_looked_up_on_origin_for_the_operator() {
  # Matching on branch name is only safe among the operator's own PRs in the
  # repo the worktrees belong to; anyone else may reuse a branch name.
  setup; make_repo widget
  add_wt widget merged; pr merged MERGED 1
  run_clean widget --dry-run || true
  grep -q -- "--repo acme/widget" "$GH_CALLS" || fail "gh not pointed at origin: $(cat "$GH_CALLS")"
  grep -q -- "--author @me" "$GH_CALLS" || fail "gh not limited to own PRs: $(cat "$GH_CALLS")"
  teardown
}

test_all_sweeps_every_repo_under_code() {
  # One command should reclaim space across all projects.
  setup; make_repo widget; make_repo gadget
  add_wt widget wmerged; pr wmerged MERGED 1
  add_wt gadget gmerged; pr gmerged MERGED 2
  mkdir -p "$HOME/code/not-a-repo"
  (cd "$HOME" && git-wt-clean --all --yes) >"$T/out" 2>&1 || fail "exited non-zero: $(cat "$T/out")"
  gone widget wmerged "--all, first repo"
  gone gadget gmerged "--all, second repo"
  teardown
}

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  echo "$t"
  "$t"
done

if (( failures )); then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "all passed"
