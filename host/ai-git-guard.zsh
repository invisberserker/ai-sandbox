# =============================================================================
# ai-git-guard.zsh — protect macOS from tampered .git/hooks & .git/config
# =============================================================================
# Copy OUTSIDE ~/ai-projects (e.g. ~/.config/zsh/ai-git-guard.zsh) and source
# from ~/.zshrc (see docs/HOST-SETUP.md). Do NOT source directly from inside
# ~/ai-projects/ai-sandbox, which is writable by the Lima VM.
#
# Limits (deliberate trade-offs):
# - Only intercepts `git` when $PWD resolves inside ~/ai-projects/ (or
#   $AI_PROJECTS_DIR); `git -C ~/ai-projects/foo ...` run from outside is not
#   guarded.
# - `command git ...` bypasses this guard intentionally when you need to
#   inspect or clean a flagged repo.
# - Mac-side repo hooks (husky, pre-commit, etc.) are disabled inside
#   ai-projects on purpose — run hooks inside the sandbox instead.
# =============================================================================

git() {
    local root="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
    local pwd_abs="${PWD:A}"
    local root_abs="${root:A}"

    if [[ "${pwd_abs}/" != "${root_abs}/"* ]]; then
        command git "$@"
        return $?
    fi

    local gdir
    gdir="$(command git -c core.fsmonitor=false -c core.hooksPath=/dev/null rev-parse --git-common-dir 2>/dev/null || true)"
    if [[ -n "$gdir" ]]; then
        setopt localoptions nocasematch
        # Block local user.name/user.email (so sandbox agent identity never
        # leaks into Mac-side commits), pushurl/push/pushremote overrides, and
        # any hook/command keys (core.sshCommand, core.fsmonitor, diff.*, etc.).
        local allow_re='^(core\.(repositoryformatversion|filemode|bare|logallrefupdates|ignorecase|precomposeunicode|symlinks|autocrlf|eol|safecrlf)|remote\..+\.(url|fetch|tagopt|prune|mirror|gh-resolved)|branch\..+\.(remote|merge|rebase|description|vscode-merge-base|github-pr-[a-z0-9-]+)|init\.defaultbranch|pull\.(rebase|ff)|push\.(default|autosetupremote)|fetch\.prune|extensions\.(objectformat|worktreeconfig)|submodule\..+\.(url|active|branch))$'

        local cfg f k
        local -a bad=()
        local -a bad_urls=()
        for cfg in "$gdir/config" "$gdir/config.worktree"; do
            [[ -f "$cfg" ]] || continue
            local keys
            if ! keys="$(command git config --file "$cfg" --no-includes --name-only --list 2>/dev/null)"; then
                print -u2 "ai-git-guard: failed to parse $cfg (refusing to run git)"
                return 1
            fi
            while IFS= read -r k; do
                [[ -n "$k" ]] || continue
                if [[ "$k" =~ $allow_re ]]; then
                    continue
                fi
                if [[ -n "${AI_GIT_GUARD_ALLOW:-}" && "$k" =~ $AI_GIT_GUARD_ALLOW ]]; then
                    continue
                fi
                bad+=("${cfg}:${k}")
            done <<< "$keys"

            local entry ukey uval
            while IFS= read -r entry; do
                [[ -n "$entry" ]] || continue
                ukey="${entry%% *}"
                uval="${entry#* }"
                if [[ "$ukey" =~ ^(remote|submodule)\..+\.url$ ]] && [[ "$uval" =~ ^https?://[^/@]+@ ]]; then
                    bad_urls+=("${cfg}:${ukey}")
                fi
            done < <(command git config --file "$cfg" --no-includes --list 2>/dev/null | sed 's/=/ /' || true)
        done

        if (( ${#bad} > 0 )); then
            print -u2 "ai-git-guard: blocked potentially unsafe or agent-polluted local git config key(s):"
            local item file key
            for item in "${bad[@]}"; do
                file="${item%%:*}"
                key="${item#*:}"
                print -u2 "  - $key (in $file)"
                print -u2 "    remove with: command git config --file ${(q)file} --unset-all ${(q)key}"
            done
            print -u2 "  (if a key is benign IDE metadata, you can also allow it via AI_GIT_GUARD_ALLOW in ~/.zshrc)"
            return 1
        fi

        if (( ${#bad_urls} > 0 )); then
            print -u2 "ai-git-guard: blocked remote URL with embedded HTTP(S) credentials:"
            local item file key
            for item in "${bad_urls[@]}"; do
                file="${item%%:*}"
                key="${item#*:}"
                print -u2 "  - $key (in $file)"
                print -u2 "    clean with: command git config --file ${(q)file} --get ${(q)key}"
            done
            return 1
        fi
    fi

    command git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.sshCommand=ssh "$@"
}
