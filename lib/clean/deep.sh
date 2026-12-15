#!/bin/bash
# Deep clean module: `mo clean --deep`.
#
# Opt-in cleanup of large developer data that the default run only reports, or
# does not mention. Every target here needs exact evidence, not age or a name
# alone: an image no emulator names, a transcript folder one plugin owns, a
# worktree whose commit a merged pull request holds.
set -euo pipefail

readonly MOLE_DEEP_IMAGE_AGE_DAYS=30
# find -mtime +1 means two full days. These files can grow by gigabytes a day,
# and only the running session reads its own.
readonly MOLE_DEEP_OBSERVER_AGE_DAYS=1
readonly MOLE_DEEP_WORKTREE_AGE_DAYS=7

# Ignored entries a worktree may hold and still be rebuilt by a checkout and an
# install. Anything else ignored (.env, local settings, fixtures) keeps it.
_deep_ignored_entry_is_rebuildable() {
    local entry="${1%/}" part
    case "$entry" in
        .husky/_ | .husky/_/* | */.husky/_ | */.husky/_/* | \
            .DS_Store | */.DS_Store | *.tsbuildinfo | \
            .terraform | .terraform/* | */.terraform | */.terraform/*)
            return 0
            ;;
    esac
    while :; do
        part="${entry%%/*}"
        local target
        for target in "${MOLE_PURGE_TARGETS[@]}"; do
            # Both names are common for folders people write by hand.
            [[ "$target" == "bin" || "$target" == "vendor" ]] && continue
            [[ "$part" == "$target" ]] && return 0
        done
        [[ "$entry" == */* ]] || return 1
        entry="${entry#*/}"
    done
}

# --- Android system images -------------------------------------------------

_deep_android_process_state() {
    mole_pgrep_any -f 'qemu-system-|/emulator/emulator|sdkmanager|avdmanager' -x studio
}

# Prints the SDK-relative image folder of every emulator, one per line. Fails
# when any emulator cannot be read, because one unknown reference makes every
# image a possible match.
_deep_avd_image_references() {
    local avd_root="$HOME/.android/avd" ini folder config line found
    [[ -d "$avd_root" ]] || return 0
    [[ -r "$avd_root" && -x "$avd_root" ]] || return 1
    for ini in "$avd_root"/*.ini "$avd_root"/*.avd; do
        [[ -e "$ini" || -L "$ini" ]] || continue
        folder="$ini"
        if [[ "$ini" == *.ini ]]; then
            [[ -r "$ini" ]] || return 1
            folder=$(sed -n 's/^path[[:space:]]*=[[:space:]]*//p' "$ini" | head -1) || return 1
            [[ -n "$folder" ]] || return 1
        fi
        config="$folder/config.ini"
        [[ -r "$config" ]] || return 1
        found=false
        while IFS= read -r line; do
            line="${line#*=}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -n "$line" ]] || continue
            found=true
            printf '%s\n' "${line%/}"
        done < <(grep -E '^image\.sysdir\.[0-9]+[[:space:]]*=' "$config" 2> /dev/null)
        [[ "$found" == "true" ]] || return 1
    done
}

