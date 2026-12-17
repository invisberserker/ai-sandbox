# Host Setup (macOS)

Optional — and recommended — Mac-side ergonomics and hardening outside
`~/ai-projects/ai-sandbox`. **Copy** these files outside `~/ai-projects`
rather than symlinking or sourcing directly from the repo, because
`~/ai-projects` is mounted writable into the Lima VM.

## 1. `box` CLI shim (run commands from any directory)

Install `bin/box` to `~/.dev/box` (`~/.dev` is already on your `PATH`; to
move it later, move that single file to any directory on `PATH`, or set
`AI_SANDBOX_DIR` if the repo lives elsewhere):

```bash
mkdir -p ~/.dev
install -m 0755 ~/ai-projects/ai-sandbox/bin/box ~/.dev/box
```

Now `box ls`, `box new my-app`, `box up my-app-dsh`, `box attach my-app`,
`box rollback my-app`, etc. work from any working directory without
changing global `just` defaults.

> [!CAUTION]
> **Never sandbox `ai-sandbox` itself** (`box up ai-sandbox` /
> `box shell ai-sandbox`). Agents inside `/workspace` would have write
> access to `Justfile` and `scripts/`, which `box` / `just` executes
> directly on your Mac.

## 2. Zsh tab completion for `box`

Copy the completion file outside `~/ai-projects`:

```bash
mkdir -p ~/.zfunc
cp ~/ai-projects/ai-sandbox/completions/_box ~/.zfunc/_box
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
cp ~/ai-projects/ai-sandbox/host/ai-git-guard.zsh ~/.config/zsh/ai-git-guard.zsh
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
cp ~/ai-projects/ai-sandbox/host/ai-sandbox.gitconfig ~/.config/git/ai-sandbox.gitconfig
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
refresh the installed copies outside `~/ai-projects`:

```bash
install -m 0755 ~/ai-projects/ai-sandbox/bin/box ~/.dev/box && \
  cp ~/ai-projects/ai-sandbox/completions/_box ~/.zfunc/_box && \
  cp ~/ai-projects/ai-sandbox/host/ai-git-guard.zsh ~/.config/zsh/ai-git-guard.zsh && \
  cp ~/ai-projects/ai-sandbox/host/ai-sandbox.gitconfig ~/.config/git/ai-sandbox.gitconfig
```

## 6. Migration checklist (upgrading an existing install)

Run these once after checking out the hardened configuration:

1. **Update VM mounts and re-seed RAM secrets:**
   ```bash
   box vm-up
   ```
   Answer `y` when prompted to apply the updated Lima mounts (adds
   `~/.config/ai-sandbox-projects → /mnt/sandbox-cfg:ro` and drops
   `/mnt/secrets`; restarts the VM while preserving your Docker volumes).
2. **Migrate each existing project's `.sandbox.env` / `.ai.env` and generate phantom tokens:**
   ```bash
   box new <project>
   ```
3. **Reload the gateway & Web UI proxy Caddyfiles and verify:**
   ```bash
   box gateway-reload
   box verify
   ```
   (`gateway-reload` also installs and enables `ai-webui.service` on existing VMs.)
4. **Confirm secret permissions on the Mac:**
   ```bash
   chmod 600 ~/.ai-secrets/ai-gateway.env
   ```
5. *(Optional)* Remove any leftover on-disk VM secrets copy if you have
   not run `seed-secrets` yet (`box vm-up` already runs it):
   ```bash
   limactl shell ai-box -- sudo rm -f /etc/ai-gateway/secrets.env
   ```
