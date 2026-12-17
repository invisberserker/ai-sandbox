# Host Setup (macOS)

Optional — and recommended — Mac-side ergonomics and hardening outside
`~/ai-projects`. **Copy** these files outside `~/ai-projects` rather than
symlinking or sourcing directly from a writable project tree.

## 1. `box` CLI shim (run commands from any directory)

Install `bin/box` to `~/.dev/box` (`~/.dev` is already on your `PATH`; it
automatically prefers `~/oss/ai-sandbox` when present and falls back to
`~/ai-projects/ai-sandbox`, or set `AI_SANDBOX_DIR` if the repo lives
elsewhere):

```bash
mkdir -p ~/.dev
install -m 0755 ~/oss/ai-sandbox/bin/box ~/.dev/box
```

Now `box ls`, `box new my-app`, `box up my-app-dsh`, `box attach my-app`,
`box open my-app-ch`, `box rollback my-app`, etc. work from any working
directory (and infer `<project>` automatically when run inside
`~/ai-projects/<project>`).

> [!CAUTION]
> **Never sandbox the live `ai-sandbox` control repo** (`box new`/`up`/`shell`
> refuse if the target resolves to it). Keep the live repo outside
> `~/ai-projects` (e.g. `~/oss/ai-sandbox`, mounted read-only into the VM
> at `/mnt/ai-sandbox-repo`), and iterate on `ai-sandbox` safely in a
> separate clone at `~/ai-projects/ai-sandbox-dev`.

## 1b. Relocate the live repo outside `~/ai-projects` (recommended)

If your checkout currently lives at `~/ai-projects/ai-sandbox`:

```bash
mkdir -p ~/oss
mv ~/ai-projects/ai-sandbox ~/oss/ai-sandbox
# Refresh ~/.dev/box (now auto-detects ~/oss/ai-sandbox) and update VM mounts:
install -m 0755 ~/oss/ai-sandbox/bin/box ~/.dev/box
box vm-up              # prompts y/N to mount ~/oss/ai-sandbox at /mnt/ai-sandbox-repo:ro
box status --sync      # sync completions + host git guard copies

# Optional: clone a separate working tree if you use sandboxed agents on ai-sandbox itself:
git clone ~/oss/ai-sandbox ~/ai-projects/ai-sandbox-dev
box new ai-sandbox-dev
```

## 2. Zsh tab completion for `box`

Copy the completion file outside `~/ai-projects`:

```bash
mkdir -p ~/.zfunc
cp ~/oss/ai-sandbox/completions/_box ~/.zfunc/_box
```

Add to `~/.zshrc` **before** `compinit` (and include `autoload -Uz
compinit && compinit` if your `~/.zshrc` does not already run it):

```zsh
fpath=(~/.zfunc $fpath)
autoload -Uz compinit && compinit
```

Rebuild the zsh completion cache:

```bash
rm -f ~/.zcompdump* && exec zsh
```

## 3. Mac-side `git` guard (protects against `.git/hooks` & `.git/config` tampering)

Sandboxes write to `/workspace/.git`, so a compromised or misconfigured
agent could drop `.git/hooks/*`, set `core.sshCommand`/`core.fsmonitor`/
`diff.external`/`filter.*`/`alias.*`, override repo-local
`user.name`/`user.email`, tamper with `remote.*.pushurl`, or leave
embedded HTTP(S) credentials in `remote.*.url`. Copy
`host/ai-git-guard.zsh` outside `~/ai-projects`:

```bash
mkdir -p ~/.config/zsh
cp ~/oss/ai-sandbox/host/ai-git-guard.zsh ~/.config/zsh/ai-git-guard.zsh
```

Append to `~/.zshrc`:

```zsh
source ~/.config/zsh/ai-git-guard.zsh
```

When your shell is inside `~/ai-projects/*`, `git` automatically inspects
`.git/config` (and `config.worktree`) against a safe key allowlist before
running, and passes `-c core.hooksPath=/dev/null -c core.fsmonitor=false
-c core.sshCommand=ssh` on the command line. Agents inside the sandbox
still keep full normal `git` access (including `git config --local
user.name` and `git push -u`). Benign IDE/CLI metadata keys
(`branch.*.vscode-merge-base`, `branch.*.github-pr-*`,
`remote.*.gh-resolved`) are allowed by default, and you can extend the
allowlist via `AI_GIT_GUARD_ALLOW` in `~/.zshrc` if another safe IDE
key appears.

## 4. Global `~/.gitconfig` `includeIf` (for macOS GUI Git clients / IDEs)

GUI Git clients and IDEs do not invoke your zsh `git()` wrapper. As a
belt-and-suspenders guard, copy `host/ai-sandbox.gitconfig`:

```bash
mkdir -p ~/.config/git
cp ~/oss/ai-sandbox/host/ai-sandbox.gitconfig ~/.config/git/ai-sandbox.gitconfig
```

Append at the **END** of `~/.gitconfig` (so it overrides earlier global
settings):

```ini
[includeIf "gitdir:~/ai-projects/"]
	path = ~/.config/git/ai-sandbox.gitconfig
```

Caveat: in Git precedence, repo-local `.git/config` still overrides
`[includeIf]` settings — which is why `ai-git-guard.zsh` above remains
the primary CLI protection.

## 5. Refreshing host copies after `git pull`

Whenever you pull updates to `bin/box`, `completions/_box`, or `host/*`,
check for drift and refresh the installed copies outside `~/ai-projects` in one step:

```bash
box status --sync
```

(`box status` compares sha256 checksums for all four host copies and checks
Time Machine exclusions on `~/.lima` and `~/.ai-snapshots`; `--sync` shows
`diff -u` and prompts before overwriting each file. Note: `box vm-up`
automatically prompts to migrate older Lima VM mounts.)