clean_deep_android_images() {
    # An SDK or emulator root elsewhere has its own references; only the
    # default pair is judged.
    [[ -z "${ANDROID_AVD_HOME:-}" && -z "${ANDROID_USER_HOME:-}" && -z "${ANDROID_EMULATOR_HOME:-}" ]] || return 0
    local sdk="$HOME/Library/Android/sdk"
    local root="$sdk/system-images"
    [[ -d "$root" && ! -L "$root" ]] || return 0

    local state=0
    _deep_android_process_state || state=$?
    if [[ $state -ne 1 ]]; then
        debug_log "Android system images kept: Android tools are running or unknown"
        return 0
    fi

    local references
    if ! references=$(_deep_avd_image_references); then
        debug_log "Android system images kept: an emulator configuration could not be read"
        return 0
    fi

    local image relative reference used
    local -a targets=()
    while IFS= read -r -d '' image; do
        relative="${image#"$sdk/"}"
        used=false
        while IFS= read -r reference; do
            # A reference may be absolute, or name the image by its SDK path.
            [[ "$reference" == "$relative" || "$reference" == */"$relative" ]] && used=true
        done <<< "$references"
        [[ "$used" == "false" ]] && targets+=("$image")
    done < <(command find "$root" -mindepth 3 -maxdepth 3 -type d -mtime "+$MOLE_DEEP_IMAGE_AGE_DAYS" -print0 2> /dev/null)
    [[ ${#targets[@]} -gt 0 ]] || return 0
    safe_clean "${targets[@]}" "Android system images without an emulator"
}

# --- claude-mem observer transcripts ---------------------------------------

# claude-mem runs a second Claude that writes memories to its own database.
# Claude Code keeps a transcript of that helper too, and it grows by gigabytes.
# should_protect_path keeps every Claude transcript; it lets these through only
# while this function runs.
clean_deep_observer_transcripts() {
    local folder file
    local -a targets=()
    for folder in "$HOME/.claude/projects"/*--claude-mem-observer-sessions; do
        [[ -d "$folder" && ! -L "$folder" ]] || continue
        while IFS= read -r -d '' file; do
            targets+=("$file")
        done < <(command find "$folder" -mindepth 1 -maxdepth 1 -type f -name '*.jsonl' \
            -mtime "+$MOLE_DEEP_OBSERVER_AGE_DAYS" -print0 2> /dev/null)
    done
    [[ ${#targets[@]} -gt 0 ]] || return 0
    local rc=0
    _MOLE_DEEP_OBSERVER_CLEANUP=true
    safe_clean "${targets[@]}" "claude-mem observer transcripts" || rc=$?
    _MOLE_DEEP_OBSERVER_CLEANUP=false
    return "$rc"
}

# --- Merged worktrees -------------------------------------------------------

_DEEP_GIT=""

# Apple's git shim opens an installer when the tools are absent, so the real
# binary is resolved the way purge_shared.sh does.
_deep_resolve_git() {
    local git_bin developer_dir
    git_bin=$(command -v git) || return 1
    if [[ "$git_bin" == /usr/bin/git || "$git_bin" -ef /usr/bin/git ]]; then
        developer_dir=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/bin/xcode-select -p 2> /dev/null) || return 1
        git_bin="$developer_dir/usr/bin/git"
    fi
    [[ "$git_bin" == /* && -x "$git_bin" ]] || return 1
    _DEEP_GIT="$git_bin"
}

_deep_git() {
    run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" \
        env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE GIT_OPTIONAL_LOCKS=0 \
        "$_DEEP_GIT" -c core.fsmonitor=false "$@" 2> /dev/null
}

# True when the remote already holds this commit as merged work: the default
# branch contains it, or a merged pull request ended on exactly this commit.
# A squash merge leaves only the second kind of evidence.
_deep_commit_is_merged() {
    local worktree="$1" head="$2" branch="$3" default_ref
    default_ref=$(_deep_git -C "$worktree" symbolic-ref -q refs/remotes/origin/HEAD) || default_ref=""
    if [[ -n "$default_ref" ]] && _deep_git -C "$worktree" merge-base --is-ancestor "$head" "$default_ref"; then
        return 0
    fi
    [[ -n "$branch" ]] || return 1
    command -v gh > /dev/null 2>&1 || return 1
    local heads
    heads=$(cd "$worktree" && GH_PROMPT_DISABLED=1 run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" \
        gh pr list --state merged --head "$branch" --json headRefOid --jq '.[].headRefOid' 2> /dev/null) || return 1
    [[ $'\n'"$heads"$'\n' == *$'\n'"$head"$'\n'* ]]
}

# Prints why a worktree stays; prints nothing when it can go.
_deep_worktree_blocker() {
    local main_checkout="$1" worktree="$2" head="$3" branch="$4" busy_folders="$5"
    local git_dir recent status line entry

    case $'\n'"$busy_folders"$'\n' in
        *$'\n'"$worktree"$'\n'* | *$'\n'"$worktree/"*)
            echo "in use"
            return 0
            ;;
    esac
    git_dir=$(_deep_git -C "$worktree" rev-parse --absolute-git-dir) || {
        echo "unreadable"
        return 0
    }
    # git never removes a worktree whose submodules were checked out.
    [[ ! -d "$git_dir/modules" ]] || {
        echo "has submodules"
        return 0
    }
    # A worktree made today sits on the default branch and looks merged.
    recent=$(command find "$worktree" "$git_dir/HEAD" "$git_dir/logs/HEAD" -maxdepth 0 \
        -mtime "-$MOLE_DEEP_WORKTREE_AGE_DAYS" -print 2> /dev/null | head -1) || recent="unknown"
    [[ -z "$recent" ]] || {
        echo "active in the last $MOLE_DEEP_WORKTREE_AGE_DAYS days"
        return 0
    }
    status=$(_deep_git -C "$worktree" -c core.quotePath=false status --porcelain --ignored --untracked-files=normal) || {
        echo "unreadable"
        return 0
    }
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$line" != '!! '* ]]; then
            echo "uncommitted work"
            return 0
        fi
        entry="${line#'!! '}"
        _deep_ignored_entry_is_rebuildable "$entry" && continue
        # A copy of the main checkout's own file (.env) is not the only one.
        [[ -f "$worktree/$entry" && ! -L "$worktree/$entry" ]] &&
            cmp -s "$worktree/$entry" "$main_checkout/$entry" && continue
        echo "local file $entry"
        return 0
    done <<< "$status"
    _deep_commit_is_merged "$worktree" "$head" "$branch" || echo "not merged"
}

_deep_clean_worktree() {
    local main_checkout="$1" worktree="$2" head="$3" branch="$4" busy_folders="$5"
    local blocker
    [[ -d "$worktree" && ! -L "$worktree" && "$worktree" == "$HOME"/* ]] || return 0
    blocker=$(_deep_worktree_blocker "$main_checkout" "$worktree" "$head" "$branch" "$busy_folders")
    if [[ -n "$blocker" ]]; then
        debug_log "Worktree kept ($blocker): $worktree"
        return 0
    fi
    # Without --force, git itself refuses a worktree that changed meanwhile.
    # The branch stays, so `git worktree add` brings the checkout back.
    clean_tool_cache "Merged worktree ${worktree##*/}" "$worktree" \
        run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" "$_DEEP_GIT" -C "$main_checkout" worktree remove "$worktree"
}

clean_deep_merged_worktrees() {
    _deep_resolve_git || return 0
    local lsof_output busy_folders
    # Exit 1 only says that some process could not be read. No output at all
    # is no evidence, so nothing is removed.
    lsof_output=$(run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" /usr/sbin/lsof -w -d cwd -Fn 2> /dev/null) || true
    busy_folders=$(sed -n 's/^n//p' <<< "$lsof_output")
    [[ -n "$busy_folders" ]] || return 0

    local repository listing line main_checkout worktree head branch locked
    while IFS= read -r repository; do
        listing=$(_deep_git -C "$repository" worktree list --porcelain) || continue
        main_checkout="" worktree="" head="" branch="" locked=false
        while IFS= read -r line; do
            case "$line" in
                "worktree "*) worktree="${line#worktree }" ;;
                "HEAD "*) head="${line#HEAD }" ;;
                "branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
                locked*) locked=true ;;
                "")
                    # The first record is the main checkout.
                    if [[ -z "$main_checkout" ]]; then
                        main_checkout="$worktree"
                    elif [[ "$locked" == "false" && -n "$worktree" && -n "$head" ]]; then
                        _deep_clean_worktree "$main_checkout" "$worktree" "$head" "$branch" "$busy_folders" || return $?
                    fi
                    worktree="" head="" branch="" locked=false
                    ;;
            esac
        done <<< "$listing"$'\n'
    done < <(mole_agent_recorded_repositories)
}

clean_deep_developer_data() {
    stop_section_spinner
    _run_developer_cleanup_step clean_deep_merged_worktrees || return $?
    _run_developer_cleanup_step clean_deep_observer_transcripts || return $?
    _run_developer_cleanup_step clean_deep_android_images || return $?
}
