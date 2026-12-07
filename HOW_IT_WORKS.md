# How It Works

`codex-claude-handoff` is a supervised workflow for using Codex and Claude Code in the same project.

It is not magic background autonomy. The tools coordinate through local files in the project folder.

## Shared Folder Model

Codex and Claude Code must both be opened on the same project directory.

For the clearest user workflow, open that project folder in VS Code and keep the Codex
and Claude Code windows or extensions pointed at the same folder. The protocol does not
provide a native VS Code extension or hidden chat bridge; the shared context is the local
handoff files below. The VS Code integrated terminal is also the recommended place for
the bounded helper commands.

The important files are:

- `AI_HANDOFF.md` - the source of truth for the current task, state, next actor, changed files, verification, and review result.
- `USER_REQUEST.md` - the latest natural-language request from the user.
- `NEXT_TURN.md` - a generated brief for the next actor.
- `.ai/roles/ROLE_ASSIGNMENT.md` - binds Master, Reviewer, and Implementer to concrete tools.
- `.ai/skills/codex-claude-handoff/` - the protocol instructions.
- `scripts/handoff.ps1` - the local helper command.

## Roles

- **Master** routes requests and writes clear task instructions.
- **Implementer** investigates or edits files.
- **Reviewer** checks scope and verification.
- **User** approves commits, pushes, tags, releases, deploys, secrets, and production decisions.

The Implementer never approves its own work.

Which tool holds which role is the user's first choice (since v3.18.0). A fresh install
is `Setup: pending` and work commands stop with exit code 14 until `handoff.ps1 setup`
records it, through a small window on Windows or as flags (`-Players`, `-Master`). With
two players the Master's tool implements and the other tool reviews, so the Reviewer
questions the plan as well as the code. With one player that tool holds every role under
`fresh-context`. Installs made before v3.18.0 keep their binding (by default Codex as
Master and Reviewer, Claude Code as Implementer).

## Switching Roles

Roles are not permanently tied to one tool. With explicit user approval, a role is
changed with `handoff.ps1 roles -SetRole <role> -SetTool <tool>` (since v3.15.0),
which validates the swap, moves the derived Task Actors in `AI_HANDOFF.md` with it,
and writes the Role Swap History row. `roles -Window` shows a live indicator with
one-click swaps (Windows). The Reviewer never shares a context with the Implementer: by
default it is a different tool, and with `Review Independence: fresh-context` (since
v3.17.0) it may be the same tool, reviewing in a separate read-only run the harness
starts. commit-check, commit-approved and release-check then accept only that harness
verdict. A second vendor's review is the stronger check; two tools remain recommended.
Every new turn rereads the role table and fails closed if the handoff is stale.

## Normal Flow

1. User starts a request with `handoff.ps1 start`.
2. Codex reads `USER_REQUEST.md` and `AI_HANDOFF.md`.
3. Codex routes the task to investigation, implementation, review, or user decision.
4. Claude investigates or implements.
5. Codex reviews.
6. User approves the guarded commit.

## Daily Commands

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 doctor
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 work
```

Use `doctor` when setup feels wrong.

Use `work` whenever you do not know the next step.

Use `verify` to run the project's checks and record the result (since v3.20.0).

Use `preset` to see the task's depth level, and `preset -Set critical` to raise it (since v3.20.1).
Use `preset -Set quick` for a small task you will review yourself; it asks you to type `quick` (since v3.20.2).

## Automation Boundary

`cycle` can run one automated Claude Code Implementer turn for either implementation
or read-only investigation:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\handoff.ps1 cycle -Yes -BudgetUsd 2 -TimeoutSeconds 240
```

`cycle` still stops for Codex review and user commit approval. For one explicitly authorized
session, `loop -IncludeMaster -IncludeReviewer` can run Master -> Claude Implementer -> Codex
Reviewer and then stops at the user's commit approval.

`NEEDS_INVESTIGATION` no longer requires opening Claude Code manually. The bounded runner
uses Claude Code `--safe-mode` to disable ambient plugins and hooks, and it fails closed if
an investigation changes any non-handoff file.

On Windows, keep the full `powershell.exe -NoProfile -ExecutionPolicy Bypass -File`
prefix shown above. It works when the current execution policy is `Restricted` without
changing the machine-wide policy.

This project is designed for supervised human-in-the-loop use, not full unattended autonomy.

## Safety Model

