# Quick Start

> **First time?** Read [START_HERE.md](START_HERE.md) before installing. This page is the install steps only.

Install `codex-claude-handoff` into one project and activate it only for the tasks
that should use the Codex -> Claude Code -> Codex review workflow.

## Recommended Workspace: VS Code

Open the same project folder in VS Code and use Codex and Claude Code from that shared
workspace. The protocol coordinates the tools through local files such as
`AI_HANDOFF.md` and `NEXT_TURN.md`; it is not a native VS Code extension or a hidden
background chat bridge. The integrated terminal is useful for the bounded helper
commands, while window turns can follow the prompt copied from `NEXT_TURN.md`.

## Before you start

Install Git, Node.js, Codex Desktop, and use a Claude account that can run Claude
Code. Your target project should be a Git repository with a clean baseline commit.

Claude Code requires a one-time sign-in on a new computer:

```powershell
npx.cmd --yes @anthropic-ai/claude-code
```

Complete the browser sign-in, then close Claude Code. You do not need to open it
manually for normal handoff tasks after that.

## Install the public beta Skill

From the Git project where you want to use the workflow, run:

```powershell
npx skills add siglernir-ai/codex-claude-handoff --skill codex-claude-handoff --agent codex claude-code --copy
```

Then open Codex in that project, enter `/skills`, select `codex-claude-handoff`,
and ask it to set up the handoff protocol. The Skill requests approval before it
copies the bundled project files. Its setup does not download or execute additional
remote code.

After setup, review and commit the installed project-local files. Include
`skills-lock.json` when the `skills` CLI created it:

```powershell
git add .agents .ai .claude scripts .gitignore COMMANDS.md skills-lock.json
git commit -m "Install codex-claude-handoff v3.20.2"
```

## Windows alternative: install the pinned release

Open PowerShell in the project folder and paste this one command. The installer
uses the current folder automatically; do not enter or edit a project path:

```powershell
$setup = Join-Path $env:TEMP "codex-claude-handoff-setup.ps1"; Invoke-WebRequest "https://raw.githubusercontent.com/siglernir-ai/codex-claude-handoff/v3.20.2/bootstrap.ps1" -OutFile $setup; powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup
```

The default install is **opt-in**. It does not add root `AGENTS.md` or `CLAUDE.md`
files and does not change normal Codex behavior.

## First setup: choose the players and the Master

A new install does not choose for you (since v3.18.0). At the end of the install a small
window asks which tools work on the project and which one is the Master. Until that is
saved, every work command stops with exit code 14 and tells you to run:

```powershell
.\scripts\handoff.ps1 setup
```

No window (a script, an agent, macOS/Linux)? Pass the choice as flags. With two players
the Master's tool implements and the other tool reviews; with one player it does both and
reviews in a separate read-only run, which is weaker than two vendors.
Examples only, for a user who chose both tools. An agent must ask the user which players and
which Master; it never chooses for them.
```powershell
.\scripts\handoff.ps1 setup -Players "Claude Code,Codex" -Master "Claude Code" -Yes
bash scripts/handoff.sh setup --players "Claude Code,Codex" --master "Codex" --yes
```

The installers accept the same choice up front: `bootstrap.ps1` / `install.ps1 -Players
"<tools>" -Master "<tool>"` (add `-NoSetupWindow` to skip the window) and
`install.sh --players ... --master ...`. An agent that installs the protocol asks you
which players and which Master; it never chooses for you.

Commit the installed project-local files before starting real work:

```powershell
git add .agents .ai .claude scripts .gitignore COMMANDS.md
git commit -m "Install codex-claude-handoff v3.20.2"
```

Check the installation:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 doctor
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 doctor -CheckUpdates
```

Inspect model routing without running an AI turn:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 models
```

The Master selects a stable capability profile (`economy`, `cheap_readonly`,
`standard`, or `high_reasoning`). All profiles safely inherit the current Claude
Code and Codex defaults until you optionally map them, either with
`HANDOFF_CLAUDE_MODEL_<PROFILE>` and `HANDOFF_CODEX_MODEL_<PROFILE>` environment
variables or in `.ai/skills/codex-claude-handoff/MODEL_ROUTING.json`. For Codex you can
map a reasoning effort instead of a model name (`HANDOFF_CODEX_EFFORT_<PROFILE>`), which
stays valid when models change. Future model
changes then require one local mapping update instead of a Skill rewrite.
`NEXT_TURN.md` names the model for each turn; when it changes, open a new window.

## What to type

