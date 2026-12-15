#!/usr/bin/env bats

load helpers/common

setup() {
    mole_test_setup_home clean-deep
}

teardown() {
    mole_test_teardown_home
}

# Runs stdin after clean.sh is loaded. Arguments are passed as environment.
run_deep() {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 MO_NO_OPLOG=1 "$@" \
        /bin/bash --noprofile --norc -c 'set -euo pipefail; source "$PROJECT_ROOT/bin/clean.sh"; eval "$(cat)"' <<< "$(cat)"
}

old() {
    touch -h -t 202001010000 "$@"
}

make_image() {
    mkdir -p "$HOME/Library/Android/sdk/system-images/$1"
    echo image > "$HOME/Library/Android/sdk/system-images/$1/system.img"
    old "$HOME/Library/Android/sdk/system-images/$1"
}

make_avd() {
    mkdir -p "$HOME/.android/avd/$1.avd"
    echo "path=$HOME/.android/avd/$1.avd" > "$HOME/.android/avd/$1.ini"
    echo "image.sysdir.1=$2" > "$HOME/.android/avd/$1.avd/config.ini"
}

# A repository with a remote, and a linked worktree named wt on branch topic.
make_worktree() {
    git init -q --bare "$HOME/remote.git"
    git init -q -b main "$HOME/repo"
    cd "$HOME/repo" || return 1
    git config user.email test@example.com
    git config user.name test
    printf '.env\nnode_modules\n' > .gitignore
    git add .gitignore
    git commit -q -m first
    git remote add origin "$HOME/remote.git"
    git push -q origin main
    git remote set-head origin main
    git worktree add -q -b topic "$HOME/repo/.claude/worktrees/wt"
    WT="$HOME/repo/.claude/worktrees/wt"
    echo change > "$WT/file"
    git -C "$WT" add file
    git -C "$WT" commit -q -m topic
    cd "$BATS_TEST_DIRNAME" || return 1
}

merge_topic() {
    git -C "$HOME/repo" merge -q --no-ff -m merge topic
    git -C "$HOME/repo" push -q origin main
}

age_worktree() {
    local git_dir
    git_dir=$(git -C "$WT" rev-parse --absolute-git-dir)
    old "$WT" "$git_dir/HEAD" "$git_dir/logs/HEAD"
}

clean_worktrees() {
    run_deep "$@" << 'EOF'
mole_agent_recorded_repositories() { printf '%s\n' "$HOME/repo"; }
run_with_timeout() {
    shift
    if [[ "$1" == /usr/sbin/lsof ]]; then printf 'p1\nn%s\n' "${BUSY:-/}"; return 0; fi
    "$@"
}
gh() { printf '%s\n' "${MERGED_HEAD:-}"; }
clean_deep_merged_worktrees
EOF
}

@test "deep removes only old Android images that no emulator names" {
    make_image android-30/google_apis/arm64-v8a
    make_image android-34/google_apis/arm64-v8a
    make_image android-35/google_apis/arm64-v8a
    touch "$HOME/Library/Android/sdk/system-images/android-35/google_apis/arm64-v8a"
    make_avd phone system-images/android-30/google_apis/arm64-v8a/
    run_deep << 'EOF'
mole_pgrep_any() { return 1; }
clean_deep_android_images
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -d "$HOME/Library/Android/sdk/system-images/android-30/google_apis/arm64-v8a" ]
    [ ! -e "$HOME/Library/Android/sdk/system-images/android-34/google_apis/arm64-v8a" ]
    [ -d "$HOME/Library/Android/sdk/system-images/android-35/google_apis/arm64-v8a" ]
}

@test "deep keeps every Android image when an emulator cannot be read or a tool runs" {
    make_image android-34/google_apis/arm64-v8a
    mkdir -p "$HOME/.android/avd/broken.avd"
    run_deep << 'EOF'
mole_pgrep_any() { return 1; }
clean_deep_android_images
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -d "$HOME/Library/Android/sdk/system-images/android-34/google_apis/arm64-v8a" ]
    rm -r "$HOME/.android/avd/broken.avd"
    run_deep << 'EOF'