- No commit without `commit-approved`.
- No push/tag/release without explicit user authorization.
- No deploy, database, secret, or production configuration changes without user approval.
- No-op turns fail closed.
- Timeouts and non-zero exits fail closed. The v3.1.5 exact-scope recovery exception only
  routes proven correction work to independent review; it never converts a failed turn into
  approval. In v3.1.6, that Reviewer also verifies relevant safe local checks and blocks when
  preservation or backward-compatibility requirements are not adequately demonstrated.
- Safe recovery routes only to the independent Reviewer; it is never implementation approval.
- A risky task gets two reviews (since v3.20.1). Each task has a depth level, the Status line
  `- Task Preset: standard` or `- Task Preset: critical`; no line is `standard`. A task whose
  changed files touch secrets (`.env`, `.mcp.json`, `.codex/config.toml`, `*.pem`, `*.key`,
  `*.p12`, `*.pfx`, `credentials.json`, `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`), a
  database (`*.sql`, `migrations/`, `migration/`, `migrate/`, `alembic/`,
  `prisma/schema.prisma`, `Authorized Operations: database`), auth (`auth/`,
  `authentication/`, `authorization/`, `auth.*`) or payments (`payment`, `billing`, `stripe`)
  is `critical` whatever the line says, and cannot be lowered. A staged rename counts by its
  old path too. A `critical` task needs two
  review passes through `review-run` and `review-apply`, the code review and then a security
  review, each with a harness record bound to the file hashes; commit and release need both
  for the same bytes, and a `REVIEW_DONE` set by hand does not count. The Master proposes
  the level (`TASK_PRESET:`), only ever upward; the user sets it with `preset -Set` or the
  roles window. A broken line (two lines, an unknown value) makes review, commit and
  release refuse.
- A small task can skip the review, by the user's choice only (since v3.20.2). The level
  `quick` means the Implementer, then the Verifier, then the user, with no Reviewer. It
  applies to at most 5 changed files and never to a sensitive task; the Master can only
  suggest it, `preset -Set quick` asks the user to type `quick`, and a level, an
  authorization or an end state an agent turn changed is put back after the turn. `commit-approved` and `release` run the checks again
  and go on only on that PASS and the user's token. An agent turn on a quick task that
  changes what the checks run without showing in git (a file under `node_modules`, an
  ignored `.npmrc`) leaves a Quick Hold: the task is standard until the user reinstalls
  the dependencies and sets quick again. If the harness cannot finish the boundary of any
  agent turn (put the protocol files back, clean its capture, hold its processes in a job),
  it writes an integrity hold: no review or Master capture is applied and nothing is
  committed or released, at any level. The user checks and restores the files with git, then
  runs the typed `integrity-clear`, which only checks they can be written and the Status is
  sound before it removes the hold.
- Checks are run by the harness, not claimed by an agent (since v3.20.0). `handoff.ps1 verify`
  runs the project's `typecheck`, `test` and `build` scripts from `package.json` (or this
  repository's protocol suite), decides by exit code (the suite also needs a `Results` line
  with 0 failed, as before), and writes `VERIFY_LAST.json`, bound to
  the task, `HEAD` and every file `git status` shows with its SHA-256. `work`, `status` and
  the commit plan show it as PASS, FAIL, NO CHECKS, NOT RUN, STALE or UNREADABLE. In this
  version it reports and does not block, and `review-run` keeps running `typecheck` and
  `test` only: a build can write files and change what a review sees. It knows
  `package.json` only, so a Python project gets NO CHECKS. A project that is a subfolder of
  its git repository gets no record (the line says NO RECORD and why), because `git status`
  names paths from the repository's top. While `verify` runs, `cycle`, `loop`, `review-run`
  and `master-run` refuse to start. `verify` itself is refused while a turn that holds a run
  marker runs (an automated Implementer turn, a read-only Claude Code turn, another
  `verify`). It is not refused during `review-run`'s checks, between two `loop` turns, or
  during a Codex read-only turn, which hold none; after the first two, the read-only Claude
  Code turn that follows refuses to start (exit 1). `verify` runs its checks in a process of
  its own, so `stop` ends them without closing the terminal it was typed in. Start `verify`
  when nothing else runs.
- An automated Implementer turn that ends through the harness leaves no `VERIFY_LAST.json`:
  the harness deletes it after the turn. A harness killed mid-turn, a process the turn left
  running, or an agent with a shell in a chat window can still leave one. The record is as
  trustworthy as the machine it runs on.
- Any extra file, no-change turn, or malformed handoff remains blocked.

## Recommended Practice

- Keep Codex and Claude Code opened on the same project folder.
- Work on one handoff task at a time.
- Start small.
- Use `work` before guessing.
- Use `doctor` when something feels off.
- Treat `AI_HANDOFF.md` as local coordination, not a file to commit.
