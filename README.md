# Codex-Claude Handoff

**One drives. One challenges. Neither ships alone.**

An open-source Agent Skill that turns **Codex** and **Claude Code** into an
accountable engineering pair on the same Git task.

[![skills.sh](https://skills.sh/b/siglernir-ai/codex-claude-handoff)](https://skills.sh/siglernir-ai/codex-claude-handoff)

The handoff is only the transport. The value is separation of duties: Codex routes
and scopes the task, Claude Code investigates or implements it, Codex independently
challenges and reviews the result, and the user approves sensitive actions. Durable
local state replaces repeated context copying while exact-scope and fail-closed
checks keep the workflow inspectable.

The core promise is bounded collaboration, not a magical private chat between
models. A blocked review can return the exact approved scope to the Implementer for
another pass, while scoped question and re-gating states let either role challenge
assumptions without silently guessing. Automated turns have explicit turn, time,
and budget limits; general question dialogue still advances through explicit turns.

> **New here? Read [START_HERE.md](START_HERE.md) first** - what this is, what it refuses to do, and why it blocks you.

> **Current release: v3.20.2 public beta.** The project-local skill is opt-in by default. Selecting
> `codex-claude-handoff` through `/skills` activates the bounded Codex -> Claude Code -> Codex
> review workflow. Ordinary Codex requests remain ordinary unless the project owner
> explicitly installs the optional always-on root instructions.

## What Makes It Different

- **One accountable task, not two disconnected answers.** Both agents work from
  the same durable state, scope, decisions, and evidence in the Git project.
- **One implements; another challenges.** The Reviewer never shares a context with
  the Implementer and can reject the work instead of merely commenting on it. By
  default it is a different tool; a project with only one tool can declare
  `fresh-context` review instead (see [Review independence](#review-independence)).
- **Review and correction, not parallel answers.** A rejection can route the exact
  approved scope back to the Implementer and continue within bounded limits.
- **Configurable roles.** Codex and Claude Code can exchange responsibilities with
  explicit user approval; automation depends on the verified adapter available for
  the selected binding.
- **Durable project state.** Task status, decisions, changed-file scope,
  verification, and execution evidence remain available across CLI and window
  turns.
- **Fail-closed safety.** Scope mismatches, stale actors, no-progress turns,
  timeouts, and malformed verdicts stop instead of being reported as success.
- **Human approval gates.** Commit, push, tag, release, deploy, database, secret,
  and role-swap actions remain under user control.

| Common pattern | Primary job | What this Skill adds |
|---|---|---|
| Session handoff | Preserve context for the next session | One live task with explicit ownership, review, and correction |
| Parallel multi-model answers | Compare independent responses | Shared task state and a single accountable result |
| One agent with a review prompt | Ask the same agent stack to critique output | A different bound tool must review the Implementer's exact scope |
| Unattended agent loop | Continue until the system decides it is done | Bounded turns, fail-closed stops, and human authority over sensitive actions |

The project does not claim to have invented multi-agent dialogue. Its value is the
specific, inspectable combination of cross-vendor agents, durable Git-local state,
separation of duties, bounded correction, exact-scope checks, and human approval.

## Quick Start / Daily Use

Install the public beta Skill into a Git project for both Codex and Claude Code:

```powershell
npx skills add siglernir-ai/codex-claude-handoff --skill codex-claude-handoff --agent codex claude-code --copy
```

Open Codex in that project, enter `/skills`, select `codex-claude-handoff`, and ask
it to set up the handoff protocol. The Skill explains the local files it will copy
and asks for approval before running its bundled offline setup.

As a direct Windows alternative, open PowerShell in the project folder and run the
pinned bootstrap command below. It uses the current folder automatically:

```powershell
$setup = Join-Path $env:TEMP "codex-claude-handoff-setup.ps1"; Invoke-WebRequest "https://raw.githubusercontent.com/siglernir-ai/codex-claude-handoff/v3.20.2/bootstrap.ps1" -OutFile $setup; powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup
```

Then verify the local install from the same PowerShell window:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 doctor
```

**First setup (since v3.18.0).** A new install does not pick the tools for you. Until you
choose the players and the Master, the project is `Setup: pending`: `doctor` and `status`
say NOT CONFIGURED, and every work command stops with exit code 14 and one instruction:

```powershell
.\scripts\handoff.ps1 setup
```

On Windows this opens a small picker; elsewhere, or from a script or an agent, pass the
choice as flags. Two players: the Master's tool implements and the other tool reviews.
One player: that tool holds every role and reviews in a separate read-only run
(`fresh-context`), which is weaker than two vendors. An agent must ask the user which players and which Master; it never chooses for them.
Examples only, for a user who chose two players with Claude Code as Master, and one with Codex:

```powershell
.\scripts\handoff.ps1 setup -Players "Claude Code,Codex" -Master "Claude Code" -Yes
bash scripts/handoff.sh setup --players "Codex" --yes
```

The installers take the same choice for scripted installs: `install.ps1 -Players ... -Master ...`
(also through `bootstrap.ps1`, and `-NoSetupWindow` to skip the picker) and
`install.sh --players ... --master ...`. Upgrading an existing install changes nothing:
a project without a `Setup:` line is configured and keeps its binding.

**What to type (since v3.19.0).** Five commands cover daily use: `work`, `start "<request>"`,
`roles -Window`, `stop` and `doctor`. They are the card at the top of `COMMANDS.md`, which
the installer puts in the project folder with every other command on one line. Running
`handoff.ps1` with no command shows the same five, then `More...`. On Windows the installer
also places `HANDOFF.cmd` there (gitignored; skip it with `-NoLauncher`): double-click it to
open the roles window, or the setup picker first while setup is pending.
`install.ps1 -VsCodeTask` adds a VS Code task that runs it when the folder opens, only if
`.vscode/tasks.json` does not exist yet.

Activate the workflow for one task by entering `/skills`, selecting
`codex-claude-handoff`, and then entering the request:

```text
Describe the task. Run the full protocol and stop before commit.
```

If the skill is not selected or mentioned, Codex works normally. The default install
does not add root `AGENTS.md` or `CLAUDE.md`. Project owners can request the old
project-wide behavior explicitly with `install.ps1 -AlwaysOn`.

For an unmodified v3.1.7-or-older always-on install, use
`install.ps1 -Force -DisableAlwaysOn` to remove only root instructions that still
match the bundled templates. Customized root instructions are never deleted.

`doctor` is a read-only health check for the local protocol install, role binding,
working tree, and CLI prerequisites. Claude Code requires a one-time account sign-in
on each computer; after that, the protocol invokes it automatically.

For the shortest beginner path, see [QUICKSTART.md](QUICKSTART.md). For the mental
model behind the workflow, see [HOW_IT_WORKS.md](HOW_IT_WORKS.md). For internal
rollout guidance, see [PUBLISHING.md](PUBLISHING.md), [SECURITY.md](SECURITY.md),
and [MODEL_GUIDANCE.md](MODEL_GUIDANCE.md). Publication assets and the reproducible
five-minute demo are maintained in [launch/](launch/README.md). Bug reports and
pull requests should follow [CONTRIBUTING.md](CONTRIBUTING.md).

Recent releases added validated role management with a live indicator window and
required actor attribution for every review (v3.15.0), a task plan with named
stops (`AI_SEQUENCE.md`, v3.14.0), database authorization gates (v3.13.x),
background runs with a blocking `wait` (v3.11.x-3.13.0), profile-based model
routing for both tools without hard-coded model names (v3.10.0), and key-file
lockdown with post-turn leak alarms (v3.9.0). The full history is in
[CHANGELOG.md](CHANGELOG.md).

The workflow is supervised, not unattended autonomy: user authorization is still
required for commits, pushes, tags, releases, deploys, database work, secrets,
role swaps, and product decisions.

## Recommended VS Code Workflow

Open the same project folder in VS Code and use Codex and Claude Code from that shared
workspace, whether through their windows, extensions, or the integrated terminal. The
handoff protocol keeps continuity in project-local files such as `AI_HANDOFF.md` and
`NEXT_TURN.md`, so both tools can resume from the same state.

This is a workspace recommendation, not a claim that the skill is a native VS Code
extension. The protocol does not create a hidden chat bridge or unrestricted background
automation. Window turns may still require pasting the prompt from `NEXT_TURN.md`, while
the bounded CLI adapters can automate only the states listed in `ADAPTERS.md`.

## Concept

The protocol is organized around three roles, bound to concrete tools in `.ai/roles/ROLE_ASSIGNMENT.md`:

- **Master** acts as advisor, architect, task writer, and decision router.
- **Implementer** acts as the implementation agent (and a read-only repo-local partner during investigation/planning).
- **Reviewer** independently reviews implementation against approved scope.
- The user remains the approval point.

Which tool holds each role is what `handoff.ps1 setup` recorded (since v3.18.0 a new install has no default; read `.ai/roles/ROLE_ASSIGNMENT.md`). Roles can be reassigned with user approval without rewriting the protocol. All roles coordinate through a shared file: `AI_HANDOFF.md`.

### Switching roles

Since v3.15.0 roles are changed with a validated command instead of a hand edit:

```powershell
.\scripts\handoff.ps1 roles                                  # show the current binding
.\scripts\handoff.ps1 roles -SetRole Master -SetTool claude-code
.\scripts\handoff.ps1 roles -Window                          # floating indicator with swap buttons (Windows)
```

The command refuses a swap while a turn is running, refuses any binding that would
make the Reviewer the Implementer (unless the project declared `fresh-context`, below),
moves `Task Actors` with the binding mid-task, and writes the Role Swap History row
itself. Each later turn rereads the role table; stale Task Actors fail closed instead of
silently using the old roles.

### Review independence

The rule is that the Reviewer never shares a context with the Implementer. One line in
`.ai/roles/ROLE_ASSIGNMENT.md` says how that is enforced:

- `Review Independence: separate-tool` (the default, and what an absent line means) -
  the Reviewer is a different tool from the Implementer. This is the setup to prefer.
- `Review Independence: fresh-context` (since v3.17.0) - the same tool may hold both
  roles. It then reviews in a separate read-only run started by the harness
  (`review-run`, then `review-apply`), never in the window that did the work.

Change it with `.\scripts\handoff.ps1 roles -ReviewIndependence fresh-context` (or
`separate-tool`). The command is refused while a turn runs, refuses `separate-tool` while
one tool holds both roles, and records the change in the Role Swap History. Any other
value, or a second line, blocks every role-dependent command; the key and value are read
without regard to letter case, and `roles -ReviewIndependence <value>` repairs a bad line
when it is the only problem.

When one tool holds both roles, `commit-check`, `commit-approved` and `release-check`
accept only a verdict the harness produced: an APPROVED `REVIEW_LAST.md` for the current
task, unchanged since `review-run` captured it, applied by `review-apply`, with the
reviewed files byte-for-byte the files `review-run` hashed. A `REVIEW_DONE` typed into a
chat window is refused. `roles`, `doctor`, `work`, `status`, the review plan,
`commit-check` and `NEXT_TURN.md` each say so in one line.

Be clear about what this is. A single-vendor review is a weaker check than a review by a
second vendor: the same model family tends to miss the same things. The harness check
stops a manual review from passing as a harness review; it is not a cryptographic proof,
and something with write access to the project could forge the local files it reads. Two
tools remain the recommended setup.

## Protocol Method

Since v0.18.0 the operating method is formally specified in
`.ai/skills/codex-claude-handoff/PROTOCOL_METHOD.md`. The method has one per-task core
(the handoff cycle above) and two coordination views over it: a sequence layer
(multi-task ordering, owned by the Master as "Sequence Owner" - a duty, not a fourth
role) and lifecycle labels (Specification, Architecture, Release, and so on) that map
onto existing states and gates. The specification adds no new states, roles, or
automation - it exists so every tool reads one method instead of inferring it from
scattered docs.

## Sequence Artifact

Since v0.18.1 the sequence layer has a concrete artifact: `AI_SEQUENCE.md` in the
project root.

- It owns multi-task ordering and progress only: the ordered task list, per-task
  status (`pending`, `active`, `released`), and release checkpoints.
- `AI_HANDOFF.md` remains the execution state for the current task; the active
  sequence task must match the handoff's Current Task.
- The Sequence Owner (a Master duty) updates it - after the user approves a numbered
  plan, when choosing the next task, and after the user approves each release.
- It is local, ignored by Git, and never committed - exactly like `AI_HANDOFF.md`.
  The installer copies a starter template and adds the `.gitignore` rule.

## Adapter Registry

Since v0.19.0, automation capability is resolved through
`.ai/skills/codex-claude-handoff/ADAPTERS.md`.

An adapter record says which role is bound to which tool, whether that role/tool is
callable, which existing states it can automate, the invocation command or manual
instruction, safety limits, stop category when it is not callable, and whether user
authorization is required.

Current local status:

- Implementer bound to Claude Code is callable for `READY_FOR_IMPLEMENTATION` and read-only `NEEDS_INVESTIGATION` through `handoff.ps1 cycle` / `run-next` / `loop`. Since v2.0.0 it runs through a bounded PowerShell process runner with stdout/stderr capture, `-TimeoutSeconds`, and process-tree termination on timeout. Since v3.1.7, automated turns use Claude Code `--safe-mode`; investigation turns additionally fail closed if any non-handoff file changes.
- Since v2.3.0, Claude Code Implementer turns write local continuity captures (CLAUDE_IMPLEMENTER_LAST.md and CLAUDE_IMPLEMENTER.jsonl) and follow CLAUDE_EXECUTION_POLICY.md for dynamic model-policy labels, model relevance reporting, subagent evidence, and CLI/window context reconstruction. These files are gitignored and clean-tree-exempt. Since v2.4.0, automated Claude Code Implementer turns also write sanitized command evidence to `CLAUDE_IMPLEMENTER_COMMAND.md` and `CLAUDE_IMPLEMENTER.jsonl.commands[]`, plus model evidence with source/confidence fields. Since v3.4.0, the Master selects a stable capability profile and the Claude adapter resolves it through environment or project-local `MODEL_ROUTING.json`, passing `--model` only when a concrete local mapping exists and otherwise inheriting the current Claude Code default.
- Master bound to Codex is callable for `NEEDS_ANALYSIS` through explicit
  `handoff.ps1 master-run` + `handoff.ps1 master-apply` commands. Since v2.1.0 the operator
  may also opt this exact turn into one loop session with `loop -IncludeMaster`
  (per-session opt-in, `cycle` never does, `Auto-loop` stays `no`). `master-run` captures a
  routing recommendation to local, gitignored artifacts; `master-apply` consumes it
  fail-closed and edits only `AI_HANDOFF.md`.
  A Codex CLI binary may be discoverable on a machine, and as of v1.1.0 a read-only `codex exec`
  smoke test has been run successfully (read-only sandbox, deterministic JSON output, no git
  change). See the "Automated Master Turn" and "Codex CLI Verification" sections of
  `ADAPTERS.md`.
- Since v1.3.0 the **Reviewer/Codex `READY_FOR_REVIEW` turn is callable end-to-end** via the
  explicit two-step `handoff.ps1 review-run` (read-only Codex capture) + `handoff.ps1
  review-apply` (apply the captured verdict's local `AI_HANDOFF.md` transition, fail-closed).
  Since v1.4.0, the operator may instead opt this exact turn into one loop session with
  `loop -IncludeReviewer`; `cycle` never runs it, and `Auto-loop` remains `no` because every
  loop session requires an explicit opt-in. `review-run` runs no git and never transitions
  `AI_HANDOFF.md`; `review-apply` edits only `AI_HANDOFF.md`. See "Automated Reviewer
  Turn", "Automated Master Turn", "Opt-in Master Loop Integration", and "Opt-in Reviewer
  Loop Integration" in `ADAPTERS.md`.
- Planning and question turns remain manual. Read-only investigation is automated and
  protected by a clean-tree preflight plus a post-turn source-change boundary.
- No adapter may commit, push, tag, deploy, alter databases, change secrets, or
  make product decisions without user authorization.
- Since v0.19.1, the PowerShell release executor can perform the mechanical
  commit/push/tag path only after `REVIEW_DONE`, exact scope checks, pre-release
  checks, and an explicit authorization token from the user.
- Since v0.19.1.1, release audit uses the current task's structured `Task Actors`
  in `AI_HANDOFF.md`, not only the global role binding used for routing/adapters.

Since v3.0.0, `handoff.ps1 doctor` checks the local install read-only and
`handoff.ps1 work` prints the daily workflow view with the exact next action. Since
v2.5.0, `handoff.ps1 user-next` prints the single next user action for the current
state, including the exact guarded `commit-approved` command when a reviewed task
is ready to commit.

Run:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 adapters
```

On macOS/Linux:

```bash
bash scripts/handoff.sh adapters
```

## Files

```text
templates/
  AGENTS.md
  CLAUDE.md
  AI_HANDOFF.md
  AI_SEQUENCE.md
  gitignore-snippet.txt
```

### `AGENTS.md`

Project context plus the Master + Reviewer protocol. Read by the tool that follows the `AGENTS.md` convention (by default Codex), which resolves its role via `.ai/roles/ROLE_ASSIGNMENT.md`.

Use it for:

- project context
- architecture rules
- Master + Reviewer role behavior
- review rules
- coordination flow

### `CLAUDE.md`

Operational entry file for Claude Code. Resolves its role via `.ai/roles/ROLE_ASSIGNMENT.md` (default: Implementer).

Use it for:

- implementation behavior
- scope discipline
- required handoff updates
- verification reporting

### `AI_HANDOFF.md`

Dynamic handoff file between Codex and Claude Code.

Use it for:

- current state
- who acts next
- current task
- changed files
- verification results
- risks and next step

### `AI_SEQUENCE.md`

Local multi-task ordering artifact (since v0.18.1), maintained by the Master as
Sequence Owner.

Use it for:

- the ordered task list of a multi-task sequence
- per-task status (`pending`, `active`, `released`)
- release checkpoints and sequence notes

It is local, ignored by Git, and never committed. Per-task execution state stays in
`AI_HANDOFF.md`.

### `gitignore-snippet.txt`

The `.gitignore` rules that keep the local protocol files out of Git:
`AI_HANDOFF.md`, `NEXT_TURN.md`, `USER_REQUEST.md`, `HANDOFF_LOOP.log`, and
`AI_SEQUENCE.md`.

## Next Step Script

A helper script prints the current handoff state and a ready-to-paste prompt.

Run from your project root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\next-step.ps1
```

On macOS/Linux:

```bash
bash scripts/next-step.sh
```

`--copy-prompt` is not supported in the Bash version; copy the prompt manually. `--prepare-file` is supported.

The script reads `AI_HANDOFF.md` and prints the current `State`, `Waiting For`, and `Current Task`, followed by a recommended prompt based on the current state. Add `-CopyPrompt` to also copy the prompt to the clipboard. The script also prints a warning when the handoff looks inconsistent.

### PrepareFile Mode

Add `-PrepareFile` to write `NEXT_TURN.md` to the project root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\next-step.ps1 -PrepareFile
```

`NEXT_TURN.md` is an entry brief derived from the current `AI_HANDOFF.md` state. It surfaces the actor, action, and `Next Recommended Step` so the target tool can orient before reading the full handoff file.

With `NEXT_TURN.md` written, paste this into the target tool:

```text
Read NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state.
```

`NEXT_TURN.md` does not replace `AI_HANDOFF.md`. The target tool must still read `AI_HANDOFF.md` before acting. `AI_HANDOFF.md` remains the source of truth.

`NEXT_TURN.md` is ephemeral and local - it is always re-generated and must never be committed. The install script adds it to `.gitignore` automatically.

You can combine both flags:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\next-step.ps1 -PrepareFile -CopyPrompt
```

This writes `NEXT_TURN.md` and also copies the tool prompt to your clipboard. `-PrepareFile` prints the short paste to the terminal; `-CopyPrompt` preserves its existing behavior of copying the protocol prompt (`$PromptText`) to the clipboard.

## Handoff Operator

A higher-level helper script with named commands for the daily workflow.

Run from your project root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 <command>
```

On macOS/Linux:

```bash
bash scripts/handoff.sh <command>
```

### `status`

Print the current state, waiting party, task, and commit status in plain English.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 status
```

Example output:

```
State:        REVIEW_DONE
Waiting For:  User
Task:         v0.9.1 - Encoding-safe handoff instructions
Commit:       ALLOWED - the Reviewer attested technical readiness; the remaining step is your commit authorization. Commit only the files listed under Changed Files.
Roles:        Master=Codex, Reviewer=Codex, Implementer=Claude Code
Adapters:     run 'handoff.ps1 adapters' for callable/manual automation status
```

### `doctor`

Run a read-only health check for the local protocol install.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 doctor
```

It reports OK/WARN/INFO lines for the Git repo, `AI_HANDOFF.md` status, installed
protocol version, role assignment, working tree after local coordination
exclusions, `npx`, and Codex CLI availability when the helper can check it. It
does not mutate files, run AI tools, commit, push, tag, deploy, touch databases, or
change secrets. Add `-CheckUpdates` to compare the installed stable version with
the public GitHub release tags. Exit code `10` means the local installation is
incomplete or invalid, `11` means an update is available, and `12` means the
remote version check could not complete.

### `work`

Print the daily workflow view: state, waiting party, current task, and the exact
next action.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 work
```

For tool turns, it points to the standard:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 next -Clip
```

For `REVIEW_DONE / Waiting For: User`, it prints the guarded
`commit-approved` command with the required authorization token.

### `adapters`

Print the current adapter status for each role: bound tool, callable yes/no,
automatable states, manual/non-callable reason, safety limits, stop category, and
next step for enabling more automation.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 adapters
```

On macOS/Linux:

```bash
bash scripts/handoff.sh adapters
```

### `next`

Generate or refresh `NEXT_TURN.md` and print exactly which tool to open and what to paste.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 next
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 next -Clip   # also copies the paste instruction to clipboard
```

### `start "<natural user request>"`

Save your request to the local ignored file `USER_REQUEST.md` and print a ready-made Master entry prompt.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 start "Add better error handling to the AI chat component"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 start "Add better error handling to the AI chat component" -Clip
```

The Master remains the decision router. The prompt tells the Master tool to read `USER_REQUEST.md`, `AI_HANDOFF.md`, and local protocol instructions before routing.

`USER_REQUEST.md` is ephemeral and local - it is never committed. The install script adds it to `.gitignore` automatically.

### `commit-check`

Dry-run the guarded commit plan after Reviewer approval. Never mutates git.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 commit-check -Message "Complete reviewed handoff task"
```

When `State: REVIEW_DONE` and `Waiting For: User`, the command lists the files from `AI_HANDOFF.md` `Changed Files`, compares them to `git status` after excluding local coordination files, and blocks if the two lists do not match. This is the commit-authorization step: the Reviewer has already attested technical readiness, so your part is approving the guarded commit - not re-doing the verification.

### `commit-approved`

Create the reviewed local commit after explicit user authorization. This command runs only `git add -- <approved files>` and `git commit -m <message>`; it never pushes, tags, deploys, touches databases, or handles secrets.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 commit-approved -Message "Complete reviewed handoff task" -Authorize "I_AUTHORIZE_COMMIT"
```

`commit-approved` has the same gates as `commit-check`, then requires the exact token `I_AUTHORIZE_COMMIT`. It commits only the files listed under `Changed Files` and refuses if the actual task Reviewer and Implementer are missing, ambiguous, or the same tool - unless `Review Independence: fresh-context` is declared, in which case one tool in both roles is accepted only with the harness verdict described under [Review independence](#review-independence).

### `release-check` and `release`

Dry-run or execute the guarded release path after Reviewer approval.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 release-check -Version v0.19.1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 release -Version v0.19.1 -Message "feat: add authorized release executor" -Authorize "I_AUTHORIZE_RELEASE_v0.19.1"
```

`release-check` never mutates git. It prints the exact files and commands that
would run, then blocks unless the handoff is `State: REVIEW_DONE` / `Waiting For:
User`, the actual task Reviewer and Implementer are present and different in
`AI_HANDOFF.md` `Task Actors` (or, under `fresh-context`, the same tool with a harness
verdict), the tag does not already exist, and the handoff
`Changed Files` list exactly matches `git status` after excluding local
coordination files (`AI_HANDOFF.md`, `AI_SEQUENCE.md`, `NEXT_TURN.md`,
`USER_REQUEST.md`, and `HANDOFF_LOOP.log`).

`Task Actors` is separate from `.ai/roles/ROLE_ASSIGNMENT.md`: the global binding
routes future turns and adapter decisions, while `Task Actors` records who actually
implemented and reviewed the current task for release audit.

`release` has the same gates, then requires the exact authorization token
`I_AUTHORIZE_RELEASE_<version>`. After authorization it runs the pre-release checks
(`git diff --check`, parser checks for changed PowerShell scripts, Bash syntax
checks for changed shell scripts when Bash is available, and mirror checks), stages
only the approved files, commits, pushes `HEAD`, creates the version tag, and pushes
that tag. It stops on the first failed check or git command. It never deploys,
touches databases, changes secrets, changes production configuration, or approves
the release by itself.

Bash does not implement the release executor. `bash scripts/handoff.sh
release-check` and `bash scripts/handoff.sh release` print a PowerShell-required
message and exit without running git mutations.

### `sequence-check` and `sequence-advance`

Advance local sequence coordination after a user-approved release, so the Master /
Sequence Owner does not hand-edit `AI_SEQUENCE.md` and `AI_HANDOFF.md`.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 sequence-check -ReleasedVersion v0.19.1.1 -Commit fc0ed49 -Tag v0.19.1.1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 sequence-advance -ReleasedVersion v0.19.1.1 -Commit fc0ed49 -Tag v0.19.1.1 -NextTask "v0.19.2 - Sequence Advance Command"
```

`sequence-check` never changes any file. It prints the exact local changes that
`sequence-advance` would make, then blocks unless: the `-ReleasedVersion`, `-Commit`,
and `-Tag` are all present and verifiable in git read-only (the tag must point at the
commit); `AI_SEQUENCE.md` has exactly one `active` task and it is the released
version; and the next task is unambiguous (exactly one pending task, or a `-NextTask`
that matches a pending task).

`sequence-advance` runs the same checks, then edits only the local, gitignored
`AI_SEQUENCE.md` and `AI_HANDOFF.md`: it marks the released task `released` with its
`commit / tag` checkpoint, marks any `-SupersededVersions` bundled tasks `released`,
sets the next task `active`, appends a dated sequence note, and prepares a fresh
`AI_HANDOFF.md` for the next task (`State: NEEDS_ANALYSIS` / `Waiting For: Master`,
with a `## Task Actors` section defaulted to `TBD`). It never runs `git`
add/commit/push/tag, deploys, database, or secret actions, and it never edits tracked
source or release files. Run `sequence-check` first to preview.

Bash does not implement the sequence advance. `bash scripts/handoff.sh
sequence-check` and `bash scripts/handoff.sh sequence-advance` print a
PowerShell-required message and exit without changing any file.

### `review-check` and `review-run` (Codex Reviewer POC, since v1.2.0)

A narrow, conservative proof of concept for invoking Codex as Reviewer during
`READY_FOR_REVIEW`. It is **capture-only**: it runs Codex in a read-only sandbox and
saves the review verdict to local artifacts. It never runs git and never changes
`AI_HANDOFF.md`, so it does not make the Reviewer callable.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 review-check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 review-run
```

`review-check` never invokes Codex. It prints the review plan and the exact read-only
invocation shape, then blocks unless: the handoff is `State: READY_FOR_REVIEW` /
`Waiting For: Reviewer`; the bound Reviewer is Codex; `AI_HANDOFF.md` `Task Actors`
has exactly one Implementer and one Reviewer; the actual Reviewer is Codex and differs
from the actual Implementer (the independent-review invariant; under `fresh-context` it may
be the same tool, reviewing in this separate run); and the `Changed Files`
list matches `git status` after excluding local coordination files. It also reports
whether a runnable Codex CLI is available for `exec --help`.

`review-run` runs the same guards, resolves the Codex CLI (preferring the `CODEX_CLI`
environment override, then a local install under
`%LOCALAPPDATA%\OpenAI\Codex\bin\*\codex.exe`, then `codex` on `PATH`; candidates are
accepted only if `exec --help` succeeds), and -
after an explicit `yes` confirmation (or `-Yes` for automation) - invokes:

```
codex exec --cd <repo> --sandbox read-only --ephemeral --json --output-last-message CODEX_REVIEW_LAST.md -    # review prompt delivered on stdin
```

The review prompt is delivered on Codex's standard input (the trailing `-`), not as a
command-line argument, so a multi-word prompt is never split into separate argv tokens.
The prompt is tightly scoped so the review finishes within the timeout: it tells Codex to
be fast, not to load `AGENTS.md` / `CLAUDE.md` / the skill or other protocol files, to
inspect only `AI_HANDOFF.md`, `git status`, and the Changed Files' diffs. Since v2.0.2,
when `git status` marks a Changed File as untracked or new and `git diff -- <file>` is
empty or insufficient, the prompt tells Codex to inspect that file's current content
directly as the diff equivalent without running `git add`, `git add -N`, or any other
index/working-tree mutation. Since v1.3.0 it
asks Codex to end with a strict four-line verdict block (`VERDICT:` APPROVED/BLOCKED,
`REVIEWER: Codex`, `TASK:` the current task verbatim, `REASON:` one line) so `review-apply`
can parse it. It never uses `--ask-for-approval`, `--dangerously-bypass-approvals-and-sandbox`,
or danger-full-access. It captures the `--json` event stream to `CODEX_REVIEW.jsonl` and
the final verdict to `CODEX_REVIEW_LAST.md` (both local and gitignored), then stops.
`review-run` itself never transitions `AI_HANDOFF.md`; apply the captured verdict with
`review-apply` (below).

`review-run` is bounded by `-TimeoutSeconds` (default 180). It runs Codex as a tracked
child process; if Codex does not finish in time, `review-run` **fails closed**: it
terminates the Codex process (and its children), preserves any partial
`CODEX_REVIEW.jsonl` clearly labelled as incomplete, removes any partial
`CODEX_REVIEW_LAST.md` so no incomplete output is mistaken for a verdict, makes no git
or `AI_HANDOFF.md` change, and exits non-zero (exit 4). Raise `-TimeoutSeconds` for a
review that legitimately needs longer.

For a code review, the evidence in the prompt comes from the Verifier's runner (since
v3.20.0; see `verify` below), which also writes `VERIFY_LAST.json` before the Reviewer starts
(except where `verify` writes none: no readable `git status`, a project in a subfolder of its
repository, no Current Task). It runs `typecheck` and `test` only, as before, and reads the
protocol suite's standard output and standard error together and finds the `Results` line
and the failing names in that raw text, as before. The prompt carries the same `PROJECT
CHECKS` / `PROTOCOL-RUN TEST EVIDENCE` text and the same hashes taken after the checks, and
the exit codes are v3.19.0's, except where one of these four new things applies:

- Key-shaped text in a check's output (a credential shape, or a private key: its marker
  and its body) reaches the prompt, the console and the
  background log as `<REDACTED:...>`; that is the only difference in the prompt text. The
  leak gate stops a run with exit 13 when a key
  shows up in a capture it scans; a key redacted at the source can no longer be echoed back
  into one.
- A check skipped through `HANDOFF_VERIFY_SKIP` is named in the prompt as skipped by the
  operator.
- An unknown name in `HANDOFF_VERIFY_SKIP` is refused (exit 1) before the confirmation.
- While a `verify` runs in another terminal, `review-run` refuses to start (exit 1); if that
  `verify` started after `review-run`, a Claude Code Reviewer turn refuses to start instead
  (exit 1).

A plan review runs nothing and leaves the record alone.

Bash does not implement these commands. `bash scripts/handoff.sh review-check`,
`review-run`, and `review-apply` print a PowerShell-required message and exit without
invoking Codex or changing `AI_HANDOFF.md`.

### Task Preset: `standard` or `critical` (since v3.20.1)

Each task has a depth level: one line in the Status section of `AI_HANDOFF.md`,
`- Task Preset: standard` or `- Task Preset: critical`. No line means `standard`, so a task
written before v3.20.1 behaves exactly as it did. Two lines, or any other value, make
`review-check`, `review-run`, `review-apply`, `commit-check`, `commit-approved`,
`release-check` and `release` refuse until the line is fixed with
`.\scripts\handoff.ps1 preset -Set <standard|critical|quick>`.

- **The level can only go up.** A task whose changed files touch a sensitive area is
  `critical` whatever the line says, and `status` says why, for example
  `Task Preset:  critical (required: supabase/migrations/007.sql)`. Nothing lowers it while
  the reason is there: not the Master, not `preset`, not the window.
- **Sensitive areas**, decided by path alone so PowerShell and Bash agree: a `.env` file
  (`.env`, `.env.*` or `*.env`, not one whose name holds example, sample or template),
  `.mcp.json`, `.codex/config.toml`, `*.pem`, `*.key`, `*.p12`, `*.pfx`, `credentials.json`,
  `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`; `*.sql`, a `migrations`, `migration`,
  `migrate` or `alembic` folder, `prisma/schema.prisma`; an `auth`, `authentication` or
  `authorization` folder, a file named `auth.*`; any
  name containing `payment`, `billing` or `stripe`. A Status line
  `- Authorized Operations: database` counts too. The paths are the declared Changed Files
  and what `git status` shows, both; a staged rename counts by its old path too.
- **What `critical` requires.** Two review passes, both through `review-run` and
  `review-apply`. Pass 1 is the normal code review. When `review-apply` approves it, the
  task stays `READY_FOR_REVIEW`, and the next `review-run` works out from the evidence that
  pass 2 is due: a security review with its own prompt, captured to `REVIEW_SECURITY_LAST.md`
  and `REVIEW_SECURITY.jsonl` (local, gitignored). Each pass leaves a harness record bound to
  the SHA-256 of the files, under either review rule. A rejection in either pass returns the
  task to the Implementer, and both passes run again. `commit-check`, `commit-approved`,
  `release-check` and `release` need both records, valid, for the same bytes; a
  `REVIEW_DONE` set by hand does not count. `loop -IncludeReviewer` runs both when it has
  the turns.
- **Who sets it.** The Master proposes it: `master-run` asks for a `TASK_PRESET:` line, and
  `master-apply` writes `critical` and never lowers a level. The user runs
  `.\scripts\handoff.ps1 preset` to see it and `preset -Set <value>` to change it, or uses
  the `Depth` row of the roles window. A new task (`start`, `task-next`) starts at
  `standard`, and also drops `Authorized Operations`, which now survives every other Status
  rewrite for the life of the task.
- `work`, `status` and the commit plan show the level; for a critical task they also say
  which pass is next and which records exist. In Bash, `status` shows the level and
  `commit-check` refuses a critical task and points to PowerShell.

### Task Preset: `quick` (since v3.20.2)

`- Task Preset: quick` is the light path for a small change: the Implementer, then the
Verifier, then you. No independent Reviewer runs, and `work`, `status`, `preset` and the
commit plan say so out loud: `quick - no independent review. You are the reviewer.`

- **You set it, at a prompt.** `.\scripts\handoff.ps1 preset -Set quick` asks you to type
  `quick`. It refuses `-Yes` and a shell whose input is redirected or that runs without a
  console prompt, which is how an agent runs a command; raising to `standard` or `critical`
  keeps `-Yes`. The `Depth` row of the roles window opens a PowerShell window for that prompt.
  The Master may propose quick (`TASK_PRESET: quick`), but `master-apply` never writes it: it
  keeps the level and prints the command for you. After every Implementer turn, `cycle` and
  `loop` check its boundary and say so when they act: Task Preset and Authorized Operations
  lines the turn changed are put back (a raise to `critical` is kept), the effective level
  never ends lower than it started, and a turn that ends anywhere an Implementer may not end
  it (`REVIEW_DONE` above all) goes to `READY_FOR_REVIEW`. Only a task that was quick before
  the turn, and still is, takes the quick path after it. Before every agent turn the harness
  runs (Implementer, Reviewer, Master), the protocol's own files are kept, and whatever the
  turn was not allowed to write (a capture, a record, `VERIFY_LAST.json`, the Status) is put
  back after it; `review-apply` and `master-apply` apply only a capture the harness wrote in its
  run.
- **Never on a sensitive task.** `preset -Set quick` refuses while a sensitive path or
  `Authorized Operations: database` is there, and a sensitive path that appears later makes
  the task `critical` whatever the line says.
- **Not with package-manager configuration.** A task whose change set includes `.npmrc`,
  `.yarnrc`, `.yarnrc.yml` or `.pnpmrc` is not quick: that file changes what the checks run
  without showing in the code you review. The Verifier also runs npm without any
  `npm_config_*` setting from the environment, with npm's default script shell and with
  `--ignore-scripts=false`.
- **Not after a turn that changed what the checks run.** git does not show `node_modules`
  or an ignored `.npmrc`, so before and after every Implementer turn on a quick task the
  harness hashes (SHA-256 of the bytes) every file under every `node_modules` folder at any
  depth, except the caches `node_modules/.cache` and `node_modules/.vite`; every `.npmrc`,
  `.yarnrc`, `.yarnrc.yml` and `.pnpmrc` in the project, tracked or ignored; your
  `~/.npmrc`; and npm's global `npmrc` in its default place. If any of them changed, the
  turn writes `- Quick Hold: ...` to the Status, the task is shown as
  `standard (quick declared, the agent turn changed verification inputs: <first path>)`,
  goes to `READY_FOR_REVIEW`, and `commit-check`, `commit-approved`, `release-check` and
  `release` refuse it while the hold stands and the task is still declared quick, at
  `IMPLEMENTED` or at `REVIEW_DONE` alike (Bash too). An agent turn cannot remove the line;
  only your typed `preset -Set quick` does. Reinstall the dependencies first (`npm ci`),
  check the change, then set quick again. Or run `preset -Set standard`: the task then goes
  through a normal review and commits as standard once it is `REVIEW_DONE`.
  A link inside `node_modules` (or `node_modules` itself as a link) to a folder in the
  project is followed; a link to the project folder itself, or to a folder that holds the
  link, is a hold by itself (`a node_modules link loops back into the project`). A quick turn
  whose files could not be fingerprinted ends with a Quick Hold too. Every agent turn the
  harness runs (Implementer, Reviewer, Master; Codex or Claude Code) runs in a Windows job
  object that is ended when the turn ends, so every process the agent started inside it
  stops then. A turn whose processes could not be held in a job, or whose job could not be
  ended, ends in an integrity hold (below), at any level. The one exception is an agent
  process that ended before it could be placed in its job (a very short turn): what it
  started is stopped by parent process id, as a best effort only. A wait for the agent
  process that fails is also an integrity hold, and `-TimeoutSeconds` is capped at
  2147483. pwsh off Windows has no job
  object: there the agent process itself is killed when its turn ends (an agent whose end
  cannot be confirmed is an integrity hold), but the processes it started are only stopped
  as a best effort (by parent process id) and may outlive the turn, so a quick turn ends with a Quick Hold (quick is in
  effect unavailable there), while standard and critical turns go on and rest on the review
  and the agent's sandbox. Changes outside the
  project (PATH folders, global installs, the node binary) are not seen; they rest on the
  agent's sandbox. On a large dependency tree, the hashing makes each quick turn longer.
- **At most 5 changed files**, counted on the same paths as the sensitive check (Changed
  Files and `git status`, rename sources too, letter case kept). With more, the task is shown
  and gated as standard, for example `Task Preset:  standard (quick declared, 7 files > 5)`.
- **The flow.** After the Implementer turn, `cycle`, `run-next` and `loop` run the Verifier
  at once and stop at `IMPLEMENTED / Waiting For: User`. You read the diff and commit.
  `review-check`, `review-run` and `review-apply` refuse a quick task; for a review, run
  `preset -Set standard`, which moves an `IMPLEMENTED` quick task to `READY_FOR_REVIEW`. A
  window Implementer ends a quick task at `IMPLEMENTED`; if it left it at `READY_FOR_REVIEW`,
  `preset -Set quick` (at the prompt) moves it.
- **What the commit needs.** `commit-check` and `release-check` preview it from the stored
  record (`VERIFY_LAST.json`): `STALE`, `FAIL`, `NO CHECKS`, `NOT RUN`, `NO RECORD` and
  `UNREADABLE` all refuse and name `verify`. The record binds rename sources too, so a
  deletion staged after `verify` makes it stale. `commit-approved` and `release` do not rest
  on the record: they run the project's checks again at that moment, on what they are about
  to commit or release, and go on only on that PASS and your token. A standard or critical
  task at `IMPLEMENTED` is refused as before. Releasing a quick commit already made counts
  `HEAD`'s whole change set against its parent, rename and copy sources included; a root
  commit is never quick. Once committed, the task is finished: `task-next` and `start` open
  the next one at standard. A release from `HEAD` counts copies whose source did not change
  too; before a commit, a copy of an unchanged sensitive file into a new path is not seen,
  because only paths are classified.
- In Bash, `status` shows the level, a Quick Hold included, and `commit-check` refuses a
  quick task and points to PowerShell.

### `integrity-clear` (since v3.20.2)

After every agent turn the harness runs (Implementer, Reviewer, Master), it puts back the
protocol files the turn had no right to change and cleans the turn's capture. If it cannot
(a file it cannot write even after resetting its read-only flag and its access list, a
capture or evidence line it cannot remove, `.git` pointing somewhere else, a Status it
cannot repair, processes it could not hold in a job object), it writes an **integrity hold**
and stops (exit 6):

- The hold is `HANDOFF_INTEGRITY_HOLD.json` in the project and `handoff-integrity-hold` in the
  git directory, both before and after the turn. It records only the reason and the time.
  Anything at either path is a hold.
- While it stands, `review-apply`, `master-apply`, `commit-check`, `commit-approved`,
  `release-check` and `release` refuse at every level, Bash `commit-check` too. A preset
  change does not clear it, and a later turn that deletes it gets it back.
- **You restore the files.** The harness cannot know which bytes are right after a turn it
  could not finish, so it restores nothing. Check the protocol files and `.git` yourself
  (`git status`, `git diff`; put back from git what is wrong).
- `.\scripts\handoff.ps1 integrity-clear` then lifts it. It prints the reason and the files
  to check, refuses while a protocol file cannot be written or `AI_HANDOFF.md` lacks exactly
  one sound Status section, and asks you to type `clear` (it refuses `-Yes` and a shell
  without a prompt). It then removes every copy of the hold, and nothing else.

### `verify [-TimeoutSeconds N]` (the Verifier, since v3.20.0)

`verify` runs the project's checks outside any sandbox, in a PowerShell process of its own
(see below). A `package.json` check passes on its exit code alone; the protocol suite
passes, as in v3.19.0, on exit code 0 and a `Results` line that reports 0 failed.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 verify
```

Exit codes:

- `0` - every check that ran passed.
- `1` - at least one check failed or timed out, or the command was refused: a
  `-TimeoutSeconds` below 1, an unknown name in `HANDOFF_VERIFY_SKIP`, or a turn that holds
  a run marker already running in this project (see below).
- `3` - no check to run, or no runner: no `package.json` checks, a `package.json` that does
  not parse, no `npm`, or every check skipped.
- `5` - the checks ran but `VERIFY_LAST.json` could not be written.
- As for any work command, the setup gate stops it with `14` and the role checkpoint with `12`.

What it runs and how:

- **The checks.** If `scripts/protocol-tests.ps1` exists, the protocol suite is the only
  check: it passes on a `Results` line with 0 failed and exit code 0 (standard output and
  standard error are read together, in the order written, as `review-run` always read them),
  and has no default timeout. Otherwise the `package.json` scripts `typecheck`, `test` and
  `build`, in that order, each only if declared (a `no test specified` placeholder does not
  count), 600 seconds each. An explicit `-TimeoutSeconds` replaces that ceiling, and gives
  the suite one. Lint is never run. **The Verifier knows `package.json` only**: a Python
  project, or any project without those scripts, gets `NO CHECKS`. The suite path does not
  support a project on a UNC path (`\\server\share\...`): `cmd` refuses a UNC working
  folder, so the suite reads as `INCONCLUSIVE`.
- **Build is `verify`'s alone.** A build can write files and change what a review sees, so
  in this version `review-run` keeps running `typecheck` and `test` only.
- **Skipping a check.** `HANDOFF_VERIFY_SKIP=build` (comma-separated: `typecheck`, `test`,
  `build`, any letter case) skips it. A skipped check is printed, recorded, shown on the
  Verifier line and named in the Reviewer's prompt as skipped by the operator. A name the
  current run does not include is printed and recorded as asked, and skips nothing.
- **Secrets in the output.** Each check's output passes through the credential gate's key
  shapes before it is shown, stored or put in a prompt; a match is replaced with
  `<REDACTED:...>`, counted in the record, and one warning line says so. A real private key
  goes as a whole block: the `-----BEGIN ... PRIVATE KEY-----` line, the base64 body lines
  after it and the `END` line if there is one, also when the key is written on one line with
  `\n` separators. A line that only names the header, such as a test name, loses just the
  header. The suite's `Results` line and failing names are read from the raw output, so
  redaction cannot hide one. The last-lines tail is redacted again after it is cut. While a
  check runs, its raw output sits in two temporary files under `%TEMP%`; a run killed by
  `stop` or by closing its terminal leaves them there.
- **Its own process.** Typed in your own PowerShell window, the script runs inside that
  shell, and a `stop` aimed at the checks would close the shell. So `verify` starts itself
  again as a child process (the same PowerShell, the same window, no new window; from the ISE,
  the console PowerShell of the same version), waits for
  it, and exits with its exit code. The child holds the run marker: `stop` ends it and its
  checks and leaves your terminal open. A background `verify` is already its own process.
  The child writes to the console directly, so `*>` or `Start-Transcript` in that shell
  does not capture it; to capture the output, run
  `powershell -File scripts\handoff.ps1 verify`. From the ISE the output may not appear in
  the ISE pane; use a console window, or read the result with `status`.
- **One `verify` at a time, and nothing long beside it.** `verify` is refused while a
  background run is in progress, or while a turn that holds a run marker runs in another
  terminal: an automated Implementer turn (Claude Code or Codex), a read-only Claude Code
  Reviewer or Master turn, or another `verify`. A Codex read-only Reviewer or Master turn
  holds no marker, so `verify` is not refused beside it. From an agent's shell it starts in
  the background (no `-Yes` needed; read the result with `wait`). While it runs, `status`
  shows it as a running turn, a role change waits for it, `stop` ends it,
  and `cycle`, `run-next`, `loop`, `review-run`, `master-run` and a second `verify` refuse to
  start (exit 1). When it ends it removes the run marker only if the marker is still its own.
  A `verify` started after one of those began (while `review-run` runs its checks, or
  between two turns of a `loop`) is not refused; instead the read-only Claude Code turn that
  comes next does not start while it runs, names it, and exits 1. A small window remains: a
  `verify` that starts in the moment between that check and the turn's own marker, or
  between the turn's end and its after-turn check, can still make the turn fail with exit 5.
  Start `verify` when nothing else is running. A `verify` that is killed by closing its
  terminal leaves its marker behind; the next read-only Claude Code turn removes it before
  it starts, and `stop` removes it too.

The record, `VERIFY_LAST.json` (local, gitignored, never committed):

- **What it holds.** The task, `HEAD`, every check's command, exit code, status, duration and
  last output lines, the checks skipped and the skip names asked for, and the working tree:
  every path `git status` shows (local coordination files excluded) with its SHA-256, a
  deleted file as `MISSING`, hashed before the checks ran. Also the paths a check left
  behind, whether the task changes its own checks (`package.json` or the suite file is in
  that tree), and how many values were redacted.
- **How it is written.** It is deleted at the start of every run and written in one piece
  at the end, with its time in the invariant culture. A run that crashes leaves none; a torn
  file reads as unreadable. In three cases the checks still run and decide the exit code,
  one line says why, and no record is written: `git status` cannot be read; **the project
  is a subfolder of its git repository** (`git status` names paths from the repository's
  top, so nothing could be bound from here; open the project at the repository's top
  folder to get a record); or `AI_HANDOFF.md` names no Current Task.
- **How it is read.** The reader is strict: every field it knows must have its type and
  value (including each check's duration and tail), and the stored result must be the one
  its checks give. Anything else is `UNREADABLE`; a field it does not know is ignored. A
  record that is well formed counts only while the task, `HEAD`, the set of changed files
  and every hash still match; otherwise it is `STALE`. In a subfolder of a repository no
  record is read at all.
- **Where you see it.** `work`, `status` and the commit plan (`commit-check`,
  `commit-approved`) print one `Verifier:` line in `READY_FOR_REVIEW`, `REVIEW_DONE` and
  `IMPLEMENTED`: `PASS ... (same tree, <time>)`, `FAIL`, `NO CHECKS`, `NOT RUN`, `STALE`,
  `UNREADABLE`, or `NO RECORD` in a subfolder of a repository. `doctor` names the checks
  `verify` would run, without running them.
- **It reports, except for a quick task.** No gate of a standard or critical task depends
  on the record. A quick task's `commit-check` and `release-check` preview the commit from it,
  and its `commit-approved` and `release` run the checks again and go on only on that PASS
  (since v3.20.2). `review-run` writes it before the Reviewer starts, so a read-only Reviewer turn
  that rewrites it is refused like one that edits the code; after any read-only boundary
  violation (`review-run` or `master-run`, exit 5) the record is deleted.
- **What the harness guarantees, and what it does not.** An automated Implementer turn
  (`cycle`, `run-next`, `loop`) that ends through the harness leaves no record: the harness
  deletes it right after the turn. That does not cover a harness that is killed mid-turn, a
  process the turn left running, or any agent with a shell in a chat window: anything with
  write access to the project folder can write this file. The record is as trustworthy as
  the machine it runs on.

Bash does not implement `verify`: `bash scripts/handoff.sh verify` refuses and points to
PowerShell.

### `review-apply [-Yes]` (automated Reviewer turn, since v1.3.0)

Applies the verdict captured by `review-run` as a local `AI_HANDOFF.md` transition. Together,
`review-run` (capture) and `review-apply` (apply) make the Reviewer/Codex `READY_FOR_REVIEW`
turn **callable end-to-end** - but only via these explicit commands; the turn is never
auto-run by `loop`/`cycle`.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 review-run     # capture a verdict (read-only Codex)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 review-apply   # apply the captured verdict to AI_HANDOFF.md
```

`review-apply` re-runs every `review-run` protocol guard (state, bound/actual Reviewer is
Codex and != actual Implementer, Changed Files == git status), then parses
`CODEX_REVIEW_LAST.md`. It **fails closed** - no transition, no file change - unless the
capture contains exactly one valid verdict block: one `VERDICT:` (exactly `APPROVED` or
`BLOCKED`), `REVIEWER: Codex`, a `TASK:` matching the current Current Task (anti-stale guard),
and a non-empty `REASON:`. After an explicit `yes` (or `-Yes`) it sets:

- `APPROVED` -> `State: REVIEW_DONE` / `Waiting For: User` (the user still authorizes release);
- `BLOCKED` -> `State: READY_FOR_IMPLEMENTATION` / `Waiting For: Implementer` (the reason is
  recorded for the Implementer).

It edits only `AI_HANDOFF.md` (rewriting the Status, Last Update, and Next Recommended Step
sections; all other sections are preserved), re-invokes no Codex, and runs no git. It is
PowerShell-only.

Because `review-apply` requires an explicit command, the Reviewer/Codex adapter is recorded
`callable: yes` for `READY_FOR_REVIEW` but `Auto-loop: no` (see `handoff.ps1 adapters`):
`loop` and `cycle` stop at a Reviewer turn by default rather than running it. Master/Codex is
similarly guarded for `NEEDS_ANALYSIS`; since v2.1.0 only `loop -IncludeMaster` may opt the
Master turn into one authorized loop session.

### `master-check`, `master-run`, and `master-apply` (automated Master turn, since v2.0.1)

The Master-side equivalent of the Reviewer capture/apply path. It invokes Codex read-only as
the **Master decision router** during `NEEDS_ANALYSIS`, captures a structured routing
recommendation to local artifacts, then applies that recommendation to local `AI_HANDOFF.md`
with a separate fail-closed command. It never runs git.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 master-check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 master-run
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 master-apply
```

`master-check` never invokes Codex. It prints the plan and the read-only invocation shape, then
blocks unless the handoff is `State: NEEDS_ANALYSIS` / `Waiting For: Master` and the bound
Master is Codex (Task Actors may still be `TBD` - the Master turn is expected to recommend
them). It also reports whether a runnable Codex CLI is available.

`master-run`, after an explicit `yes` (or `-Yes`), runs the same verified read-only invocation
shape used by `review-run` (`codex exec --cd <repo> --sandbox read-only --ephemeral --json
--output-last-message CODEX_MASTER_LAST.md -`, prompt on stdin), bounded by `-TimeoutSeconds`
(default 180) with a process-tree kill on timeout. The prompt is tightly scoped (inspect only
`AI_HANDOFF.md`, `AI_SEQUENCE.md` if present, `git status --short`, and narrowly the protocol
docs) and asks Codex to end with a strict recommendation block:

```
MASTER_RECOMMENDATION: READY_FOR_IMPLEMENTATION|PLAN_REQUIRED|NEEDS_INVESTIGATION|BLOCKED
WAITING_FOR: Implementer|User
IMPLEMENTER: <tool or TBD>
REVIEWER: <tool or TBD>
TASK: <current Current Task exactly>
REASON: <one non-empty line>
```

It captures the `--json` stream to `CODEX_MASTER.jsonl` and the recommendation to
`CODEX_MASTER_LAST.md` (both local and gitignored), then stops. `master-apply` parses that
capture and applies one local transition: `READY_FOR_IMPLEMENTATION`, `NEEDS_INVESTIGATION`,
or `PLAN_REQUIRED` routes to `Waiting For: Implementer`; `BLOCKED` routes to `Waiting For:
User`. It fails closed on a missing/malformed/stale capture, an invalid state/Waiting For
pair, missing concrete actors for Implementer-routed work, Reviewer == Implementer (unless `Review Independence: fresh-context`), or captured
actors that do not match the current role binding.

**Master/Codex is `callable: yes` but `Auto-loop: no`** for `NEEDS_ANALYSIS`: it is callable
via explicit `master-run` + `master-apply`. Since v2.1.0, `loop -IncludeMaster` may opt that
same guarded pair into one authorized loop session; without the flag `loop` stops at Master,
and `cycle` never runs Master turns. Bash refuses `master-check` / `master-run` /
`master-apply` honestly and points to PowerShell.

### `cycle [-BudgetUsd N]`

Run one bounded handoff cycle: at most one Claude Code Implementer turn, then prepare the
next handoff (typically the Reviewer prompt) and stop. Requires `npx`; a network connection
is needed only if the package is not cached.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 cycle
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 cycle -BudgetUsd 5   # raise the budget cap
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 cycle -TimeoutSeconds 600 -Yes
```

`run-next` is a fully supported alias of `cycle` (same implementation, kept for backward
compatibility).

**Eligible states:** `cycle` asks the adapter registry whether the current role/tool/state is callable. `State: READY_FOR_IMPLEMENTATION` and `State: NEEDS_INVESTIGATION`, both with `Waiting For: Implementer`, are callable when the Implementer is bound to Claude Code. Investigation is source-read-only and fails closed on any non-handoff change. All other states are blocked with a message and exit code 1.

**Blocked states and manual workflow:**

| State | Waiting For | What to do instead |
|---|---|---|
| READY_FOR_IMPLEMENTATION | Implementer (Claude Code) | Eligible - cycle proceeds |
| NEEDS_INVESTIGATION | Implementer (Claude Code) | Eligible - cycle performs a guarded read-only investigation |
| PLAN_REQUIRED | Implementer | Blocked - run `next` and paste manually |
| Any | Master | Blocked - open the Master tool and paste the prompt |
| Any | Implementer (not Claude Code) | Blocked - that tool has no local CLI; paste manually |
| Any | User | Blocked - see AI_HANDOFF.md |

Investigation and planning states are blocked because the Claude Code CLI cannot safely restrict file edits to `AI_HANDOFF.md` only in non-interactive mode.

**What cycle does:**
1. Checks eligibility through the adapter registry: state, turn ownership, Implementer bound to Claude Code, the
   Reviewer != Implementer role invariant (relaxed only under a declared `fresh-context`), and a clean working tree (tracked and untracked
   files; local coordination files are exempt). Since v3.1.5, an exact `Changed Files`
   match is also allowed when resuming a correction after a Reviewer `BLOCKED` verdict;
   any unrelated dirty file still blocks.
2. Refreshes `NEXT_TURN.md` (intentional local handoff-file write).
3. Checks that Claude Code is available via `npx --yes @anthropic-ai/claude-code`.
4. Prints the command it is about to run.
5. Requires you to type exactly `yes` before proceeding.
6. Runs one Claude Code turn with these constraints:
   - `--permission-mode acceptEdits` - file edits auto-accepted in non-interactive mode
   - `--disallowed-tools "Bash"` - shell execution explicitly blocked
   - `--max-budget-usd N` - hard spending cap (default: $2)
   - `--no-session-persistence` - session not saved or resumed
7. Re-reads `AI_HANDOFF.md` after the turn.
8. If the new state is `READY_FOR_REVIEW` / `Waiting For: Reviewer`: refreshes
   `NEXT_TURN.md` for the Reviewer, copies the paste instruction to the clipboard, and stops.
   Otherwise it reports the next actor (tool + role) and stops, or routes an inconsistent
   handoff to the User with exit code 6. `cycle` never runs a second tool turn.

**The Reviewer turn is not automated by `cycle`.** `cycle` prepares and displays the Reviewer
handoff. Run the guarded `review-run` + `review-apply` commands explicitly, paste manually,
or use the per-session `loop -IncludeReviewer` opt-in. Codex remains a tool independent from
the Claude Code Implementer in every mode.

**Bash is blocked during the assisted turn.** Claude Code cannot run tests, typecheck, or lint. Run them after the turn completes: `handoff.ps1 verify` (since v3.20.0) runs the project's checks and records the result.

**No automatic commit, push, or deploy.** `cycle` never calls `git add`, `git commit`, `git push`, deploy commands, DB commands, or secret commands.

**No Master automation in `cycle`.** The default Master (Codex) is callable only through the guarded Master commands, or through the `loop -IncludeMaster` per-session opt-in. `cycle` still only automates the Implementer turn.

**macOS/Linux.** `cycle` requires PowerShell (`handoff.ps1`). If you have `pwsh` on macOS/Linux, use `pwsh scripts/handoff.ps1 cycle`. Without `pwsh`, use `bash scripts/handoff.sh next` to generate `NEXT_TURN.md` and paste the prompt manually. `bash scripts/handoff.sh cycle` prints a blocked message and exits 1.

**npx first-run behavior.** `npx --yes @anthropic-ai/claude-code` downloads the package automatically on first run. If the network is unavailable and the package is not cached, the preflight check fails and `cycle` exits with code 3.

**Exit codes:** 0 success, 1 blocked, 2 cancelled, 3 prerequisite missing or runner start failure, 4 NEXT_TURN.md failure or unrecovered Claude Code timeout, 5 unrecovered Claude Code non-timeout error, 6 turn succeeded but the post-turn handoff is inconsistent (`Waiting For` mismatch or unrecognized state - resolve in AI_HANDOFF.md before continuing). Since v3.1.5, an interrupted exact-scope Reviewer correction may route to independent review instead of returning 4/5; it is never treated as approval. Every role-dependent command also has three stops of its own: 12 role checkpoint (binding and Task Actors out of sync, or an invalid role-file line), 13 exposed credential, and 14 setup pending (since v3.18.0: run `handoff.ps1 setup`).

### `loop [-MaxTurns N] [-BudgetUsd N] [-SessionBudgetUsd N] [-TimeoutSeconds N] [-IncludeMaster] [-IncludeReviewer] [-Yes]`

Run a bounded loop of automated handoff turns until a hard stop. It routes each turn by
`State -> Role -> Tool -> Adapter`, runs only callable safe turns, re-reads
`AI_HANDOFF.md` after every automated turn, writes a local turn log, and stops with a
clear reason.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 loop                                      # defaults: MaxTurns 3, BudgetUsd 2, SessionBudgetUsd 6
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 loop -MaxTurns 2
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 loop -MaxTurns 5 -BudgetUsd 3 -SessionBudgetUsd 10
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 loop -IncludeMaster                       # also auto-run the Codex Master turn (opt-in)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 loop -IncludeReviewer                     # also auto-run the Codex Reviewer turn (opt-in)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 loop -IncludeMaster -IncludeReviewer      # authorized Master -> Implementer -> Reviewer session
```

**What it automates:** by default, only states the adapter registry marks `AutoLoopEligible` -
`READY_FOR_IMPLEMENTATION` and read-only `NEEDS_INVESTIGATION`, both waiting for the
Claude Code Implementer. These are the same callable turns as `cycle`, repeated up to
`MaxTurns` times with one upfront confirmation for the whole session.

**Opt-in Master turn (since v2.1.0):** with `-IncludeMaster`, the loop also auto-runs the
**Codex Master's `NEEDS_ANALYSIS` turn** in-session instead of stopping at it. It runs the
already-proven, guarded `master-run` (read-only Codex capture) then `master-apply` (consume
the captured routing recommendation, edit only `AI_HANDOFF.md`), forcing their
non-interactive path because you authorized the loop session. A Master turn counts against
`-MaxTurns`. The adapter stays `callable: yes` / `Auto-loop: no`; this is a per-session
opt-in only, and `cycle` never auto-runs a Master turn.

**Opt-in Reviewer turn (since v1.4.0):** with `-IncludeReviewer`, the loop also auto-runs the
**Codex Reviewer's `READY_FOR_REVIEW` turn** in-session instead of stopping at it. It runs the
already-proven, guarded `review-run` (read-only Codex capture) then `review-apply` (consume the
captured verdict, edit only `AI_HANDOFF.md`), forcing their non-interactive path because you
authorized the loop session. `APPROVED` stops the loop at `REVIEW_DONE` / `Waiting For: User`
(release authorization stays yours); `BLOCKED` returns to `READY_FOR_IMPLEMENTATION` /
`Waiting For: Implementer` and the loop continues under `MaxTurns`/budget. A Reviewer turn
counts against `-MaxTurns`. This is a per-session opt-in only: the adapter stays
`callable: yes` / `Auto-loop: no`, `cycle` never auto-runs a Reviewer turn, and any guard
violation or malformed/stale/missing verdict fails closed with no transition. The session-start
clean-tree gate is relaxed whenever the session begins directly at the Codex Reviewer's
`READY_FOR_REVIEW` turn (the working tree carries the changes under review) - in both modes;
without `-IncludeReviewer` the loop just stops cleanly there, and with it
`review-run`/`review-apply` still enforce Changed Files == git status.

**What it cannot automate:** User decisions are never automated. Without `-IncludeMaster`,
Master turns are not automated; without `-IncludeReviewer`, Reviewer turns are not automated
either. When the next non-enabled actor is Codex, the loop refreshes `NEXT_TURN.md`, prints
the exact next actor and paste instruction, and stops with exit 0. Investigation
(`NEEDS_INVESTIGATION`), planning (`PLAN_REQUIRED`), and `QUESTION_FOR_IMPLEMENTER` turns also
remain manual - the Claude Code CLI turn cannot be safely restricted to handoff-only edits.

**Hard stops:** `REVIEW_DONE`, `WAITING_FOR_USER`, `BLOCKED`, `IMPLEMENTED`, unrecognized
state, `Waiting For` mismatch, Reviewer == Implementer (unless `Review Independence: fresh-context`), an unapproved dirty working tree,
missing Claude Code/npx, Claude Code runner start failure, an unrecovered timeout/non-zero
exit, `MaxTurns` reached, and the session budget cap. Since v3.1.5 the only dirty-tree
exception is a Reviewer-`BLOCKED` correction whose Git status equals `Changed Files`
exactly. After an interrupted turn, automation may continue only to the independent Reviewer
when the post-turn handoff and scope are exact, or when an exact-scope correction has a proven
before/after content change. Extra files, no change, and malformed states still fail closed.

**Budget semantics:** `-BudgetUsd` is the per-turn cap passed to `--max-budget-usd`.
`-SessionBudgetUsd` is a conservative worst-case authorized-spend cap: before each turn,
if authorized-so-far plus one more per-turn budget would exceed it, the loop stops cleanly.
The script tracks authorized budget, not actual spend.

**Loop log:** each session appends ASCII lines to `HANDOFF_LOOP.log` in the project root -
session parameters, each turn's pre/post state, Claude exit codes, and the final stop
reason. The file is local and ignored by Git (the installer adds the rule); never commit it.

**Exit codes:** same meanings as `cycle` - 0 clean expected stop (non-callable next actor,
MaxTurns, session budget, or a safe route to Reviewer after validated recovery), 1 blocked
(preflight, invalid arguments, invariant, unapproved dirty tree), 2 cancelled confirmation,
3 prerequisite missing, 4 NEXT_TURN.md failure or unrecovered timeout, 5 unrecovered Claude
Code error, 6 mismatch or unrecognized state.

**Safety:** one explicit `yes` confirmation before the session starts (fail-closed - EOF,
empty, or anything else cancels); Bash is disallowed during automated turns; no commit,
push, tag, deploy, database, or secret automation; `cycle` and `run-next` are unchanged.

---

## Protocol Test Harness

Since v0.20.0, a repeatable protocol-level test harness verifies the handoff scripts
without touching your real coordination files.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\protocol-tests.ps1
```

On macOS/Linux:

```bash
bash scripts/protocol-tests.sh
```

`scripts/protocol-tests.ps1` is the full, PowerShell-first suite. Each test builds a
disposable fixture project in a temp directory and runs the real `handoff.ps1` against
it as a child process, asserting on exit codes and printed output. It covers state
routing, turn-ownership mismatch routing, adapter decisions, stop categories, the
release-executor guards, the sequence-advance guards, mirror parity, and the safety
boundaries (dry-run commands change no files and run no git mutations). It never reads
or mutates the real `AI_HANDOFF.md` / `AI_SEQUENCE.md`. Exit code `0` means all checks
passed; `1` means one or more failed.

`scripts/protocol-tests.sh` is an honest Bash companion (Bash is not the executor host
for `release`/`sequence-advance`). It verifies the Bash-side behavior `handoff.sh` is
responsible for - that the PowerShell-only executors are refused honestly and change no
files, and that the canonical/template script mirrors are in sync - and points to the
PowerShell suite for the full coverage. The harness runs no `git` mutations and adds no
deploy/database/secret behavior.

---

## Quick Prompts

Use these short prompts to run the handoff workflow without rewriting the protocol each time.

### Short form

For Codex:

```text
Use the codex-claude-handoff skill. Read AI_HANDOFF.md and continue from the current state.
```

For Claude Code:

```text
Read CLAUDE.md and AI_HANDOFF.md. Continue the protocol from the current state.
```

### Start a Codex review

```text
Use the codex-claude-handoff skill.

Read AI_HANDOFF.md and review the files listed under Changed Files.
Only review the requested scope.
Update AI_HANDOFF.md with your review result.
```

### Ask Codex to prepare a Claude Code task

```text
Use the codex-claude-handoff skill.

Prepare a focused Implementer task in AI_HANDOFF.md.
Set State: READY_FOR_IMPLEMENTATION.
Set Waiting For: Implementer.
Keep the scope limited to the requested files.
```

### Start a Claude Code implementation session

```text
Read CLAUDE.md and AI_HANDOFF.md.

Implement only the current task in AI_HANDOFF.md.
Keep changes limited to the requested scope.
After finishing, update AI_HANDOFF.md with changed files, verification, risks, and next step.
```

### Ask Claude Code to update AI_HANDOFF.md after implementation

```text
Update AI_HANDOFF.md for the work you just completed.

Set State: READY_FOR_REVIEW.
Set Waiting For: Reviewer.
List changed files, verification results, open issues, risks, and the next recommended step.
```

## Natural Request Mode

You do not need to know the protocol states. Paste your request into the Master tool
(Codex by default) and it will classify the task, choose the appropriate gate, set
`AI_HANDOFF.md`, and give the Implementer a focused instruction.

Example:

```text
Add better error handling to the AI chat component.
```

The Master classifies this, selects a gate if needed, and updates `AI_HANDOFF.md`.
You still approve all commits, pushes, deploys, DB work, migrations, secrets, and
production changes.

The Master uses a six-path decision router for natural requests: advisory (answer directly, no handoff), investigation, planning, implementation, user decision, and review. Advisory-first means the Master answers questions and advisory requests directly without creating an Implementer task - only explicit action requests ("add", "fix", "implement") trigger a handoff. Risky topics phrased as questions stay advisory or route to a user decision, not automatic Implementer tasks.

## Daily Workflow

Run this from the project root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\next-step.ps1
```

On macOS/Linux:

```bash
bash scripts/next-step.sh
```

The script reads `AI_HANDOFF.md` and prints a three-block turn dashboard:

- **Handoff Status** - current State, Waiting For, and Current Task.
- **Next Action** - the role/tool that should act next, the action required, and whether a commit is allowed.
- **Prompt** - a ready-to-paste prompt, printed only when the next role is the Master or the Implementer.

The script resolves the next role to the bound tool. Paste the Prompt into that tool. The tool acts, updates `AI_HANDOFF.md`, and the cycle continues.

The `Commit:` line in Next Action is the commit signal:

- `Commit: ALLOWED` means the Reviewer attested technical readiness; the remaining
  step is your commit authorization. Commit only the files listed under Changed Files -
  you approve the guarded commit, you do not re-run the technical verification.
- `Commit: Blocked - ...` means a review or decision is still pending. Do not commit.

Since v0.18.2 the output also prints a `Stop:` / `Stop category:` line naming the stop
category (User Commit Authorization, User Release Authorization, User Decision, Operator Manual Action, Protocol
Repair, Environment/Preflight, or Non-callable Actor) so it is always clear whether a
user decision is required and who or what acts next. See `PROTOCOL_METHOD.md`,
"Stop Routing".

Do not commit `AI_HANDOFF.md`.

## Short Workflow Example

A typical handoff cycle looks like this:

1. **The Master prepares the task.** The Master reads `AI_HANDOFF.md`, analyzes the request, and writes a focused implementation task. It sets `State: READY_FOR_IMPLEMENTATION` and `Waiting For: Implementer`.

2. **The Implementer implements the scoped task.** The Implementer reads `CLAUDE.md` and `AI_HANDOFF.md`, implements only the requested scope, and makes no unrelated changes.

3. **The Implementer updates `AI_HANDOFF.md` to `READY_FOR_REVIEW`.** After finishing, the Implementer records changed files, verification results, and risks, then sets `State: READY_FOR_REVIEW` and `Waiting For: Reviewer`.

4. **The Reviewer reviews only `Changed Files` and attests readiness.** The Reviewer reads `AI_HANDOFF.md`, reviews only the files listed under the `Changed Files` section, and checks the verification evidence. Setting `State: REVIEW_DONE` / `Waiting For: User` is an attestation that the work is technically ready for release.

5. **User grants commit authorization.** The user approves turning the reviewed work into a local commit, or asks Codex in Window Mode to run `commit-approved` with the exact authorization token. Push/tag/release remain separate user decisions. The user is not expected to re-run the technical verification - that is what the Reviewer attested. `AI_HANDOFF.md` is not committed.

`AI_HANDOFF.md` is a working coordination file - it tracks current task state between tools and sessions. It is not a source file and should stay out of version control. A `.gitignore` rule for it is included in `gitignore-snippet.txt` and applied automatically by the install script. The user remains the final approval point for all commits and pushes.

## Protocol Gates

Three optional gates can be inserted before or after implementation depending on task risk.

### Investigation Gate

Use when information is missing before a task can be scoped.

The Master sets `State: NEEDS_INVESTIGATION`. The Implementer gathers evidence only - no source-file edits. The Implementer reports findings and sets `State: READY_FOR_REVIEW`.

### Planning Gate

Use for risky tasks (DB migrations, RLS/Auth, security, deployment, architecture changes, large refactors, production AI routing) or any time the goal is to exercise or enforce the Planning Gate before implementation.

**The Master must not write the implementation plan itself.** The Master's role is to: classify the task as risky or plan-required; set `State: PLAN_REQUIRED` and `Waiting For: Implementer`; write clear plan-only instructions under `Next Recommended Step`.

The Implementer writes a plan only - no source-file edits - and sets `State: PLAN_READY_FOR_REVIEW` and `Waiting For: Reviewer`.

The Reviewer reviews the plan. Outcomes: approve (`READY_FOR_IMPLEMENTATION`), request changes (`PLAN_REQUIRED`), or require user approval (`WAITING_FOR_USER`).

### Verification Gate

After every Implementer implementation, the Reviewer should verify using safe read-only commands (`git status`, `git diff`, typecheck, lint, tests where available). The Reviewer must compare actual changes against `Changed Files` and detect scope creep or unlisted edits before approving.

Good verification evidence includes:
- **Commands run:** list each command and a short result summary (e.g. "git diff: 3 files changed, 28 insertions, 4 deletions")
- **Skipped commands:** state why (e.g. "lint: not run - documentation change only")
- **Manual Check:** state expected vs actual, not just "looks good"

Vague entries like "not run" or "not applicable" without explanation are not sufficient evidence for the Reviewer to approve.

### Unsafe Command Rules

No role may run the following without explicit user approval:

- Deploy commands
- Live database migrations
- Database reset or destructive data operations
- File deletion or permanent removal
- Production configuration changes
- Secret or environment variable changes

If any are required, set `State: WAITING_FOR_USER` and document the required action under `Open Issues`.

### Skill Fallback

If the `codex-claude-handoff` skill is unavailable, the Master should read `.agents/skills/codex-claude-handoff/SKILL.md` and follow it as local protocol instructions, then confirm the current role binding in `.ai/roles/ROLE_ASSIGNMENT.md`.

### Claude Skill Awareness

The Master may ask the Implementer whether relevant project-local or global Claude skills exist when context is missing for a risky task, the user reports a skill change, or a memory/context skill might help recover prior decisions, constraints, or risks.

When asked, the Implementer should report only relevant skills. Memory or context skills may be used to recover task-relevant prior decisions, constraints, and risks. The Implementer must not expose unrelated private memory. The Master should not ask every session - only when it adds value.

### v0.3.0 Out of Scope (now tracked in ROADMAP.md)

The following were deferred at the v0.3.0 phase. They are now tracked as future milestones
in [ROADMAP.md](ROADMAP.md).

- Full automation between Codex and Claude Code
- File watcher or event-driven orchestration
- Full Codex <-> Claude automation as default background behavior. The adapter-driven
  `loop` can now opt in to Master and Reviewer turns per session, but User/release decisions
  remain hard stops and broader chat-window orchestration is still being built.
- Full shared memory layer
- `AI_SKILLS.md` registry
- Automatic discovery or ranking of newly released provider models. v3.4.0 resolves
  stable capability profiles through a replaceable local mapping instead.
- Token-budget system

## Tested Workflow

This protocol was tested in multiple stages.

### Manual install test

The template files were manually installed into a fresh test project.

Verified behavior:

- `AGENTS.md` was copied into the project root.
- `CLAUDE.md` was copied into the project root.
- `AI_HANDOFF.md` was copied into the project root.
- `.gitignore` was configured to ignore `AI_HANDOFF.md`.
- Git tracked only stable files.
- `AI_HANDOFF.md` remained local.

### End-to-end handoff test

A fresh test project was used to validate the workflow.

Verified behavior:

- A task was written into `AI_HANDOFF.md`.
- Claude Code implemented only the requested scope.
- Claude Code updated `AI_HANDOFF.md`.
- Codex reviewed only the file listed under `Changed Files`.
- Codex requested a correction when the output was incomplete.
- The correction was applied.
- Codex approved the final result.
- Only the intended changed file was committed.

### Codex Skill test

The Codex Skill was tested in a project with an active `AI_HANDOFF.md`.

Verified behavior:

- Codex read `AI_HANDOFF.md` first.
- Codex identified `State`.
- Codex identified `Waiting For`.
- Codex recognized when it was Codex's turn.
- Codex stated that it should review only files listed under `Changed Files`.
- Codex did not modify files during the read-only test.

### Package-level install test

The full package was tested in a fresh project using `scripts/install.ps1`.

Verified behavior:

- The installer copied `AGENTS.md`, `CLAUDE.md`, and `AI_HANDOFF.md`.
- The installer created `.gitignore`.
- `AI_HANDOFF.md` was correctly ignored by Git.
- Claude Code read the installed handoff files and created `PACKAGE_TEST.md`.
- Codex reviewed the result and requested a correction.
- Claude Code corrected the missing title.
- Codex approved the final result.
- Only the stable protocol files and the intended test output were committed.

### v0.3.1 validation - Planning Gate and Verification Gate

The v0.3.1 protocol gates were validated in a real project.

Verified behavior:

- Codex classified the task as risky and set `State: PLAN_REQUIRED` / `Waiting For: Claude Code`.
- Claude Code wrote a plan only and did not modify source files.
- Claude Code set `State: PLAN_READY_FOR_REVIEW` / `Waiting For: Codex`.
- Codex reviewed and approved the plan.
- Claude Code implemented the approved scope.
- Codex ran the Verification Gate using `git diff` and `npm.cmd run lint`.
- Codex caught two real issues: the timeout timer was not cleared after a successful AI response, and lint was reported inaccurately.
- Claude Code fixed the timeout cleanup and corrected the verification report.
- Codex approved.
- User committed and pushed: `9d037ed Improve AI chat production error handling`.
- Final gym status was clean.

### v0.6.0 validation - Codex-Led Operating Mode

The v0.6.0 Codex-Led Operating Mode was validated successfully in the real gym project.

Verified behavior:

- The gym project was updated to v0.6.0 without overwriting project-specific `AGENTS.md` context.
- The user gave Codex a natural AI chat improvement request without specifying a State or Gate.
- Codex classified the task as `NEEDS_INVESTIGATION`.
- Claude Code performed a read-only investigation without modifying source files.
- Codex reviewed the findings and narrowed the work to a safe UI-only implementation.
- Claude Code implemented the approved two-file change in `app/chat/chat-interface.tsx` and `app/my-plan/chat-system.tsx`.
- Codex reviewed and approved.
- User committed and pushed: `0ca1576 Improve AI chat error state UX`.
- Final gym status was clean.

## Shared Skill Architecture

The protocol ships with a shared canonical protocol folder plus portable Skill entry
points for Codex and Claude Code. In the source repository, both Skill folders also
carry the self-contained public-beta setup payload used by compatible skills clients.

### Layout

```text
.ai/roles/ROLE_ASSIGNMENT.md        <- role-to-tool binding
.ai/skills/codex-claude-handoff/    <- shared source of truth
  README.md        human-facing overview
  SKILL.md         shared protocol index and role model (skill entrypoint)
  MASTER.md        Master + Reviewer protocol: decision router, gates, states, review
  IMPLEMENTER.md   Implementer protocol: investigation mode, planning mode, implementation
  ADAPTERS.md      adapter registry and automation capability contract
  CODEX.md         Codex entry pointer (resolves role -> MASTER.md or IMPLEMENTER.md)
  CLAUDE.md        Claude Code entry pointer (resolves role -> IMPLEMENTER.md or MASTER.md)
  CAPABILITIES.md  agent capability profile (tool strengths + default role binding)
  MODEL_ROUTING.json stable capability-profile to current Claude model mapping
  VERSION          installed protocol version

.agents/skills/codex-claude-handoff/          <- Codex Skill + bundled setup payload
.claude/skills/codex-claude-handoff/          <- Claude Skill + identical setup payload
```

After project setup, the runtime protocol content lives in
`.ai/skills/codex-claude-handoff/`. The bundled Skill payload exists to create that
project-local installation without fetching additional code.

### File Roles

| File | Role |
|---|---|
| `.ai/roles/ROLE_ASSIGNMENT.md` | Role-to-tool binding (Master / Implementer / Reviewer) |
| `.ai/skills/codex-claude-handoff/SKILL.md` | Shared source of truth - protocol index and role model |
| `.ai/skills/codex-claude-handoff/MASTER.md` | Master + Reviewer role protocol |
| `.ai/skills/codex-claude-handoff/IMPLEMENTER.md` | Implementer role protocol |
| `.ai/skills/codex-claude-handoff/ADAPTERS.md` | Adapter registry and automation capability contract |
| `.ai/skills/codex-claude-handoff/MODEL_ROUTING.json` | Replaceable project-local mapping from stable capability profiles to current Claude models |
| `.ai/skills/codex-claude-handoff/CODEX.md` | Codex entry pointer - resolves Codex's role |
| `.ai/skills/codex-claude-handoff/CLAUDE.md` | Claude Code entry pointer - resolves Claude Code's role |
| `.agents/skills/codex-claude-handoff/` | Codex-facing portable Skill and offline setup payload |
| `.claude/skills/codex-claude-handoff/` | Claude-facing byte-identical Skill and offline setup payload |
| Root `CLAUDE.md` | Claude Code **operational entry** file (customized per project) - separate from the skill folder |
| `AI_HANDOFF.md` | Execution state - dynamic, local, not committed |

Root `CLAUDE.md` remains the Claude Code operational behavior file. It is not replaced by the skill folder.

### Install

The direct installer copies the canonical shared folder and both portable entry
points into target projects. A skills CLI installation first copies the standalone
Skill payload; after explicit approval, its local setup installs the same canonical
project files. Existing files are not refreshed without an explicit force/update path.

### Skill Location Distinction

Codex and Claude Code discover the protocol through different channels:

- **Codex** reads `.agents/skills/codex-claude-handoff/SKILL.md`. It offers approved
  first-use setup when `.ai/` is absent, then follows the canonical protocol.
- **Claude Code** discovers the same portable entry point under `.claude/skills/` and
  follows the role binding and canonical protocol after setup.

Because of this, when asked to "find the handoff skill", Claude Code should not search only `.claude/skills/`. If the protocol is installed, also check `.agents/skills/codex-claude-handoff/SKILL.md` and the canonical `.ai/skills/codex-claude-handoff/` folder.

## Codex Skill

This repository includes a Codex Skill for the handoff protocol.

Codex adapter path:

```text
.agents/skills/codex-claude-handoff/SKILL.md
```

The Skill installs the bundled protocol on approved first use when necessary. Once
installed, Codex reads `CODEX.md`, which resolves its current role via
`.ai/roles/ROLE_ASSIGNMENT.md` and sends it to the matching role protocol
(`MASTER.md` by default), plus `SKILL.md` for the shared index.

When active, Codex should:

- Read `AI_HANDOFF.md` first.
- Check `State`.
- Check `Waiting For`.
- Avoid acting if it is not Codex's turn.
- Prepare focused tasks for Claude Code.
- Review only files listed under `Changed Files` by default.
- Update `AI_HANDOFF.md` when analysis or review is complete.

The skill does not replace the template files.

The project still needs:

```text
AGENTS.md
CLAUDE.md
AI_HANDOFF.md
AI_SEQUENCE.md
```
Use the install script or manual install steps to place those files into the target project. `AI_HANDOFF.md` and `AI_SEQUENCE.md` stay local and ignored by Git.

## Install Script

PowerShell (`install.ps1`) and Bash (`install.sh`) install scripts are available for Windows and macOS/Linux respectively.

Use them to install the handoff protocol files into another project without copying manually.

### Run the installer

From this repository root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -TargetPath "C:\path\to\your-project"
```

Example:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -TargetPath "C:\Users\user\Desktop\projects\my-project"
```

These commands explicitly bypass the current process's script policy; they do not change
the machine-wide PowerShell policy. This is required on systems where the policy is
`Restricted`.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -TargetPath "C:\path\to\your-project"
```

On macOS/Linux, use the Bash installer:

```bash
bash scripts/install.sh /path/to/your-project
```

Example:

```bash
bash scripts/install.sh ~/projects/my-project
```

After install, mark the Bash scripts executable:

```bash
chmod +x /path/to/your-project/scripts/handoff.sh /path/to/your-project/scripts/next-step.sh /path/to/your-project/scripts/protocol-tests.sh
```

### What the installer does

The installer copies these files into the target project:

**Root protocol files:**
```text
AGENTS.md
CLAUDE.md
AI_HANDOFF.md
AI_SEQUENCE.md
```

**Shared canonical skill architecture:**
```text
.ai/skills/codex-claude-handoff/VERSION
.ai/skills/codex-claude-handoff/README.md
.ai/skills/codex-claude-handoff/SKILL.md
.ai/skills/codex-claude-handoff/MASTER.md
.ai/skills/codex-claude-handoff/IMPLEMENTER.md
.ai/skills/codex-claude-handoff/PROTOCOL_METHOD.md
.ai/skills/codex-claude-handoff/ADAPTERS.md
.ai/skills/codex-claude-handoff/CODEX.md
.ai/skills/codex-claude-handoff/CLAUDE.md
.ai/skills/codex-claude-handoff/CAPABILITIES.md
.ai/roles/ROLE_ASSIGNMENT.md
```

**Tool-specific skill adapters:**
```text
.agents/skills/codex-claude-handoff/SKILL.md
.claude/skills/codex-claude-handoff/SKILL.md
```

**Workflow scripts:**
```text
scripts/handoff.ps1
scripts/next-step.ps1
scripts/handoff.sh
scripts/next-step.sh
scripts/protocol-tests.ps1
scripts/protocol-tests.sh
```

It also creates or updates:

```text
.gitignore
```

and ensures these rules exist:

```gitignore
AI_HANDOFF.md
NEXT_TURN.md
USER_REQUEST.md
HANDOFF_LOOP.log
AI_SEQUENCE.md
```

### Safety behavior

The installer does not overwrite existing protocol files or skill files.

If any of these files already exist in the target project, they are skipped:

**Root files:**
```text
AGENTS.md
CLAUDE.md
AI_HANDOFF.md
AI_SEQUENCE.md
```

**Skill files:**
```text
.ai/skills/codex-claude-handoff/VERSION
.ai/skills/codex-claude-handoff/README.md
.ai/skills/codex-claude-handoff/SKILL.md
.ai/skills/codex-claude-handoff/MASTER.md
.ai/skills/codex-claude-handoff/IMPLEMENTER.md
.ai/skills/codex-claude-handoff/PROTOCOL_METHOD.md
.ai/skills/codex-claude-handoff/ADAPTERS.md
.ai/skills/codex-claude-handoff/CODEX.md
.ai/skills/codex-claude-handoff/CLAUDE.md
.ai/skills/codex-claude-handoff/CAPABILITIES.md
.ai/roles/ROLE_ASSIGNMENT.md
.agents/skills/codex-claude-handoff/SKILL.md
.claude/skills/codex-claude-handoff/SKILL.md
```

**Workflow scripts:**
```text
scripts/handoff.ps1
scripts/next-step.ps1
scripts/handoff.sh
scripts/next-step.sh
scripts/protocol-tests.ps1
scripts/protocol-tests.sh
```

This prevents accidental loss of project-specific instructions, customized skill adapters, or customized workflow scripts.

### Verify after install

In the target project, run:

```powershell
git status
```

Expected result:

```text
AGENTS.md
CLAUDE.md
.gitignore
.ai/skills/codex-claude-handoff/VERSION
.ai/skills/codex-claude-handoff/README.md
.ai/skills/codex-claude-handoff/SKILL.md
.ai/skills/codex-claude-handoff/MASTER.md
.ai/skills/codex-claude-handoff/IMPLEMENTER.md
.ai/skills/codex-claude-handoff/PROTOCOL_METHOD.md
.ai/skills/codex-claude-handoff/ADAPTERS.md
.ai/skills/codex-claude-handoff/CODEX.md
.ai/skills/codex-claude-handoff/CLAUDE.md
.ai/skills/codex-claude-handoff/CAPABILITIES.md
.ai/roles/ROLE_ASSIGNMENT.md
.agents/skills/codex-claude-handoff/SKILL.md
.claude/skills/codex-claude-handoff/SKILL.md
scripts/handoff.ps1
scripts/next-step.ps1
scripts/handoff.sh
scripts/next-step.sh
scripts/protocol-tests.ps1
scripts/protocol-tests.sh
```

`AI_HANDOFF.md` should not appear in `git status`, because it should remain local and ignored by Git. Same for `NEXT_TURN.md`, `USER_REQUEST.md`, `HANDOFF_LOOP.log`, and `AI_SEQUENCE.md`.

Then verify the workflow scripts work:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 status
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 next
```

On macOS/Linux (Bash):

```bash
bash scripts/handoff.sh status
bash scripts/next-step.sh
```

Both should run successfully from the target project root.

## Manual Install - Step by Step

Use these steps inside any project where you want Codex and Claude Code to coordinate through this protocol.

### 1. Copy the template files into your project root

From this repository, copy:

```text
templates/AGENTS.md
templates/CLAUDE.md
templates/AI_HANDOFF.md
templates/AI_SEQUENCE.md
templates/gitignore-snippet.txt
```

Into the root folder of your target project.

Your target project should then look like this:

```text
your-project/
  AGENTS.md
  CLAUDE.md
  AI_HANDOFF.md
  AI_SEQUENCE.md
  package.json
  app/
  src/
  ...
```

The exact project files may differ. The important point is that `AGENTS.md`, `CLAUDE.md`, `AI_HANDOFF.md`, and `AI_SEQUENCE.md` sit at the project root.

### 2. Add the local protocol files to `.gitignore`

Open your target project `.gitignore` file and add the rules from
`templates/gitignore-snippet.txt`:

```gitignore
# Local AI handoff context
AI_HANDOFF.md
NEXT_TURN.md
USER_REQUEST.md
HANDOFF_LOOP.log
AI_SEQUENCE.md
```

This keeps local task and sequence context out of Git.

If your project does not have a `.gitignore` file yet, create one.

On Windows PowerShell, you can create it safely with:

```powershell
Set-Content -Path .gitignore -Value "# Local AI handoff context`nAI_HANDOFF.md`nNEXT_TURN.md`nUSER_REQUEST.md`nHANDOFF_LOOP.log`nAI_SEQUENCE.md" -Encoding utf8
```

Then verify that the local files are ignored:

```bash
git status
```
Expected result: `AI_HANDOFF.md` and `AI_SEQUENCE.md` should not appear in the list of files to commit.

### 3. Customize `AGENTS.md`

Open:

```text
AGENTS.md
```

Replace the placeholder sections with the real project context:

- Project Overview
- Tech Stack
- Architecture Rules
- Do Not Touch

This file tells Codex how to understand and review the project.

### 4. Review `CLAUDE.md`

Open:

```text
CLAUDE.md
```

Usually you do not need to change much here.

This file tells Claude Code how to behave:

- implement only approved tasks
- keep changes small
- update `AI_HANDOFF.md` after implementation
- report changed files and verification results

### 5. Start the first handoff

Open:

```text
AI_HANDOFF.md
```

Set the first task manually, or ask the Master to prepare it.

Typical starting state:

```md
State: NEEDS_ANALYSIS
Waiting For: Master
```

After the Master prepares an Implementer task, it should set:

```md
State: READY_FOR_IMPLEMENTATION
Waiting For: Implementer
```

### 6. Commit the stable protocol files

Commit only the stable files:

```bash
git status
git add AGENTS.md CLAUDE.md .gitignore
git commit -m "Add Codex-Claude handoff protocol"
git push
```

Do not commit `AI_HANDOFF.md` or `AI_SEQUENCE.md` - they are local files listed in `.gitignore`.

## Basic Workflow

### 1. User asks the Master to analyze a task

The Master reads:

```text
AI_HANDOFF.md
AGENTS.md
```

Then the Master prepares the task for the Implementer by setting:

```md
State: READY_FOR_IMPLEMENTATION
Waiting For: Implementer
```

### 2. The Implementer implements

The Implementer reads:

```text
AI_HANDOFF.md
CLAUDE.md
AGENTS.md
```

The Implementer implements only the requested scope.

After finishing, the Implementer updates `AI_HANDOFF.md` and sets:

```md
State: READY_FOR_REVIEW
Waiting For: Reviewer
```

### 3. The Reviewer reviews

The Reviewer reviews only files listed under:

```md
## Changed Files
```

Then the Reviewer sets:

```md
State: REVIEW_DONE
Waiting For: User
```

### 4. User approves and commits

The user commits the approved change.

Recommended Git flow:

```bash
git status
git add AGENTS.md CLAUDE.md .gitignore
git commit -m "Add Codex-Claude handoff protocol"
git push
```

Do not commit `AI_HANDOFF.md` or `AI_SEQUENCE.md` - they are local files listed in `.gitignore`.

## Two-Way Dialogue

The protocol supports scoped, two-directional questions so the Master and the Implementer can resolve uncertainty without escalating to the user. Each exchange is a discrete turn - there is no automatic loop, and commit stays blocked while a dialogue state is active.

- `QUESTION_FOR_MASTER` - The Implementer asks the Master a scoped question (ambiguous scope, a design choice the Master owns). The Master answers, then returns the working state.
- `QUESTION_FOR_IMPLEMENTER` - The Master asks the Implementer a scoped question (repo reality, feasibility, verification). The Implementer answers read-only.
- `RE_GATE_REQUESTED` - The Implementer finds mid-implementation that the task is riskier or larger than scoped; the Master re-routes it through the Decision Router.

Questions and answers are logged under a `## Dialogue / Open Questions` section in `AI_HANDOFF.md`. The pre-v0.13.0 names `QUESTION_FOR_CODEX` and `QUESTION_FOR_CLAUDE` are still accepted by the workflow scripts as aliases.

## Allowed States

| State | Meaning |
|---|---|
| `NEEDS_ANALYSIS` | The Master should analyze before the Implementer can start. |
| `NEEDS_INVESTIGATION` | Investigation needed; the Implementer gathers evidence only, no source edits. |
| `PLAN_REQUIRED` | Risky task; the Implementer writes a plan only before implementation. |
| `PLAN_READY_FOR_REVIEW` | Plan written; the Reviewer reviews before approving implementation. |
| `READY_FOR_IMPLEMENTATION` | Task is defined and the Implementer should implement. |
| `IMPLEMENTED` | The Implementer finished and no review is required. |
| `READY_FOR_REVIEW` | The Implementer finished and the Reviewer should review. |
| `REVIEW_DONE` | The Reviewer attested technical readiness; the user grants commit authorization. |
| `QUESTION_FOR_MASTER` | The Implementer asked the Master a scoped question; no source edits while waiting. |
| `QUESTION_FOR_IMPLEMENTER` | The Master asked the Implementer a scoped question; the Implementer answers read-only. |
| `RE_GATE_REQUESTED` | The Implementer found the task riskier/larger than scoped; the Master re-routes. |
| `BLOCKED` | Work is blocked. Reason must be documented. |
| `WAITING_FOR_USER` | User input or approval is needed. |

## Current Scope

This repository currently includes:

1. reusable templates
2. manual install instructions
3. PowerShell install script
4. Codex Skill
5. tested manual, end-to-end, skill, and package-level workflows
6. protocol gates: Investigation Gate, Planning Gate, Verification Gate, unsafe command rules, skill fallback, Claude skill awareness

Next possible steps:

1. evaluate whether Claude Code needs a separate skill or whether `CLAUDE.md` is sufficient
2. improve cross-platform installation
3. add release/versioning once the workflow stabilizes

See [ROADMAP.md](ROADMAP.md) for the full milestone plan and acceptance criteria.

## Release Discipline

The following checklist applies before bumping a version and creating a release commit.
Both the Master and the Implementer should verify these before handing off to the Reviewer.
The checklist is the roles' attestation duty: after the Reviewer sets `REVIEW_DONE`, the
user's step is commit/release authorization, not re-verification.

See [ROADMAP.md](ROADMAP.md) for planned milestones and their acceptance criteria.

### Release Checklist

- Working tree status understood: `git status --short --branch` shows only intended changes.
- Version files updated: `.ai/skills/codex-claude-handoff/VERSION` and its `templates/` mirror
  both contain the new version string.
- Changelog entry added: `CHANGELOG.md` has a top entry for the new version.
- Canonical/template mirrors checked: every file in `.ai/skills/codex-claude-handoff/` has a
  matching file in `templates/.ai/skills/codex-claude-handoff/` with identical content.
- Scripts checked: if any `.ps1` script was changed, run the PowerShell parser on it
  (`[System.Management.Automation.Language.Parser]::ParseFile`) and confirm zero syntax errors.
  If scripts were not changed, note that parser checks were skipped.
- `git diff --check`: no trailing whitespace or line-ending issues.
- Changed files accurate: the `Changed Files` list in `AI_HANDOFF.md` matches
  `git status --short --untracked-files=all` before the Reviewer reviews. (`git diff --stat`
  shows tracked file changes but omits new untracked files; use the status command instead.)
- Local-only files not staged: `AI_HANDOFF.md`, `NEXT_TURN.md`, `USER_REQUEST.md`,
  `HANDOFF_LOOP.log`, and `AI_SEQUENCE.md` do not appear in the staged file list.

### v0.4.0 validation

v0.4.0 was validated in the real `gym` project with a small AI chat wording task.
The workflow confirmed that `next-step.ps1` can guide the user through Codex -> Claude Code -> Codex -> User using short ready-to-paste prompts.