mole_pgrep_any() { return 2; }
clean_deep_android_images
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -d "$HOME/Library/Android/sdk/system-images/android-34/google_apis/arm64-v8a" ]
}

@test "deep removes only old claude-mem observer transcripts" {
    local projects="$HOME/.claude/projects"
    mkdir -p "$projects/-Users-me--claude-mem-observer-sessions/sub" "$projects/-Users-me-app"
    echo x > "$projects/-Users-me--claude-mem-observer-sessions/old.jsonl"
    echo x > "$projects/-Users-me--claude-mem-observer-sessions/new.jsonl"
    echo x > "$projects/-Users-me--claude-mem-observer-sessions/sub/old.jsonl"
    echo x > "$projects/-Users-me-app/old.jsonl"
    old "$projects/-Users-me--claude-mem-observer-sessions/old.jsonl" \
        "$projects/-Users-me--claude-mem-observer-sessions/sub/old.jsonl" "$projects/-Users-me-app/old.jsonl"
    run_deep <<< clean_deep_observer_transcripts
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$projects/-Users-me--claude-mem-observer-sessions/old.jsonl" ]
    [ -e "$projects/-Users-me--claude-mem-observer-sessions/new.jsonl" ]
    [ -e "$projects/-Users-me--claude-mem-observer-sessions/sub/old.jsonl" ]
    [ -e "$projects/-Users-me-app/old.jsonl" ]
}

@test "observer transcripts stay protected outside deep, whatever the environment says" {
    run_deep _MOLE_DEEP_OBSERVER_CLEANUP=true << 'EOF'
should_protect_path "$HOME/.claude/projects/-Users-me--claude-mem-observer-sessions/old.jsonl" && echo protected
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *protected* ]]
}

@test "deep removes a merged worktree and keeps its branch" {
    make_worktree
    merge_topic
    mkdir "$WT/node_modules"
    echo same > "$WT/.env"
    echo same > "$HOME/repo/.env"
    age_worktree
    clean_worktrees
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$WT" ] || { echo "$output"; return 1; }
    git -C "$HOME/repo" rev-parse --verify -q topic
}

@test "deep accepts a squash merge only when the pull request ended on this commit" {
    make_worktree
    age_worktree
    clean_worktrees MERGED_HEAD=0000000000000000000000000000000000000000
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -d "$WT" ] || { echo "$output"; return 1; }
    clean_worktrees MERGED_HEAD="$(git -C "$WT" rev-parse HEAD)"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$WT" ]
}

@test "deep keeps a merged worktree with local work, a local file, recent activity or a process" {
    make_worktree
    merge_topic
    clean_worktrees
    [ -d "$WT" ] || { echo "recent: $output"; return 1; }
    age_worktree
    clean_worktrees BUSY="$WT/src"
    [ -d "$WT" ] || { echo "busy: $output"; return 1; }
    echo secret > "$WT/.env"
    age_worktree
    clean_worktrees
    [ -d "$WT" ] || { echo "ignored: $output"; return 1; }
    rm "$WT/.env"
    echo draft > "$WT/draft"
    age_worktree
    clean_worktrees
    [ -d "$WT" ] || { echo "untracked: $output"; return 1; }
    rm "$WT/draft"
    age_worktree
    clean_worktrees MOLE_DRY_RUN=1
    [ -d "$WT" ] || { echo "dry run: $output"; return 1; }
    clean_worktrees
    [ ! -e "$WT" ] || { echo "control: $output"; return 1; }
}

@test "clean runs the deep section only with --deep" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
start_cleanup() { :; }
refuse_cleanup_without_write_access() { :; }
perform_cleanup() { echo "deep=$DEEP_CLEAN"; }
(main --dry-run)
(main --deep --dry-run)
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"deep=false"*"deep=true"* ]]
}