`COMMANDS.md` in the project folder starts with the five commands for daily use:
`work`, `start "<request>"`, `roles -Window`, `stop` and `doctor`. Every other command
follows, one line each. On Windows, double-click `HANDOFF.cmd` in the project folder to
open the roles window (it opens the setup picker first while setup is pending). It is
gitignored; `install.ps1 -NoLauncher` skips it, and `install.ps1 -VsCodeTask` adds a VS Code
task that runs it when the folder opens, if `.vscode/tasks.json` does not exist yet.

## Use it for one task

Open the target project in Codex Desktop. Enter `/skills`, select
`codex-claude-handoff`, and then describe the task:

```text
Fix the login form validation and run the full protocol. Stop before commit.
```

That explicit skill selection is the activation boundary. If you do not select or
mention the skill, Codex works normally in the project.

The workflow may analyze, call Claude Code as Implementer, review with Codex, and run
safe local tests. `handoff.ps1 verify` runs the project's `typecheck`, `test` and `build`
scripts from `package.json` and records the result in `VERIFY_LAST.json`, bound to the
working tree; `work` shows it. It reports and does not block, and a project without those
scripts (a Python project, for example) gets NO CHECKS. It stops before commit, push, tag, release, deploy, database work,
or secret changes until the user explicitly authorizes the relevant action.

A task that touches secrets, a database, auth or payments is `critical` (since v3.20.1):
it gets two reviews through `review-run`, the code review and then a security review,
and the commit waits for both. `work` and `status` show the level and why. Raise any
other task to `critical` with `.\scripts\handoff.ps1 preset -Set critical`, or with the
`change` button in the roles window.

For a small change you will check yourself, `.\scripts\handoff.ps1 preset -Set quick`
(since v3.20.2): at most 5 changed files and never a sensitive one. No Reviewer runs; after
the Implementer, the Verifier runs, and you read the diff and commit; `commit-approved`
runs the checks again and commits only if they pass. The command asks you to type `quick`
and refuses `-Yes`, so an agent cannot set it for you in the usual way.

## Optional: switch roles

Since v3.15.0 one validated command changes a role and records the swap:

```powershell
.\scripts\handoff.ps1 roles                                  # show who holds each role
.\scripts\handoff.ps1 roles -SetRole Master -SetTool claude-code
.\scripts\handoff.ps1 roles -Window                          # floating role indicator (Windows)
```

The Reviewer cannot also be the Implementer, and a swap is refused while a turn is
running. If you have only one of the two tools, declare a fresh-context review:

```powershell
.\scripts\handoff.ps1 roles -ReviewIndependence fresh-context
```

The same tool may then hold every role. It reviews in a separate read-only run that the
harness starts (`review-run`, then `review-apply`), and commit and release accept only
that verdict. This is a weaker check than a second vendor's review; two tools remain the
recommended setup. Every later turn checks the current binding again and stops if the handoff
still contains the old assignment.

## Optional always-on mode

Only project owners who want every Codex/Claude session routed through the protocol
should install root instructions:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -AlwaysOn
```

`-AlwaysOn` is not the default because it changes agent behavior for the entire
project.

## Updating an installed copy

Download the newer pinned bootstrap script and run it with `-Force`. In opt-in mode,
this refreshes only managed protocol files and leaves project root instructions,
`AI_HANDOFF.md`, `AI_SEQUENCE.md`, and the current role binding intact.

Projects upgraded from v3.1.7 or older may still contain the bundled always-on
`AGENTS.md` and `CLAUDE.md`. Migrate them only when those files were not customized:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup -Force -DisableAlwaysOn
```

The migration compares both root files to the bundled templates before removal. It
fails safely instead of deleting customized project instructions.

## Local clone alternative

Users who prefer to inspect the package before running it can clone the tag and run
the local installer:

```powershell
git clone --branch v3.20.2 --single-branch https://github.com/siglernir-ai/codex-claude-handoff.git C:\Tools\codex-claude-handoff
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Tools\codex-claude-handoff\install.ps1 -Project C:\Projects\MY_PROJECT
```

## skills.sh / skills CLI

v3.20.2 packages a self-contained public beta Skill. From a clean Git project, run:

```powershell
npx skills add siglernir-ai/codex-claude-handoff --skill codex-claude-handoff --copy
```

Then open Codex, select `codex-claude-handoff` through `/skills`, and ask it to set
up the project. The Skill explains the local changes and requests approval before
running its bundled offline installer. It downloads no additional code and runs no
Git commit, push, tag, release, deploy, database, or secret action.

After setup, review and commit the stable installed files, run `doctor`, and start
with a small non-production task. The pinned bootstrap command remains the direct
installation alternative.

The skills CLI creates `skills-lock.json`; include it in the reviewed installation
commit together with `.agents`, `.ai`, `.claude`, `scripts`, and `.gitignore`.
