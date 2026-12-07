param(
    [Parameter(Position = 0)]
    [string]$Command,
    [Parameter(Position = 1)]
    [string]$Request,
    [string]$Version,
    [string]$Message,
    [string]$Authorize,
    [string]$ReleasedVersion,
    [string]$Commit,
    [string]$Tag,
    [string]$NextTask,
    [string]$SetRole,
    [string]$SetTool,
    [string]$ReviewIndependence,
    [string]$Players,
    [string]$Master,
    [string]$SupersededVersions,
    [string]$ModelProfile,
    [string]$Model,
    [string]$CodexModel,
    [string]$CodexEffort,
    [string]$Set,
    [int]$TimeoutSeconds = 180,
    [switch]$Yes,
    [switch]$IncludeMaster,
    [switch]$IncludeReviewer,
    [switch]$Window,
    [switch]$WindowOff,
    [switch]$Clip,
    [switch]$CopyPrompt,  # backward-compatible alias for -Clip
    [switch]$CheckUpdates,
    [switch]$AllowModelEscalation,
    [switch]$Activate,
    [string]$Standard,
    [string]$CheapReadonly,
    [string]$Economy,
    [string]$HighReasoning,
    [decimal]$BudgetUsd = 2,
    [int]$MaxTurns = 3,
    [decimal]$SessionBudgetUsd = 6
)

if ($CopyPrompt) { $Clip = $true }

# v3.11.0: kept so a background run can be relaunched with exactly the arguments given.
$ScriptBoundParameters = @{} + $PSBoundParameters

# v3.20.0: verify runs its checks in a process of its own (Invoke-Verify). The process it
# starts is told the starter's id through this variable, which is taken out of the
# environment at once, so nothing this run starts inherits it.
$VerifyParentVariable = "HANDOFF_VERIFY_PARENT_PID"
$VerifyParentClaim = [System.Environment]::GetEnvironmentVariable($VerifyParentVariable, "Process")
if ($null -ne $VerifyParentClaim) { [System.Environment]::SetEnvironmentVariable($VerifyParentVariable, $null, "Process") }

# v3.10.1: an Implementer turn that edits several files routinely needs more than three
# minutes. At 180 seconds a real turn was killed mid-edit and left partial work that took
# a review and a correction round to repair. cycle and loop default to 600 seconds; an
# explicit -TimeoutSeconds still wins, and the capture commands keep 180.
if (-not $PSBoundParameters.ContainsKey('TimeoutSeconds') -and (@('cycle', 'run-next', 'loop') -contains $Command)) {
    $TimeoutSeconds = 600
}
# v3.13.0: wait blocks on an already-running background run, so its ceiling is a whole run.
if (-not $PSBoundParameters.ContainsKey('TimeoutSeconds') -and $Command -eq 'wait') {
    $TimeoutSeconds = 1800
}
# v3.20.2 (review fix): every wait is in milliseconds as an Int32. A larger -TimeoutSeconds made
# the wait throw after the agent had started, before its process could be stopped.
$MaxTimeoutSeconds = [int]([int]::MaxValue / 1000) - 1
if ($TimeoutSeconds -gt $MaxTimeoutSeconds) {
    Write-Host "handoff.ps1 $Command blocked."
    Write-Host "Reason: -TimeoutSeconds must be at most $MaxTimeoutSeconds (got: $TimeoutSeconds)."
    Write-Host "Stop category: Environment/Preflight - not a user decision."
    exit 1
}

# Some Windows hosts can expose both Path and PATH in the process environment. PowerShell's
# Start-Process fails before launching children when those case-only duplicates exist.
if ($env:OS -eq "Windows_NT") {
    $pathValue = $env:Path
    if ([string]::IsNullOrEmpty($pathValue)) { $pathValue = $env:PATH }
    [System.Environment]::SetEnvironmentVariable("PATH", $null, "Process")
    if (-not [string]::IsNullOrEmpty($pathValue)) {
        [System.Environment]::SetEnvironmentVariable("Path", $pathValue, "Process")
    }
}

$HandoffFile = Join-Path (Get-Location) "AI_HANDOFF.md"

if (-not (Test-Path $HandoffFile) -and $Command -ne "doctor") {
    Write-Host "No AI_HANDOFF.md found. Run from your project root."
    exit 1
}

$Lines = @()
if (Test-Path $HandoffFile) {
    $Lines = Get-Content -Encoding UTF8 -Path $HandoffFile
}

# --- Shared parser ---

function Get-SectionLines {
    param([string[]]$Lines, [string]$Heading)
    $inSection = $false
    $result = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $Lines) {
        if ($line.TrimEnd() -eq "## $Heading") { $inSection = $true; continue }
        if ($inSection) {
            if ($line -match "^##\s") { break }
            $result.Add($line)
        }
    }
    return $result.ToArray()
}

# v3.20.2 (review fix): the sections the gates read must each appear once. A second '## Status'
# straight after the first is read as part of it (and its State wins), and one further down is
# not read at all, so either way the document says two things. It is refused by review, commit
# and release, and an agent turn that wrote one has it removed (Restore-AgentTurnBoundary).
# Returns the reason, or "".
$HandoffSingleSections = @("Status", "Changed Files", "Last Update", "Task Actors", "Plan")
function Get-HandoffStructureError {
    param([string[]]$FromLines = $Lines)
    foreach ($heading in $HandoffSingleSections) {
        $count = @($FromLines | Where-Object { ([string]$_).TrimEnd() -ieq "## $heading" }).Count
        if ($count -gt 1) {
            return "AI_HANDOFF.md has $count '## $heading' sections, and the gates read exactly one. Keep the one that is true and remove the others by hand before continuing."
        }
    }
    return ""
}

function Get-SectionContent {
    param([string[]]$Lines, [string]$Heading)
    return ((Get-SectionLines -Lines $Lines -Heading $Heading) -join "`n").Trim()
}

# Backward-compatible state aliases (pre-v0.13.0 tool-named dialogue states)
$StateAlias = @{
    "QUESTION_FOR_CODEX"  = "QUESTION_FOR_MASTER"
    "QUESTION_FOR_CLAUDE" = "QUESTION_FOR_IMPLEMENTER"
}

function Read-HandoffState {
    param([string[]]$Lines)
    $status = @{ State = "(unknown)"; WaitingFor = "(unknown)"; CurrentTask = "(unknown)"; ModelProfile = "auto" }
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Status")) {
        if ($line -match "^- State:\s*(.+)")        { $status.State       = $Matches[1].Trim() }
        if ($line -match "^- Waiting For:\s*(.+)")  { $status.WaitingFor  = $Matches[1].Trim() }
        if ($line -match "^- Current Task:\s*(.+)") { $status.CurrentTask = $Matches[1].Trim() }
        if ($line -match "^- Model Profile:\s*(.+)") { $status.ModelProfile = $Matches[1].Trim() }
    }
    if ($StateAlias.ContainsKey($status.State)) { $status.State = $StateAlias[$status.State] }
    return $status
}

# --- v3.20.1: ONE function builds the Status section ---
#
# Six commands rewrote the Status section, each from its own list of lines, and each dropped
# every line it did not know. review-apply dropped '- Authorized Operations:' that way, and a
# '- Task Preset: critical' line would have gone the same way, turning a critical task into a
# standard one without a word. Every writer now goes through this function, and the suite
# checks that no other line of this file writes a State line.
#
# The two lines a task carries for its whole life are copied verbatim from the current Status,
# every copy of them, so a broken declaration (two lines, an unknown value) still breaks the
# gates after a rewrite instead of being repaired by accident. -NewTask drops them: a new task
# starts at standard and with no authorization. -TaskPreset replaces every Task Preset line
# with one; it is how preset and master-apply set the level.
# v3.20.2 (review fix): '- Quick Hold:' is carried the same way. The harness writes it after an
# Implementer turn that changed the files the Verifier runs (Get-VerificationInputFingerprint);
# only the user's typed 'preset -Set quick' (-ClearQuickHold) removes it. A new task starts
# without it, as it starts without quick.
$StatusCarriedLinePattern = '^- (Task Preset|Authorized Operations|Quick Hold):'
$QuickHoldPrefix = "the agent turn changed verification inputs: "
$BoundaryHoldPrefix = "the turn boundary could not be enforced"

function New-HandoffStatusBody {
    param(
        [string]$StateValue,
        [string]$WaitingForValue,
        [string]$UpdatedBy,
        [string]$UpdatedAt,
        [string]$Task,
        [string]$ProfileValue,
        [string[]]$FromLines = @(),
        [switch]$NewTask,
        [string]$TaskPreset = "",
        [object]$RestoreCarriedLines = $null,
        [switch]$ClearQuickHold
    )
    $body = [System.Collections.Generic.List[string]]::new()
    $body.Add("- State: $StateValue")
    $body.Add("- Waiting For: $WaitingForValue")
    $body.Add("- Last Updated By: $UpdatedBy")
    $body.Add("- Last Updated At: $UpdatedAt")
    $body.Add("- Current Task: $Task")
    $body.Add("- Model Profile: $ProfileValue")
    $presetWritten = $false
    # v3.20.2 (review fix): -RestoreCarriedLines puts back the Task Preset and Authorized
    # Operations lines a task had before an agent turn, verbatim, in place of whatever the turn
    # left (none, if it had none).
    if (-not $NewTask -and $null -ne $RestoreCarriedLines) {
        foreach ($restored in @($RestoreCarriedLines)) { $body.Add([string]$restored) }
    }
    if (-not $NewTask) {
        foreach ($line in (Get-SectionLines -Lines $FromLines -Heading "Status")) {
            if ($line -notmatch $StatusCarriedLinePattern) { continue }
            if ($null -ne $RestoreCarriedLines) { continue }
            if ($Matches[1] -eq "Quick Hold" -and $ClearQuickHold) { continue }
            if ($Matches[1] -eq "Task Preset" -and $TaskPreset -ne "") {
                if (-not $presetWritten) { $body.Add("- Task Preset: $TaskPreset"); $presetWritten = $true }
                continue
            }
            $body.Add($line.TrimEnd())
        }
    }
    if ($TaskPreset -ne "" -and -not $presetWritten) { $body.Add("- Task Preset: $TaskPreset") }
    return ,$body.ToArray()
}

# --- v3.20.1: the task's depth level, standard or critical (v3.20.2: or quick) ---
#
# One optional Status line, '- Task Preset: standard' or '- Task Preset: critical'. No line
# is standard, so a task written before this version is unchanged. Two lines or an unknown
# value is not guessed at: review, commit and release refuse and name the fix.
#
# The declared level can only raise. A task that touches a sensitive area is critical
# whatever the line says, and nothing lowers it while that is so: not the Master, not the
# preset command, not the window. The areas are decided by path alone, so that handoff.sh
# answers exactly as this file does (its _sensitive_path_area is the same table, and the
# suite holds the two to one list of paths). The paths are the task's changed files: the
# declared Changed Files and what git status shows, both, so neither list can hide one. A
# staged rename or copy counts by both its new and its old path.
#
# v3.20.2: a third value, quick: the Implementer, then the Verifier, then the user approves
# the commit, with no independent Reviewer. Only the user sets it (preset), at most five
# changed files, and never on a sensitive task: a sensitive area forces critical, and a
# quick declaration over the cap is shown, and gated, as standard.
$TaskPresetValues = @("standard", "critical", "quick")
$TaskPresetFix = ".\scripts\handoff.ps1 preset -Set <standard|critical|quick>"
$QuickFileCap = 5
$QuickDisplay = "quick - no independent review. You are the reviewer."

function Get-TaskPresetDeclaration {
    param([string[]]$FromLines = $Lines)
    $found = @()
    foreach ($line in (Get-SectionLines -Lines $FromLines -Heading "Status")) {
        if ($line -match '^- Task Preset:(.*)$') { $found += $Matches[1].Trim() }
    }
    $result = @{ Ok = $true; Declared = ($found.Count -gt 0); Value = "standard"; Error = "" }
    if ($found.Count -gt 1) {
        $result.Ok = $false
        $result.Error = "AI_HANDOFF.md Status declares 'Task Preset:' $($found.Count) times. Keep exactly one line, '- Task Preset: standard', '- Task Preset: critical' or '- Task Preset: quick'. Fix it with: $TaskPresetFix"
    } elseif ($found.Count -eq 1) {
        $value = $found[0].ToLowerInvariant()
        if ($TaskPresetValues -notcontains $value) {
            $result.Ok = $false
            $result.Error = "AI_HANDOFF.md Status declares 'Task Preset: $($found[0])'. The value must be standard, critical or quick. Fix it with: $TaskPresetFix"
        } else {
            $result.Value = $value
        }
    }
    return $result
}

# v3.20.2 (review fix): one ordinal, case-sensitive set of paths. Sort-Object -Unique folds
# letter case, so src/A.js and src/a.js became one path and one file's bytes were never bound.
function Get-UniqueOrdinalPaths {
    param([object[]]$Paths = @())
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @($Paths)) {
        $text = [string]$p
        if ([string]::IsNullOrEmpty($text)) { continue }
        if ($seen.Add($text)) { $list.Add($text) }
    }
    $sorted = $list.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    # The elements, one by one; callers wrap the result in @().
    return $sorted
}

# The sensitive-path table. Returns the area (secrets, database, auth, payments) or "".
# Case does not matter; a backslash counts as a slash.
#   secrets:  a file named .env, .env.<anything> or <anything>.env, unless the name holds
#             example, sample or template; .mcp.json; .codex/config.toml; *.pem; *.key;
#             *.p12; *.pfx; credentials.json; id_rsa, id_dsa, id_ecdsa, id_ed25519
#   database: *.sql; any folder (or file) named migrations, migration, migrate or alembic;
#             prisma/schema.prisma
#   auth:     any folder (or file) named auth, authentication or authorization; a file
#             whose name starts auth.
#   payments: any folder or file name that contains payment, billing or stripe
# 'Authorized Operations: database' in Status counts as database too (Get-TaskPresetState).
function Get-SensitivePathArea {
    param([string]$Path)
    $p = ([string]$Path).Replace('\', '/').Trim().ToLowerInvariant()
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    $p = $p.TrimEnd('/')
    $parts = @($p.Split('/') | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) { return "" }
    $name = $parts[$parts.Count - 1]
    $parent = if ($parts.Count -ge 2) { $parts[$parts.Count - 2] } else { "" }
    if (($name -eq '.env' -or $name.StartsWith('.env.') -or $name.EndsWith('.env')) -and $name -notmatch 'example|sample|template') { return "secrets" }
    if ($name -eq '.mcp.json') { return "secrets" }
    if ($parent -eq '.codex' -and $name -eq 'config.toml') { return "secrets" }
    if ($name.EndsWith('.pem') -or $name.EndsWith('.key') -or $name.EndsWith('.p12') -or $name.EndsWith('.pfx')) { return "secrets" }
    if (@('credentials.json', 'id_rsa', 'id_dsa', 'id_ecdsa', 'id_ed25519') -contains $name) { return "secrets" }
    if ($name.EndsWith('.sql')) { return "database" }
    if (($parts -contains 'migrations') -or ($parts -contains 'migration') -or ($parts -contains 'migrate') -or ($parts -contains 'alembic')) { return "database" }
    if ($parent -eq 'prisma' -and $name -eq 'schema.prisma') { return "database" }
    if (($parts -contains 'auth') -or ($parts -contains 'authentication') -or ($parts -contains 'authorization')) { return "auth" }
    if ($name.StartsWith('auth.')) { return "auth" }
    if ($p -match 'payment|billing|stripe') { return "payments" }
    return ""
}

# --- v3.20.2 (review fix): the integrity hold ---
#
# Two holds, for two different things. A Quick Hold (a Status line) says the files the
# Verifier runs may have changed: it holds a quick task only. An integrity hold says the
# harness could not finish the boundary of an agent turn (a protocol file it could not put
# back, .git pointing somewhere else after the turn, a Status it could not repair): then a
# capture, a record or a Status the turn forged may still be on disk, so review-apply,
# master-apply, commit-check, commit-approved, release-check and release refuse under every
# level until the user runs the typed 'integrity-clear'. A level change never clears it.
#
# The hold is written to HANDOFF_INTEGRITY_HOLD.json in the project (the place every later
# command reads, whatever .git points to) and to handoff-integrity-hold in the git directory
# as it was before the turn and as it is now. Anything at either path counts as a hold, a
# folder or a file that cannot be read included, so a turn cannot make the write fail without
# leaving a hold behind. The record holds only the reason and the time: the user checks and
# restores the files (git status, git diff), and integrity-clear only checks that the files
# can be written and the Status is sound before it removes every copy.
$IntegrityHoldName = "HANDOFF_INTEGRITY_HOLD.json"
$IntegrityGitHoldName = "handoff-integrity-hold"

# The git directory, resolved now (never cached: a turn can point .git somewhere else).
function Get-HandoffGitDir {
    $found = ""
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "git"
        $psi.Arguments = "rev-parse --absolute-git-dir"
        $psi.WorkingDirectory = (Get-Location).Path
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $out = $proc.StandardOutput.ReadToEnd()
        $null = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        if ($proc.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($out)) { $found = [System.IO.Path]::GetFullPath($out.Trim()) }
    } catch { $found = "" }
    return $found
}

# What .git is in the project folder (a folder, a gitfile and its bytes, or nothing) and the
# git directory it resolves to.
function Get-GitIdentity {
    $dotGit = Join-Path (Get-Location) ".git"
    $kind = "missing"
    $content = ""
    if (Test-Path -LiteralPath $dotGit -PathType Container) { $kind = "dir" }
    elseif (Test-Path -LiteralPath $dotGit -PathType Leaf) {
        $kind = "file"
        try { $content = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($dotGit)) } catch { $content = "unreadable" }
    }
    return @{ Kind = $kind; Content = $content; GitDir = (Get-HandoffGitDir) }
}

function Test-SameGitIdentity {
    param([object]$Before, [object]$After)
    if ($null -eq $Before -or $null -eq $After) { return $false }
    return (([string]$Before.Kind -ceq [string]$After.Kind) -and ([string]$Before.Content -ceq [string]$After.Content) -and ([string]$Before.GitDir -ieq [string]$After.GitDir))
}

function Get-IntegrityHoldPaths {
    param([string[]]$GitDirs = @())
    $paths = [System.Collections.Generic.List[string]]::new()
    $paths.Add((Join-Path (Get-Location) $IntegrityHoldName))
    foreach ($gitDir in @(@($GitDirs) + @(Get-HandoffGitDir))) {
        if ([string]::IsNullOrEmpty($gitDir)) { continue }
        $candidate = Join-Path $gitDir $IntegrityGitHoldName
        if (-not ($paths -contains $candidate)) { $paths.Add($candidate) }
    }
    return $paths.ToArray()
}

# Raw text of a hold path: $null when nothing is there, "" when something is there that
# cannot be read as a file.
function Get-IntegrityHoldPathRaw {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "" }
    try { return [System.IO.File]::ReadAllText($Path) } catch { return "" }
}

# The reason of the first hold found, or "".
function Get-IntegrityHoldText {
    foreach ($path in @(Get-IntegrityHoldPaths)) {
        $text = Get-IntegrityHoldPathRaw -Path $path
        if ($null -eq $text) { continue }
        $reason = ""
        try { $reason = [string](($text | ConvertFrom-Json -ErrorAction Stop).reason) } catch { $reason = "" }
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = "an integrity hold whose record cannot be read ($path)" }
        return $reason
    }
    return ""
}

function Get-IntegrityHoldError {
    $text = Get-IntegrityHoldText
    if ($text -eq "") { return "" }
    return "An integrity hold stands: $text. The harness could not finish the boundary of an agent turn, so what that turn may have forged (a capture, a record, the Status) is not applied or committed, at any level; a preset change does not clear it. Check the files the hold names, then run .\scripts\handoff.ps1 integrity-clear (typed by you)."
}

# A file the turn made read-only is made writable again before the harness writes it.
function Clear-ReadOnlyAttribute {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    if ($env:OS -eq "Windows_NT") {
        $attributes = [System.IO.File]::GetAttributes($Path)
        if (($attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            [System.IO.File]::SetAttributes($Path, ($attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
    } else {
        & chmod u+w -- $Path 2>$null
    }
}

# Resets the access list of a path the turn may have changed (Windows: icacls /reset gives it
# the folder's inherited entries back; elsewhere: chmod u+w). Best effort: the write that
# follows decides.
function Reset-ProtocolFileAccess {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if ($env:OS -eq "Windows_NT") {
        $icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
        if (Test-Path -LiteralPath $icacls) { $null = & $icacls $Path /reset /Q 2>&1 }
    } else {
        & chmod u+w -- $Path 2>$null
    }
    try { Clear-ReadOnlyAttribute -Path $Path } catch { }
}

# Writes the bytes back (or removes the path when $Bytes is $null); on a refusal, resets the
# path's access and tries once more. Throws when it still cannot.
function Set-ProtocolFileBytes {
    param([string]$Path, [object]$Bytes)
    # .NET resolves a relative path against the process folder, not the project.
    if (-not [System.IO.Path]::IsPathRooted($Path)) { $Path = Join-Path (Get-Location).Path $Path }
    $attempt = {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { try { Clear-ReadOnlyAttribute -Path $Path } catch { } }
        if ((Test-Path -LiteralPath $Path) -and -not (Test-Path -LiteralPath $Path -PathType Leaf)) { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop }
        if ($null -eq $Bytes) {
            # File.Delete needs only the right to delete, not to change attributes.
            if (Test-Path -LiteralPath $Path -PathType Leaf) { [System.IO.File]::Delete($Path) }
        } else {
            $parent = Split-Path -Parent $Path
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            [System.IO.File]::WriteAllBytes($Path, [byte[]]$Bytes)
        }
    }
    try { & $attempt } catch {
        Reset-ProtocolFileAccess -Path $Path
        & $attempt
    }
}

# Writes the integrity hold. Returns $true only if every place was written.
function Write-IntegrityHold {
    param([string]$Reason, [string]$CommandLabel)
    # v3.20.2 (review fix): the reason and the time, nothing a later command would restore.
    $json = ([ordered]@{ reason = $Reason; writtenAtUtc = (Get-Date).ToUniversalTime().ToString("o") }) | ConvertTo-Json
    $failed = [System.Collections.Generic.List[string]]::new()
    $written = [System.Collections.Generic.List[string]]::new()
    foreach ($path in @(Get-IntegrityHoldPaths -GitDirs @($script:TurnGitDirBefore))) {
        try {
            Set-ProtocolFileBytes -Path $path -Bytes ((New-Object System.Text.UTF8Encoding($false)).GetBytes($json))
            $written.Add($path)
        } catch { $failed.Add("${path}: $($_.Exception.Message)") }
    }
    Write-Host ""
    Write-Host "${CommandLabel}: INTEGRITY HOLD - $Reason"
    foreach ($path in $written) { Write-Host "  Written: $path" }
    foreach ($failure in $failed) { Write-Host "  NOT WRITTEN: $failure" }
    if ($failed.Count -gt 0) {
        Write-Host "  The hold could not be recorded everywhere. Do not run review-apply, master-apply or a commit until you have checked the protocol files by hand."
    }
    return ($failed.Count -eq 0)
}

# v3.20.2 (review fix): writes the integrity hold and stops the command (exit 6).
function Stop-WithIntegrityHold {
    param([string]$Reason, [string]$CommandLabel, [string]$Detail = "")
    $recorded = Write-IntegrityHold -Reason $Reason -CommandLabel $CommandLabel
    Write-Host ""
    Write-Host "${CommandLabel}: BOUNDARY FAILURE - $(if ($Detail -ne '') { $Detail } else { $Reason })"
    if (-not $recorded) { Write-Host "${CommandLabel}: FATAL - the integrity hold could not be written everywhere (see above)." }
    Write-Host "Stop category: Protocol Repair - check the protocol files by hand (git status, git diff), then run .\scripts\handoff.ps1 integrity-clear."
    Write-Host ""
    exit 6
}

# v3.20.2 (review fix): a capture the harness discards must be gone. A read-only flag or an
# access list the turn set is reset first (Set-ProtocolFileBytes); if it still cannot be
# removed, the integrity hold.
function Remove-TurnCapture {
    param([string]$Path, [string]$CommandLabel)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "capture") { throw "HANDOFF_TEST_BOUNDARY_FAIL: the capture was made to stay" }
        Set-ProtocolFileBytes -Path $Path -Bytes $null
    } catch {
        Stop-WithIntegrityHold -Reason "${BoundaryHoldPrefix} after the $CommandLabel turn: the capture $(Split-Path -Leaf $Path) could not be discarded ($($_.Exception.Message))" -CommandLabel $CommandLabel
    }
}

# Puts the hold paths back as they were before a turn (the snapshot's "<hold>" entry).
# Returns whether anything had to be put back; throws when it cannot.
function Restore-IntegrityHoldFiles {
    param([hashtable]$Before)
    $changed = $false
    foreach ($path in @($Before.Keys)) {
        $was = $Before[$path]
        $now = Get-IntegrityHoldPathRaw -Path $path
        if (($null -eq $was) -and ($null -eq $now)) { continue }
        if (($null -ne $was) -and ($null -ne $now) -and ([string]$was -ceq [string]$now)) { continue }
        $bytes = if ($null -eq $was) { $null } else { (New-Object System.Text.UTF8Encoding($false)).GetBytes([string]$was) }
        Set-ProtocolFileBytes -Path $path -Bytes $bytes
        $changed = $true
    }
    return $changed
}

# The effective level. -GitFiles takes a git status file list a caller already read.
function Get-TaskPresetState {
    param([string[]]$FromLines = $Lines, [object]$GitFiles = $null, [string[]]$ExtraPaths = @(), [string]$QuickBlocked = "")
    $declaration = Get-TaskPresetDeclaration -FromLines $FromLines
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ReleaseChangedFiles -FromLines $FromLines)) { if (-not $paths.Contains([string]$f)) { $paths.Add([string]$f) } }
    # v3.20.2 (review fix): a release from HEAD adds HEAD's whole change set, rename and copy
    # sources included, so a move out of a sensitive area committed by hand still counts.
    foreach ($f in @($ExtraPaths)) { if (-not [string]::IsNullOrEmpty([string]$f) -and -not ($LocalHandoffFiles -contains [string]$f) -and -not $paths.Contains([string]$f)) { $paths.Add([string]$f) } }
    if ($null -eq $GitFiles) {
        $gitRead = Get-GitChangedFilesForRelease
        $GitFiles = if ($gitRead.Ok) { $gitRead.Files } else { @() }
    }
    foreach ($f in @($GitFiles)) { if (-not [string]::IsNullOrEmpty([string]$f) -and -not $paths.Contains([string]$f)) { $paths.Add([string]$f) } }
    # A rename or copy out of a sensitive area counts by its old path too.
    $statusRead = Get-GitStatusFields
    if ($statusRead.Ok) {
        foreach ($f in @(ConvertFrom-GitStatusRenameSources -Fields $statusRead.Fields)) { if (-not $paths.Contains([string]$f)) { $paths.Add([string]$f) } }
    }
    $sorted = [string[]]$paths.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    $reasons = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $sorted) { if ((Get-SensitivePathArea -Path $p) -ne "") { $reasons.Add($p) } }
    $holdText = ""
    foreach ($line in (Get-SectionLines -Lines $FromLines -Heading "Status")) {
        # v3.20.2 (review fix): the hold the harness wrote after an agent turn changed the files
        # the Verifier runs. It holds quick back until the user sets quick again.
        if ($holdText -eq "" -and $line -match '^- Quick Hold:\s*(.+?)\s*$') { $holdText = $Matches[1] }
        if ($line -match "^- Authorized Operations:\s*(.+)$") {
            $tokens = @($Matches[1] -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() })
            if (($tokens -contains $DatabaseOperationToken) -and -not $reasons.Contains("Authorized Operations: database")) { $reasons.Add("Authorized Operations: database") }
        }
    }
    $required = ($reasons.Count -gt 0)
    # v3.20.2: quick counts the same path set, so a rename source counts as a file too.
    $fileCount = $sorted.Count
    $quickDeclared = ($declaration.Ok -and $declaration.Value -eq "quick")
    $quickOverCap = ($quickDeclared -and -not $required -and $fileCount -gt $QuickFileCap)
    # v3.20.2 (review fix): .npmrc and its kin change what the checks run without showing in
    # the code under review, so a task that changes one is not quick.
    $packageConfigHits = @($sorted | Where-Object { @(".npmrc", ".yarnrc", ".yarnrc.yml", ".pnpmrc") -icontains (([string]$_).Replace('\', '/').Split('/') | Select-Object -Last 1) })
    if ($holdText -ne "") { $QuickBlocked = $holdText }
    if ($QuickBlocked -eq "" -and $packageConfigHits.Count -gt 0) { $QuickBlocked = "the task changes $($packageConfigHits[0])" }
    $quickRefused = ($quickDeclared -and -not $required -and -not $quickOverCap -and $QuickBlocked -ne "")
    $effective = if ($required -or $declaration.Value -eq "critical") { "critical" } elseif ($quickDeclared -and -not $quickOverCap -and -not $quickRefused) { "quick" } else { "standard" }
    $display = $effective
    if ($required) {
        $display = "critical (required: $($reasons[0])$(if ($reasons.Count -gt 1) { ", +$($reasons.Count - 1) more" }))"
    } elseif ($effective -eq "quick") {
        $display = $QuickDisplay
    } elseif ($quickOverCap) {
        $display = "standard (quick declared, $fileCount files > $QuickFileCap)"
    } elseif ($quickRefused) {
        $display = "standard (quick declared, $QuickBlocked)"
    }
    if (-not $declaration.Ok) { $display = "INVALID - $($declaration.Error)" }
    return @{
        Ok = $declaration.Ok
        Error = $declaration.Error
        Declared = $declaration.Declared
        DeclaredValue = $declaration.Value
        Effective = $effective
        Required = $required
        Reasons = $reasons.ToArray()
        Display = $display
        FileCount = $fileCount
        QuickDeclared = $quickDeclared
        QuickOverCap = $quickOverCap
        HoldText = $holdText
        QuickHeld = ($quickDeclared -and -not $required -and $holdText -ne "")
    }
}

# v3.20.2 (review fix): what commit and release say while a Quick Hold stands.
function Get-QuickHoldError {
    param([hashtable]$PresetState)
    return "This task was declared quick, but $($PresetState.HoldText). The files the Verifier runs (node_modules, an .npmrc) may have changed where git does not show them, so its PASS proves nothing until they are reinstalled. A review settles it too: .\scripts\handoff.ps1 preset -Set standard, then review-run; a held task still declared quick is never committed. Reinstall the dependencies yourself (npm ci), check what the turn changed, then set quick again, typed by you: .\scripts\handoff.ps1 preset -Set quick."

}

# --- Dynamic model routing ---

$ModelRoutingFile = Join-Path (Get-Location) ".ai/skills/codex-claude-handoff/MODEL_ROUTING.json"
$ValidModelProfiles = @("auto", "inherit", "economy", "cheap_readonly", "standard", "high_reasoning", "explicit_user_choice")
# v3.16.0: Codex has no floating model aliases, so a concrete model name in a mapping goes
# stale whenever the vendor replaces the model. Reasoning effort levels are stable across
# model generations, so a profile can also map to an effort. The list is closed on purpose:
# the value is passed to codex exec as a configuration override, and a misspelled level
# must stop here rather than reach Codex.
$ValidCodexEfforts = @("minimal", "low", "medium", "high", "xhigh")

function Normalize-ModelProfile {
    param([string]$Value)
    $normalized = if ([string]::IsNullOrWhiteSpace($Value)) { "auto" } else { $Value.Trim().ToLowerInvariant() }
    switch ($normalized) {
        "economical" { return "economy" }
        "cheap" { return "economy" }
        "readonly" { return "cheap_readonly" }
        "deep_reasoning" { return "high_reasoning" }
        "strongest_available" { return "high_reasoning" }
        default { return $normalized }
    }
}

function Test-SafeModelValue {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return ($Value -match "^[A-Za-z0-9][A-Za-z0-9._:/@-]*$")
}

function Resolve-ModelSelection {
    param(
        [string]$ForState,
        [string]$HandoffProfile,
        [string]$CommandProfile,
        [string]$CommandModel,
        [string]$CodexCommandModel,
        [string]$CodexCommandEffort
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $requested = if (-not [string]::IsNullOrWhiteSpace($CommandProfile)) {
        Normalize-ModelProfile -Value $CommandProfile
    } else {
        Normalize-ModelProfile -Value $HandoffProfile
    }

    # v3.10.0: -Model names a CLAUDE model, so it moves only Claude to explicit_user_choice.
    # Codex keeps the task's profile; -CodexModel is its own explicit choice.
    $taskRequested = $requested
    if (-not [string]::IsNullOrWhiteSpace($CommandModel)) {
        $requested = "explicit_user_choice"
    }
    if ($ValidModelProfiles -notcontains $requested) {
        $errors.Add("Unknown model profile '$requested'. Valid profiles: $($ValidModelProfiles -join ', ').")
    }

    $effective = $requested
    if ($effective -eq "auto") {
        $effective = if ($ForState -eq "NEEDS_INVESTIGATION") { "cheap_readonly" } else { "standard" }
    }
    $codexEffective = $taskRequested
    if ($ValidModelProfiles -notcontains $codexEffective) { $codexEffective = "inherit" }
    if ($codexEffective -eq "auto") {
        $codexEffective = if ($ForState -eq "NEEDS_INVESTIGATION") { "cheap_readonly" } else { "standard" }
    }

    $resolvedModel = "inherit"
    $source = "built-in fallback"
    $config = $null
    if (Test-Path -LiteralPath $ModelRoutingFile) {
        try {
            $config = Get-Content -Encoding UTF8 -Raw -LiteralPath $ModelRoutingFile | ConvertFrom-Json -ErrorAction Stop
            if ($config.schemaVersion -ne 1) {
                $errors.Add("MODEL_ROUTING.json schemaVersion must be 1.")
            }
        } catch {
            $errors.Add("MODEL_ROUTING.json is invalid JSON: $($_.Exception.Message)")
        }
    }

    # v3.10.0: one profile, one model per tool. The same resolution order serves both
    # vendors, so the question "which model does this turn run on" has one answer shape
    # whichever tool holds the role.
    $claude = Resolve-ToolModel -EnvPrefix "HANDOFF_CLAUDE_MODEL_" -ConfigKey "claudeModel" -CommandFlag "-Model" `
        -Effective $effective -Config $config -CommandValue $CommandModel
    $codex = Resolve-ToolModel -EnvPrefix "HANDOFF_CODEX_MODEL_" -ConfigKey "codexModel" -CommandFlag "-CodexModel" `
        -Effective $codexEffective -Config $config -CommandValue $CodexCommandModel
    foreach ($resolution in @(@{ Tool = "Claude"; Model = $claude.Model }, @{ Tool = "Codex"; Model = $codex.Model })) {
        if ($resolution.Model -ne "inherit" -and -not (Test-SafeModelValue -Value $resolution.Model)) {
            $errors.Add("Resolved $($resolution.Tool) model value must be a single model identifier using letters, digits, dot, underscore, colon, slash, at-sign, or hyphen.")
        }
    }

    # v3.16.0: the Codex reasoning effort follows the same profile and the same resolution
    # order as the Codex model. It is independent of the model: either may be mapped alone.
    $codexEffort = Resolve-ToolModel -EnvPrefix "HANDOFF_CODEX_EFFORT_" -ConfigKey "codexEffort" -CommandFlag "-CodexEffort" `
        -Effective $codexEffective -Config $config -CommandValue $CodexCommandEffort
    $codexEffort.Model = $codexEffort.Model.ToLowerInvariant()
    if ($codexEffort.Model -eq "default") { $codexEffort.Model = "inherit" }
    if ($codexEffort.Model -ne "inherit" -and $ValidCodexEfforts -notcontains $codexEffort.Model) {
        $errors.Add("Resolved Codex reasoning effort must be one of: $($ValidCodexEfforts -join ', '), or inherit.")
    }
    $codexModelEscalates = ($codex.Model -ne "inherit" -and [string]::IsNullOrWhiteSpace($CodexCommandModel))
    $codexEffortEscalates = ($codexEffort.Model -ne "inherit" -and [string]::IsNullOrWhiteSpace($CodexCommandEffort))

    return @{
        Ok = ($errors.Count -eq 0)
        Errors = $errors
        RequestedProfile = $requested
        EffectiveProfile = $effective
        ClaudeModel = $claude.Model
        Source = $claude.Source
        UsesConcreteModel = ($claude.Model -ne "inherit")
        NeedsEscalationApproval = ($effective -eq "high_reasoning" -and $claude.Model -ne "inherit")
        CodexModel = $codex.Model
        CodexSource = $codex.Source
        CodexUsesConcreteModel = ($codex.Model -ne "inherit")
        CodexEffectiveProfile = $codexEffective
        CodexEffort = $codexEffort.Model
        CodexEffortSource = $codexEffort.Source
        CodexUsesConcreteEffort = ($codexEffort.Model -ne "inherit")
        # A value named on the command line is the user's explicit choice and needs no
        # second approval; a value that arrives through the profile does.
        CodexNeedsEscalationApproval = ($codexEffective -eq "high_reasoning" -and ($codexModelEscalates -or $codexEffortEscalates))
    }
}

# Resolution order for one tool: command line, then <EnvPrefix><PROFILE>, then the
# profile's <ConfigKey> in MODEL_ROUTING.json, then inherit (the tool's own default).
function Resolve-ToolModel {
    param(
        [string]$EnvPrefix,
        [string]$ConfigKey,
        [string]$CommandFlag,
        [string]$Effective,
        $Config,
        [string]$CommandValue
    )
    $model = "inherit"
    $source = "built-in fallback"
    if (-not [string]::IsNullOrWhiteSpace($CommandValue)) {
        $model = $CommandValue.Trim()
        $source = "command line $CommandFlag"
    } else {
        $envName = $EnvPrefix + $Effective.ToUpperInvariant()
        $envValue = [System.Environment]::GetEnvironmentVariable($envName, "Process")
        if (-not [string]::IsNullOrWhiteSpace($envValue)) {
            $model = $envValue.Trim()
            $source = "environment $envName"
        } elseif ($null -ne $Config -and $null -ne $Config.profiles) {
            $profileConfig = $Config.profiles.PSObject.Properties[$Effective]
            if ($null -ne $profileConfig -and $null -ne $profileConfig.Value -and $null -ne $profileConfig.Value.PSObject.Properties[$ConfigKey]) {
                $candidate = [string]$profileConfig.Value.PSObject.Properties[$ConfigKey].Value
                if (-not [string]::IsNullOrWhiteSpace($candidate)) {
                    $model = $candidate.Trim()
                    $source = "MODEL_ROUTING.json"
                }
            }
        }
    }
    if ($model -eq "default") { $model = "inherit" }
    return @{ Model = $model; Source = $source }
}

# --- Canonical tool identity (v3.4.1) ---
#
# Role gates must compare tool IDENTITY, never display text. Before v3.4.1 the
# invariant checks used raw string equality, so 'Codex' and 'Codex Window' read as
# two different tools and one tool could implement and review the same task.
#
# Every legal tool has one canonical id, one display name, and an explicit alias
# list. An identity that is not in the registry is REJECTED, never guessed: an
# unrecognized actor must fail closed rather than silently satisfy an invariant.

$CanonicalToolRegistry = @(
    @{
        Canonical = "codex"
        Display   = "Codex"
        Aliases   = @("codex", "codex window", "codex cli", "codex desktop", "openai codex")
    },
    @{
        Canonical = "claude-code"
        Display   = "Claude Code"
        Aliases   = @("claude code", "claude-code", "claudecode", "claude code cli", "claude code window")
    }
)

# Sentinels are not tools. They are legal placeholders for a freshly opened task
# whose actors are not bound yet, and they never satisfy or violate the
# Reviewer != Implementer invariant.
$ToolIdentitySentinels = @("tbd", "(unknown)", "unknown")

function Resolve-ToolIdentity {
    param([string]$Tool)

    $raw = if ($null -eq $Tool) { "" } else { $Tool.Trim() }

    if ([string]::IsNullOrWhiteSpace($raw)) {
        return @{
            Ok = $false; Kind = "empty"; Canonical = ""; Display = ""; Input = $raw
            Reason = "No tool identity was supplied."
        }
    }

    $key = $raw.ToLowerInvariant()

    if ($ToolIdentitySentinels -contains $key) {
        return @{
            Ok = $true; Kind = "sentinel"; Canonical = ""; Display = $raw; Input = $raw
            Reason = "Placeholder actor; not bound to a tool yet."
        }
    }

    if ($key -eq "user") {
        return @{
            Ok = $true; Kind = "user"; Canonical = "user"; Display = "User"; Input = $raw
            Reason = "The User is the approval authority and is never a tool role."
        }
    }

    foreach ($entry in $CanonicalToolRegistry) {
        if ($entry.Aliases -contains $key) {
            return @{
                Ok = $true; Kind = "tool"; Canonical = $entry.Canonical; Display = $entry.Display; Input = $raw
                Reason = ""
            }
        }
    }

    $known = ($CanonicalToolRegistry | ForEach-Object { $_.Display }) -join ", "
    return @{
        Ok = $false; Kind = "unknown"; Canonical = ""; Display = $raw; Input = $raw
        Reason = "Unrecognized tool identity '$raw'. Known tools: $known. Add an explicit alias to the canonical registry rather than relying on a display name."
    }
}

# True only when both values resolve to the SAME real tool. Sentinels, empty
# values and unresolvable identities never report a collision here; callers that
# must reject those cases check Resolve-ToolIdentity directly, so that an
# unknown identity fails closed on its own terms instead of masquerading as
# "not a collision".
function Test-SameToolIdentity {
    param([string]$First, [string]$Second)
    $a = Resolve-ToolIdentity -Tool $First
    $b = Resolve-ToolIdentity -Tool $Second
    if (-not $a.Ok -or -not $b.Ok) { return $false }
    if ($a.Kind -ne "tool" -or $b.Kind -ne "tool") { return $false }
    return ($a.Canonical -eq $b.Canonical)
}

# --- Git ignore semantics (v3.4.1) ---
#
# Ask Git whether a path is ignored. Hand-parsing .gitignore text cannot know
# about anchoring, negation, directory rules or precedence, and getting any of
# them wrong produces a warning the user learns to dismiss.
#
# Unresolvable answers report "not ignored" on purpose: warning when we cannot
# tell is the safe direction for a file that must never be committed.
function Test-PathIgnoredByGit {
    param([string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }
    try {
        & git check-ignore -q -- $RelativePath *> $null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

# --- Handoff history: archive before reset (v3.4.1) ---
#
# AI_HANDOFF.md is gitignored, so the record of who implemented a task, who
# reviewed it, and what was approved lives on exactly one disk and in exactly one
# file. Until v3.4.1 `start` overwrote it, and that record was simply gone.
#
# The archive lives in a VISIBLE project-local directory rather than inside .git:
# an audit trail hidden in .git is the most deletable thing in the repository, and
# it survives neither a fresh clone nor a .git cleanup.
#
# Every archive is verified by re-reading the written bytes and comparing hashes.
# A failed archive must leave the live handoff untouched: losing history silently
# is worse than refusing to start a new task.

$HandoffHistoryRelative = ".ai/handoff-history"

function Save-HandoffArchive {
    param(
        [string]$HandoffPath,
        [string]$Label = "handoff"
    )

    $result = @{ Ok = $false; Path = ""; Hash = ""; Error = "" }

    if (-not (Test-Path -LiteralPath $HandoffPath)) {
        $result.Error = "No handoff file to archive at '$HandoffPath'."
        return $result
    }

    try {
        $bytes = [System.IO.File]::ReadAllBytes($HandoffPath)
        $sourceHash = (Get-FileHash -LiteralPath $HandoffPath -Algorithm SHA256).Hash

        $historyDir = Join-Path (Get-Location) $HandoffHistoryRelative
        if (-not (Test-Path -LiteralPath $historyDir)) {
            New-Item -ItemType Directory -Path $historyDir -Force | Out-Null
        }

        $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmssZ")
        $slug = ($Label -replace '[^A-Za-z0-9]+', '-').Trim('-')
        if ([string]::IsNullOrWhiteSpace($slug)) { $slug = "handoff" }
        if ($slug.Length -gt 60) { $slug = $slug.Substring(0, 60).Trim('-') }

        # Collision-safe: two archives inside the same second must not overwrite
        # each other, which would defeat the entire point of archiving.
        $base = "$stamp-$slug"
        $target = Join-Path $historyDir "$base-AI_HANDOFF.md"
        $n = 2
        while (Test-Path -LiteralPath $target) {
            $target = Join-Path $historyDir "$base-$n-AI_HANDOFF.md"
            $n++
        }

        $temp = "$target.tmp"
        [System.IO.File]::WriteAllBytes($temp, $bytes)
        Move-Item -LiteralPath $temp -Destination $target -Force

        $archiveHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($archiveHash -ne $sourceHash) {
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            $result.Error = "Archive verification failed: written bytes do not match the source hash."
            return $result
        }

        # Sidecar metadata so the archive is interpretable without the live file.
        $commit = "(unknown)"
        try {
            $rev = & git rev-parse --short HEAD 2>$null
            if ($LASTEXITCODE -eq 0 -and $rev) { $commit = "$rev".Trim() }
        } catch { }

        $actors = Get-TaskActors
        $meta = @(
            "archived-at-utc: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))",
            "sha256: $sourceHash",
            "bytes: $($bytes.Length)",
            "commit: $commit",
            "state: $State",
            "waiting-for: $WaitingFor",
            "current-task: $CurrentTask",
            "implementer: $($actors.Implementer)",
            "reviewer: $($actors.Reviewer)",
            "note: exact bytes of AI_HANDOFF.md at archive time; never edit this file."
        ) -join "`n"
        [System.IO.File]::WriteAllText("$target.meta.txt", $meta, (New-Object System.Text.UTF8Encoding($false)))

        $result.Ok = $true
        $result.Path = $target
        $result.Hash = $sourceHash
        return $result
    } catch {
        $result.Error = "$($_.Exception.Message)"
        return $result
    }
}

# --- Role binding (State -> Role -> Tool) ---

function Get-RoleBinding {
    $binding = @{ Master = "Codex"; Reviewer = "Codex"; Implementer = "Claude Code" }
    $rolesFile = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (Test-Path $rolesFile) {
        foreach ($line in (Get-Content -Encoding UTF8 -Path $rolesFile)) {
            if ($line -match '^\|\s*(Master|Reviewer|Implementer)\s*\|\s*(.+?)\s*\|') {
                $binding[$Matches[1]] = $Matches[2].Trim()
            }
        }
    }
    return $binding
}

function Resolve-Actor {
    param([string]$Role, [hashtable]$Binding)
    if ($Role -eq "User") { return "User" }
    if ($Binding.ContainsKey($Role)) { return $Binding[$Role] }
    return $Role
}

# --- v3.17.0: review independence ---
#
# The requirement was never "two vendors". It is "the Reviewer never shares a context with
# the Implementer". By default that is enforced by binding the two roles to different tools
# (separate-tool), and someone who has only one tool could not get a review at all. A
# project may declare fresh-context instead: the same tool may then hold both roles, and
# its verdict counts only when the harness produced it in a separate read-only process
# (review-run, then review-apply). A verdict typed into a chat window cannot prove a clean
# context, so commit and release refuse it. The setting is explicit and never implied: an
# absent line is separate-tool, and any other value fails closed.
$ReviewIndependenceValues = @("separate-tool", "fresh-context")

# v3.18.0: 'Review Independence:' and 'Setup:' are read by one reader: an optional bullet,
# a non-breaking space read as a space (v3.17.0 review fix, as the Bash readers do), and
# the key and value without regard to case. Every value is returned in file order, so a
# caller refuses a duplicated line instead of choosing one.
function Get-RoleFileLineValues {
    param([string]$Key)
    $values = @()
    $rolesFile = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (-not (Test-Path -LiteralPath $rolesFile)) { return }
    $pattern = '^\s*(?:[-*]\s+)?' + [regex]::Escape($Key) + '\s*:(.*)$'
    foreach ($line in (Get-Content -Encoding UTF8 -LiteralPath $rolesFile)) {
        if ($line.Replace([string][char]0x00A0, ' ') -match $pattern) { $values += $Matches[1].Trim() }
    }
    # Unrolled on purpose: every caller wraps the call in @().
    return $values
}

function Get-ReviewIndependence {
    $result = @{ Mode = "separate-tool"; Declared = $false; Ok = $true; Error = ""; Values = @() }
    $values = @(Get-RoleFileLineValues -Key "Review Independence")
    if ($values.Count -eq 0) { return $result }
    $result.Declared = $true
    $result.Values = @($values | ForEach-Object { ([string]$_).ToLowerInvariant() })
    if ($values.Count -gt 1) {
        $result.Ok = $false
        $result.Error = "ROLE_ASSIGNMENT.md declares 'Review Independence:' $($values.Count) times. Keep exactly one line: 'Review Independence: separate-tool' or 'Review Independence: fresh-context'."
        return $result
    }
    $value = ([string]$values[0]).ToLowerInvariant()
    if ($ReviewIndependenceValues -notcontains $value) {
        $result.Ok = $false
        $result.Error = "ROLE_ASSIGNMENT.md declares 'Review Independence: $($values[0])'. The value must be separate-tool or fresh-context."
        return $result
    }
    $result.Mode = $value
    return $result
}

# --- v3.18.0: first setup is a choice, never a default ---
#
# A fresh install used to run on the template's binding (Master=Codex, Reviewer=Codex,
# Implementer=Claude Code) without anyone having chosen it. The shipped role file now says
# 'Setup: pending', and every work command refuses to run until the user has chosen the
# players and the Master with 'handoff.ps1 setup'. The requirement is on the setting, not
# on a window: a scripted install, an agent or a Linux shell passes the same choice as flags.
#
# No line means configured: every install made before v3.18.0, and every project that
# upgrades, keeps working exactly as before. Any other value, or a second line, fails
# closed through the role checkpoint, as an invalid Review Independence line does.
$SetupLineValues = @("pending", "complete")

function Get-SetupState {
    $result = @{ Declared = $false; Ok = $true; Pending = $false; Value = ""; Error = "" }
    $values = @(Get-RoleFileLineValues -Key "Setup")
    if ($values.Count -eq 0) { return $result }
    $result.Declared = $true
    if ($values.Count -gt 1) {
        $result.Ok = $false
        $result.Error = "ROLE_ASSIGNMENT.md declares 'Setup:' $($values.Count) times. Keep exactly one line, 'Setup: pending' or 'Setup: complete'."
        return $result
    }
    $value = ([string]$values[0]).ToLowerInvariant()
    if ($SetupLineValues -notcontains $value) {
        $result.Ok = $false
        $result.Error = "ROLE_ASSIGNMENT.md declares 'Setup: $($values[0])'. The value must be pending or complete."
        return $result
    }
    $result.Value = $value
    $result.Pending = ($value -eq "pending")
    return $result
}

function Write-SetupRequired {
    Write-Host ""
    Write-Host "Setup required: this project has not chosen its players and its Master yet."
    Write-Host "Run:  .\scripts\handoff.ps1 setup"
    Write-Host "      (without a window: .\scripts\handoff.ps1 setup -Players `"<Claude Code, Codex, or both>`" -Master `"<one of the players>`")"
    Write-Host "An agent must ask the user which players and which Master; it never chooses for them."
    Write-Host "Nothing was started and nothing was changed."
    Write-Host ""
}

# The untouched install state: the handoff the installer ships, before any task.
function Test-InitialHandoffState {
    return ($State -eq "WAITING_FOR_USER" -and $WaitingFor -eq "User" -and $CurrentTask -eq "Initial setup")
}

# True only for a valid, declared fresh-context. An invalid line is never read as
# fresh-context: it blocks at the role checkpoint and every gate keeps the strict rule.
function Test-FreshContextReview {
    return ($null -ne $script:ReviewIndependenceState -and $script:ReviewIndependenceState.Ok -and $script:ReviewIndependenceState.Mode -eq "fresh-context")
}

# True when fresh-context is active AND the two tools really are one tool. Only then does a
# verdict have to come from the harness; two different tools behave as under separate-tool.
function Test-SingleVendorReview {
    param([string]$Reviewer, [string]$Implementer)
    return ((Test-FreshContextReview) -and (Test-SameToolIdentity -First $Reviewer -Second $Implementer))
}

# v3.17.0 (review fix): at review, commit and release a task is single-vendor when EITHER
# its Task Actors or the current binding put one tool in both roles. Reading Task Actors
# alone let a placeholder (TBD) pass as "two different tools" and skip the harness check.
function Test-SingleVendorTask {
    param([hashtable]$TaskActors)
    if (-not (Test-FreshContextReview)) { return $false }
    if ((Test-SameToolIdentity -First $TaskActors.Reviewer -Second $TaskActors.Implementer)) { return $true }
    return (Test-SameToolIdentity -First $Binding.Reviewer -Second $Binding.Implementer)
}

# A single-vendor commit names the tools that implemented and reviewed. A placeholder or an
# unknown actor cannot be tied to the harness verdict, so it is refused.
function Get-SingleVendorActorErrors {
    param([hashtable]$TaskActors)
    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($role in @("Implementer", "Reviewer")) {
        $identity = Resolve-ToolIdentity -Tool $TaskActors[$role]
        if (-not $identity.Ok -or $identity.Kind -ne "tool") {
            $errors.Add("Single-vendor review: AI_HANDOFF.md Task Actors $role is '$($TaskActors[$role])', not a known tool. With one tool in both roles both actors must be named, so the verdict can be tied to the tool that reviewed.")
        }
    }
    return ,$errors
}

# v3.17.0 (review fix): status, user-next and work must not offer a commit that
# commit-check refuses. Returns the first reason, or "" when the gate would pass this check.
# Called only at dispatch time, after every function in this file is defined.
function Get-SingleVendorCommitBlock {
    if ($State -ne "REVIEW_DONE") { return "" }
    $actors = Get-TaskActors
    if (-not (Test-SingleVendorTask -TaskActors $actors)) { return "" }
    $reasons = [System.Collections.Generic.List[string]]::new()
    foreach ($e in (Get-SingleVendorActorErrors -TaskActors $actors)) { $reasons.Add($e) }
    foreach ($e in (Test-HarnessReviewEvidence -Files @(Get-ReleaseChangedFiles) -RequireApproved -RequireApplied)) { $reasons.Add($e) }
    if ($reasons.Count -eq 0) { return "" }
    return $reasons[0]
}

# v3.20.1: the same promise for a task's level: status, user-next and work do not offer a
# commit that commit-check refuses because the level line is broken or a critical task's
# two review passes are not both in place. Returns the first reason, or "".
function Get-CriticalCommitBlock {
    if ($State -ne "REVIEW_DONE") { return "" }
    $presetState = Get-TaskPresetState
    if (-not $presetState.Ok) { return $presetState.Error }
    if ($presetState.Effective -ne "critical") { return "" }
    $reasons = Get-CriticalReviewErrors -Files @(Get-ReleaseChangedFiles)
    if ($reasons.Count -eq 0) { return "" }
    return $reasons[0]
}

function Write-CriticalCommitBlock {
    param([string]$Reason)
    if ($Reason.Contains("Fix it with: ")) {
        Write-Host "Do this next: repair the Task Preset line in the Status section of AI_HANDOFF.md."
        Write-Host "Reason:      $Reason"
        Write-Host "commit-check and commit-approved refuse this task until then."
        Write-Host ""
        return
    }
    Write-Host "Do this next: this task is critical, and it needs two reviews from the harness before it can be committed."
    Write-Host "Reason:      $Reason"
    Write-Host ""
    Write-Host "Set State: READY_FOR_REVIEW / Waiting For: Reviewer in AI_HANDOFF.md, then run, twice if needed:"
    Write-Host "  .\scripts\handoff.ps1 review-run"
    Write-Host "  .\scripts\handoff.ps1 review-apply"
    Write-Host "The first review-run is the code review, the second the security review. commit-check and"
    Write-Host "commit-approved refuse this REVIEW_DONE until both are approved for the same bytes."
    Write-Host ""
}

# --- v3.20.2: the quick level's commit condition ---
#
# A quick task has no Reviewer, so the evidence the commit rests on is the Verifier's: a
# VERIFY_LAST.json that the strict reader accepts, with result pass, for this task, this HEAD
# and exactly the bytes git status shows now (Get-VerifyRecordStatus). Every other answer
# (STALE, FAIL, NO CHECKS, NOT RUN, NO RECORD, UNREADABLE) refuses and names verify.
# -FromHead is the release of a quick commit already made: the tree is clean, so the record
# must name the parent of HEAD, the file set HEAD committed, and the bytes now on disk.
# v3.20.2 (review fix): a check the operator skipped through HANDOFF_VERIFY_SKIP is not
# evidence, so a quick gate never counts a PASS that skipped one. Plain verify keeps the skip.
function Get-QuickSkipError {
    param($Record)
    if ($null -eq $Record) { return "" }
    $skippedNames = @(@($Record.skipped) | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
    if ($skippedNames.Count -eq 0) { return "" }
    return "Quick task: the Verifier's PASS skipped $([string]::Join(', ', $skippedNames)) through HANDOFF_VERIFY_SKIP, and a quick task needs every check to run. Unset HANDOFF_VERIFY_SKIP and run: .\scripts\handoff.ps1 verify"
}

function Get-QuickVerifierErrors {
    param([switch]$FromHead, [object[]]$Files = @())
    $errors = [System.Collections.Generic.List[string]]::new()
    $fix = "Run: .\scripts\handoff.ps1 verify"
    if (-not $FromHead) {
        $verifyStatus = Get-VerifyRecordStatus
        if ($verifyStatus.Status -ne "pass") {
            $line = "Verifier: UNREADABLE"
            try { $line = Get-VerifierLine -VerifyStatus $verifyStatus } catch { }
            $errors.Add("Quick task: there is no independent review, so the commit needs a Verifier PASS for exactly these bytes, and the record says: $line. $fix")
        } else {
            $skipError = Get-QuickSkipError -Record $verifyStatus.Record
            if ($skipError -ne "") { $errors.Add($skipError) }
        }
        return ,$errors
    }
    # v3.20.2 (review fix): after the quick commit, 'verify' on the clean tree writes a record
    # bound to HEAD itself; a valid PASS there covers exactly what is released, too.
    $headStatus = Get-VerifyRecordStatus
    if ($headStatus.Status -eq "pass") {
        $skipError = Get-QuickSkipError -Record $headStatus.Record
        if ($skipError -ne "") { $errors.Add($skipError) }
        return ,$errors
    }
    $why = ""
    $path = Join-Path (Get-Location) $VerifyRecordName
    $record = $null
    if (Test-VerifyProjectIsSubfolder) { $why = "this project is not the top-level folder of its git repository, so no record is read here" }
    elseif (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $why = "there is no $VerifyRecordName" }
    else {
        try { $record = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop } catch { $record = $null }
        if ($null -eq $record -or -not (Test-VerifyRecordShape -Record $record)) { $why = "$VerifyRecordName is not a valid Verifier record" }
    }
    if ($why -eq "") {
        $parent = "none"
        try {
            $p = (& git rev-parse --verify -q "HEAD~1" 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and $p -match '^[0-9a-f]{40,64}$') { $parent = $p }
        } catch { }
        $recorded = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in @($record.files)) { $recorded[[string]$entry.path] = [string]$entry.sha256 }
        if ([string]$record.result -cne "pass") { $why = "its result is $($record.result), not pass" }
        elseif ([string]$record.task -cne [string]$CurrentTask) { $why = "it was written for another task" }
        elseif ([string]$record.head -cne $parent) { $why = "it was not written on the commit before HEAD" }
        elseif (-not (Test-SameFileSet -Expected @($Files) -Actual @($recorded.Keys))) { $why = "it names other files than HEAD committed" }
        elseif ((Get-QuickSkipError -Record $record) -ne "") { $why = "it skipped a check through HANDOFF_VERIFY_SKIP, and a quick task needs every check to run" }
        else {
            foreach ($f in @($Files)) { if ($recorded[[string]$f] -cne (Get-ReviewFileHash -RelativePath $f)) { $why = "files changed since the verification"; break } }
        }
    }
    if ($why -ne "") {
        $errors.Add("Quick task: the release needs a Verifier PASS for exactly the bytes HEAD committed, and $why. $fix")
    }
    return ,$errors
}

# v3.20.2 (review fix): the record is a local file that anything with a shell can write, so
# the commands that commit or release a quick task do not rest on it. commit-approved and
# release run the Verifier themselves, at that moment, on the bytes about to be committed or
# released, and go on only on that PASS, bound to the tree as it is when the checks end.
function Invoke-QuickFreshVerification {
    param([string]$CommandLabel)
    $result = @{ Ok = $false; Reason = "" }
    $other = Get-RunMarkerState
    if ($other.Alive -and $other.ProcessId -ne $PID) {
        $result.Reason = "Quick task: a turn or a verify is running now ($($other.Kind), process $($other.ProcessId)); the commit runs its own checks and waits for that to finish."
        return $result
    }
    Write-Host ""
    Write-Host "Quick task: $CommandLabel runs the Verifier now, on these bytes; it goes on only if every check passes."
    $fresh = Invoke-Verifier -WrittenBy "handoff.ps1 verify" -CheckNames $VerifierCheckOrder -Purpose "the quick $CommandLabel"
    if (-not $fresh.Ok) { $result.Reason = "Quick task: the Verifier could not run: $($fresh.Error)"; return $result }
    if ($fresh.Result -ne "pass") { $result.Reason = "Quick task: the checks $CommandLabel ran did not pass (result: $($fresh.Result)). Fix them, then run it again."; return $result }
    $freshRecord = Get-VerifyRecordStatus
    $freshSkip = Get-QuickSkipError -Record $freshRecord.Record
    if ($freshSkip -ne "") { $result.Reason = $freshSkip; return $result }
    if ($fresh.RecordState -ne "written") { $result.Reason = "Quick task: the checks passed, but no record could be bound to this tree ($($fresh.RecordState)), so nothing shows what they ran against."; return $result }
    $after = Get-VerifyRecordStatus
    if ($after.Status -ne "pass") {
        $line = "Verifier: UNREADABLE"
        try { $line = Get-VerifierLine -VerifyStatus $after } catch { }
        $result.Reason = "Quick task: the tree changed while the checks ran: $line"
        return $result
    }
    Write-Host (Get-VerifierLine -VerifyStatus $after)
    $result.Ok = $true
    return $result
}

# The quick counterpart of Get-CriticalCommitBlock: status, user-next and work do not offer a
# quick commit that commit-check refuses. Returns "" when the task is not a quick task waiting
# for its commit, or when the Verifier condition holds.
function Test-QuickAtUser {
    if (-not ((@("IMPLEMENTED", "REVIEW_DONE") -contains $State) -and $WaitingFor -eq "User")) { return $false }
    $presetState = Get-TaskPresetState
    return ($presetState.Ok -and $presetState.Effective -eq "quick")
}

# Waiting for its commit: something to commit is still in the tree.
function Test-QuickCommitState {
    if (-not (Test-QuickAtUser)) { return $false }
    $tree = Get-WorkingTreeState
    return (-not $tree.Ok -or $tree.Files.Count -gt 0)
}

# Closed: committed from IMPLEMENTED, so nothing of the task is left in the tree. task-next,
# start and work treat it as a finished task.
function Test-QuickClosed {
    if (-not (Test-QuickAtUser)) { return $false }
    $tree = Get-WorkingTreeState
    return ($tree.Ok -and $tree.Files.Count -eq 0)
}

function Get-QuickCommitBlock {
    if (-not (Test-QuickCommitState)) { return "" }
    $reasons = Get-QuickVerifierErrors
    if ($reasons.Count -eq 0) { return "" }
    return $reasons[0]
}

function Write-QuickCommitGuidance {
    param([string]$Label = "Next action")
    $block = Get-QuickCommitBlock
    if ($block -ne "") {
        Write-Host "${Label}: run the Verifier on these bytes; the quick commit needs its PASS."
        Write-Host "Reason:      $block"
        Write-Host ""
        Write-Host "Run:"
        Write-Host "  .\scripts\handoff.ps1 verify"
    } else {
        Write-Host "${Label}: you are the reviewer. Read the diff, then approve the guarded local commit."
        Write-Host ""
        Write-Host "Run:"
        Write-Host "  git diff"
        Write-Host "  cd `"$((Get-Location).Path)`"; .\scripts\handoff.ps1 commit-approved -Message `"$(Get-SafeCommitMessage)`" -Authorize `"I_AUTHORIZE_COMMIT`""
    }
    Write-Host ""
    Write-Host "For an independent review instead: .\scripts\handoff.ps1 preset -Set standard"
    Write-Host ""
}

# A quick task the Implementer left at READY_FOR_REVIEW (a window turn) has no Reviewer to
# wait for, and IMPLEMENTED on any other level has no commit. Both say what moves them.
function Write-QuickStateGuidance {
    param([hashtable]$PresetState, [string]$Label = "Next action")
    if ($PresetState.Ok -and $PresetState.Effective -eq "quick" -and $State -eq "READY_FOR_REVIEW") {
        Write-Host "${Label}: this task is quick, so no Reviewer takes it. Move it to IMPLEMENTED / Waiting For: User:"
        Write-Host ""
        Write-Host "Run:"
        Write-Host "  .\scripts\handoff.ps1 preset -Set quick"
        Write-Host ""
        Write-Host "Then .\scripts\handoff.ps1 verify, read the diff, and commit. For a review instead: .\scripts\handoff.ps1 preset -Set standard"
        Write-Host ""
        return $true
    }
    if ($PresetState.Ok -and $PresetState.Effective -ne "quick" -and $State -eq "IMPLEMENTED") {
        Write-Host "${Label}: IMPLEMENTED is committed only on a quick task, and this task is $($PresetState.Display)."
        Write-Host "             It needs its review: set State: READY_FOR_REVIEW / Waiting For: Reviewer in AI_HANDOFF.md,"
        if ($PresetState.QuickDeclared) {
            Write-Host "             or run .\scripts\handoff.ps1 preset -Set $($PresetState.Effective), which moves it there."
        } else {
            Write-Host "             then run .\scripts\handoff.ps1 review-run."
        }
        Write-Host ""
        return $true
    }
    return $false
}

function Write-SingleVendorCommitBlock {
    param([string]$Reason)
    Write-Host "Do this next: the review must come from the harness before this can be committed."
    Write-Host "Reason:      $Reason"
    Write-Host ""
    Write-Host "Set State: READY_FOR_REVIEW / Waiting For: Reviewer in AI_HANDOFF.md, then run:"
    Write-Host "  .\scripts\handoff.ps1 review-run"
    Write-Host "  .\scripts\handoff.ps1 review-apply"
    Write-Host "commit-check and commit-approved refuse this REVIEW_DONE until then."
    Write-Host ""
}

function Get-SingleVendorReviewLine {
    param([string]$Tool)
    $display = (Resolve-ToolIdentity -Tool $Tool).Display
    return "Single-vendor review: $display is both Implementer and Reviewer. It reviews in a separate read-only run started by the harness (review-run, then review-apply), never in the Implementer's context."
}

# v3.17.0: advisory, never a block. The long-standing default binding puts Master and
# Reviewer on one tool, so the Reviewer checks code against a plan its own tool wrote.
function Get-MasterReviewerAdvisoryLine {
    $tools = @()
    foreach ($role in @("Master", "Reviewer", "Implementer")) {
        $identity = Resolve-ToolIdentity -Tool $Binding[$role]
        if ($identity.Ok -and $identity.Kind -eq "tool" -and $tools -notcontains $identity.Canonical) { $tools += $identity.Canonical }
    }
    if ($tools.Count -lt 2) { return "" }
    if (-not (Test-SameToolIdentity -First $Binding.Master -Second $Binding.Reviewer)) { return "" }
    $display = (Resolve-ToolIdentity -Tool $Binding.Master).Display
    return "Advisory: Master and Reviewer are both $display. A Reviewer from a different tool than the Master questions the plan as well as the code."
}

function Test-BrokenLineAsksFreshContext {
    $present = @($script:ReviewIndependenceState.Values | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($present.Count -eq 0) { return $false }
    return (@($present | Where-Object { $_ -ne "fresh-context" }).Count -eq 0)
}

function Test-RoleCheckpoint {
    $errors = [System.Collections.Generic.List[string]]::new()
    $drifted = $false
    $driftErrors = 0
    # v3.17.0 (review fix): count the errors that a valid Review Independence line could
    # resolve, so 'roles -ReviewIndependence' may repair exactly that case and no other.
    $modeErrors = 0
    $sameToolErrors = 0

    # The bound identities must resolve before anything is compared. An
    # unrecognized tool in ROLE_ASSIGNMENT.md is rejected outright: guessing what
    # it means is exactly how one tool ends up reviewing its own work.
    foreach ($role in @('Implementer', 'Reviewer', 'Master')) {
        $bound = Resolve-ToolIdentity -Tool $Binding[$role]
        if (-not $bound.Ok) {
            $errors.Add("Invalid role binding: $role='$($Binding[$role])'. $($bound.Reason)")
        }
    }
    # v3.17.0: an unreadable Review Independence line is never guessed at. It fails here,
    # so no role-dependent command runs under a rule nobody can state.
    if (-not $script:ReviewIndependenceState.Ok) {
        $errors.Add("Invalid review independence: $($script:ReviewIndependenceState.Error)")
        $modeErrors++
    }
    # v3.18.0: an unreadable Setup line is never read as configured or as pending.
    $setupErrors = 0
    if ($null -ne $script:SetupState -and -not $script:SetupState.Ok) {
        $errors.Add("Invalid setup line: $($script:SetupState.Error)")
        $setupErrors++
    }
    # v3.17.0: under fresh-context one tool may hold both roles; its verdict then has to
    # come from the harness, which commit-check and release-check verify.
    if ((Test-SameToolIdentity -First $Binding.Reviewer -Second $Binding.Implementer) -and -not (Test-FreshContextReview)) {
        $errors.Add("Invalid role binding: Reviewer and Implementer both resolve to the same tool ('$($Binding.Reviewer)' / '$($Binding.Implementer)'). An implementer cannot be the sole reviewer of its own work.")
        $sameToolErrors++
    }

    $actors = @{ Implementer = ""; Reviewer = "" }
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Task Actors")) {
        if ($line.Trim() -match '^[-*]\s*Implementer:\s*(.+)$') { $actors.Implementer = $Matches[1].Trim() }
        if ($line.Trim() -match '^[-*]\s*Reviewer:\s*(.+)$') { $actors.Reviewer = $Matches[1].Trim() }
    }
    foreach ($role in @('Implementer', 'Reviewer')) {
        $actual = $actors[$role]
        if ([string]::IsNullOrWhiteSpace($actual)) { continue }
        $resolved = Resolve-ToolIdentity -Tool $actual
        # A fresh task may carry a sentinel actor; it is not drift.
        if ($resolved.Ok -and $resolved.Kind -eq "sentinel") { continue }
        if (-not $resolved.Ok) {
            $errors.Add("Unrecognized Task Actors $role='$actual'. $($resolved.Reason)")
            continue
        }
        $expected = $Binding[$role]
        # Compare canonical identity, not display text, so a legacy alias such as
        # 'Codex Window' matches the bound 'Codex' instead of reading as drift.
        if (-not (Test-SameToolIdentity -First $actual -Second $expected)) {
            $drifted = $true
            $driftErrors++
            $errors.Add("Role drift: AI_HANDOFF.md Task Actors $role='$actual' but ROLE_ASSIGNMENT.md binds $role='$expected'.")
        }
    }

    # The actual actors must also be two different tools, even when both match the
    # binding, because the binding itself can be edited between turns.
    if ((Test-SameToolIdentity -First $actors.Implementer -Second $actors.Reviewer) -and -not (Test-FreshContextReview)) {
        $errors.Add("Independent-review invariant: Task Actors Implementer='$($actors.Implementer)' and Reviewer='$($actors.Reviewer)' resolve to the same tool.")
        $sameToolErrors++
    }

    # DriftOnly means the ONLY problem is that Task Actors name different tools than
    # the binding. An unknown identity or a Reviewer/Implementer collision is never
    # drift-only, so neither can be waved through by the start recovery path.
    return @{
        Ok = ($errors.Count -eq 0)
        Errors = $errors
        Drifted = $drifted
        DriftOnly = ($drifted -and $driftErrors -eq $errors.Count)
        # A one-tool binding is repairable only when the broken line already asks for
        # fresh-context: every non-empty value it carries is fresh-context. A broken
        # separate-tool line, or mixed values, is no way into fresh-context.
        RepairableByMode = ($modeErrors -gt 0 -and ($errors.Count -eq ($modeErrors + $(if (Test-BrokenLineAsksFreshContext) { $sameToolErrors } else { 0 }))))
        # v3.18.0: 'setup' may rewrite a broken Setup line only when it is the sole problem.
        RepairableBySetup = ($setupErrors -gt 0 -and $errors.Count -eq $setupErrors)
    }
}

function Write-RoleCheckpointFailure {
    param([hashtable]$Checkpoint)
    Write-Host ""
    Write-Host "Role checkpoint: BLOCKED - the current role binding and AI_HANDOFF.md are out of sync."
    foreach ($error in $Checkpoint.Errors) { Write-Host "Reason: $error" }
    Write-Host ""
    Write-Host "Recovery:"
    if ($Checkpoint.Drifted) {
        # Before v3.4.1 this message told the user to synchronize the Task Actors by
        # hand. On a finished task that silently rewrites who implemented and who
        # reviewed it - the audit record the protocol exists to protect. The
        # supported route archives the finished record first and lets start reset
        # the actors itself.
        Write-Host "  If the drifted task is FINISHED (State REVIEW_DONE or BLOCKED, Waiting For: User)"
        Write-Host "  and the working tree is clean, retire it with a new request:"
        Write-Host ""
        Write-Host "      handoff.ps1 start `"<your next request>`""
        Write-Host ""
        Write-Host "  start archives the finished record to .ai/handoff-history/ with a verified"
        Write-Host "  hash, then opens a fresh task. It will refuse if the archive cannot be"
        Write-Host "  written, so the live handoff is never lost."
        Write-Host ""
        Write-Host "  If the drifted task is still ACTIVE, do NOT retire it. Finish or block the"
        Write-Host "  current turn first, or correct .ai/roles/ROLE_ASSIGNMENT.md so the binding"
        Write-Host "  matches the tools that actually did the work."
        Write-Host ""
        Write-Host "  Do not hand-edit Task Actors on a finished task. That rewrites the audit"
        Write-Host "  record instead of retiring it."
    } elseif (Test-FreshContextReview) {
        Write-Host "  Correct .ai/roles/ROLE_ASSIGNMENT.md. Every bound tool must be a recognized identity."
    } else {
        Write-Host "  Correct .ai/roles/ROLE_ASSIGNMENT.md. Reviewer and Implementer must be two"
        Write-Host "  different known tools, and every bound tool must be a recognized identity."
    }
    # v3.17.0 (review fix): said whatever else went wrong, drift included.
    if (-not $script:ReviewIndependenceState.Ok) {
        Write-Host ""
        Write-Host "  The 'Review Independence:' line must appear once and read separate-tool or fresh-context."
        if ($Checkpoint.RepairableByMode) {
            Write-Host "  Repair it with: .\scripts\handoff.ps1 roles -ReviewIndependence <separate-tool|fresh-context> -Yes"
        } else {
            Write-Host "  Repair it by hand in .ai/roles/ROLE_ASSIGNMENT.md: keep one line, for example"
            Write-Host "  'Review Independence: separate-tool'. The roles command repairs it only when that"
            Write-Host "  line, and the one-tool binding it would allow, are the only problems."
        }
    }
    if ($null -ne $script:SetupState -and -not $script:SetupState.Ok) {
        Write-Host ""
        Write-Host "  The 'Setup:' line must appear once and read pending or complete."
        if ($Checkpoint.RepairableBySetup) {
            Write-Host "  Repair it by choosing the players and the Master again: .\scripts\handoff.ps1 setup"
        } else {
            Write-Host "  Repair the other problems first; .\scripts\handoff.ps1 setup repairs the Setup line only"
            Write-Host "  when that line is the only problem."
        }
    }
    Write-Host ""
    Write-Host "No role-dependent action was performed."
}

# --- v3.5.0: captures are named after the ROLE, not the vendor ---
#
# These files used to be CODEX_REVIEW_LAST.md and CODEX_MASTER_LAST.md, which was
# accurate only while each role had exactly one possible tool. Roles are symmetric now -
# either tool may hold either role - so a vendor-named capture would lie as soon as the
# roles were swapped. The name states which role produced the file.
#
# Legacy vendor-named captures are still READ when no role-named file is present, so an
# install carrying captures written by an earlier version keeps working. New captures are
# always written under the role name.
# Local, gitignored, never committed.
$ReviewJsonlName = "REVIEW.jsonl"
$ReviewLastName  = "REVIEW_LAST.md"
$LegacyReviewJsonlName = "CODEX_REVIEW.jsonl"
$LegacyReviewLastName  = "CODEX_REVIEW_LAST.md"
# v3.20.1: a critical task's second review pass, the security pass, has captures of its
# own, so the first pass's capture and harness record survive while the second one runs.
$SecurityReviewJsonlName = "REVIEW_SECURITY.jsonl"
$SecurityReviewLastName  = "REVIEW_SECURITY_LAST.md"

$MasterJsonlName = "MASTER.jsonl"
$MasterLastName  = "MASTER_LAST.md"
$LegacyMasterJsonlName = "CODEX_MASTER.jsonl"
$LegacyMasterLastName  = "CODEX_MASTER_LAST.md"

# Local Implementer capture artifacts (v2.3.0/v2.4.0; renamed by role in v3.5.0).
# Either tool may now hold the Implementer role, so these are named after the role.
# Local, gitignored, never committed.
$ClaudeImplementerJsonlName = "IMPLEMENTER.jsonl"
$ClaudeImplementerLastName  = "IMPLEMENTER_LAST.md"
$ClaudeImplementerCommandName = "IMPLEMENTER_COMMAND.md"
$ImplementerJsonlName = $ClaudeImplementerJsonlName
$ImplementerLastName  = $ClaudeImplementerLastName
$LegacyImplementerJsonlName = "CLAUDE_IMPLEMENTER.jsonl"
$LegacyImplementerLastName  = "CLAUDE_IMPLEMENTER_LAST.md"
$LegacyImplementerCommandName = "CLAUDE_IMPLEMENTER_COMMAND.md"

# Marker written while an automated turn is in flight (v3.4.2). Local and gitignored.
$RunMarkerName = "HANDOFF_RUN.json"
# v3.20.0: the kind the standalone Verifier writes. The long commands refuse to start while
# a live marker of this kind belongs to another process; no other kind triggers that.
$VerifyRunMarkerKind = "Verifier (handoff.ps1 verify)"

# Marker and output of a run started in the background from an agent window (v3.11.0).
$BackgroundMarkerName = "HANDOFF_BACKGROUND.json"
$BackgroundLogName = "HANDOFF_BACKGROUND.log"

# Local protocol files exempt from the clean-tree guard - they are expected to
# change between turns and must never be committed.
# v3.5.0: the legacy vendor-named captures stay on this list. They are still readable,
# so an install that carries them must not trip the clean-tree guard on their account.
$LocalHandoffFiles = @("AI_HANDOFF.md", "AI_SEQUENCE.md", "NEXT_TURN.md", "USER_REQUEST.md", "HANDOFF_LOOP.log", $RunMarkerName, $BackgroundMarkerName, $BackgroundLogName, "HANDOFF_UI.json", "HANDOFF_UI_WINDOW.json", $ReviewJsonlName, $ReviewLastName, $LegacyReviewJsonlName, $LegacyReviewLastName, $MasterJsonlName, $MasterLastName, $LegacyMasterJsonlName, $LegacyMasterLastName, $ClaudeImplementerJsonlName, $ClaudeImplementerLastName, $ClaudeImplementerCommandName, $LegacyImplementerJsonlName, $LegacyImplementerLastName, $LegacyImplementerCommandName)
# v3.6.0: the protocol's own configuration change was blocking the protocol.
#
# A role swap edits .ai/roles/ROLE_ASSIGNMENT.md, and that file is tracked by design -
# it records who holds which role and belongs in the project's history. But the moment
# it changed, the clean-tree gate refused the very automated turn the swap existed to
# enable, and the only way out was a commit. So a swap the user had already approved
# demanded a second, unrelated approval before anything could run.
#
# Adding it here does two things at once. The gate stops counting it as a project
# change, and Get-ReadOnlyBoundarySnapshot starts hashing it, so a read-only turn still
# cannot rewrite the binding it is supposed to obey. Nothing rests on the file being
# committed: every turn already rereads the binding and fails closed on drift or on
# Reviewer == Implementer. The file stays tracked; committing it is the user's call
# again instead of a precondition for running a turn.
$LocalHandoffFiles = $LocalHandoffFiles + @(".ai/roles/ROLE_ASSIGNMENT.md")
# v3.19.0: the launcher the installer puts in the project root. It is gitignored, but a
# project whose .gitignore lost the line must not have cycle refuse, or a commit plan list
# it, because of a file the protocol itself placed there. Being on this list also puts it
# in the read-only boundary: a Master or Reviewer turn cannot rewrite what a double-click runs.
$LauncherFileName = "HANDOFF.cmd"
$LocalHandoffFiles = $LocalHandoffFiles + @($LauncherFileName)
# v3.20.0: the Verifier's record. Gitignored, but on this list for the same three reasons:
# cycle never refuses over it, it never enters a commit plan, and the read-only boundary
# hashes it, so a Reviewer turn cannot rewrite the record review-run wrote before it.
$VerifyRecordName = "VERIFY_LAST.json"
$LocalHandoffFiles = $LocalHandoffFiles + @($VerifyRecordName)
# v3.20.2 (review fix): the integrity hold the harness writes after a turn it could not finish.
$LocalHandoffFiles = $LocalHandoffFiles + @("HANDOFF_INTEGRITY_HOLD.json")
# v3.20.1: the security pass's captures, for the same reasons; the read-only boundary of the
# first pass hashes them, and that of the second pass hashes the first pass's captures.
$LocalHandoffFiles = $LocalHandoffFiles + @($SecurityReviewJsonlName, $SecurityReviewLastName)

# --- v3.5.0: permission follows the ROLE, not the tool ---
#
# Until v3.5.0 the permission a turn ran under was in practice a property of the vendor:
# Codex was always invoked read-only, because Codex only ever held Master or Reviewer,
# and Claude Code was always invoked write-enabled, because it only ever held
# Implementer. Nothing stated the rule; it was an accident of who sat where. That stays
# invisible until the roles are allowed to swap, at which point it silently hands a
# Reviewer write access purely because of which vendor filled the seat.
#
# The rule is stated once, here, and every adapter and every invocation reads it:
#   Master      -> read-only. It routes work; it must never edit what it routes.
#   Reviewer    -> read-only. It judges work; a reviewer that can edit is not independent.
#   Implementer -> write.     It is the only role that changes the repository.
# Whichever tool holds a role inherits the ROLE's permission, never its own.
function Get-RolePermission {
    param([string]$Role)
    switch ($Role) {
        "Master"      { return "read-only" }
        "Reviewer"    { return "read-only" }
        "Implementer" { return "write" }
        default       { return "read-only" }
    }
}

# Returns the capture path to READ for a role: the role-named file when it exists,
# otherwise a legacy vendor-named file that does, otherwise the role-named path (so the
# caller reports the current name when nothing has been captured at all).
function Resolve-CapturePath {
    param([string]$RepoRoot, [string]$Preferred, [string]$Legacy)
    $preferredPath = Join-Path $RepoRoot $Preferred
    if (Test-Path -LiteralPath $preferredPath) { return $preferredPath }
    $legacyPath = Join-Path $RepoRoot $Legacy
    if (Test-Path -LiteralPath $legacyPath) { return $legacyPath }
    return $preferredPath
}

# --- Exact-scope Git status capture (v3.4.1) ---
#
# The scope guards compare AI_HANDOFF.md Changed Files against what Git actually
# reports. Until v3.4.1 that comparison read `git status --short` and sliced the
# path with Substring(3). Two separate defects hid there:
#
#   1. With the default core.quotePath, Git QUOTES and octal-escapes any path
#      containing non-ASCII characters or spaces. A short Hebrew filename
#      "\327\236\327\241\327\236\327\232.md" - quotes and escapes included - which can
#      never equal a path a human wrote by hand. The comparison failed closed, so
#      commit-check and release-check were simply unusable in such a repository.
#
#   2. Even with -z (which suppresses quoting), `& git` decodes native output using
#      [Console]::OutputEncoding. Under a non-UTF-8 console - codepage 437 is the
#      Windows default - the same command yields mojibake. A -z-only fix passes every
#      test on a UTF-8 machine and silently corrupts non-ASCII paths for everyone
#      else: the identical failure class, one layer down.
#
# So the capture is explicit about BOTH: -z for the wire format, and an explicit
# UTF-8 decode that does not depend on the host console.
#
# Returns @{ Ok = capture succeeded; Fields = raw NUL-delimited fields }.
function Get-GitStatusFields {
    $result = @{ Ok = $false; Fields = @() }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "git"
        $psi.Arguments = "status --porcelain=v1 -z --untracked-files=all"
        $psi.WorkingDirectory = (Get-Location).Path
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

        $proc = [System.Diagnostics.Process]::Start($psi)
        # Both redirected pipes must be drained CONCURRENTLY. Reading stdout to EOF
        # first would hang the moment git wrote enough to fill the stderr buffer:
        # git blocks on the unread stderr pipe, never closes stdout, and this process
        # waits forever - a hang, not a fail-closed result. Start stderr asynchronously
        # before the blocking stdout read so neither pipe can back up.
        $errTask = $proc.StandardError.ReadToEndAsync()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $null = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { return $result }

        $result.Ok = $true
        # A trailing NUL always produces one empty tail field; drop empties.
        $result.Fields = @($stdout -split "`0" | Where-Object { $_ -ne "" })
        return $result
    } catch {
        return $result
    }
}

# Walk the NUL-delimited fields into changed paths.
#
# Each entry field is "XY<space><path>". For a rename or copy (X or Y is R or C)
# the SOURCE path follows as its own bare field with no XY prefix, so it must be
# consumed and discarded - otherwise the pre-rename path is counted as an extra
# changed file. The pre-v3.4.1 " -> " regex is meaningless under -z.
#
# Paths are used exactly as Git spells them: forward slashes, no normalization.
# Changed Files must be authored the same way. Normalizing separators would be
# wrong on filesystems where a backslash is a legal filename character, and it
# would weaken the exact identity this guard exists to enforce.
function ConvertFrom-GitStatusFields {
    param([string[]]$Fields)
    $files = [System.Collections.Generic.List[string]]::new()
    $i = 0
    while ($i -lt $Fields.Count) {
        $entry = $Fields[$i]
        $i++
        if ($null -eq $entry -or $entry.Length -lt 4) { continue }
        $x = $entry.Substring(0, 1)
        $y = $entry.Substring(1, 1)
        $path = $entry.Substring(3)
        if (($x -eq "R") -or ($x -eq "C") -or ($y -eq "R") -or ($y -eq "C")) {
            $i++   # discard the source path field that follows
        }
        if ([string]::IsNullOrEmpty($path)) { continue }
        if ($LocalHandoffFiles -contains $path) { continue }
        $files.Add($path)
    }
    return $files
}

# v3.20.1: the SOURCE paths of staged renames and copies, which ConvertFrom-GitStatusFields
# discards on purpose. Only the task preset reads them: a file renamed out of a sensitive
# area still changes that area (the commit deletes it there), so the old path must count.
function ConvertFrom-GitStatusRenameSources {
    # -RenamesOnly (v3.20.2 review fix): the source of a rename only, never of a copy. A copy
    # leaves its source unchanged, and git reports it before the commit only under a copy-
    # detection setting, so the bytes a review or a check is bound to leave copy sources out;
    # the level and the 5-file count still count them (the default, both kinds).
    param([string[]]$Fields, [switch]$RenamesOnly)
    $sources = [System.Collections.Generic.List[string]]::new()
    $i = 0
    while ($i -lt $Fields.Count) {
        $entry = $Fields[$i]
        $i++
        if ($null -eq $entry -or $entry.Length -lt 4) { continue }
        $x = $entry.Substring(0, 1)
        $y = $entry.Substring(1, 1)
        if (($x -eq "R") -or ($x -eq "C") -or ($y -eq "R") -or ($y -eq "C")) {
            $isRename = (($x -eq "R") -or ($y -eq "R"))
            if ($i -lt $Fields.Count) {
                $source = $Fields[$i]
                if (-not [string]::IsNullOrEmpty($source) -and -not ($LocalHandoffFiles -contains $source) -and ($isRename -or -not $RenamesOnly)) { $sources.Add($source) }
            }
            $i++
        }
    }
    return $sources
}

# Working tree state for the automation guards (cycle and loop).
# Returns @{ Ok = git check succeeded; Files = non-exempt changed files (tracked + untracked) }.
function Get-WorkingTreeState {
    $status = Get-GitStatusFields
    if (-not $status.Ok) { return @{ Ok = $false; Files = [System.Collections.Generic.List[string]]::new() } }
    return @{ Ok = $true; Files = (ConvertFrom-GitStatusFields -Fields $status.Fields) }
}

# v3.6.0: the clean-tree gate is where credentials leak.
#
# cycle and loop refuse to run on a dirty tree, print every blocking file, and say
# "Commit, stash, revert, or remove these files". Facing a long list, the operator's
# path of least resistance is `git add -A` - and that is exactly how an agent MCP
# config, which holds an API token in plain text, lands in history. This protocol
# stops before commit, push, tag, release, deploy, database and secret actions;
# burying a live credential in Git was the one sensitive action it nudged toward.
#
# Two cheap signals: a filename known to hold agent credentials, and a
# high-confidence token pattern inside a small configuration file. Content scanning
# is limited to configuration formats and a size cap so this stays fast on large
# repositories, and skips the obvious template names to avoid crying wolf on
# .env.example. This function only reads and reports - doctor is read-only by
# contract, and the block sites print a warning without changing what they allow.
# v3.9.0: one list of credential shapes, shared by doctor and by the post-turn leak gate.
# A second copy of this list would drift, and the copy that drifted would be the one that
# missed the key. The look-behind keeps a shape from matching inside a longer word, so
# ordinary text such as "risk-assessment-for-the-new-catalog" is not mistaken for a key.
$script:CredentialContentPatterns = @(
    @{ Rx = '(?<![A-Za-z0-9_\-])sbp_[a-z0-9]{20,}';               Why = 'Supabase access token' },
    @{ Rx = '(?<![A-Za-z0-9_\-])sb_secret_[A-Za-z0-9_\-]{20,}';   Why = 'Supabase secret key' },
    @{ Rx = '(?<![A-Za-z0-9_\-])sk-[A-Za-z0-9_\-]{20,}';          Why = 'OpenAI-style secret key' },
    @{ Rx = '(?<![A-Za-z0-9_\-])gh[pousr]_[A-Za-z0-9]{20,}';      Why = 'GitHub token' },
    @{ Rx = '(?<![A-Za-z0-9_\-])github_pat_[A-Za-z0-9_]{20,}';    Why = 'GitHub fine-grained token' },
    @{ Rx = '(?<![A-Za-z0-9_\-])AIza[0-9A-Za-z_\-]{30,}';         Why = 'Google API key' },
    @{ Rx = '(?<![A-Za-z0-9_\-])AQ\.[A-Za-z0-9_\-]{30,}';         Why = 'Google API key' },
    @{ Rx = '(?<![A-Za-z0-9_\-])xox[baprs]-[A-Za-z0-9\-]{10,}';   Why = 'Slack token' },
    @{ Rx = 'BEGIN [A-Z ]*PRIVATE KEY';                           Why = 'private key' }
)

function Get-CredentialRiskPaths {
    param([string[]]$Paths = @())

    $findings = [System.Collections.Generic.List[object]]::new()
    if (-not $Paths -or $Paths.Count -eq 0) { return $findings }

    $exemptLeaf = 'example|sample|template|placeholder|defaults'
    $namePatterns = @(
        @{ Rx = '(^|/)\.mcp\.json$';          Why = 'Claude Code MCP configuration' },
        @{ Rx = '(^|/)\.codex/config\.toml$'; Why = 'Codex MCP configuration' },
        @{ Rx = '(^|/)\.env$';                Why = 'environment file' },
        @{ Rx = '(^|/)\.env\.[^/]+$';         Why = 'environment file' }
    )
    $contentPatterns = $script:CredentialContentPatterns
    $scannableExt = @('.json', '.toml', '.yaml', '.yml', '.ini', '.conf', '.cfg')
    $maxBytes = 262144
    $maxScanned = 400
    $scanned = 0
    $repoRoot = (Get-Location).Path

    foreach ($rel in $Paths) {
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }
        $norm = $rel.Replace([char]92, [char]47).Trim()
        $leaf = Split-Path -Leaf $norm
        $reason = $null

        if ($leaf -notmatch $exemptLeaf) {
            foreach ($n in $namePatterns) {
                if ($norm -match $n.Rx) { $reason = $n.Why; break }
            }
        }

        if (-not $reason -and $scanned -lt $maxScanned -and $leaf -notmatch $exemptLeaf) {
            $ext = [System.IO.Path]::GetExtension($norm)
            if (($scannableExt -contains $ext) -or ($leaf -like '.env*')) {
                $full = Join-Path $repoRoot $norm
                if (Test-Path -LiteralPath $full -PathType Leaf) {
                    try {
                        $item = Get-Item -LiteralPath $full -ErrorAction Stop
                        if ($item.Length -le $maxBytes) {
                            $scanned++
                            $text = Get-Content -Encoding UTF8 -Raw -LiteralPath $full -ErrorAction Stop
                            foreach ($c in $contentPatterns) {
                                if ($text -cmatch $c.Rx) { $reason = $c.Why; break }
                            }
                        }
                    } catch { }
                }
            }
        }

        if ($reason) { $findings.Add([pscustomobject]@{ Path = $norm; Reason = $reason }) }
    }
    return $findings
}

# --- v3.9.0: credential leak gate ---
#
# On 2026-09-14 an Implementer opened .mcp.json against an explicit written instruction,
# and a live access token and an API key went into that session. Nothing in the protocol
# noticed; a person found it by reading the handoff afterwards. An instruction is not a
# boundary. After every automated turn the local captures are searched for credential
# shapes. A match is redacted in place and the run stops, because a key that passed
# through an agent session is exposed whatever happens to the file afterwards.
function Invoke-CredentialLeakGate {
    param([string]$CommandLabel)

    $scanNames = @(
        $ClaudeImplementerJsonlName, $ClaudeImplementerLastName, $ClaudeImplementerCommandName,
        $ReviewJsonlName, $ReviewLastName, $SecurityReviewJsonlName, $SecurityReviewLastName, $MasterJsonlName, $MasterLastName,
        "CODEX_REVIEW.jsonl", "CODEX_REVIEW_LAST.md", "CODEX_MASTER.jsonl", "CODEX_MASTER_LAST.md",
        "CLAUDE_IMPLEMENTER.jsonl", "CLAUDE_IMPLEMENTER_LAST.md", "CLAUDE_IMPLEMENTER_COMMAND.md",
        "HANDOFF_LOOP.log", "HANDOFF_BACKGROUND.log", "AI_HANDOFF.md", "NEXT_TURN.md"
    ) | Select-Object -Unique

    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $scanNames) {
        $path = Join-Path (Get-Location) $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $content = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        } catch {
            Write-Host "WARNING: ${CommandLabel}: could not read $name to check it for credentials: $_"
            continue
        }
        $redacted = $content
        $reasons = [System.Collections.Generic.List[string]]::new()
        foreach ($shape in $script:CredentialContentPatterns) {
            if ($redacted -cmatch $shape.Rx) {
                if (-not $reasons.Contains($shape.Why)) { $reasons.Add($shape.Why) }
                $redacted = [regex]::Replace($redacted, $shape.Rx, "<REDACTED:$($shape.Why)>")
            }
        }
        if ($reasons.Count -eq 0) { continue }
        $wasRedacted = $true
        try {
            [System.IO.File]::WriteAllText($path, $redacted, (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            $wasRedacted = $false
        }
        $findings.Add([pscustomobject]@{ File = $name; Reasons = $reasons.ToArray(); Redacted = $wasRedacted })
    }
    if ($findings.Count -eq 0) { return }

    Write-Host ""
    Write-Host "${CommandLabel}: SECURITY STOP - a credential appeared in this turn's local captures."
    foreach ($finding in $findings) {
        $how = if ($finding.Redacted) { "redacted" } else { "COULD NOT BE REDACTED - delete this file" }
        Write-Host "  $($finding.File): $([string]::Join(', ', $finding.Reasons)) ($how)"
    }
    Write-Host "The value is not printed here. It already passed through the agent session, and terminal output above may still show it."
    Write-Host "Treat it as exposed: revoke or rotate that credential with its provider now."
    Write-Host "Stop category: Security - rotate the exposed credential before continuing. Nothing was committed, pushed or deployed."
    Write-Host "$CommandLabel stops here."
    Write-Host ""
    exit 13
}

# --- v3.5.0: content-level read-only boundary ---
#
# A Reviewer legitimately runs on a DIRTY tree: the whole point of a code review is that
# the Implementer's changes are sitting there waiting to be judged. So "did the tree
# change" cannot be answered by comparing the set of changed FILE NAMES before and after
# the turn - a read-only turn that edits a file which was already dirty leaves that set
# identical and walks straight through. The reviewer could silently rewrite the very code
# it was reviewing, which is precisely the failure the independent-review invariant
# exists to prevent.
#
# So the boundary is taken at the level of CONTENT. Every file Git reports as changed,
# plus every local coordination file, is hashed before the turn and again after it. A
# differing hash, a vanished path, or a path that appeared are all changes.
#
# Fails closed: if the tree cannot be read or a file cannot be hashed, the snapshot is
# not Ok, and the caller must refuse the capture rather than accept an unverified one.
function Get-ReadOnlyBoundarySnapshot {
    param([string[]]$ExcludePaths = @())
    $result = @{ Ok = $false; Entries = @{} }
    $tree = Get-WorkingTreeState
    if (-not $tree.Ok) { return $result }

    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $tree.Files) { if (-not $paths.Contains($f)) { $paths.Add($f) } }
    # The local coordination files are excluded from the changed-file list by design, so
    # they must be added explicitly - a read-only turn must not rewrite AI_HANDOFF.md
    # either. review-run and master-run promise capture only.
    foreach ($local in $LocalHandoffFiles) { if (-not $paths.Contains($local)) { $paths.Add($local) } }

    $repoRoot = (Get-Location).Path
    $entries = @{}
    foreach ($p in $paths) {
        if ($ExcludePaths -contains $p) { continue }
        $full = Join-Path $repoRoot $p
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            try {
                $entries[$p] = (Get-FileHash -Algorithm SHA256 -LiteralPath $full -ErrorAction Stop).Hash
            } catch {
                return $result
            }
        } else {
            $entries[$p] = "<absent>"
        }
    }
    $result.Ok = $true
    $result.Entries = $entries
    return $result
}

# Names every path whose content, presence or absence differs between two snapshots.
function Compare-ReadOnlyBoundary {
    param([hashtable]$Before, [hashtable]$After)
    $changed = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $Before.Keys) {
        if (-not $After.ContainsKey($key)) { $changed.Add($key); continue }
        if ($After[$key] -cne $Before[$key]) { $changed.Add($key) }
    }
    foreach ($key in $After.Keys) {
        if (-not $Before.ContainsKey($key)) { $changed.Add($key) }
    }
    return @($changed | Sort-Object -Unique)
}

# --- v3.20.2 (review fix): an agent turn may write only what its role owns ---
#
# A file an agent turn writes is a file a later command may trust: review-apply reads
# REVIEW_LAST.md, master-apply MASTER_LAST.md, commit-check the harness records and
# VERIFY_LAST.json, task-next AI_SEQUENCE.md. So before every agent turn the harness runs
# (the Implementer in cycle, run-next and loop; the Reviewer in review-run, both passes; the
# Master in master-run), the bytes of every such file are kept in memory, and right after the
# agent process ends, on every path, each one the turn had no right to change is put back
# (deleted if it did not exist). An Implementer owns the code and AI_HANDOFF.md outside its
# Status (Restore-AgentTurnBoundary checks the Status); a Reviewer or Master turn owns only
# the capture files the harness itself names for it. A harness killed mid-turn restores
# nothing; and these are local files with no secret behind them, so this stops an agent turn
# the harness runs, not a person at the keyboard or an agent in a chat window.
$ProtocolEvidenceFiles = @("AI_HANDOFF.md", "NEXT_TURN.md", "AI_SEQUENCE.md", ".ai/roles/ROLE_ASSIGNMENT.md",
    $ReviewLastName, $ReviewJsonlName, $SecurityReviewLastName, $SecurityReviewJsonlName, $LegacyReviewLastName, $LegacyReviewJsonlName,
    $MasterLastName, $MasterJsonlName, $LegacyMasterLastName, $LegacyMasterJsonlName, $VerifyRecordName)

function Save-ProtocolSnapshot {
    $snapshot = [ordered]@{}
    foreach ($rel in $ProtocolEvidenceFiles) {
        $full = Join-Path (Get-Location) $rel
        $bytes = $null
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            try { $bytes = [System.IO.File]::ReadAllBytes($full) } catch { $bytes = $null }
        }
        $snapshot[$rel] = $bytes
    }
    # v3.20.2 (review fix): what .git points to, and the integrity hold files, before the turn.
    $gitIdentity = Get-GitIdentity
    $snapshot["<git>"] = $gitIdentity
    $script:TurnGitDirBefore = [string]$gitIdentity.GitDir
    $script:TurnContainment = ""
    $script:TurnUncontained = ""
    $script:TurnProcess = $null
    $holdBefore = @{}
    foreach ($path in @(Get-IntegrityHoldPaths -GitDirs @($gitIdentity.GitDir))) { $holdBefore[$path] = Get-IntegrityHoldPathRaw -Path $path }
    $snapshot["<hold>"] = $holdBefore
    return $snapshot
}

# Returns the paths it put back (callers wrap the result in @()), and names them.
function Restore-ProtocolSnapshot {
    param([System.Collections.IDictionary]$Snapshot, [string[]]$Owned = @(), [string]$CommandLabel, [string]$TurnLabel)
    Stop-SurvivingTurnProcess
    $restored = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Snapshot) { return }
    foreach ($rel in @($Snapshot.Keys)) {
        if (([string]$rel).StartsWith("<")) { continue }
        if ($Owned -contains $rel) { continue }
        $full = Join-Path (Get-Location) $rel
        $before = $Snapshot[$rel]
        $isFile = Test-Path -LiteralPath $full -PathType Leaf
        $exists = Test-Path -LiteralPath $full
        $same = $false
        if ($null -eq $before) {
            $same = -not $exists
        } elseif ($isFile) {
            try { $same = ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($full)) -ceq [System.Convert]::ToBase64String([byte[]]$before)) } catch { $same = $false }
        }
        if ($same) { continue }
        try {
            # v3.20.2 (review fix): a read-only attribute or an access list the turn set is reset
            # (icacls /reset on Windows) before the second try.
            Set-ProtocolFileBytes -Path $full -Bytes $before
            $restored.Add($rel)
        } catch {
            $restored.Add("$rel (COULD NOT BE PUT BACK: $($_.Exception.Message))")
        }
    }
    if ($Snapshot.Contains("<hold>")) {
        try {
            if (Restore-IntegrityHoldFiles -Before $Snapshot["<hold>"]) { $restored.Add("$IntegrityHoldName (the integrity hold)") }
        } catch { $restored.Add("$IntegrityHoldName (COULD NOT BE PUT BACK: $($_.Exception.Message))") }
    }
    if ($Snapshot.Contains("<git>")) {
        $gitBefore = $Snapshot["<git>"]
        $gitNow = Get-GitIdentity
        if (-not (Test-SameGitIdentity -Before $gitBefore -After $gitNow)) {
            if ($gitBefore.Kind -eq "file" -and $gitNow.Kind -ne "dir") {
                try { Set-ProtocolFileBytes -Path (Join-Path (Get-Location) ".git") -Bytes ([System.Convert]::FromBase64String([string]$gitBefore.Content)) } catch { }
            }
            $restored.Add(".git (INTEGRITY FAILURE: the turn changed what .git is or points to: before $($gitBefore.Kind) -> $($gitBefore.GitDir), after $($gitNow.Kind) -> $($gitNow.GitDir))")
        }
    }
    if ($restored.Count -gt 0) {
        Write-Host ""
        Write-Host "${CommandLabel}: BOUNDARY - the $TurnLabel turn changed protocol files that only the harness or the user may write. They were put back as they were before the turn:"
        foreach ($path in $restored) { Write-Host "  - $path" }
    }
    return $restored.ToArray()
}

# v3.20.2 (review fix): a .jsonl a Reviewer or Master turn owns is the harness's diagnostic log
# of that turn, and the harness appends its evidence record to it after the turn. The turn could
# have written an evidence-shaped line of its own, so every such line is removed before the
# harness writes; review-apply and master-apply then trust only the record the harness wrote.
function Remove-AgentEvidenceLines {
    param([string]$JsonlPath, [string]$Pattern, [string]$CommandLabel)
    # v3.20.2 (review fix): a .jsonl the harness cannot clean holds evidence the turn may have
    # forged, so a failure here is the integrity hold, not an error after the checks passed.
    try {
        if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "sanitize") { throw "HANDOFF_TEST_BOUNDARY_FAIL: the evidence lines were made to stay" }
        if (-not (Test-Path -LiteralPath $JsonlPath -PathType Leaf)) { return }
        $all = @(Get-Content -Encoding UTF8 -LiteralPath $JsonlPath -ErrorAction Stop)
        $keep = @($all | Where-Object { $_ -notmatch $Pattern })
        if ($keep.Count -eq $all.Count) { return }
        try { Set-Content -LiteralPath $JsonlPath -Value $keep -Encoding utf8 -ErrorAction Stop } catch {
            Reset-ProtocolFileAccess -Path $JsonlPath
            Set-Content -LiteralPath $JsonlPath -Value $keep -Encoding utf8 -ErrorAction Stop
        }
        Write-Host "${CommandLabel}: BOUNDARY - $($all.Count - $keep.Count) evidence record line(s) in $(Split-Path -Leaf $JsonlPath) were not written by the harness and were removed."
    } catch {
        Stop-WithIntegrityHold -Reason "${BoundaryHoldPrefix} after the $CommandLabel turn: the evidence lines in $(Split-Path -Leaf $JsonlPath) could not be removed ($($_.Exception.Message))" -CommandLabel $CommandLabel
    }
}

# v3.20.2 (review fix): a protocol file that could not be put back stops the command: the
# run must not go on with a record the turn may have forged.
function Assert-ProtocolRestored {
    param([string[]]$Restored, [string]$CommandLabel)
    $failed = @(@($Restored) | Where-Object { $_ -match 'COULD NOT BE PUT BACK|INTEGRITY FAILURE' })
    if ($failed.Count -eq 0) { return }
    # v3.20.2 (review fix): an integrity hold, under every level and for every turn type.
    Stop-WithIntegrityHold -Reason "${BoundaryHoldPrefix} after the $CommandLabel turn: $($failed[0])" -CommandLabel $CommandLabel -Detail "protocol files the turn changed could not be put back: $([string]::Join('; ', $failed))"
}

# v3.20.2 (review fix): a Reviewer or Master turn whose processes were not held in a job (or
# whose job could not be ended) may have left a process that writes after the checks.
function Assert-TurnContained {
    param([string]$CommandLabel)
    if ([string]$script:TurnContainment -eq "") { return }
    Stop-WithIntegrityHold -Reason "${BoundaryHoldPrefix} after the $CommandLabel turn: $($script:TurnContainment)" -CommandLabel $CommandLabel
}

# The SOURCE paths of staged renames git status shows, local coordination files excluded. The
# Verifier's record and every review record bind them (as MISSING when the file moved away),
# so a deletion staged after a check or a review makes it stale. A copy's source is unchanged
# by the copy and is not bound; it counts only for the level (sensitivity and the quick cap).
function Get-StatusRenameSourcePaths {
    $statusRead = Get-GitStatusFields
    if (-not $statusRead.Ok) { return }
    return @(ConvertFrom-GitStatusRenameSources -Fields $statusRead.Fields -RenamesOnly)
}

function Test-ClaudeAvailable {
    $null = npx --yes @anthropic-ai/claude-code --version 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Get-ChildProcessIds {
    param([int]$ParentProcessId)
    $ids = [System.Collections.Generic.List[int]]::new()
    $children = @()
    try {
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$ParentProcessId" -ErrorAction Stop)
    } catch {
        try { $children = @(Get-WmiObject Win32_Process -Filter "ParentProcessId=$ParentProcessId" -ErrorAction Stop) } catch { $children = @() }
    }
    foreach ($child in $children) {
        $childId = [int]$child.ProcessId
        $ids.Add($childId)
        foreach ($descendantId in (Get-ChildProcessIds -ParentProcessId $childId)) {
            $ids.Add([int]$descendantId)
        }
    }
    return $ids.ToArray()
}

function Stop-ProcessTree {
    param([int]$ProcessId)
    $descendants = @(Get-ChildProcessIds -ParentProcessId $ProcessId)
    $taskkill = $null
    if ($env:SystemRoot) {
        $candidate = Join-Path $env:SystemRoot "System32\taskkill.exe"
        if (Test-Path $candidate) { $taskkill = $candidate }
    }
    if (-not $taskkill) {
        $cmd = Get-Command taskkill.exe -ErrorAction SilentlyContinue
        if ($cmd) { $taskkill = $cmd.Source }
    }
    if ($taskkill) {
        & $taskkill /PID $ProcessId /T /F *> $null
    }
    foreach ($id in ($descendants | Select-Object -Unique | Sort-Object -Descending)) {
        try { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue } catch { }
    }
    try { Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue } catch { }
    Start-Sleep -Milliseconds 200
    foreach ($id in ($descendants | Select-Object -Unique | Sort-Object -Descending)) {
        try {
            $p = Get-Process -Id $id -ErrorAction SilentlyContinue
            if ($p) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
        } catch { }
    }
}

# Windows Job Objects provide a WMI-independent process-tree boundary. This is
# important in restricted environments where Win32_Process enumeration and
# taskkill /T can both be denied even for descendants of the current process.
# v3.20.2 (review fix): the job is created with KILL_ON_JOB_CLOSE and no breakaway, and it is
# terminated when the agent process ends normally too, so a detached child the turn started
# (a delayed writer) dies before the harness fingerprints and checks what the turn left.
# v3.20.2 (review fix): the job type is compiled before an agent process starts, so the
# process is placed in its job at once (compiling takes about a second the first time, and a
# fast process could start children, or end, in that time).
function Initialize-HandoffJobType {
    if ($env:OS -ne "Windows_NT") { return $false }
    if ("HandoffWindowsJob" -as [type]) { return $true }
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class HandoffWindowsJob {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateJobObject(IntPtr attributes, string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool TerminateJobObject(IntPtr job, uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr handle);

    [StructLayout(LayoutKind.Sequential)]
    public struct BasicLimits {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct IoCounters {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct ExtendedLimits {
        public BasicLimits BasicLimitInformation;
        public IoCounters IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimits info, uint length);

    // JobObjectExtendedLimitInformation (9) with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE (0x2000) and
    // no breakaway flag: every process the agent starts stays in the job and dies with it.
    public static bool SetKillOnClose(IntPtr job) {
        ExtendedLimits info = new ExtendedLimits();
        info.BasicLimitInformation.LimitFlags = 0x2000;
        return SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf(typeof(ExtendedLimits)));
    }
}
'@
        return $true
    } catch { return $false }
}

function New-HandoffProcessJob {
    param([System.Diagnostics.Process]$Process)
    if ($env:OS -ne "Windows_NT" -or $null -eq $Process -or $env:HANDOFF_TEST_PLATFORM -eq "no-job") { return [IntPtr]::Zero }
    # The handle first, so the exit code stays readable whatever happens below.
    try { $null = $Process.Handle } catch { }
    try {
        if (-not (Initialize-HandoffJobType)) { return [IntPtr]::Zero }
        $job = [HandoffWindowsJob]::CreateJobObject([IntPtr]::Zero, $null)
        if ($job -eq [IntPtr]::Zero) { return [IntPtr]::Zero }
        # v3.20.2 (review fix): closing the job kills every process still in it.
        if (-not [HandoffWindowsJob]::SetKillOnClose($job)) {
            [HandoffWindowsJob]::CloseHandle($job) | Out-Null
            return [IntPtr]::Zero
        }
        if (-not [HandoffWindowsJob]::AssignProcessToJobObject($job, $Process.Handle)) {
            [HandoffWindowsJob]::CloseHandle($job) | Out-Null
            return [IntPtr]::Zero
        }
        return $job
    } catch {
        return [IntPtr]::Zero
    }
}

function Stop-HandoffProcessJob {
    param([IntPtr]$Job)
    if ($Job -eq [IntPtr]::Zero -or -not ("HandoffWindowsJob" -as [type])) { return $false }
    try {
        $terminated = [HandoffWindowsJob]::TerminateJobObject($Job, 4)
        [HandoffWindowsJob]::CloseHandle($Job) | Out-Null
        return [bool]$terminated
    } catch {
        try { [HandoffWindowsJob]::CloseHandle($Job) | Out-Null } catch { }
        return $false
    }
}

# v3.20.2 (review fix): on Windows, "" when the turn's processes are held in a job that kills
# them all when the turn ends; otherwise why not. On every turn and every level that reason
# is an integrity hold (and on a quick task a Quick Hold too). Off Windows see
# Test-NoJobPlatform: $script:TurnUncontained says so, and only a quick turn is held for it.
$script:TurnContainment = ""
$script:TurnUncontained = ""
$script:TurnProcess = $null
$script:TurnGitDirBefore = ""
# v3.20.2 (review fix): pwsh off Windows has no job object. There "no job" is not a failure:
# standard, critical, Reviewer and Master turns go on as in v3.20.1 (their check is the review
# and the agent's sandbox), a quick Implementer turn ends with a Quick Hold, and the processes
# the agent started are stopped by parent process id as a best effort. The agent process itself
# is always killed and its end confirmed (Stop-UncontainedTurn); if it cannot be confirmed,
# that is an integrity hold at every level. HANDOFF_TEST_PLATFORM=no-job lets the suite take
# this path on Windows (no job is created then).
function Test-NoJobPlatform {
    return (($env:OS -ne "Windows_NT") -or ($env:HANDOFF_TEST_PLATFORM -eq "no-job"))
}

# The process ids under a live process, read before it is killed (afterwards its children are
# handed to another parent and cannot be found by its id). Best effort: [] when unknown.
function Get-UncontainedChildIds {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return @() }
    try {
        if ($env:OS -eq "Windows_NT") { return @(Get-ChildProcessIds -ParentProcessId $ProcessId) }
        $pgrep = Get-Command pgrep -ErrorAction SilentlyContinue
        if ($null -eq $pgrep) { return @() }
        $found = [System.Collections.Generic.List[int]]::new()
        $queue = [System.Collections.Generic.Queue[int]]::new()
        $queue.Enqueue($ProcessId)
        while ($queue.Count -gt 0) {
            $parentId = $queue.Dequeue()
            foreach ($line in @(& $pgrep.Source -P $parentId 2>$null)) {
                $childId = 0
                if ([int]::TryParse(([string]$line).Trim(), [ref]$childId) -and -not $found.Contains($childId)) { $found.Add($childId); $queue.Enqueue($childId) }
            }
        }
        return $found.ToArray()
    } catch { return @() }
}

# v3.20.2 (review fix): the end of a turn with no job object. The agent process itself is
# killed and its end confirmed (a bounded wait); then the processes found under it before the
# kill are stopped, best effort (a failure there is a warning). An agent process whose end
# cannot be confirmed is a containment failure, so an integrity hold at every level.
function Stop-UncontainedTurn {
    $root = $script:TurnProcess
    if ($null -eq $root) { return }
    $children = @()
    try { if (-not $root.HasExited) { $children = @(Get-UncontainedChildIds -ProcessId $root.Id) } } catch { }
    $ended = $false
    try {
        if (-not $root.HasExited) { $root.Kill() }
        $ended = $root.WaitForExit(10000)
    } catch {
        try { $ended = $root.HasExited } catch { $ended = $false }
    }
    if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "rootkill") { $ended = $false }
    if (-not $ended) { Set-TurnContainment -Reason "the agent process could not be confirmed stopped when its turn ended" }
    foreach ($childId in ($children | Select-Object -Unique)) {
        try { Stop-Process -Id $childId -Force -ErrorAction Stop } catch {
            $still = $null
            try { $still = Get-Process -Id $childId -ErrorAction SilentlyContinue } catch { }
            if ($null -ne $still) { Write-Host "WARNING: process $childId the agent started could not be stopped; it may still run." }
        }
    }
}

function Get-TurnContainmentFailure {
    param([IntPtr]$Job, [System.Diagnostics.Process]$Process = $null)
    if ($null -ne $Process) { $script:TurnProcess = $Process }
    if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "job") { return "the agent process could not be placed in a job object, so the processes it started could not be stopped when its turn ended" }
    if (Test-NoJobPlatform) {
        $script:TurnUncontained = "this system has no job object, so the processes the agent started may outlive its turn"
        return ""
    }
    if ($Job -ne [IntPtr]::Zero) { return "" }
    # A process that ended before it could be placed in its job (a very short turn): what it
    # started is looked up by its parent process id and stopped, as a best effort only. That is
    # not containment: a child that already ended breaks the lookup of what it started, and
    # errors are not reported. The turn goes on as a turn with no job would off Windows.
    if ($null -ne $Process) {
        try { if ($Process.HasExited) { Stop-ProcessTree -ProcessId $Process.Id; return "" } } catch { }
    }
    return "the agent process could not be placed in a job object, so the processes it started could not be stopped when its turn ended"
}

function Set-TurnContainment {
    param([string]$Reason)
    if ($Reason -ne "" -and [string]$script:TurnContainment -eq "") { $script:TurnContainment = $Reason }
}

# Ends the turn's job; a job that could not be ended is a containment failure.
function Stop-TurnProcessJob {
    param([IntPtr]$Job)
    if (Test-NoJobPlatform) {
        if ($Job -ne [IntPtr]::Zero) { [void](Stop-HandoffProcessJob -Job $Job) }
        Stop-UncontainedTurn
        return $true
    }
    $stopped = Stop-HandoffProcessJob -Job $Job
    if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "terminate") { $stopped = $false }
    if (-not $stopped -and ($Job -ne [IntPtr]::Zero -or $env:HANDOFF_TEST_BOUNDARY_FAIL -eq "terminate")) { Set-TurnContainment -Reason "the processes the agent started could not be stopped when its turn ended (the job could not be ended)" }
    return $stopped
}

# v3.20.2 (review fix): the first step of every turn boundary, before anything is put back. An
# agent process still running then (an error skipped the normal stop) is killed with what it
# started, and that is a containment failure (an integrity hold): the turn's end was not
# controlled. It never throws.
function Stop-SurvivingTurnProcess {
    $root = $script:TurnProcess
    if ($null -eq $root) { return }
    $alive = $false
    try { $alive = -not $root.HasExited } catch { $alive = $false }
    if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "survivor") { $alive = $true }
    if (-not $alive) { return }
    Set-TurnContainment -Reason "the agent process was still running when its turn's boundary began, so it was stopped there"
    try { Stop-UncontainedTurn } catch { Set-TurnContainment -Reason "the agent process could not be confirmed stopped when its turn ended" }
}

# v3.20.2 (review fix): waits for a turn's agent process and never throws. A wait that fails
# counts as a timeout, so the caller still stops the process, and it is a containment failure
# (an integrity hold), since the turn's end could not be observed.
function Wait-TurnExit {
    param([System.Diagnostics.Process]$Process, [int]$Seconds)
    try {
        if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "wait") { throw "test: wait failed" }
        return [bool]$Process.WaitForExit($Seconds * 1000)
    } catch {
        Set-TurnContainment -Reason "waiting for the agent process failed ($_), so its turn's end could not be observed"
        return $false
    }
}

function Close-HandoffProcessJob {
    param([IntPtr]$Job)
    if ($Job -eq [IntPtr]::Zero -or -not ("HandoffWindowsJob" -as [type])) { return }
    try { [HandoffWindowsJob]::CloseHandle($Job) | Out-Null } catch { }
}

function Remove-AnsiEscape {
    param([string]$Value)
    if ($null -eq $Value) { return "" }
    return ([regex]::Replace($Value, "\x1B\[[0-?]*[ -/]*[@-~]", ""))
}

function Get-ClaudeEvidenceField {
    param([string]$Text, [string]$Label, [string]$Default = "unknown/not exposed")
    $clean = Remove-AnsiEscape -Value $Text
    $pattern = "(?im)^\s*-?\s*" + [regex]::Escape($Label) + "\s*:\s*(.+?)\s*$"
    $m = [regex]::Match($clean, $pattern)
    if ($m.Success -and -not [string]::IsNullOrWhiteSpace($m.Groups[1].Value)) {
        return $m.Groups[1].Value.Trim()
    }
    return $Default
}

function Get-ClaudeModelCommandSuffix {
    if ($null -ne $script:ModelSelection -and $script:ModelSelection.UsesConcreteModel) {
        return " --model `"$($script:ModelSelection.ClaudeModel)`""
    }
    return ""
}

function Get-SanitizedClaudeInvocation {
    return "npx --yes @anthropic-ai/claude-code --safe-mode --append-system-prompt <system-prompt:redacted> -p <prompt:redacted> --permission-mode acceptEdits --disallowed-tools Bash --max-budget-usd <budget> --no-session-persistence --output-format text --setting-sources `"project,local`"$(Get-ClaudeModelCommandSuffix)"
}

function Test-ModelTurnPreflight {
    # v3.10.0: the Implementer turn's cost gate belongs to the tool that runs it. Checking
    # Claude's mapping for a Codex Implementer let the turn pass here, ask for "yes", and
    # only then stop inside the Codex runner with a misleading Claude error and exit 5.
    $preflightImplementer = Resolve-Actor -Role "Implementer" -Binding $script:Binding
    if (Test-SameToolIdentity -First $preflightImplementer -Second "Codex") {
        return (Test-CodexModelPreflight -CommandLabel "Codex Implementer turn")
    }
    if (-not $script:ModelSelection.Ok) {
        Write-Host "Model routing blocked."
        foreach ($error in $script:ModelSelection.Errors) { Write-Host "Reason: $error" }
        Write-Host "Stop category: Environment/Preflight - repair model routing before retrying."
        return $false
    }
    if ($script:ModelSelection.NeedsEscalationApproval -and -not $AllowModelEscalation) {
        Write-Host "Model routing blocked."
        Write-Host "Reason: profile high_reasoning resolves to a concrete model and requires explicit cost escalation approval."
        Write-Host "Next step: rerun with -AllowModelEscalation after reviewing the resolved model with 'handoff.ps1 models'."
        Write-Host "Stop category: User Decision - model cost escalation approval required."
        return $false
    }
    return $true
}

# v3.10.0: automated Codex turns (Master, Reviewer, Implementer) run on the model the
# task's profile resolves to, under the same cost gate as Claude. Before this, every
# codex exec inherited whatever model the local Codex configuration named, so a task the
# Master marked high_reasoning ran on the standard model, and a window left on the
# strongest model ran ordinary turns on it.
function Test-CodexModelPreflight {
    param([string]$CommandLabel)
    if (-not $script:ModelSelection.Ok) {
        Write-Host "$($CommandLabel): blocked - model routing is invalid."
        foreach ($routingError in $script:ModelSelection.Errors) { Write-Host "Reason: $routingError" }
        Write-Host "Stop category: Environment/Preflight - repair model routing before retrying."
        return $false
    }
    if ($script:ModelSelection.CodexNeedsEscalationApproval -and -not $AllowModelEscalation) {
        Write-Host "$($CommandLabel): blocked - model routing."
        $concrete = @()
        if ($script:ModelSelection.CodexUsesConcreteModel) { $concrete += "the concrete Codex model '$($script:ModelSelection.CodexModel)'" }
        if ($script:ModelSelection.CodexUsesConcreteEffort) { $concrete += "the Codex reasoning effort '$($script:ModelSelection.CodexEffort)'" }
        Write-Host "Reason: profile high_reasoning resolves to $($concrete -join ' and ') and requires explicit cost escalation approval."
        Write-Host "Next step: rerun with -AllowModelEscalation after reviewing the resolved model with 'handoff.ps1 models'."
        Write-Host "Stop category: User Decision - model cost escalation approval required."
        return $false
    }
    return $true
}

function Get-CodexModelDisplay {
    $display = ""
    if ($null -ne $script:ModelSelection -and $script:ModelSelection.CodexUsesConcreteModel) {
        $display += " --model `"$($script:ModelSelection.CodexModel)`""
    }
    if ($null -ne $script:ModelSelection -and $script:ModelSelection.CodexUsesConcreteEffort) {
        $display += " -c model_reasoning_effort=$($script:ModelSelection.CodexEffort)"
    }
    return $display
}

# v3.16.0: the effort override for codex exec, or nothing when the profile maps none.
# The value was checked against the closed list in Resolve-ModelSelection.
function Get-CodexEffortArgs {
    if ($null -ne $script:ModelSelection -and $script:ModelSelection.CodexUsesConcreteEffort) {
        return @('-c', "model_reasoning_effort=$($script:ModelSelection.CodexEffort)")
    }
    return @()
}

function New-ClaudeCommandEvidence {
    param([int]$ExitCode)
    return @([ordered]@{
        cmd = Get-SanitizedClaudeInvocation
        exitCode = $ExitCode
        purpose = "run Claude Code Implementer turn through the bounded handoff adapter"
        sanitized = $true
        redactions = @("prompt", "system prompt", "budget value")
    })
}

function Write-ClaudeCommandCapture {
    param([string]$Timestamp, [int]$ExitCode, [bool]$TimedOut)
    try {
        $commandPath = Join-Path (Get-Location) $ClaudeImplementerCommandName
        $timeoutText = if ($TimedOut) { "true" } else { "false" }
        $body = @(
            "# Claude Implementer Command Capture",
            "",
            "- Timestamp: $Timestamp",
            "- Current Task: $CurrentTask",
            "- Runner: bounded PowerShell runner",
            "- Adapter: Claude Code Implementer",
            "- Sanitized: true",
            "- Exit Code: $ExitCode",
            "- Timed Out: $timeoutText",
            "- Timeout Seconds: $TimeoutSeconds",
            "- Budget USD: $BudgetUsd",
            "",
            "## Sanitized Invocation",
            "",
            '```text',
            (Get-SanitizedClaudeInvocation),
            '```',
            "",
            "## Redaction Rules",
            "",
            "- Prompt content is redacted from the command line view; see CLAUDE_IMPLEMENTER_LAST.md for the captured prompt.",
            "- Secret-like values, tokens, credentials, and dangerous full commands must be redacted before writing command evidence.",
            "- This file is local coordination evidence only and must never be committed."
        )
        Set-Content -Path $commandPath -Value ($body -join "`n") -Encoding utf8 -ErrorAction Stop
    } catch {
        Write-Host "WARNING: could not write Claude Implementer command capture artifact: $_"
    }
}
function Write-ClaudeImplementerCapture {
    param(
        [string]$Prompt,
        [string]$StdoutText,
        [string]$StderrText,
        [int]$ExitCode,
        [bool]$TimedOut
    )

    try {
        $ts = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
        $lastPath = Join-Path (Get-Location) $ClaudeImplementerLastName
        $jsonlPath = Join-Path (Get-Location) $ClaudeImplementerJsonlName
        $cleanStdout = Remove-AnsiEscape -Value $StdoutText
        $stdoutForMd = if ([string]::IsNullOrWhiteSpace($cleanStdout)) { "(empty)" } else { $cleanStdout.TrimEnd() }
        $stderrForMd = if ([string]::IsNullOrWhiteSpace($StderrText)) { "(empty)" } else { $StderrText.TrimEnd() }
        $modelPolicyRequested = if ($null -ne $script:ModelSelection) { $script:ModelSelection.EffectiveProfile } else { Get-ClaudeEvidenceField -Text $cleanStdout -Label "Model policy requested" -Default "inherit" }
        $modelRequestedViaCli = if ($null -ne $script:ModelSelection -and $script:ModelSelection.UsesConcreteModel) { $script:ModelSelection.ClaudeModel } else { "none (inherit)" }
        $actualModelObserved = Get-ClaudeEvidenceField -Text $cleanStdout -Label "Actual model observed" -Default "unknown/not exposed"
        $modelSource = if ($null -ne $script:ModelSelection) { $script:ModelSelection.Source } else { Get-ClaudeEvidenceField -Text $cleanStdout -Label "Model source" -Default "not exposed" }
        $modelConfidence = Get-ClaudeEvidenceField -Text $cleanStdout -Label "Model confidence" -Default "low"
        $commands = New-ClaudeCommandEvidence -ExitCode $ExitCode
        Write-ClaudeCommandCapture -Timestamp $ts -ExitCode $ExitCode -TimedOut $TimedOut
        $body = @(
            "# Claude Implementer Turn Capture",
            "",
            "- Timestamp: $ts",
            "- State Before Turn: $State",
            "- Waiting For Before Turn: $WaitingFor",
            "- Current Task: $CurrentTask",
            "- Exit Code: $ExitCode",
            "- Timed Out: $TimedOut",
            "",
            "## Command Transparency",
            "",
            "- Command Evidence: $ClaudeImplementerCommandName",
            "- Sanitized Invocation: $(Get-SanitizedClaudeInvocation)",
            "",
            "## Model Evidence",
            "",
            "- Requested policy/profile: $modelPolicyRequested",
            "- Requested concrete model: $modelRequestedViaCli",
            "- Actual model observed: $actualModelObserved",
            "- Model source: $modelSource",
            "- Confidence: $modelConfidence",
            "",
            "## Prompt",
            "",
            '```text',
            $Prompt.TrimEnd(),
            '```',
            "",
            "## Stdout",
            "",
            '```text',
            $stdoutForMd,
            '```',
            "",
            "## Stderr",
            "",
            '```text',
            $stderrForMd,
            '```'
        )
        Set-Content -Path $lastPath -Value ($body -join "`n") -Encoding utf8 -ErrorAction Stop

        $record = [ordered]@{
            ts = $ts
            state = $State
            waitingFor = $WaitingFor
            currentTask = $CurrentTask
            exitCode = $ExitCode
            timedOut = $TimedOut
            stdout = $StdoutText
            stderr = $StderrText
            commands = $commands
            modelEvidence = [ordered]@{
                requestedProfile = $modelPolicyRequested
                requestedConcreteModel = $modelRequestedViaCli
                actualModelObserved = $actualModelObserved
                source = $modelSource
                confidence = $modelConfidence
            }
        }
        Add-Content -Path $jsonlPath -Value ($record | ConvertTo-Json -Compress -Depth 6) -Encoding utf8 -ErrorAction Stop
    } catch {
        Write-Host "WARNING: could not write Claude Implementer capture artifacts: $_"
    }
}
# --- Running-turn visibility and stop (v3.4.2) ---
#
# Automated turns are bounded by timeout, MaxTurns and budget, and nothing runs unless
# the operator asks for it. But until v3.4.2 a turn in flight was invisible from any
# other window, and the only way to end one was Ctrl+C in the window that started it.
# A bounded process you cannot see or stop still feels like a runaway.
#
# The marker is local and gitignored, like every other coordination file. A marker
# whose process is gone is reported as stale and cleared - never treated as a live run,
# because a false "something is running" is its own kind of alarm.

function Write-RunMarker {
    param([int]$ProcessId, [string]$Kind, [decimal]$Budget, [int]$Timeout)
    try {
        # A process id alone is not an identity: the operating system reuses ids, so a
        # recycled id would let stop terminate an unrelated process. Recording the
        # process start time makes the pair unique in practice.
        $startTicks = 0
        try { $startTicks = (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch { $startTicks = 0 }
        $marker = [ordered]@{
            processId  = $ProcessId
            startTicks = $startTicks
            kind       = $Kind
            startedUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            budgetUsd  = $Budget
            timeoutSec = $Timeout
        }
        $path = Join-Path (Get-Location) $RunMarkerName
        [System.IO.File]::WriteAllText($path, ($marker | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Clear-RunMarker {
    try {
        $path = Join-Path (Get-Location) $RunMarkerName
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    } catch { }
}

function Get-RunMarkerState {
    $result = @{ Present = $false; Alive = $false; Stale = $false; ProcessId = 0; StartTicks = 0; Kind = ""; StartedUtc = ""; BudgetUsd = 0; TimeoutSec = 0 }
    $path = Join-Path (Get-Location) $RunMarkerName
    if (-not (Test-Path -LiteralPath $path)) { return $result }
    $result.Present = $true
    try {
        $data = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
        $result.ProcessId  = [int]$data.processId
        if ($null -ne $data.startTicks) { $result.StartTicks = [int64]$data.startTicks }
        $result.Kind       = [string]$data.kind
        $result.StartedUtc = [string]$data.startedUtc
        $result.BudgetUsd  = $data.budgetUsd
        $result.TimeoutSec = $data.timeoutSec
    } catch {
        $result.Stale = $true
        return $result
    }
    # Alive means "the recorded process is still running", not "some process holds that
    # id". A reused id must read as stale, so stop can never target a stranger.
    # No verifiable identity means STALE, never alive. Falling back to a bare id match
    # when startTicks is missing or zero would reintroduce exactly the hazard the field
    # exists to remove: a recycled id could then be terminated by stop. The cost of
    # being wrong here is asymmetric - refusing to kill something is recoverable,
    # killing a stranger is not.
    $alive = $false
    if ($result.StartTicks -gt 0) {
        try {
            $running = Get-Process -Id $result.ProcessId -ErrorAction Stop
            $alive = ($running.StartTime.ToUniversalTime().Ticks -eq $result.StartTicks)
        } catch { $alive = $false }
    }
    $result.Alive = $alive
    $result.Stale = -not $alive
    return $result
}

function Invoke-Stop {
    $bg = Get-BackgroundRunState
    if ($bg.Alive) {
        Write-Host ""
        Write-Host "Stopping the background run."
        Write-Host "  Command:    $($bg.Command)"
        Write-Host "  Process:    $($bg.ProcessId)"
        Write-Host "  Started:    $($bg.StartedUtc) UTC"
        Stop-ProcessTree -ProcessId $bg.ProcessId
        Set-BackgroundRunFinished -ExitCode "stopped"
        Clear-RunMarker
        Write-Host ""
        Write-Host "stop: complete. The background run and its turn were terminated."
        Write-Host "AI_HANDOFF.md was not changed, and no git, deploy, database or secret action was run."
        Write-Host "The run stopped mid-flight, so re-read AI_HANDOFF.md and git status before continuing."
        Write-Host ""
        return
    }
    $state = Get-RunMarkerState
    Write-Host ""
    if (-not $state.Present) {
        Write-Host "stop: nothing to stop."
        Write-Host "No automated turn is recorded as running in this project."
        Write-Host "Nothing runs in the background here: turns start only from cycle or loop."
        Write-Host ""
        return
    }
    if ($state.Stale) {
        Clear-RunMarker
        Write-Host "stop: nothing to stop."
        Write-Host "A stale run marker was found (process $($state.ProcessId) is no longer running) and has been cleared."
        Write-Host ""
        return
    }

    Write-Host "Stopping the running turn."
    Write-Host "  Kind:       $($state.Kind)"
    Write-Host "  Process:    $($state.ProcessId)"
    Write-Host "  Started:    $($state.StartedUtc) UTC"
    Stop-ProcessTree -ProcessId $state.ProcessId
    Clear-RunMarker
    Write-Host ""
    Write-Host "stop: complete. The process tree was terminated and the marker cleared."
    Write-Host "AI_HANDOFF.md was not changed, and no git, deploy, database or secret action was run."
    Write-Host "The turn stopped mid-flight, so re-read AI_HANDOFF.md and git status before continuing."
    Write-Host ""
}

# --- The roles indicator and guarded role swaps (v3.15.0) ---
#
# Who holds which role decides what may run and who may review, and until now it lived in
# a Markdown table the user had to open and edit by hand. A user who does not work in a
# terminal had no way to see it at all. The rules stay in one place - this command - and
# the window is only a view that calls it.
$RolesUiSettingsName = "HANDOFF_UI.json"
$KnownRoleTools = @("Claude Code", "Codex")

function Get-RolesUiSetting {
    $result = @{ Enabled = $false; Present = $false }
    $path = Join-Path (Get-Location) $RolesUiSettingsName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $result }
    $result.Present = $true
    try {
        $data = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
        $result.Enabled = [bool]$data.rolesWindow
    } catch { }
    return $result
}

function Set-RolesUiSetting {
    param([bool]$Enabled)
    $path = Join-Path (Get-Location) $RolesUiSettingsName
    $body = [ordered]@{ rolesWindow = $Enabled }
    [System.IO.File]::WriteAllText($path, ($body | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
}

# A swap is refused, not merely discouraged, when it would break the invariant the whole
# protocol rests on, or when a turn is in flight and could land under the new binding.
function Test-RoleSwapAllowed {
    param([string]$Role, [string]$Tool)
    $result = @{ Ok = $true; Errors = [System.Collections.Generic.List[string]]::new(); MidTask = $false; ExchangeRole = ""; ExchangeTool = "" }
    if (@("Master", "Reviewer", "Implementer") -notcontains $Role) {
        $result.Ok = $false
        $result.Errors.Add("-SetRole must be Master, Reviewer or Implementer (got: '$Role').")
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($Tool)) {
        $result.Ok = $false
        $result.Errors.Add("-SetTool is required, for example -SetTool `"Codex`".")
        return $result
    }
    # v3.18.0 (review fix): a role is held by a tool. A placeholder (TBD), the User, or an
    # unknown name was accepted here, and on a fresh install it then reached Task Actors.
    $setIdentity = Resolve-ToolIdentity -Tool $Tool
    if (-not $setIdentity.Ok -or $setIdentity.Kind -ne "tool") {
        $result.Ok = $false
        $result.Errors.Add("-SetTool must be a known tool ($(($CanonicalToolRegistry | ForEach-Object { $_.Display }) -join ', ')); '$Tool' is not one.")
        return $result
    }
    $proposed = @{ Master = $Binding.Master; Reviewer = $Binding.Reviewer; Implementer = $Binding.Implementer }
    $proposed[$Role] = $Tool
    # v3.17.0: under fresh-context one tool may hold both roles, so there is nothing to
    # exchange and nothing to refuse; the verdict is checked at commit instead.
    if ((Test-SameToolIdentity -First $proposed.Reviewer -Second $proposed.Implementer) -and -not (Test-FreshContextReview)) {
        if (@("Reviewer", "Implementer") -contains $Role) {
            $other = if ($Role -eq "Reviewer") { "Implementer" } else { "Reviewer" }
            $vacated = $Binding[$Role]
            if (Test-SameToolIdentity -First $vacated -Second $Tool) {
                $result.Ok = $false
                $result.Errors.Add("Independent-review invariant: Reviewer and Implementer would both be '$Tool'.")
            } else {
                $result.ExchangeRole = $other
                $result.ExchangeTool = $vacated
            }
        } else {
            $result.Ok = $false
            $result.Errors.Add("Independent-review invariant: Reviewer and Implementer would both be '$Tool'. A tool never reviews work it performed.")
        }
    }
    $runState = Get-RunMarkerState
    $bgState = Get-BackgroundRunState
    if ($runState.Alive -or $bgState.Alive) {
        $result.Ok = $false
        $result.Errors.Add("A turn is running now. Wait for it ('handoff.ps1 wait') or stop it ('handoff.ps1 stop') before changing who holds a role.")
    }
    # Mid-task means the handoff already names actors for work in flight. The swap then has
    # to move Task Actors with it, or the next command fails the role checkpoint.
    if (@("REVIEW_DONE", "WAITING_FOR_USER", "NEEDS_ANALYSIS") -notcontains $State) { $result.MidTask = $true }
    return $result
}

# The history row is written into an existing '## Role Swap History' table, after its last
# row. v3.17.0: the shipped ROLE_ASSIGNMENT.md has no such section, so on a fresh install
# every swap printed "Recorded in the Role Swap History table" and recorded nothing. The
# section is now created at the end of the file when it is missing. It is not added to the
# template on purpose: the installer refreshes template sections on upgrade and carries
# project-added ones across, so a history kept in the template would be wiped.
function Add-RoleSwapHistoryRow {
    param([System.Collections.Generic.List[string]]$Lines, [string]$Row)
    $final = [System.Collections.Generic.List[string]]::new()
    $inHistory = $false
    $written = $false
    foreach ($line in $Lines) {
        if ($line.TrimEnd() -eq "## Role Swap History") { $inHistory = $true; $final.Add($line); continue }
        if ($inHistory -and -not $written -and $line.Trim() -eq "" -and $final[$final.Count - 1].Trim() -match '^\|') {
            $final.Add($Row); $written = $true
        }
        if ($inHistory -and -not $written -and $line -match '^##\s' -and $line.TrimEnd() -ne "## Role Swap History") {
            $final.Add($Row); $written = $true
        }
        $final.Add($line)
    }
    if ($inHistory -and -not $written) { $final.Add($Row); $written = $true }
    if (-not $inHistory) {
        while ($final.Count -gt 0 -and $final[$final.Count - 1].Trim() -eq "") { $final.RemoveAt($final.Count - 1) }
        $final.Add("")
        $final.Add("## Role Swap History")
        $final.Add("")
        $final.Add("| Date | Before | After | Decided by |")
        $final.Add("|---|---|---|---|")
        $final.Add($Row)
    }
    return ,$final
}

function Set-RoleBinding {
    param([string]$Role, [string]$Tool, [bool]$AlsoTaskActors)
    $rolesPath = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (-not (Test-Path -LiteralPath $rolesPath)) { return @{ Ok = $false; Error = "ROLE_ASSIGNMENT.md is missing." } }
    $before = @{ Master = $Binding.Master; Reviewer = $Binding.Reviewer; Implementer = $Binding.Implementer }
    $lines = @(Get-Content -Encoding UTF8 -Path $rolesPath)
    $out = [System.Collections.Generic.List[string]]::new()
    $changed = $false
    foreach ($line in $lines) {
        $emit = $line
        if ($line -match '^\|\s*(Master|Reviewer|Implementer)\s*\|\s*(.+?)\s*\|') {
            if ($Matches[1] -eq $Role) { $emit = "| $Role | $Tool |"; $changed = $true }
        }
        $out.Add($emit)
    }
    if (-not $changed) { return @{ Ok = $false; Error = "No '| $Role | ... |' row found in ROLE_ASSIGNMENT.md." } }
    # The history row is the record of who decided. It was skipped every time a swap was
    # made by hand, so the file said what changed and never why.
    $after = @{ Master = $before.Master; Reviewer = $before.Reviewer; Implementer = $before.Implementer }
    $after[$Role] = $Tool
    $historyRow = "| $((Get-Date).ToString('yyyy-MM-dd')) | Master=$($before.Master), Reviewer=$($before.Reviewer), Implementer=$($before.Implementer) | Master=$($after.Master), Reviewer=$($after.Reviewer), Implementer=$($after.Implementer) | User (handoff.ps1 roles) |"
    $final = Add-RoleSwapHistoryRow -Lines $out -Row $historyRow
    [System.IO.File]::WriteAllLines($rolesPath, $final.ToArray(), (New-Object System.Text.UTF8Encoding($false)))

    if ($AlsoTaskActors -and (Test-Path $HandoffFile)) {
        Set-HandoffTaskActors -Implementer $after.Implementer -Reviewer $after.Reviewer
    }
    return @{ Ok = $true; Error = ""; Before = $before; After = $after }
}

# Rewrites the two Task Actors lines of AI_HANDOFF.md. Callers decide when that is allowed:
# mid-task with a swap, or in the untouched install state; never on a finished task.
function Set-HandoffTaskActors {
    param([string]$Implementer, [string]$Reviewer)
    $handoffLines = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $updated = [System.Collections.Generic.List[string]]::new()
    $inActors = $false
    foreach ($line in $handoffLines) {
        $emit = $line
        if ($line.TrimEnd() -eq "## Task Actors") { $inActors = $true; $updated.Add($emit); continue }
        if ($inActors -and $line -match '^##\s') { $inActors = $false }
        if ($inActors) {
            if ($line -match '^-\s*Implementer:') { $emit = "- Implementer: $Implementer" }
            elseif ($line -match '^-\s*Reviewer:') { $emit = "- Reviewer: $Reviewer" }
        }
        $updated.Add($emit)
    }
    Set-Content -Path $HandoffFile -Value $updated.ToArray() -Encoding utf8 -ErrorAction Stop
}

function Write-RolesView {
    Write-Host ""
    Write-Host "Roles in this project"
    Write-Host "  Master:      $($Binding.Master)   (decides the next task and routes it)"
    Write-Host "  Implementer: $($Binding.Implementer)   (writes the code)"
    Write-Host "  Reviewer:    $($Binding.Reviewer)   (checks it and gives the verdict)"
    Write-Host ""
    if (Test-FreshContextReview) {
        Write-Host "Rule:        the Reviewer never shares a context with the Implementer. Review Independence: fresh-context -"
        Write-Host "             the same tool may hold both roles, and then only a verdict from review-run counts."
    } else {
        Write-Host "Rule:        the Reviewer is never the Implementer. Master and Reviewer may be the same tool."
    }
    if (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) {
        Write-Host "Review:      $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
    }
    $rolesAdvisory = Get-MasterReviewerAdvisoryLine
    if ($rolesAdvisory -ne "") { Write-Host "Note:        $rolesAdvisory" }
    Write-Host "State:       $State / Waiting For: $WaitingFor"
    $ui = Get-RolesUiSetting
    Write-Host "Indicator:   $(if ($ui.Enabled) { 'on - a small window shows this and swaps roles with a click' } else { 'off - turn it on with: handoff.ps1 roles -Window' })"
    Write-Host ""
    Write-Host "Change one role:"
    Write-Host "  .\scripts\handoff.ps1 roles -SetRole Reviewer -SetTool `"Codex`""
    Write-Host "Change review independence (separate-tool or fresh-context):"
    Write-Host "  .\scripts\handoff.ps1 roles -ReviewIndependence $(if (Test-FreshContextReview) { 'separate-tool' } else { 'fresh-context' })"
    Write-Host ""
}

# v3.17.0: -ReviewIndependence changes the review rule under the same guards as a role swap:
# never while a turn runs, and never into a state the protocol would refuse to run under.
function Test-ReviewIndependenceChangeAllowed {
    param([string]$Value)
    $result = @{ Ok = $true; Errors = [System.Collections.Generic.List[string]]::new(); Mode = "" }
    $normalized = if ($null -eq $Value) { "" } else { $Value.Trim().ToLowerInvariant() }
    if ($ReviewIndependenceValues -notcontains $normalized) {
        $result.Ok = $false
        $result.Errors.Add("-ReviewIndependence must be separate-tool or fresh-context (got: '$Value').")
        return $result
    }
    $result.Mode = $normalized
    if ($normalized -eq "fresh-context") {
        $reviewerAdapter = Get-AdapterProfile -Role "Reviewer" -Tool $Binding.Reviewer
        if (-not $reviewerAdapter.Callable) {
            $result.Ok = $false
            $result.Errors.Add("fresh-context needs a Reviewer the harness can start in its own read-only process, and '$($Binding.Reviewer)' has no callable Reviewer adapter. Bind the Reviewer to Codex or Claude Code first.")
        }
    } elseif (Test-SameToolIdentity -First $Binding.Reviewer -Second $Binding.Implementer) {
        $result.Ok = $false
        $result.Errors.Add("Reviewer and Implementer are both '$($Binding.Reviewer)', and separate-tool requires two different tools. Reassign a role first, for example: handoff.ps1 roles -SetRole Reviewer -SetTool `"<the other tool>`".")
    }
    $runState = Get-RunMarkerState
    $bgState = Get-BackgroundRunState
    if ($runState.Alive -or $bgState.Alive) {
        $result.Ok = $false
        $result.Errors.Add("A turn is running now. Wait for it ('handoff.ps1 wait') or stop it ('handoff.ps1 stop') before changing the review rule.")
    }
    return $result
}

function Set-ReviewIndependenceLine {
    param([string]$Mode)
    $rolesPath = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (-not (Test-Path -LiteralPath $rolesPath)) { return @{ Ok = $false; Error = "ROLE_ASSIGNMENT.md is missing." } }
    $beforeMode = if ($script:ReviewIndependenceState.Ok) { $script:ReviewIndependenceState.Mode } else { "invalid" }
    $lines = @(Get-Content -Encoding UTF8 -Path $rolesPath)
    $out = [System.Collections.Generic.List[string]]::new()
    $replaced = $false
    $lastRoleRow = -1
    foreach ($line in $lines) {
        if ($line.Replace([string][char]0x00A0, ' ') -match '^\s*(?:[-*]\s+)?Review Independence\s*:') {
            if (-not $replaced) { $out.Add("Review Independence: $Mode"); $replaced = $true }
            continue
        }
        if ($line -match '^\|\s*(Master|Reviewer|Implementer)\s*\|\s*(.+?)\s*\|') { $lastRoleRow = $out.Count }
        $out.Add($line)
    }
    if (-not $replaced) {
        if ($lastRoleRow -lt 0) { return @{ Ok = $false; Error = "No role binding table found in ROLE_ASSIGNMENT.md to place the 'Review Independence:' line after." } }
        $out.Insert($lastRoleRow + 1, "Review Independence: $Mode")
        $out.Insert($lastRoleRow + 1, "")
    }
    $bindingText = "Master=$($Binding.Master), Reviewer=$($Binding.Reviewer), Implementer=$($Binding.Implementer)"
    $historyRow = "| $((Get-Date).ToString('yyyy-MM-dd')) | $bindingText, Review Independence=$beforeMode | $bindingText, Review Independence=$Mode | User (handoff.ps1 roles) |"
    $final = Add-RoleSwapHistoryRow -Lines $out -Row $historyRow
    [System.IO.File]::WriteAllLines($rolesPath, $final.ToArray(), (New-Object System.Text.UTF8Encoding($false)))
    return @{ Ok = $true; Error = ""; Before = $beforeMode; After = $Mode }
}

function Invoke-ReviewIndependenceChange {
    $check = Test-ReviewIndependenceChangeAllowed -Value $ReviewIndependence
    if (-not $check.Ok) {
        Write-Host ""
        Write-Host "roles: blocked."
        foreach ($err in $check.Errors) { Write-Host "Reason:      $err" }
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }
    $currentMode = if ($script:ReviewIndependenceState.Ok) { $script:ReviewIndependenceState.Mode } else { "invalid" }
    if ($currentMode -eq $check.Mode) {
        Write-Host ""
        Write-Host "roles: Review Independence is already $($check.Mode). Nothing to change."
        Write-Host ""
        return
    }
    Write-Host ""
    Write-Host "Changing the review rule."
    Write-Host "  Review Independence: $currentMode -> $($check.Mode)"
    if ($check.Mode -eq "fresh-context") {
        Write-Host "  Meaning:     the Reviewer never shares a context with the Implementer. The same tool may"
        Write-Host "               hold both roles; its verdict then counts only when review-run produced it in a"
        Write-Host "               separate read-only process, and commit-check refuses a verdict written by hand."
        Write-Host "  Weaker:      one vendor reviewing its own vendor's work misses what a second vendor would catch."
        Write-Host "               Two tools remain the recommended setup."
    } else {
        Write-Host "  Meaning:     the Reviewer is never the same tool as the Implementer."
    }
    Write-Host "  Changes:     .ai/roles/ROLE_ASSIGNMENT.md (the Review Independence line + a history row)."
    Write-Host "  Never:       no git, deploy, database or secret action; no turn is started."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; applying without an interactive prompt."
    } else {
        $confirm = Read-Host 'Type "yes" to change the review rule, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            exit 2
        }
    }
    $applied = Set-ReviewIndependenceLine -Mode $check.Mode
    if (-not $applied.Ok) {
        Write-Host ""
        Write-Host "roles: blocked."
        Write-Host "Reason:      $($applied.Error)"
        Write-Host ""
        exit 1
    }
    $script:ReviewIndependenceState = Get-ReviewIndependence
    Write-Host ""
    Write-Host "roles: applied. Review Independence: $($applied.After)"
    if (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) {
        Write-Host "  $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
    }
    Write-Host ""
    Write-Host "Recorded in the Role Swap History table. No turn was started and no git action was run."
    Write-Host ""
}

function Invoke-Roles {
    if ($ScriptBoundParameters.ContainsKey('ReviewIndependence')) {
        if (-not [string]::IsNullOrWhiteSpace($SetRole) -or -not [string]::IsNullOrWhiteSpace($SetTool)) {
            Write-Host ""
            Write-Host "roles: blocked."
            Write-Host "Reason:      change one thing at a time - -ReviewIndependence cannot be combined with -SetRole or -SetTool."
            Write-Host "Nothing was changed."
            Write-Host ""
            exit 1
        }
        Invoke-ReviewIndependenceChange
        return
    }
    if ($WindowOff) {
        Set-RolesUiSetting -Enabled $false
        Stop-RolesWindow
        Write-Host ""
        Write-Host "roles: the indicator is off for this project. Turn it back on with: handoff.ps1 roles -Window"
        Write-Host ""
        return
    }
    if ($Window) {
        Set-RolesUiSetting -Enabled $true
        $started = Start-RolesWindow
        Write-Host ""
        if ($started) {
            Write-Host "roles: the indicator is on. A small window shows who holds each role and swaps them with a click."
        } else {
            Write-Host "roles: the indicator is on for this project, but the window could not be started here (it needs Windows)."
            Write-Host "       The same information is printed by: handoff.ps1 roles"
        }
        Write-RolesView
        return
    }
    if ([string]::IsNullOrWhiteSpace($SetRole) -and [string]::IsNullOrWhiteSpace($SetTool)) {
        Write-RolesView
        return
    }

    $check = Test-RoleSwapAllowed -Role $SetRole -Tool $SetTool
    if (-not $check.Ok) {
        Write-Host ""
        Write-Host "roles: blocked."
        foreach ($err in $check.Errors) { Write-Host "Reason:      $err" }
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }
    $currentTool = $Binding[$SetRole]
    if (Test-SameToolIdentity -First $currentTool -Second $SetTool) {
        Write-Host ""
        Write-Host "roles: $SetRole is already $SetTool. Nothing to change."
        Write-Host ""
        return
    }

    Write-Host ""
    Write-Host "Changing who holds a role."
    Write-Host "  Role:        $SetRole"
    Write-Host "  From:        $currentTool"
    Write-Host "  To:          $SetTool"
    if ($check.ExchangeRole -ne "") {
        Write-Host "  Exchange:    $($check.ExchangeRole) takes $($check.ExchangeTool), because the Reviewer is never the Implementer."
    }
    # v3.18.0: the untouched install state carries the template's Task Actors, which name no
    # task anyone did. A swap there left them behind, and every command then stopped on role
    # drift. They now follow the binding; a finished task's actors are history and never do.
    $swapMovesActors = ($check.MidTask -or (Test-InitialHandoffState))
    if ($check.MidTask) {
        Write-Host "  Task:        '$CurrentTask' is in flight ($State). Task Actors will be updated with the binding,"
        Write-Host "               or the next command fails the role checkpoint."
    } elseif ($swapMovesActors) {
        Write-Host "  Task:        no task has started yet. The install's Task Actors follow the binding."
    }
    Write-Host "  Changes:     .ai/roles/ROLE_ASSIGNMENT.md (binding + a history row)$(if ($swapMovesActors) { ', and AI_HANDOFF.md Task Actors' })."
    Write-Host "  Never:       no git, deploy, database or secret action; no turn is started."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; applying without an interactive prompt."
    } else {
        $confirm = Read-Host 'Type "yes" to change the role, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            exit 2
        }
    }
    if ($check.ExchangeRole -ne "") {
        $exchange = Set-RoleBinding -Role $check.ExchangeRole -Tool $check.ExchangeTool -AlsoTaskActors $false
        if (-not $exchange.Ok) {
            Write-Host ""
            Write-Host "roles: blocked."
            Write-Host "Reason:      $($exchange.Error)"
            Write-Host ""
            exit 1
        }
        $script:Binding = Get-RoleBinding
    }
    $applied = Set-RoleBinding -Role $SetRole -Tool $SetTool -AlsoTaskActors $swapMovesActors
    if (-not $applied.Ok) {
        Write-Host ""
        Write-Host "roles: blocked."
        Write-Host "Reason:      $($applied.Error)"
        Write-Host ""
        exit 1
    }
    $script:Binding = Get-RoleBinding
    Write-Host ""
    Write-Host "roles: applied."
    Write-Host "  Master:      $($applied.After.Master)"
    Write-Host "  Implementer: $($applied.After.Implementer)"
    Write-Host "  Reviewer:    $($applied.After.Reviewer)"
    if (Test-SingleVendorReview -Reviewer $applied.After.Reviewer -Implementer $applied.After.Implementer) {
        Write-Host "  $(Get-SingleVendorReviewLine -Tool $applied.After.Reviewer)"
    }
    Write-Host ""
    Write-Host "Recorded in the Role Swap History table. No turn was started and no git action was run."
    Write-Host ""
}

# The indicator window. One window, two things to say: what is running, and who holds
# which role. It owns no rules: a swap shells out to 'handoff.ps1 roles', which validates,
# records the history row and refuses what must be refused.
$RolesWindowMarkerName = "HANDOFF_UI_WINDOW.json"

function Get-RolesWindowState {
    $result = @{ Present = $false; Alive = $false; ProcessId = 0 }
    $path = Join-Path (Get-Location) $RolesWindowMarkerName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $result }
    $result.Present = $true
    try {
        $data = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
        $result.ProcessId = [int]$data.processId
        $ticks = 0
        if ($null -ne $data.startTicks) { $ticks = [int64]$data.startTicks }
        if ($ticks -gt 0) {
            $running = Get-Process -Id $result.ProcessId -ErrorAction Stop
            $result.Alive = ($running.StartTime.ToUniversalTime().Ticks -eq $ticks)
        }
    } catch { $result.Alive = $false }
    return $result
}

function Stop-RolesWindow {
    $state = Get-RolesWindowState
    if ($state.Alive) { try { Stop-Process -Id $state.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    $path = Join-Path (Get-Location) $RolesWindowMarkerName
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

function Start-RolesWindow {
    if ($env:OS -ne "Windows_NT") { return $false }
    if ($env:HANDOFF_BACKGROUND_NO_WINDOW) { return $false }
    $existing = Get-RolesWindowState
    if ($existing.Alive) { return $true }   # one window, never two
    Stop-RolesWindow

    $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-roles-" + [Guid]::NewGuid().ToString("N") + ".ps1")
    $body = New-RolesWindowScript -WorkDir (Get-Location).Path -HandoffScript $PSCommandPath -BackgroundMarker $BackgroundMarkerName -WindowMarker $RolesWindowMarkerName
    [System.IO.File]::WriteAllText($scriptPath, $body, (New-Object System.Text.UTF8Encoding($true)))
    $statusHost = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $statusHost)) { return $false }
    try {
        Start-Process -FilePath $statusHost -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$scriptPath`"") -WindowStyle Hidden | Out-Null
    } catch { return $false }
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if ((Get-RolesWindowState).Alive) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

# v3.18.0 (review fix): generation is split from launching, so the tests can parse exactly
# what the indicator would run without ever showing it.
function New-RolesWindowScript {
    param([string]$WorkDir, [string]$HandoffScript, [string]$BackgroundMarker, [string]$WindowMarker)
    $workDir = $WorkDir
    $body = @"
`$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Set-Location -LiteralPath $(ConvertTo-PowerShellLiteral $workDir)
`$handoff = $(ConvertTo-PowerShellLiteral $HandoffScript)
`$project = $(ConvertTo-PowerShellLiteral (Split-Path -Leaf $workDir))
`$markerPath = Join-Path (Get-Location) $(ConvertTo-PowerShellLiteral $BackgroundMarker)
`$rolesPath = Join-Path (Get-Location) '.ai/roles/ROLE_ASSIGNMENT.md'
`$handoffPath = Join-Path (Get-Location) 'AI_HANDOFF.md'
`$uiMarker = Join-Path (Get-Location) $(ConvertTo-PowerShellLiteral $WindowMarker)
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
`$started = (Get-Process -Id `$PID).StartTime.ToUniversalTime()
[System.IO.File]::WriteAllText(`$uiMarker, ([ordered]@{ processId = `$PID; startTicks = `$started.Ticks } | ConvertTo-Json), `$utf8)

function Read-Roles {
    `$roles = [ordered]@{ Master = '?'; Implementer = '?'; Reviewer = '?' }
    foreach (`$line in (Get-Content -Encoding UTF8 -LiteralPath `$rolesPath -ErrorAction SilentlyContinue)) {
        if (`$line -match '^\|\s*(Master|Reviewer|Implementer)\s*\|\s*(.+?)\s*\|') { `$roles[`$Matches[1]] = `$Matches[2].Trim() }
    }
    return `$roles
}
function Read-Status {
    `$status = [ordered]@{ State = '?'; Task = '' }
    `$inStatus = `$false
    foreach (`$line in (Get-Content -Encoding UTF8 -LiteralPath `$handoffPath -ErrorAction SilentlyContinue)) {
        if (`$line.TrimEnd() -eq '## Status') { `$inStatus = `$true; continue }
        if (`$inStatus -and `$line -match '^##\s') { break }
        if (`$inStatus -and `$line -match '^- State:\s*(.+)') { `$status.State = `$Matches[1].Trim() }
        if (`$inStatus -and `$line -match '^- Current Task:\s*(.+)') { `$status.Task = `$Matches[1].Trim() }
    }
    return `$status
}
# v3.17.0: read-only. The window shows the review rule; it never changes it.
function Get-RuleHint {
    `$values = @()
    foreach (`$line in (Get-Content -Encoding UTF8 -LiteralPath `$rolesPath -ErrorAction SilentlyContinue)) {
        if (`$line.Replace([string][char]0x00A0, ' ') -match '^\s*(?:[-*]\s+)?Review Independence\s*:(.*)`$') { `$values += `$Matches[1].Trim().ToLowerInvariant() }
    }
    if (`$values.Count -eq 0) { return 'the reviewer is never the implementer' }
    if (`$values.Count -eq 1 -and `$values[0] -eq 'separate-tool') { return 'the reviewer is never the implementer' }
    if (`$values.Count -eq 1 -and `$values[0] -eq 'fresh-context') { return 'review: fresh-context - harness-run verdict only' }
    return 'review rule INVALID - every turn is blocked; see roles'
}
function Read-Run {
    `$run = [ordered]@{ Alive = `$false; Command = ''; StartedUtc = ''; Finished = `$false; ExitCode = '' }
    if (-not (Test-Path -LiteralPath `$markerPath)) { return `$run }
    try {
        `$data = Get-Content -Encoding UTF8 -Raw -LiteralPath `$markerPath | ConvertFrom-Json
        `$run.Command = [string]`$data.command
        `$run.StartedUtc = [string]`$data.startedUtc
        if (`$data.finishedUtc) { `$run.Finished = `$true; `$run.ExitCode = [string]`$data.exitCode; return `$run }
        `$ticks = 0
        if (`$null -ne `$data.startTicks) { `$ticks = [int64]`$data.startTicks }
        if (`$ticks -gt 0) {
            `$p = Get-Process -Id ([int]`$data.processId) -ErrorAction Stop
            `$run.Alive = (`$p.StartTime.ToUniversalTime().Ticks -eq `$ticks)
        }
    } catch { }
    return `$run
}

`$form = New-Object System.Windows.Forms.Form
`$form.Text = 'HANDOFF - ' + `$project
`$form.FormBorderStyle = 'SizableToolWindow'
`$form.TopMost = `$true
`$form.ShowInTaskbar = `$false
`$form.ClientSize = New-Object System.Drawing.Size(360, 244)
`$form.MinimumSize = New-Object System.Drawing.Size(330, 256)
`$form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 27)
`$screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
`$form.StartPosition = 'Manual'
`$stagger = 0
foreach (`$ch in (Get-Location).Path.ToLowerInvariant().ToCharArray()) { `$stagger = (`$stagger * 17 + [int]`$ch) % 5 }
`$form.Location = New-Object System.Drawing.Point((`$screen.Right - 384), (`$screen.Top + 16 + (`$stagger * 40)))

function New-Text {
    param(`$x, `$y, `$w, `$h, `$color, `$size, `$style)
    `$l = New-Object System.Windows.Forms.Label
    `$l.AutoSize = `$false
    `$l.Size = New-Object System.Drawing.Size(`$w, `$h)
    `$l.Location = New-Object System.Drawing.Point(`$x, `$y)
    `$l.ForeColor = `$color
    `$l.Font = New-Object System.Drawing.Font('Segoe UI', `$size, `$style)
    return `$l
}
`$accentSeed = 0
foreach (`$ch in (Get-Location).Path.ToLowerInvariant().ToCharArray()) { `$accentSeed = (`$accentSeed * 31 + [int]`$ch) % 360 }
`$accent = [System.Drawing.Color]::FromArgb(
    [int](127 + 100 * [Math]::Sin(`$accentSeed * [Math]::PI / 180)),
    [int](127 + 100 * [Math]::Sin((`$accentSeed + 120) * [Math]::PI / 180)),
    [int](127 + 100 * [Math]::Sin((`$accentSeed + 240) * [Math]::PI / 180)))
`$white = [System.Drawing.Color]::FromArgb(250, 250, 250)
`$grey  = [System.Drawing.Color]::FromArgb(161, 161, 170)
`$green = [System.Drawing.Color]::FromArgb(163, 230, 53)
`$red   = [System.Drawing.Color]::FromArgb(248, 113, 113)

`$title = New-Text 12 8 336 22 `$white 10 ([System.Drawing.FontStyle]::Bold)
`$title.Anchor = 'Top,Left,Right'
`$title.Text = `$project
`$title.ForeColor = `$accent
`$tip = New-Object System.Windows.Forms.ToolTip
`$tip.SetToolTip(`$title, (Get-Location).Path)
`$stripe = New-Object System.Windows.Forms.Label
`$stripe.Size = New-Object System.Drawing.Size(4, 62)
`$stripe.Location = New-Object System.Drawing.Point(4, 8)
`$stripe.BackColor = `$accent
`$form.Controls.Add(`$stripe)
`$taskLabel = New-Text 12 30 336 18 `$grey 9 ([System.Drawing.FontStyle]::Regular)
`$taskLabel.Anchor = 'Top,Left,Right'
`$runLabel = New-Text 12 50 336 20 `$green 10 ([System.Drawing.FontStyle]::Regular)
`$runLabel.Anchor = 'Top,Left,Right'
`$form.Controls.Add(`$title); `$form.Controls.Add(`$taskLabel); `$form.Controls.Add(`$runLabel)

`$sep = New-Object System.Windows.Forms.Label
`$sep.Size = New-Object System.Drawing.Size(336, 1)
`$sep.Anchor = 'Top,Left,Right'
`$sep.Location = New-Object System.Drawing.Point(12, 76)
`$sep.BackColor = [System.Drawing.Color]::FromArgb(63, 63, 70)
`$form.Controls.Add(`$sep)

`$roleOrder = @('Master', 'Implementer', 'Reviewer')
`$roleTitles = @{ Master = 'Master'; Implementer = 'Implementer'; Reviewer = 'Reviewer' }
`$roleLabels = @{}
`$roleButtons = @{}
`$y = 86
foreach (`$role in `$roleOrder) {
    `$name = New-Text 12 `$y 96 20 `$grey 9 ([System.Drawing.FontStyle]::Regular)
    `$name.Text = `$roleTitles[`$role]
    `$value = New-Text 112 `$y 166 20 `$white 9 ([System.Drawing.FontStyle]::Regular)
    `$value.Anchor = 'Top,Left,Right'
    `$btn = New-Object System.Windows.Forms.Button
    `$btn.Text = 'swap'
    `$btn.Size = New-Object System.Drawing.Size(62, 22)
    `$btn.Location = New-Object System.Drawing.Point(286, (`$y - 2))
    `$btn.Anchor = 'Top,Right'
    `$btn.FlatStyle = 'Flat'
    `$btn.ForeColor = `$white
    `$btn.BackColor = [System.Drawing.Color]::FromArgb(39, 39, 42)
    `$btn.Tag = `$role
    `$btn.Add_Click({
        `$thisRole = `$this.Tag
        `$current = (Read-Roles)[`$thisRole]
        `$next = if (`$current -eq 'Codex') { 'Claude Code' } else { 'Codex' }
        `$answer = [System.Windows.Forms.MessageBox]::Show(
            ("Change " + `$thisRole + " from " + `$current + " to " + `$next + "?"),
            'HANDOFF', 'YesNo', 'Question')
        if (`$answer -ne 'Yes') { return }
        `$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File `$handoff roles -SetRole `$thisRole -SetTool `$next -Yes 2>&1 | Out-String
        if (`$out -match 'roles: blocked') {
            `$reason = (`$out -split "`r?`n" | Where-Object { `$_ -match 'Reason:' }) -join "`n"
            [void][System.Windows.Forms.MessageBox]::Show(`$reason, 'HANDOFF - not changed', 'OK', 'Warning')
        }
    })
    `$form.Controls.Add(`$name); `$form.Controls.Add(`$value); `$form.Controls.Add(`$btn)
    `$roleLabels[`$role] = `$value
    `$roleButtons[`$role] = `$btn
    `$y += 26
}

# v3.20.1: the task's depth level. The window reads it from 'handoff.ps1 preset' in a process
# of its own every 15 seconds while no turn runs, so the window never waits on it, and changes it
# through 'handoff.ps1 preset -Set'.
# It holds no rule: the command says when the level is forced, and refuses what it must.
`$depthName = New-Text 12 `$y 96 20 `$grey 9 ([System.Drawing.FontStyle]::Regular)
`$depthName.Text = 'Depth'
`$depthValue = New-Text 112 `$y 166 20 `$white 9 ([System.Drawing.FontStyle]::Regular)
`$depthValue.Anchor = 'Top,Left,Right'
`$depthValue.Text = '?'
`$depthButton = New-Object System.Windows.Forms.Button
`$depthButton.Text = 'change'
`$depthButton.Size = New-Object System.Drawing.Size(62, 22)
`$depthButton.Location = New-Object System.Drawing.Point(286, (`$y - 2))
`$depthButton.Anchor = 'Top,Right'
`$depthButton.FlatStyle = 'Flat'
`$depthButton.ForeColor = `$white
`$depthButton.BackColor = [System.Drawing.Color]::FromArgb(39, 39, 42)
`$depthButton.Enabled = `$false
`$script:depthLevel = ''
`$script:depthForced = `$false
`$script:depthQuery = `$null
`$script:depthTask = `$null
`$script:depthStarted = Get-Date
`$script:depthLast = [datetime]::MinValue
function Start-DepthQuery {
    if (`$null -ne `$script:depthQuery) { return }
    `$psi = New-Object System.Diagnostics.ProcessStartInfo
    `$psi.FileName = 'powershell.exe'
    `$psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + `$handoff + '" preset'
    `$psi.WorkingDirectory = (Get-Location).Path
    `$psi.UseShellExecute = `$false
    `$psi.CreateNoWindow = `$true
    `$psi.RedirectStandardOutput = `$true
    `$psi.RedirectStandardError = `$true
    # git status from the query must never hold the index lock another git command needs.
    `$psi.EnvironmentVariables['GIT_OPTIONAL_LOCKS'] = '0'
    try {
        `$script:depthQuery = [System.Diagnostics.Process]::Start(`$psi)
        `$script:depthTask = `$script:depthQuery.StandardOutput.ReadToEndAsync()
        [void]`$script:depthQuery.StandardError.ReadToEndAsync()
        `$script:depthStarted = Get-Date
    } catch { `$script:depthQuery = `$null }
}
function Read-DepthQuery {
    if (`$null -eq `$script:depthQuery) { return }
    if (-not `$script:depthTask.IsCompleted) {
        if (((Get-Date) - `$script:depthStarted).TotalSeconds -gt 30) {
            try { `$script:depthQuery.Kill() } catch { }
            `$script:depthQuery = `$null
            `$script:depthLevel = ''
            `$script:depthLast = Get-Date
        }
        return
    }
    `$text = [string]`$script:depthTask.Result
    `$script:depthQuery = `$null
    `$script:depthLast = Get-Date
    `$script:depthLevel = ''
    `$script:depthForced = `$false
    foreach (`$line in (`$text -split "`r?`n")) {
        if (`$line -match '^Task Preset:\s*(\S+)(.*)`$') {
            `$script:depthLevel = `$Matches[1]
            `$script:depthForced = (`$Matches[2] -match '^\s*\(required')
        }
    }
}
# v3.20.2: three choices in a menu; quick is the user's own choice, and preset refuses it
# on a sensitive task.
function Set-DepthLevel {
    param([string]`$next)
    `$current = `$script:depthLevel
    if (`$current -eq '' -or `$script:depthForced -or `$next -eq `$current) { return }
    `$note = if (`$next -eq 'quick') { "`r`n`r`nquick: no independent review. You are the reviewer." } else { '' }
    `$answer = [System.Windows.Forms.MessageBox]::Show(
        ("Change the task's depth from " + `$current + " to " + `$next + "?" + `$note),
        'HANDOFF', 'YesNo', 'Question')
    if (`$answer -ne 'Yes') { return }
    # quick is typed by the user: a visible PowerShell window runs the interactive command.
    if (`$next -eq 'quick') {
        Start-Process -FilePath 'powershell.exe' -WorkingDirectory (Get-Location).Path -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', ('"' + `$handoff + '"'), 'preset', '-Set', 'quick')
        `$script:depthLast = [datetime]::MinValue
        return
    }
    `$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File `$handoff preset -Set `$next -Yes 2>&1 | Out-String
    if (`$out -match 'preset: blocked') {
        `$reason = (`$out -split "`r?`n" | Where-Object { `$_ -match 'Reason:' }) -join "`n"
        [void][System.Windows.Forms.MessageBox]::Show(`$reason, 'HANDOFF - not changed', 'OK', 'Warning')
    }
    `$script:depthLast = [datetime]::MinValue
}
`$depthMenu = New-Object System.Windows.Forms.ContextMenuStrip
foreach (`$depthChoice in @('standard', 'critical', 'quick')) { [void]`$depthMenu.Items.Add(`$depthChoice) }
`$depthMenu.Add_ItemClicked({
    param(`$menuSource, `$menuArgs)
    `$depthMenu.Close()
    Set-DepthLevel ([string]`$menuArgs.ClickedItem.Text)
})
`$depthButton.Add_Click({
    if (`$script:depthLevel -eq '' -or `$script:depthForced) { return }
    foreach (`$depthItem in `$depthMenu.Items) { `$depthItem.Enabled = ([string]`$depthItem.Text -ne `$script:depthLevel) }
    `$depthMenu.Show(`$depthButton, 0, `$depthButton.Height)
})
`$form.Controls.Add(`$depthName); `$form.Controls.Add(`$depthValue); `$form.Controls.Add(`$depthButton)
`$y += 26

`$hint = New-Text 12 (`$y + 6) 336 18 `$grey 8 ([System.Drawing.FontStyle]::Regular)
`$hint.Anchor = 'Top,Left,Right'
`$hint.Text = (Get-RuleHint)
`$form.Controls.Add(`$hint)

# v3.18.0: the picker for players and Master. The command owns the rules and the write.
`$setupButton = New-Object System.Windows.Forms.Button
`$setupButton.Text = 'setup'
`$setupButton.Size = New-Object System.Drawing.Size(62, 22)
`$setupButton.Location = New-Object System.Drawing.Point(286, (`$y + 28))
`$setupButton.Anchor = 'Top,Right'
`$setupButton.FlatStyle = 'Flat'
`$setupButton.ForeColor = `$white
`$setupButton.BackColor = [System.Drawing.Color]::FromArgb(39, 39, 42)
`$setupButton.Add_Click({
    `$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File `$handoff setup -Window 2>&1 | Out-String
    if (`$out -match 'setup: blocked') {
        `$reason = (`$out -split "`r?`n" | Where-Object { `$_ -match 'Reason:' }) -join "`n"
        [void][System.Windows.Forms.MessageBox]::Show(`$reason, 'HANDOFF - not changed', 'OK', 'Warning')
    }
})
`$form.Controls.Add(`$setupButton)

`$timer = New-Object System.Windows.Forms.Timer
`$timer.Interval = 1000
`$timer.Add_Tick({
    if (-not (Test-Path -LiteralPath `$rolesPath) -or -not (Test-Path -LiteralPath `$handoffPath)) {
        `$timer.Stop(); `$form.Close(); return
    }
    `$roles = Read-Roles
    foreach (`$role in `$roleOrder) { `$roleLabels[`$role].Text = `$roles[`$role] }
    `$status = Read-Status
    `$task = `$status.Task
    if (`$task.Length -gt 52) { `$task = `$task.Substring(0, 49) + '...' }
    `$taskLabel.Text = `$task
    `$run = Read-Run
    Read-DepthQuery
    if ((`$null -eq `$script:depthQuery) -and -not `$run.Alive -and (((Get-Date) - `$script:depthLast).TotalSeconds -ge 15)) { Start-DepthQuery }
    `$depthValue.Text = if (`$script:depthLevel -eq '') { '?' } elseif (`$script:depthForced) { 'critical (required)' } elseif (`$script:depthLevel -eq 'quick') { 'quick - no review' } else { `$script:depthLevel }
    if (`$run.Alive) {
        `$elapsed = (Get-Date).ToUniversalTime() - ([datetime]::Parse(`$run.StartedUtc).ToUniversalTime())
        `$runLabel.ForeColor = `$green
        `$runLabel.Text = `$run.Command + '  running  ' + ('{0:mm\:ss}' -f `$elapsed)
        foreach (`$role in `$roleOrder) { `$roleButtons[`$role].Enabled = `$false }
        `$setupButton.Enabled = `$false
        `$depthButton.Enabled = `$false
        `$hint.Text = 'a turn is running - roles are locked'
    } else {
        foreach (`$role in `$roleOrder) { `$roleButtons[`$role].Enabled = `$true }
        `$setupButton.Enabled = `$true
        `$depthButton.Enabled = ((`$script:depthLevel -ne '') -and -not `$script:depthForced)
        `$hint.Text = (Get-RuleHint)
        if (`$run.Finished) {
            if (`$run.ExitCode -eq '0') { `$runLabel.ForeColor = `$green; `$runLabel.Text = `$run.Command + '  finished  exit 0' }
            else { `$runLabel.ForeColor = `$red; `$runLabel.Text = `$run.Command + '  finished  exit ' + `$run.ExitCode }
        } else {
            `$runLabel.ForeColor = `$grey
            `$runLabel.Text = `$status.State
        }
    }
})
`$timer.Start()
`$form.Add_FormClosed({
    if (`$null -ne `$script:depthQuery) { try { `$script:depthQuery.Kill() } catch { } }
    Remove-Item -LiteralPath `$uiMarker -Force -ErrorAction SilentlyContinue
})
[void]`$form.ShowDialog()
Remove-Item -LiteralPath `$PSCommandPath -Force -ErrorAction SilentlyContinue
"@
    return $body
}

# --- v3.18.0: setup - the players and the Master are chosen, never assumed ---
#
# One rule decides everything, Resolve-SetupChoice. The flags, the text prompt and the
# picker window all end in the same apply path; the window owns no rules and writes no
# files, it only returns a choice. With two players the Master and the Reviewer are
# different tools: the Master's tool implements, the other tool reviews. With one player
# all three roles are that tool, under Review Independence: fresh-context.

function Get-NpxCommand {
    $npxCmd = Get-Command npx -ErrorAction SilentlyContinue
    if (-not $npxCmd) { $npxCmd = Get-Command npx.cmd -ErrorAction SilentlyContinue }
    return $npxCmd
}

function Test-TurnRunning {
    return ((Get-RunMarkerState).Alive -or (Get-BackgroundRunState).Alive)
}

# The known tools, from the registry, in a stable display order.
function Get-SetupTools {
    return @($CanonicalToolRegistry | Sort-Object -Property @{ Expression = { $_.Display } } | ForEach-Object { @{ Canonical = $_.Canonical; Display = $_.Display } })
}

function Resolve-SetupChoice {
    param([string]$Players, [string]$Master)
    $result = @{ Ok = $false; Errors = [System.Collections.Generic.List[string]]::new(); Players = @(); Master = ""; Implementer = ""; Reviewer = ""; Mode = ""; SingleVendor = $false }
    $tools = @(Get-SetupTools)
    $known = ($tools | ForEach-Object { $_.Display }) -join ", "
    $names = @()
    if (-not [string]::IsNullOrWhiteSpace($Players)) {
        $names = @($Players -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    }
    if ($names.Count -eq 0) {
        $result.Errors.Add("Choose at least one player. Known tools: $known. For example: -Players `"<Claude Code, Codex, or both>`".")
        return $result
    }
    $chosen = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($name in $names) {
        $identity = Resolve-ToolIdentity -Tool $name
        if (-not $identity.Ok -or $identity.Kind -ne "tool") {
            $result.Errors.Add("Unknown player '$name'. Known tools: $known.")
            continue
        }
        if (@($chosen | Where-Object { $_.Canonical -eq $identity.Canonical }).Count -eq 0) {
            $chosen.Add(@{ Canonical = $identity.Canonical; Display = $identity.Display })
        }
    }
    if ($result.Errors.Count -gt 0) { return $result }
    $result.Players = @($chosen | ForEach-Object { $_.Display })
    if ($chosen.Count -gt 2) {
        # The rule is stated for one player or two. A third tool needs its own rule first.
        $result.Errors.Add("setup binds one player or two; $($chosen.Count) were given ($($result.Players -join ', ')).")
        return $result
    }
    $masterIdentity = $null
    if (-not [string]::IsNullOrWhiteSpace($Master)) {
        $masterIdentity = Resolve-ToolIdentity -Tool $Master
        if (-not $masterIdentity.Ok -or $masterIdentity.Kind -ne "tool") {
            $result.Errors.Add("Unknown Master '$Master'. Known tools: $known.")
            return $result
        }
        if (@($chosen | Where-Object { $_.Canonical -eq $masterIdentity.Canonical }).Count -eq 0) {
            $result.Errors.Add("The Master must be one of the players. '$($masterIdentity.Display)' is not in the players ($($result.Players -join ', ')).")
            return $result
        }
    }
    if ($chosen.Count -eq 1) {
        $only = $chosen[0]
        # v3.17.0 precondition: fresh-context needs a Reviewer the harness can start itself.
        $reviewerAdapter = Get-AdapterProfile -Role "Reviewer" -Tool $only.Display
        if (-not $reviewerAdapter.Callable) {
            $result.Errors.Add("With one player, $($only.Display) reviews under fresh-context, in a separate read-only run the harness starts, and $($only.Display) has no callable Reviewer adapter. Choose two players.")
            return $result
        }
        $result.Master = $only.Display
        $result.Implementer = $only.Display
        $result.Reviewer = $only.Display
        $result.Mode = "fresh-context"
        $result.SingleVendor = $true
    } else {
        if ($null -eq $masterIdentity) {
            $result.Errors.Add("With two players, choose the Master: -Master `"$($chosen[0].Display)`" or -Master `"$($chosen[1].Display)`". No Master is chosen for you.")
            return $result
        }
        $other = @($chosen | Where-Object { $_.Canonical -ne $masterIdentity.Canonical })[0]
        $result.Master = $masterIdentity.Display
        $result.Implementer = $masterIdentity.Display
        $result.Reviewer = $other.Display
        $result.Mode = "separate-tool"
    }
    $result.Ok = $true
    return $result
}

# The review rule a choice leads to, in the words the plan and the window use.
function Get-SetupRuleLines {
    param([hashtable]$Choice)
    if ($Choice.Mode -eq "fresh-context") {
        return @(
            "fresh-context - $($Choice.Reviewer) reviews in a separate read-only run the harness starts (review-run, then review-apply), never in the Implementer's context.",
            "Weaker:      one vendor reviewing its own vendor's work misses what a second vendor would catch.",
            "             Two tools remain the recommended setup."
        )
    }
    return @("separate-tool - $($Choice.Reviewer) reviews what $($Choice.Implementer) writes; the Reviewer is never the Implementer's tool.")
}

function Get-SetupRuleShort {
    param([hashtable]$Choice)
    if ($Choice.Mode -eq "fresh-context") {
        return "Single-vendor review: $($Choice.Reviewer) reviews in a separate read-only run. Weaker than two vendors; two tools remain the recommended setup."
    }
    return "$($Choice.Reviewer) reviews what $($Choice.Implementer) writes. The Reviewer is never the Implementer's tool."
}

# Pure on purpose: the caller passes the facts, so the decision can be tested without a
# window ever being shown.
function Test-SetupWindowPossible {
    param([bool]$ExplicitWindow, [bool]$IsWindows, [bool]$NoWindowEnv, [bool]$InputRedirected, [bool]$IsAgent)
    if (-not $IsWindows -or $NoWindowEnv) { return $false }
    if ($ExplicitWindow) { return $true }
    return (-not $InputRedirected -and -not $IsAgent)
}

function Test-SetupAllowed {
    $result = @{ Ok = $true; Errors = [System.Collections.Generic.List[string]]::new() }
    if (Test-TurnRunning) {
        $result.Ok = $false
        $result.Errors.Add("A turn is running now. Wait for it ('handoff.ps1 wait') or stop it ('handoff.ps1 stop') before choosing the players.")
    }
    if ($SetupState.Pending) {
        # v3.18.0 (review fix): a pending project gets the free path only in the untouched
        # install state. Anything else in AI_HANDOFF.md was written before anyone chose the
        # players, and setup would otherwise adopt it - a hand-written REVIEW_DONE included.
        if (-not (Test-InitialHandoffState)) {
            $result.Ok = $false
            $result.Errors.Add((Get-SetupAdoptRefusal))
        }
    } else {
        # A configured project reconfigures only at a finished task, the state the start
        # drift recovery retires. v3.18.0 (review fix): WAITING_FOR_USER mid-task was allowed
        # here, and afterwards start, setup and roles all stopped on role drift.
        $atBoundary = (Test-InitialHandoffState) -or (($WaitingFor -eq "User") -and (@("REVIEW_DONE", "BLOCKED") -contains $State))
        if (-not $atBoundary) {
            $result.Ok = $false
            $result.Errors.Add("'$CurrentTask' is in flight ($State / Waiting For: $WaitingFor). setup changes every role at once, which is allowed only at a finished task (REVIEW_DONE or BLOCKED, Waiting For: User). To change one role now: handoff.ps1 roles -SetRole <role> -SetTool <tool>.")
        }
    }
    return $result
}

function Get-SetupAdoptRefusal {
    return "AI_HANDOFF.md is not the untouched install state ('$CurrentTask', $State / Waiting For: $WaitingFor). setup does not adopt a record written before the players were chosen. To keep it, move AI_HANDOFF.md into .ai/handoff-history/ (local and gitignored there); then re-run the installer with -Force (install.sh --force) to restore a clean AI_HANDOFF.md, and run setup."
}

function Write-SetupBlocked {
    param($Errors)
    Write-Host ""
    Write-Host "setup: blocked."
    foreach ($err in $Errors) { Write-Host "Reason:      $err" }
    Write-Host "Nothing was changed."
    Write-Host ""
}

function Write-SetupFlagUsage {
    Write-Host ""
    Write-Host "setup: choose the players and the Master."
    Write-Host "No window can open here and nobody can be asked, so pass the choice as flags."
    Write-Host "Examples only - the choice is the user's; an agent asks the user and never chooses:"
    Write-Host ""
    Write-Host "  .\scripts\handoff.ps1 setup -Players `"Claude Code,Codex`" -Master `"Claude Code`" -Yes"
    Write-Host "  .\scripts\handoff.ps1 setup -Players `"Claude Code,Codex`" -Master `"Codex`" -Yes"
    Write-Host "  .\scripts\handoff.ps1 setup -Players `"Codex`" -Yes"
    Write-Host ""
    Write-Host "Players: one or both of $((Get-SetupTools | ForEach-Object { $_.Display }) -join ', ')."
    Write-Host "Two players: -Master is required. The Master's tool implements; the other tool reviews."
    Write-Host "One player:  that tool holds every role and reviews in a separate read-only run (fresh-context)."
    Write-Host "An agent installing this protocol asks the user; it never chooses for them."
    Write-Host "Nothing was changed."
    Write-Host ""
}

# Builds the new role file in memory. Nothing is written here.
function New-SetupRoleFileLines {
    param([string[]]$Lines, [hashtable]$Choice, [string]$BeforeText)
    $out = [System.Collections.Generic.List[string]]::new()
    $rowCount = @{ Master = 0; Reviewer = 0; Implementer = 0 }
    $roleNames = @{ master = "Master"; reviewer = "Reviewer"; implementer = "Implementer" }
    $reviewIndex = -1
    $setupWritten = $false
    $setupIndex = -1
    $lastRoleRow = -1
    foreach ($line in $Lines) {
        $probe = $line.Replace([string][char]0x00A0, ' ')
        if ($probe -match '^\s*(?:[-*]\s+)?Review Independence\s*:') {
            if ($reviewIndex -lt 0) { $out.Add("Review Independence: $($Choice.Mode)"); $reviewIndex = $out.Count - 1 }
            continue
        }
        if ($probe -match '^\s*(?:[-*]\s+)?Setup\s*:') {
            if (-not $setupWritten) { $out.Add("Setup: complete"); $setupWritten = $true; $setupIndex = $out.Count - 1 }
            continue
        }
        if ($line -match '^\|\s*(Master|Reviewer|Implementer)\s*\|\s*(.+?)\s*\|') {
            $role = $roleNames[$Matches[1].ToLowerInvariant()]
            $rowCount[$role]++
            $out.Add("| $role | $($Choice[$role]) |")
            $lastRoleRow = $out.Count - 1
            continue
        }
        $out.Add($line)
    }
    foreach ($role in @("Master", "Reviewer", "Implementer")) {
        if ($rowCount[$role] -ne 1) {
            return @{ Ok = $false; Error = "ROLE_ASSIGNMENT.md must have exactly one '| $role | <tool> |' row (found $($rowCount[$role])). Repair the table, or re-run the installer with -Force." }
        }
    }
    if ($reviewIndex -lt 0 -and $setupWritten -and $setupIndex -gt $lastRoleRow) {
        # Keep the two lines together: the missing review line goes just above Setup.
        $out.Insert($setupIndex, "Review Independence: $($Choice.Mode)")
        $reviewIndex = $setupIndex
    } elseif ($reviewIndex -lt 0) {
        $out.Insert($lastRoleRow + 1, "Review Independence: $($Choice.Mode)")
        $out.Insert($lastRoleRow + 1, "")
        $reviewIndex = $lastRoleRow + 2
    }
    if (-not $setupWritten) { $out.Insert($reviewIndex + 1, "Setup: complete") }
    $afterText = "Master=$($Choice.Master), Reviewer=$($Choice.Reviewer), Implementer=$($Choice.Implementer), Review Independence=$($Choice.Mode), Setup=complete"
    $historyRow = "| $((Get-Date).ToString('yyyy-MM-dd')) | $BeforeText | $afterText | User (handoff.ps1 setup) |"
    $final = Add-RoleSwapHistoryRow -Lines $out -Row $historyRow
    return @{ Ok = $true; Error = ""; Lines = $final.ToArray() }
}

function Invoke-SetupApply {
    param([hashtable]$Choice, [bool]$Confirmed)
    $rolesPath = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (-not (Test-Path -LiteralPath $rolesPath)) {
        Write-SetupBlocked -Errors @("ROLE_ASSIGNMENT.md is missing. Re-run the installer.")
        exit 1
    }
    $currentMode = if ($ReviewIndependenceState.Ok) { $ReviewIndependenceState.Mode } else { "invalid" }
    $currentSetup = if (-not $SetupState.Ok) { "invalid" } elseif ($SetupState.Declared) { $SetupState.Value } else { "none" }
    $sameBinding = (Test-SameToolIdentity -First $Binding.Master -Second $Choice.Master) -and (Test-SameToolIdentity -First $Binding.Reviewer -Second $Choice.Reviewer) -and (Test-SameToolIdentity -First $Binding.Implementer -Second $Choice.Implementer)
    if ($currentSetup -eq "complete" -and $sameBinding -and $currentMode -eq $Choice.Mode) {
        Write-Host ""
        Write-Host "setup: this project already has these players and this Master. Nothing to change."
        Write-Host ""
        return
    }
    # Task Actors move with the binding only in the untouched install state. A finished
    # task's actors are the record of who did it; the start drift recovery retires it.
    $moveActors = Test-InitialHandoffState

    Write-Host ""
    if ($SetupState.Pending) { Write-Host "First setup: the players and the Master for this project." } else { Write-Host "Reconfiguring the players and the Master for this project." }
    Write-Host "  Players:     $($Choice.Players -join ', ')"
    Write-Host "  Master:      $($Choice.Master)   (decides the next task and routes it)"
    Write-Host "  Implementer: $($Choice.Implementer)   (writes the code)"
    Write-Host "  Reviewer:    $($Choice.Reviewer)   (checks it and gives the verdict)"
    $ruleLines = @(Get-SetupRuleLines -Choice $Choice)
    Write-Host "  Review:      $($ruleLines[0])"
    for ($i = 1; $i -lt $ruleLines.Count; $i++) { Write-Host "  $($ruleLines[$i])" }
    Write-Host "  Changes:     .ai/roles/ROLE_ASSIGNMENT.md (binding, Review Independence, Setup: complete, a history row)$(if ($moveActors) { ', and AI_HANDOFF.md Task Actors' })."
    Write-Host "  Never:       no git, deploy, database or secret action; no turn is started."
    Write-Host ""
    if ($Confirmed) {
        Write-Host "Confirmation: given; applying without a further prompt."
    } else {
        $confirm = Read-Host 'Type "yes" to save this setup, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled. Nothing was changed."
            if ($SetupState.Pending) { Write-Host "Setup is still pending. Run .\scripts\handoff.ps1 setup when you are ready." }
            exit 2
        }
    }

    $beforeText = "Master=$($Binding.Master), Reviewer=$($Binding.Reviewer), Implementer=$($Binding.Implementer), Review Independence=$currentMode, Setup=$currentSetup"
    $built = New-SetupRoleFileLines -Lines @(Get-Content -Encoding UTF8 -LiteralPath $rolesPath) -Choice $Choice -BeforeText $beforeText
    if (-not $built.Ok) {
        Write-SetupBlocked -Errors @($built.Error)
        exit 1
    }
    # Written beside the file and swapped in, so a failure leaves the old file whole.
    $originalBytes = [System.IO.File]::ReadAllBytes($rolesPath)
    $tempPath = "$rolesPath.setup-$([Guid]::NewGuid().ToString('N'))"
    $backupPath = "$rolesPath.backup-$([Guid]::NewGuid().ToString('N'))"
    $writeError = ""
    try {
        [System.IO.File]::WriteAllLines($tempPath, $built.Lines, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::Replace($tempPath, $rolesPath, $backupPath)
    } catch {
        $writeError = $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
    }
    if ($writeError -ne "") {
        Write-SetupBlocked -Errors @("ROLE_ASSIGNMENT.md could not be written: $writeError")
        exit 1
    }
    if ($moveActors) {
        try {
            Set-HandoffTaskActors -Implementer $Choice.Implementer -Reviewer $Choice.Reviewer
        } catch {
            [System.IO.File]::WriteAllBytes($rolesPath, $originalBytes)
            Write-SetupBlocked -Errors @("AI_HANDOFF.md Task Actors could not be written, so the role file was restored: $($_.Exception.Message)")
            exit 1
        }
    }
    $script:Binding = Get-RoleBinding
    $script:ReviewIndependenceState = Get-ReviewIndependence
    $script:SetupState = Get-SetupState

    Write-Host ""
    Write-Host "setup: complete."
    Write-Host "  Master:      $($Binding.Master)"
    Write-Host "  Implementer: $($Binding.Implementer)"
    Write-Host "  Reviewer:    $($Binding.Reviewer)"
    Write-Host "  Review:      Review Independence: $($ReviewIndependenceState.Mode)"
    if (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) {
        Write-Host "  $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
    }
    Write-Host ""
    Write-Host "Recorded in the Role Swap History table. No turn was started and no git action was run."
    $actorsDrift = $false
    if (-not $moveActors) {
        $actors = Get-TaskActors
        foreach ($role in @("Implementer", "Reviewer")) {
            $actorIdentity = Resolve-ToolIdentity -Tool $actors[$role]
            if ($actorIdentity.Ok -and $actorIdentity.Kind -eq "sentinel") { continue }
            if ([string]::IsNullOrWhiteSpace($actors[$role])) { continue }
            if (-not (Test-SameToolIdentity -First $actors[$role] -Second $Binding[$role])) { $actorsDrift = $true }
        }
        if ($actorsDrift) {
            Write-Host "'$CurrentTask' keeps its Task Actors (Implementer=$($actors.Implementer), Reviewer=$($actors.Reviewer)): they record"
            Write-Host "who did it. Until a new task is open, work stops on role drift."
            Write-Host "Next: .\scripts\handoff.ps1 start `"<your next request>`""
        }
    }
    # v3.18.0 (review fix): work would stop on role drift until start retires the record.
    if (-not $actorsDrift) { Write-Host "Next: .\scripts\handoff.ps1 work" }
    Write-Host ""
}

# The text prompt for a console with a person at it and no window.
function Read-SetupChoiceFromPrompt {
    $tools = @(Get-SetupTools)
    Write-Host ""
    Write-Host "Which tools will work on this project?"
    for ($i = 0; $i -lt $tools.Count; $i++) { Write-Host "  $($i + 1). $($tools[$i].Display) only" }
    Write-Host "  $($tools.Count + 1). All of them: $(($tools | ForEach-Object { $_.Display }) -join ' and ') (recommended)"
    $answer = Read-Host "Choose 1-$($tools.Count + 1), or press Enter to cancel"
    $n = 0
    if ($null -eq $answer -or -not [int]::TryParse($answer.Trim(), [ref]$n) -or $n -lt 1 -or $n -gt ($tools.Count + 1)) { return @{ Cancelled = $true } }
    if ($n -le $tools.Count) { return @{ Cancelled = $false; Players = $tools[$n - 1].Display; Master = "" } }
    Write-Host ""
    Write-Host "Which tool is the Master? It routes the work and implements it; the other tool reviews."
    for ($i = 0; $i -lt $tools.Count; $i++) { Write-Host "  $($i + 1). $($tools[$i].Display)" }
    $answer = Read-Host "Choose 1-$($tools.Count), or press Enter to cancel"
    $m = 0
    if ($null -eq $answer -or -not [int]::TryParse($answer.Trim(), [ref]$m) -or $m -lt 1 -or $m -gt $tools.Count) { return @{ Cancelled = $true } }
    return @{ Cancelled = $false; Players = (($tools | ForEach-Object { $_.Display }) -join ","); Master = $tools[$m - 1].Display }
}

# Every combination the window can show, computed here by Resolve-SetupChoice, so the
# window looks results up instead of carrying a second copy of the rules.
function Get-SetupChoiceTable {
    param([object[]]$Tools)
    $table = [ordered]@{}
    $n = $Tools.Count
    for ($mask = 1; $mask -lt (1 -shl $n); $mask++) {
        $members = @()
        for ($i = 0; $i -lt $n; $i++) { if ($mask -band (1 -shl $i)) { $members += $Tools[$i] } }
        $masterOptions = @("") + @($members | ForEach-Object { $_.Canonical })
        foreach ($masterCanonical in $masterOptions) {
            $masterDisplay = ""
            foreach ($t in $Tools) { if ($t.Canonical -eq $masterCanonical) { $masterDisplay = $t.Display } }
            $choice = Resolve-SetupChoice -Players (($members | ForEach-Object { $_.Display }) -join ",") -Master $masterDisplay
            $entry = @{ Ok = [bool]$choice.Ok; Implementer = $choice.Implementer; Reviewer = $choice.Reviewer; Rule = ""; Error = "" }
            if ($choice.Ok) { $entry.Rule = Get-SetupRuleShort -Choice $choice } else { $entry.Error = [string]$choice.Errors[0] }
            $table["$mask|$masterCanonical"] = $entry
        }
    }
    return $table
}

# Generates the picker script. Text only: it shows nothing and starts nothing, so the
# tests can parse exactly what a user would run.
function New-SetupWindowScript {
    param([string]$ResultPath, [string]$Project, [object[]]$Tools, $Table, [bool]$NoneDetected)
    $toolLines = [System.Collections.Generic.List[string]]::new()
    foreach ($t in $Tools) {
        $toolLines.Add("    @{ Canonical = $(ConvertTo-PowerShellLiteral $t.Canonical); Display = $(ConvertTo-PowerShellLiteral $t.Display); Detected = `$$([bool]$t.Detected) }")
    }
    $choiceLines = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $Table.Keys) {
        $e = $Table[$key]
        $choiceLines.Add("`$choices[$(ConvertTo-PowerShellLiteral $key)] = @{ Ok = `$$([bool]$e.Ok); Implementer = $(ConvertTo-PowerShellLiteral $e.Implementer); Reviewer = $(ConvertTo-PowerShellLiteral $e.Reviewer); Rule = $(ConvertTo-PowerShellLiteral $e.Rule); Error = $(ConvertTo-PowerShellLiteral $e.Error) }")
    }
    $noneLine = if ($NoneDetected) { "Neither tool was found on this machine, so both are ticked. Untick a tool you will not use." } else { "Ticked: the tools found on this machine. You may tick a tool that was not found." }
    $body = @"
`$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# v3.18.0: the first-setup picker. It owns no rules and writes no project file: every
# result below was computed by handoff.ps1 setup, and Save only returns the choice to it.
`$resultPath = $(ConvertTo-PowerShellLiteral $ResultPath)
`$project = $(ConvertTo-PowerShellLiteral $Project)
`$tools = @(
$($toolLines -join ",`r`n")
)
`$choices = @{}
$($choiceLines -join "`r`n")
`$detectNote = $(ConvertTo-PowerShellLiteral $noneLine)

`$white = [System.Drawing.Color]::FromArgb(250, 250, 250)
`$grey  = [System.Drawing.Color]::FromArgb(161, 161, 170)
`$red   = [System.Drawing.Color]::FromArgb(248, 113, 113)
`$panelColor = [System.Drawing.Color]::FromArgb(39, 39, 42)

function New-Text {
    param(`$x, `$y, `$w, `$h, `$color, `$size, `$style)
    `$l = New-Object System.Windows.Forms.Label
    `$l.AutoSize = `$false
    `$l.Size = New-Object System.Drawing.Size(`$w, `$h)
    `$l.Location = New-Object System.Drawing.Point(`$x, `$y)
    `$l.ForeColor = `$color
    `$l.Font = New-Object System.Drawing.Font('Segoe UI', `$size, `$style)
    return `$l
}

`$form = New-Object System.Windows.Forms.Form
`$form.Text = 'HANDOFF - first setup - ' + `$project
`$form.FormBorderStyle = 'FixedDialog'
`$form.MaximizeBox = `$false
`$form.MinimizeBox = `$false
`$form.TopMost = `$true
`$form.StartPosition = 'CenterScreen'
`$form.ClientSize = New-Object System.Drawing.Size(440, 262)
`$form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 27)

`$title = New-Text 12 10 416 22 `$white 10 ([System.Drawing.FontStyle]::Bold)
`$title.Text = 'Who works on ' + `$project + '?'
`$form.Controls.Add(`$title)
`$sub = New-Text 12 34 416 18 `$grey 9 ([System.Drawing.FontStyle]::Regular)
# v3.19.0: short enough to fit with room to spare at 125% scaling; the longer line was cut off.
`$sub.Text = 'Nothing runs until you save. Change it later with setup.'
`$form.Controls.Add(`$sub)

`$playersLabel = New-Text 12 66 96 20 `$grey 9 ([System.Drawing.FontStyle]::Regular)
`$playersLabel.Text = '1. Players:'
`$form.Controls.Add(`$playersLabel)
`$masterLabel = New-Text 12 98 96 20 `$grey 9 ([System.Drawing.FontStyle]::Regular)
`$masterLabel.Text = '2. Master:'
`$form.Controls.Add(`$masterLabel)

`$radioPanel = New-Object System.Windows.Forms.Panel
`$radioPanel.Location = New-Object System.Drawing.Point(112, 94)
`$radioPanel.Size = New-Object System.Drawing.Size(316, 26)
`$form.Controls.Add(`$radioPanel)

`$boxes = @()
`$radios = @()
`$anyDetected = `$false
foreach (`$t in `$tools) { if (`$t.Detected) { `$anyDetected = `$true } }
for (`$i = 0; `$i -lt `$tools.Count; `$i++) {
    `$box = New-Object System.Windows.Forms.CheckBox
    `$box.Text = `$tools[`$i].Display
    `$box.ForeColor = `$white
    # The standard style stays on purpose. FlatStyle 'Flat' was tried in v3.19.0 against
    # the embossed look of a disabled choice, and it drew the disabled text near-black on
    # this dark background: unreadable. The embossed grey is the readable one.
    `$box.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Regular)
    `$box.Location = New-Object System.Drawing.Point((112 + 140 * `$i), 64)
    `$box.Size = New-Object System.Drawing.Size(136, 24)
    `$box.Checked = (`$tools[`$i].Detected -or -not `$anyDetected)
    `$form.Controls.Add(`$box)
    `$boxes += `$box
    `$radio = New-Object System.Windows.Forms.RadioButton
    `$radio.Text = `$tools[`$i].Display
    `$radio.ForeColor = `$white
    `$radio.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Regular)
    `$radio.Location = New-Object System.Drawing.Point((140 * `$i), 2)
    `$radio.Size = New-Object System.Drawing.Size(136, 22)
    `$radio.Checked = `$false
    `$radioPanel.Controls.Add(`$radio)
    `$radios += `$radio
}

`$note = New-Text 12 126 416 18 `$grey 8 ([System.Drawing.FontStyle]::Regular)
`$note.Text = `$detectNote
`$form.Controls.Add(`$note)
`$preview = New-Text 12 154 416 20 `$white 9 ([System.Drawing.FontStyle]::Bold)
`$form.Controls.Add(`$preview)
`$rule = New-Text 12 176 416 36 `$grey 8 ([System.Drawing.FontStyle]::Regular)
`$form.Controls.Add(`$rule)

`$save = New-Object System.Windows.Forms.Button
`$save.Text = 'Save'
`$save.Size = New-Object System.Drawing.Size(84, 28)
`$save.Location = New-Object System.Drawing.Point(252, 222)
`$save.FlatStyle = 'Flat'
`$save.ForeColor = `$white
`$save.BackColor = `$panelColor
`$save.Enabled = `$false
`$form.Controls.Add(`$save)
`$cancel = New-Object System.Windows.Forms.Button
`$cancel.Text = 'Cancel'
`$cancel.Size = New-Object System.Drawing.Size(84, 28)
`$cancel.Location = New-Object System.Drawing.Point(344, 222)
`$cancel.FlatStyle = 'Flat'
`$cancel.ForeColor = `$white
`$cancel.BackColor = `$panelColor
`$form.Controls.Add(`$cancel)
`$form.CancelButton = `$cancel

`$script:updating = `$false
`$script:lastCount = -1
`$script:selection = `$null
function Update-View {
    if (`$script:updating) { return }
    `$script:updating = `$true
    try {
        `$mask = 0
        `$count = 0
        for (`$i = 0; `$i -lt `$tools.Count; `$i++) { if (`$boxes[`$i].Checked) { `$mask = `$mask -bor (1 -shl `$i); `$count++ } }
        for (`$i = 0; `$i -lt `$tools.Count; `$i++) {
            if (-not `$boxes[`$i].Checked) { `$radios[`$i].Checked = `$false }
            `$radios[`$i].Enabled = (`$boxes[`$i].Checked -and `$count -gt 1)
        }
        # One player: the Master is that player. Two: nothing is preselected, ever.
        if (`$count -eq 1) { for (`$i = 0; `$i -lt `$tools.Count; `$i++) { `$radios[`$i].Checked = `$boxes[`$i].Checked } }
        elseif (`$count -gt 1 -and `$script:lastCount -eq 1) { foreach (`$r in `$radios) { `$r.Checked = `$false } }
        `$script:lastCount = `$count
        `$masterKey = ''
        `$masterDisplay = ''
        for (`$i = 0; `$i -lt `$tools.Count; `$i++) { if (`$radios[`$i].Checked) { `$masterKey = `$tools[`$i].Canonical; `$masterDisplay = `$tools[`$i].Display } }
        `$script:selection = `$null
        `$save.Enabled = `$false
        `$preview.ForeColor = `$white
        if (`$count -eq 0) { `$preview.Text = 'Tick at least one player.'; `$rule.Text = ''; return }
        if (`$count -gt 1 -and `$masterKey -eq '') { `$preview.Text = 'Choose the Master. No Master is chosen for you.'; `$rule.Text = 'The Master routes the work and implements it; the other tool reviews.'; return }
        `$key = [string]`$mask + '|' + `$masterKey
        if (-not `$choices.ContainsKey(`$key)) { `$preview.ForeColor = `$red; `$preview.Text = 'This choice is not available.'; `$rule.Text = ''; return }
        `$c = `$choices[`$key]
        if (-not `$c.Ok) { `$preview.ForeColor = `$red; `$preview.Text = 'Not available'; `$rule.Text = `$c.Error; return }
        `$preview.Text = 'Implementer: ' + `$c.Implementer + '      Reviewer: ' + `$c.Reviewer
        `$rule.Text = `$c.Rule
        `$players = @()
        for (`$i = 0; `$i -lt `$tools.Count; `$i++) { if (`$boxes[`$i].Checked) { `$players += `$tools[`$i].Display } }
        `$script:selection = [ordered]@{ players = (`$players -join ','); master = `$masterDisplay }
        `$save.Enabled = `$true
    } finally { `$script:updating = `$false }
}
foreach (`$b in `$boxes) { `$b.Add_CheckedChanged({ Update-View }) }
foreach (`$r in `$radios) { `$r.Add_CheckedChanged({ Update-View }) }
`$script:saved = `$false
`$save.Add_Click({
    if (`$null -eq `$script:selection) { return }
    `$script:saved = `$true
    [System.IO.File]::WriteAllText(`$resultPath, (`$script:selection | ConvertTo-Json), (New-Object System.Text.UTF8Encoding(`$false)))
    `$form.Close()
})
`$cancel.Add_Click({ `$form.Close() })
# A cancel says so. No result at all means the window failed, never that the user cancelled.
`$form.Add_FormClosed({ if (-not `$script:saved) { [System.IO.File]::WriteAllText(`$resultPath, '{"cancelled": true}', (New-Object System.Text.UTF8Encoding(`$false))) } })
Update-View
[void]`$form.ShowDialog()
"@
    return $body
}

# v3.18.0 (review fix): what the picker left behind. A cancel is a file that says so; a
# choice is a file with players; a non-zero exit, no file, or anything else is a failure,
# never reported as a cancel. Pure, so the tests can feed it every case.
function Read-SetupWindowResult {
    param([int]$ExitCode, [string]$ResultPath)
    $result = @{ Cancelled = $false; Failed = $false; Players = ""; Master = ""; Error = "" }
    if ($ExitCode -ne 0) { $result.Failed = $true; $result.Error = "the picker exited with code $ExitCode"; return $result }
    if (-not (Test-Path -LiteralPath $ResultPath -PathType Leaf)) { $result.Failed = $true; $result.Error = "the picker closed without writing a result"; return $result }
    try {
        $data = Get-Content -Encoding UTF8 -Raw -LiteralPath $ResultPath | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $result.Failed = $true; $result.Error = "the picker wrote a result that is not valid JSON"; return $result
    }
    if ($null -eq $data) { $result.Failed = $true; $result.Error = "the picker wrote an empty result"; return $result }
    $names = @($data.PSObject.Properties | ForEach-Object { $_.Name })
    if ($names -contains "cancelled" -and $data.cancelled -eq $true -and $names.Count -eq 1) { $result.Cancelled = $true; return $result }
    if (($names -contains "players") -and ($data.players -is [string]) -and -not [string]::IsNullOrWhiteSpace($data.players) -and (($names -notcontains "master") -or ($null -eq $data.master) -or ($data.master -is [string]))) {
        $result.Players = [string]$data.players
        $result.Master = [string]$data.master
        return $result
    }
    $result.Failed = $true
    $result.Error = "the picker wrote a result this version does not understand"
    return $result
}

# Shows the picker and waits for it. Returns the choice, or Cancelled, or Failed.
function Invoke-SetupWindow {
    $result = @{ Cancelled = $false; Failed = $false; Players = ""; Master = ""; Error = "" }
    $statusHost = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $statusHost)) { $result.Failed = $true; $result.Error = "Windows PowerShell was not found."; return $result }
    # Detection is advisory and reuses what doctor checks: npx for Claude Code, the Codex CLI.
    $codexFound = $false
    try { $codexFound = [bool](Resolve-CodexCli).Ok } catch { $codexFound = $false }
    $claudeFound = ($null -ne (Get-NpxCommand))
    $tools = @(Get-SetupTools | ForEach-Object {
        $found = if ($_.Canonical -eq "codex") { $codexFound } elseif ($_.Canonical -eq "claude-code") { $claudeFound } else { $false }
        @{ Canonical = $_.Canonical; Display = $_.Display; Detected = $found }
    })
    $noneDetected = (@($tools | Where-Object { $_.Detected }).Count -eq 0)
    $table = Get-SetupChoiceTable -Tools $tools
    $stamp = [Guid]::NewGuid().ToString("N")
    $resultPath = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-setup-result-" + $stamp + ".json")
    $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-setup-" + $stamp + ".ps1")
    $body = New-SetupWindowScript -ResultPath $resultPath -Project (Split-Path -Leaf (Get-Location).Path) -Tools $tools -Table $table -NoneDetected $noneDetected
    try {
        [System.IO.File]::WriteAllText($scriptPath, $body, (New-Object System.Text.UTF8Encoding($true)))
        $proc = Start-Process -FilePath $statusHost -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$scriptPath`"") -WindowStyle Hidden -Wait -PassThru
        $parsed = Read-SetupWindowResult -ExitCode $proc.ExitCode -ResultPath $resultPath
        $result.Cancelled = $parsed.Cancelled
        $result.Failed = $parsed.Failed
        $result.Error = $parsed.Error
        $result.Players = $parsed.Players
        $result.Master = $parsed.Master
    } catch {
        $result.Failed = $true
        $result.Error = $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    }
    return $result
}

function Invoke-Setup {
    if (-not [string]::IsNullOrWhiteSpace($Master) -and -not $ScriptBoundParameters.ContainsKey('Players')) {
        Write-SetupBlocked -Errors @("-Master needs -Players: -Players `"<Claude Code, Codex, or both>`" -Master `"$Master`".")
        exit 1
    }
    $allowed = Test-SetupAllowed
    if (-not $allowed.Ok) {
        Write-SetupBlocked -Errors $allowed.Errors
        exit 1
    }
    if ($SetupCheckpointExempt -and -not $SetupState.Pending) {
        Write-Host ""
        Write-Host "Role checkpoint: repairing the Setup line; no other role-dependent action runs."
        foreach ($checkpointError in $RoleCheckpoint.Errors) { Write-Host "  $checkpointError" }
    }
    $chosenPlayers = $Players
    $chosenMaster = $Master
    $confirmed = [bool]$Yes
    if (-not $ScriptBoundParameters.ContainsKey('Players')) {
        $inputRedirected = $true
        try { $inputRedirected = [Console]::IsInputRedirected } catch { $inputRedirected = $true }
        $isAgent = (Get-AgentShell).IsAgent
        $windowPossible = Test-SetupWindowPossible -ExplicitWindow ([bool]$Window) -IsWindows ($env:OS -eq "Windows_NT") -NoWindowEnv (-not [string]::IsNullOrEmpty($env:HANDOFF_BACKGROUND_NO_WINDOW)) -InputRedirected $inputRedirected -IsAgent $isAgent
        $picked = $null
        if ($windowPossible) {
            Write-Host ""
            Write-Host "setup: a window is open to choose the players and the Master. Save there, or Cancel."
            $picked = Invoke-SetupWindow
            if ($picked.Cancelled) {
                Write-Host "setup: cancelled in the window. Nothing was changed."
                if ($SetupState.Pending) { Write-Host "Setup is still pending. Run .\scripts\handoff.ps1 setup when you are ready." }
                Write-Host ""
                exit 2
            }
            if ($picked.Failed) {
                # v3.18.0 (review fix): a failure is not a cancel, and it never falls back to a
                # console prompt: from the indicator that console is hidden and would hang.
                Write-Host "setup: FAILED - the picker window did not return a choice ($($picked.Error))."
                Write-Host "Nothing was changed. Choose with flags instead: .\scripts\handoff.ps1 setup -Players `"<Claude Code, Codex, or both>`" -Master `"<one of the players>`""
                Write-Host ""
                exit 3
            }
            # The Save click is the confirmation.
            $chosenPlayers = $picked.Players
            $chosenMaster = $picked.Master
            $confirmed = $true
        }
        if ($null -eq $picked) {
            if ($Window) {
                # An explicit -Window (the indicator's button) never falls back to a prompt.
                Write-SetupFlagUsage
                exit 1
            }
            if (-not $inputRedirected -and -not $isAgent) {
                $prompted = Read-SetupChoiceFromPrompt
                if ($prompted.Cancelled) {
                    Write-Host "Cancelled. Nothing was changed."
                    if ($SetupState.Pending) { Write-Host "Setup is still pending. Run .\scripts\handoff.ps1 setup when you are ready." }
                    exit 2
                }
                $chosenPlayers = $prompted.Players
                $chosenMaster = $prompted.Master
            } else {
                Write-SetupFlagUsage
                exit 1
            }
        }
    }
    $choice = Resolve-SetupChoice -Players $chosenPlayers -Master $chosenMaster
    if (-not $choice.Ok) {
        Write-SetupBlocked -Errors $choice.Errors
        exit 1
    }
    Invoke-SetupApply -Choice $choice -Confirmed $confirmed
}

# --- The plan, the next task, and what a stop means (v3.14.0) ---
#
# A Master that finishes a task and stops is not finished work, it is a queue with no
# queue. In one measured session every task boundary became a question to the user, and
# the Master looked for the next task in the user's personal notes, because AI_SEQUENCE.md
# held nothing but its own template. The plan belongs in the project, and moving to the
# next task belongs in a command: opening a task by hand left the previous task's Changed
# Files in place, and the next Implementer turn was spent asking about it.
function Add-SequenceTask {
    param([string]$TaskText)
    $seqPath = Join-Path (Get-Location) "AI_SEQUENCE.md"
    if (-not (Test-Path -LiteralPath $seqPath)) {
        return @{ Ok = $false; Error = "AI_SEQUENCE.md is missing. Reinstall the protocol templates, or create it from templates/AI_SEQUENCE.md." }
    }
    $seqLines = @(Get-Content -Encoding UTF8 -Path $seqPath)
    $rows = @(Get-SequenceTaskRows -SeqLines $seqLines)
    # The shipped template carries two placeholder rows. They are the file's instructions,
    # not work, and the first real task replaces them instead of queueing behind them.
    $placeholders = @($rows | Where-Object { $_.Task -match '^\[.*\]$' })
    $realRows = @($rows | Where-Object { $_.Task -notmatch '^\[.*\]$' })
    $nextNum = 1
    foreach ($row in $realRows) { if ($row.Num -match '^\d+$' -and [int]$row.Num -ge $nextNum) { $nextNum = [int]$row.Num + 1 } }
    $newRow = "| $nextNum | $TaskText | pending | - |"

    $out = [System.Collections.Generic.List[string]]::new()
    $inTasks = $false
    $inserted = $false
    foreach ($line in $seqLines) {
        if ($line.TrimEnd() -eq "## Tasks") { $inTasks = $true; $out.Add($line); continue }
        if ($inTasks -and $line -match '^##\s') {
            if (-not $inserted) { $out.Add($newRow); $out.Add(""); $inserted = $true }
            $inTasks = $false
            $out.Add($line)
            continue
        }
        if ($inTasks -and $line.Trim() -match '^\|') {
            $cols = $line.Trim().Trim('|') -split '\|'
            if ($cols.Count -ge 4 -and $placeholders.Count -gt 0 -and ($cols[1].Trim() -match '^\[.*\]$')) { continue }
        }
        if ($inTasks -and -not $inserted -and $line.Trim() -eq "" -and $out[$out.Count - 1].Trim() -match '^\|') {
            $out.Add($newRow); $inserted = $true
        }
        $out.Add($line)
    }
    if (-not $inserted) { $out.Add($newRow) }
    [System.IO.File]::WriteAllLines($seqPath, $out.ToArray(), (New-Object System.Text.UTF8Encoding($false)))
    return @{ Ok = $true; Error = ""; Number = $nextNum; Task = $TaskText }
}

function Invoke-SequenceAdd {
    if ([string]::IsNullOrWhiteSpace($NextTask)) {
        Write-Host ""
        Write-Host "sequence-add: blocked."
        Write-Host "Reason:      -NextTask is required, for example:"
        Write-Host "               .\scripts\handoff.ps1 sequence-add -NextTask `"Secure the image generation endpoint`""
        Write-Host "The plan lives in AI_SEQUENCE.md so the Master can take the next task without asking."
        Write-Host ""
        exit 1
    }
    $added = Add-SequenceTask -TaskText $NextTask.Trim()
    if (-not $added.Ok) {
        Write-Host ""
        Write-Host "sequence-add: blocked."
        Write-Host "Reason:      $($added.Error)"
        Write-Host ""
        exit 1
    }
    Write-Host ""
    Write-Host "sequence-add: task $($added.Number) added to AI_SEQUENCE.md as pending."
    Write-Host "  $($added.Task)"
    Write-Host ""
    Write-Host "AI_SEQUENCE.md is local and gitignored. Open the next task with: .\scripts\handoff.ps1 task-next"
    Write-Host ""
}

function Set-SequenceRowStatus {
    param([string]$TaskText, [string]$Status, [string]$Checkpoint = "-")
    $seqPath = Join-Path (Get-Location) "AI_SEQUENCE.md"
    if (-not (Test-Path -LiteralPath $seqPath)) { return $false }
    $seqLines = @(Get-Content -Encoding UTF8 -Path $seqPath)
    $out = [System.Collections.Generic.List[string]]::new()
    $changed = $false
    $inTasks = $false
    foreach ($line in $seqLines) {
        if ($line.TrimEnd() -eq "## Tasks") { $inTasks = $true; $out.Add($line); continue }
        if ($inTasks -and $line -match '^##\s') { $inTasks = $false }
        $emit = $line
        if ($inTasks -and $line.Trim() -match '^\|') {
            $cols = $line.Trim().Trim('|') -split '\|'
            if ($cols.Count -ge 4) {
                $num = $cols[0].Trim(); $task = $cols[1].Trim()
                if ($num -ne '#' -and $num -notmatch '^[-: ]+$' -and $task -eq $TaskText) {
                    $emit = "| $num | $task | $Status | $Checkpoint |"
                    $changed = $true
                }
            }
        }
        $out.Add($emit)
    }
    if ($changed) { [System.IO.File]::WriteAllLines($seqPath, $out.ToArray(), (New-Object System.Text.UTF8Encoding($false))) }
    return $changed
}

# Opening a task is one operation: archive the finished one, take the next from the plan,
# reset the declared scope, and write the brief. Done by hand, the scope is what gets
# forgotten - and the Implementer may not touch a file the handoff does not declare.
function Invoke-TaskNext {
    $closedStates = @("REVIEW_DONE", "WAITING_FOR_USER")
    $currentIsInitial = ($CurrentTask -eq "Initial setup")
    # v3.20.2: a quick task is finished when it was committed from IMPLEMENTED.
    if (-not ($closedStates -contains $State) -and -not $currentIsInitial -and -not (Test-QuickClosed)) {
        Write-Host ""
        Write-Host "task-next: blocked."
        Write-Host "State:       $State / Waiting For: $WaitingFor"
        Write-Host "Reason:      the current task is not finished. A task is finished at REVIEW_DONE (reviewed),"
        Write-Host "             WAITING_FOR_USER (handed to the user), or, for a quick task, at IMPLEMENTED once it is committed."
        Write-Host "             Finish or resolve it before opening the next one."
        Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
        Write-Host ""
        exit 1
    }

    $seqPath = Join-Path (Get-Location) "AI_SEQUENCE.md"
    $rows = @()
    if (Test-Path -LiteralPath $seqPath) { $rows = @(Get-SequenceTaskRows -SeqLines @(Get-Content -Encoding UTF8 -Path $seqPath)) }
    $realRows = @($rows | Where-Object { $_.Task -notmatch '^\[.*\]$' })
    $pending = @($realRows | Where-Object { $_.Status -eq 'pending' })

    $taskText = ""
    $fromSequence = $false
    if (-not [string]::IsNullOrWhiteSpace($NextTask)) {
        $taskText = $NextTask.Trim()
    } elseif ($pending.Count -gt 0) {
        $taskText = $pending[0].Task
        $fromSequence = $true
    } else {
        Write-Host ""
        Write-Host "task-next: nothing to open."
        Write-Host "Reason:      AI_SEQUENCE.md has no pending task, and no -NextTask was given."
        Write-Host "Stop category: Empty Plan - a user decision: only the user knows what the project does next."
        Write-Host "Next step:   ask the user what comes next, then record it so the plan survives this window:"
        Write-Host "               .\scripts\handoff.ps1 sequence-add -NextTask `"<the next task>`""
        Write-Host "             Or open one task directly: .\scripts\handoff.ps1 task-next -NextTask `"<the task>`""
        Write-Host ""
        exit 3
    }

    Write-Host ""
    Write-Host "Opening the next task."
    Write-Host "  Finished:    $CurrentTask  ($State)"
    Write-Host "  Next task:   $taskText"
    Write-Host "  Source:      $(if ($fromSequence) { 'AI_SEQUENCE.md (pending row)' } else { '-NextTask' })"
    Write-Host "  Changes:     archives AI_HANDOFF.md to .ai/handoff-history/, then rewrites Status, Current Task,"
    Write-Host "               Changed Files (reset), Last Update and Next Recommended Step, and regenerates NEXT_TURN.md."
    Write-Host "  Never:       no git, deploy, database or secret action; AI_SEQUENCE.md and AI_HANDOFF.md stay local."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; opening without an interactive prompt."
    } else {
        $confirm = Read-Host 'Type "yes" to open the next task, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            exit 2
        }
    }

    $archive = Save-HandoffArchive -HandoffPath $HandoffFile -Label $CurrentTask
    if (-not $archive.Ok) {
        Write-Host ""
        Write-Host "task-next: blocked."
        Write-Host "Reason:      the finished task's handoff could not be archived: $($archive.Error)"
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }

    $today = (Get-Date).ToString("yyyy-MM-dd")
    $working = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $compressed = Compress-HandoffForNextTask -Lines $working
    $working = $compressed.Lines
    # v3.20.1: a new task starts at standard and with no authorization (-NewTask).
    $statusBody = New-HandoffStatusBody -StateValue "NEEDS_ANALYSIS" -WaitingForValue "Master" -UpdatedBy "Task Next (local coordination via handoff.ps1 task-next)" -UpdatedAt $today -Task $taskText -ProfileValue "auto" -NewTask
    $statusResult = Set-HandoffSectionBody -Lines $working -Heading "Status" -NewBody $statusBody
    if (-not $statusResult.Ok) {
        Write-Host "task-next: blocked. AI_HANDOFF.md has no '## Status' section to rewrite. Nothing was changed."
        exit 1
    }
    $working = $statusResult.Lines
    foreach ($section in @(
        @{ Heading = "Changed Files"; Body = @("- None yet") },
        @{ Heading = "Last Update"; Body = @("- Actor: Task Next (local coordination via handoff.ps1 task-next)", "- Date: $today", "- Task: Opened this task$(if ($fromSequence) { ' from the AI_SEQUENCE.md plan' } else { '' }). The finished task's handoff was archived to .ai/handoff-history/.") },
        @{ Heading = "Next Recommended Step"; Body = @("- Master: route this task through the Decision Router, assign the Task Actors, and dispatch it. Do not stop at this boundary; stop only for a user decision, an authorization, a plan change, or a real blocker.") }
    )) {
        $sectionResult = Set-HandoffSectionBody -Lines $working -Heading $section.Heading -NewBody $section.Body
        if ($sectionResult.Ok) { $working = $sectionResult.Lines }
    }
    Set-Content -Path $HandoffFile -Value $working -Encoding utf8 -ErrorAction Stop

    if ($fromSequence) {
        [void](Set-SequenceRowStatus -TaskText $CurrentTask -Status "done" -Checkpoint "closed $today")
        [void](Set-SequenceRowStatus -TaskText $taskText -Status "active")
    }

    $script:Lines = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $freshStatus = Read-HandoffState -Lines $script:Lines
    $script:State = $freshStatus.State
    $script:WaitingFor = $freshStatus.WaitingFor
    $script:CurrentTask = $freshStatus.CurrentTask
    Invoke-Next -Silent $true

    Write-Host "task-next: opened."
    Write-Host "  State:       NEEDS_ANALYSIS / Waiting For: Master"
    Write-Host "  Current Task: $taskText"
    Write-Host "  Archived:    $($archive.Path)"
    Write-Host "  NEXT_TURN.md regenerated; Changed Files reset to 'None yet'."
    Write-Host "  Working copy compacted: $($compressed.Dropped) finished-task section(s) left only in the archive; Done, Verification and Plan reset."
    Write-Host ""
    $remaining = @($pending | Where-Object { $_.Task -ne $taskText })
    if ($remaining.Count -gt 0) {
        Write-Host "Still pending in the plan after this one: $($remaining.Count)"
        foreach ($row in ($remaining | Select-Object -First 3)) { Write-Host "  $($row.Num). $($row.Task)" }
        Write-Host ""
    }
    Write-Host "Next step: take this Master turn now - route the task and dispatch it. No git, deploy, database or secret action was run."
    Write-Host ""
}

function Get-PendingSequenceTasks {
    $seqPath = Join-Path (Get-Location) "AI_SEQUENCE.md"
    if (-not (Test-Path -LiteralPath $seqPath)) { return @() }
    $rows = @(Get-SequenceTaskRows -SeqLines @(Get-Content -Encoding UTF8 -Path $seqPath))
    return @($rows | Where-Object { $_.Status -eq 'pending' -and $_.Task -notmatch '^\[.*\]$' })
}

# What the user sees while an automated turn runs. Until now the only signal was a
# notification at the end, so the user asked "is it still going?" and the agent guessed.
function Get-TurnOutputText {
    $text = ""
    foreach ($name in @($ClaudeImplementerLastName, $ClaudeImplementerJsonlName, $LegacyImplementerLastName, $ReviewLastName, $MasterLastName)) {
        $path = Join-Path (Get-Location) $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $content = Get-Content -Encoding UTF8 -LiteralPath $path -Tail 40 -ErrorAction Stop
            $text += ($content -join "`n") + "`n"
        } catch { }
    }
    return $text
}

function Write-ProviderQuotaStop {
    param([string]$CommandLabel, [string]$Tool, [string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    if ($Output -notmatch '(?i)usage limit|rate[_ ]limit|quota exceeded|out of credits|insufficient_quota|429') { return $false }
    $resumeHint = ""
    if ($Output -match '(?i)try again at ([0-9:apm ]{4,12})') { $resumeHint = $Matches[1].Trim() }
    Write-Host ""
    Write-Host "$($CommandLabel): stopped - the $Tool account has no usage left."
    Write-Host "Stop category: Provider Quota - not a protocol failure and not a user decision about the work."
    if ($resumeHint -ne "") { Write-Host "Resumes:     $resumeHint (as reported by the provider)." }
    Write-Host "What this means: the turn did not run. AI_HANDOFF.md is unchanged, and no work was lost."
    Write-Host "Next step:   tell the user plainly that $Tool is out of usage and the work cannot continue until it"
    Write-Host "             resets. The options are waiting, a cheaper model profile for this task, or swapping the"
    Write-Host "             role to the other tool with 'handoff.ps1 start' after the user approves the swap."
    Write-Host ""
    return $true
}

# --- Database authorization, generated-brief check and waiting (v3.13.0) ---
#
# Three defects found in one real session, all of them the protocol's fault:
#
# 1. The Master dispatched an approved database acceptance matrix to an automated
#    Implementer turn. That turn's prompt forbids database access unconditionally, so the
#    Implementer correctly refused and the turn was spent on a task that could never run.
#    A blanket prohibition cannot express "the user authorized exactly this". The handoff
#    now carries the authorization, the prompt follows it, and a task that reads as
#    database execution without it is refused BEFORE the turn is spent.
# 2. The Master hand-wrote NEXT_TURN.md instead of generating it, so the brief was outside
#    the protocol and nothing said so. The generated file is stamped and the stamp checked.
# 3. A run started in the background told an interactive Claude Code Master to end its turn
#    and ask the user to open a new window. Claude Code can wait by itself; `wait` blocks
#    until the run finishes, so no window is handed back and nothing polls.
$DatabaseOperationToken = "database"

function Get-AuthorizedOperations {
    $ops = [System.Collections.Generic.List[string]]::new()
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Status")) {
        if ($line -match "^- Authorized Operations:\s*(.+)$") {
            foreach ($part in ($Matches[1] -split ',')) {
                $token = $part.Trim().ToLowerInvariant()
                if ($token -ne "" -and $token -ne "none") { [void]$ops.Add($token) }
            }
        }
    }
    return $ops.ToArray()
}

# v3.14.1: a sentence that DENIES the execution is not execution. A real task said "No
# database access, no bucket creation, no migration apply - source files only", and the
# first version of this check blocked it on the very words it used to rule the work out.
# Match only text that reads as RUNNING something against a database: a database noun and
# an execution verb in the same sentence. "Write migration 009" is implementation and must
# still run; "apply migration 009" and "run the database acceptance matrix" are execution.
function Test-TaskNeedsDatabaseExecution {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    foreach ($sentence in ($Text -split '(?<=[\.;:!\?])\s+|\r?\n')) {
        if ($sentence -notmatch '(?i)\b(database|db|supabase|sql|psql|migrations?|rpc)\b') { continue }
        if ($sentence -match "(?i)\b(no|not|never|without|don't|do not|avoid|refrain)\b") { continue }
        if ($sentence -match '(?i)\b(run|runs|running|execute|executes|executing|apply|applies|applying|push|pushes|pushing|seed|seeds|seeding|insert|inserts|inserting|query|queries|querying|connect|connects|connecting|acceptance matrix|repair|repairs|reset|resets|backfill|backfills)\b') {
            return $true
        }
    }
    return $false
}

function Test-AuthorizedOperationsDeclared {
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Status")) {
        if ($line -match "^- Authorized Operations:\s*\S") { return $true }
    }
    return $false
}

function Test-DatabaseAuthorizationGate {
    param([string]$CommandLabel)
    $authorized = @(Get-AuthorizedOperations)
    if ($authorized -contains $DatabaseOperationToken) { return $true }
    # An explicit declaration is the Master's answer to this question. "- Authorized
    # Operations: none" says this task needs none, the turn prompt still forbids it, and a
    # guess about the task's wording has nothing left to add.
    if (Test-AuthorizedOperationsDeclared) { return $true }
    $taskText = "$CurrentTask`n" + ((Get-SectionLines -Lines $Lines -Heading "Next Recommended Step") -join "`n")
    if (-not (Test-TaskNeedsDatabaseExecution -Text $taskText)) { return $true }
    Write-Host ""
    Write-Host "$($CommandLabel): blocked before the turn was spent."
    Write-Host "Reason:      the task reads as database execution, and AI_HANDOFF.md does not authorize it."
    Write-Host "             An automated Implementer turn is forbidden to touch a database unless the handoff"
    Write-Host "             says the user authorized it, so this turn would refuse the work and end BLOCKED."
    Write-Host "Task:        $CurrentTask"
    Write-Host "Stop category: Scope/Authorization - a user decision, not a protocol repair."
    Write-Host "Next step:   if the user has authorized database execution for THIS task, the Master adds this"
    Write-Host "             line to the AI_HANDOFF.md Status section and runs the command again:"
    Write-Host "               - Authorized Operations: database"
    Write-Host "             If this task needs no database at all, say so once and the check steps aside:"
    Write-Host "               - Authorized Operations: none"
    Write-Host "             If the user has not authorized database work, ask them; never assume."
    Write-Host ""
    return $false
}

# The allowance is written into the turn prompt only when the handoff carries it, and it
# stays narrow: disposable data, no reset or backfill, no schema change beyond the task,
# cleanup, and exact recorded commands.
function Get-DatabaseTurnPromptClause {
    $authorized = @(Get-AuthorizedOperations)
    if ($authorized -contains $DatabaseOperationToken) {
        return "AI_HANDOFF.md Status authorizes database work for this task (Authorized Operations: database), so you MAY connect to the project's database and run exactly what the task requires. Use disposable test data only; never reset, restore, backfill or delete data you did not create; never change schema, roles, policies or secrets beyond what the task names; clean up everything you created; and record the exact commands you ran and their observed output in AI_HANDOFF.md. Never open a credential file to do it: use the connection the project's tooling already provides, and if none is available, stop and record a blocker."
    }
    return "Never access or mutate a database. If the task cannot be completed without database access, stop and record it in AI_HANDOFF.md as a blocker for the user; the user can authorize it by adding '- Authorized Operations: database' to the Status section."
}

# NEXT_TURN.md is generated by 'handoff.ps1 next'. A Master that hand-writes it is working
# outside the protocol, and until now nothing said so.
$NextTurnStampPrefix = "<!-- handoff-generated: handoff.ps1 next; sha256="

function Get-TextSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Add-NextTurnStamp {
    param([string]$Body)
    return $Body + "`n`n" + $NextTurnStampPrefix + (Get-TextSha256 -Text $Body) + " -->"
}

function Test-NextTurnGenerated {
    $result = @{ Present = $false; Stamped = $false; Valid = $false }
    $path = Join-Path (Get-Location) "NEXT_TURN.md"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $result }
    $result.Present = $true
    try { $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } catch { return $result }
    $normalized = $text.Replace("`r`n", "`n").TrimEnd("`n")
    $index = $normalized.LastIndexOf($NextTurnStampPrefix)
    if ($index -lt 0) { return $result }
    $result.Stamped = $true
    $trailer = $normalized.Substring($index)
    if ($trailer -notmatch '^<!-- handoff-generated: handoff\.ps1 next; sha256=([0-9a-f]{64}) -->$') { return $result }
    $body = $normalized.Substring(0, $index).TrimEnd("`n")
    $result.Valid = ((Get-TextSha256 -Text $body) -eq $Matches[1])
    return $result
}

function Write-NextTurnGeneratedWarning {
    param([string]$Prefix = "WARNING: ")
    $brief = Test-NextTurnGenerated
    if (-not $brief.Present -or $brief.Valid) { return $false }
    if ($brief.Stamped) {
        Write-Host "$($Prefix)NEXT_TURN.md was edited after it was generated; its stamp no longer matches."
    } else {
        Write-Host "$($Prefix)NEXT_TURN.md was not generated by 'handoff.ps1 next'."
    }
    Write-Host "         The Master drives the protocol through its commands; this brief is generated from"
    Write-Host "         AI_HANDOFF.md, never hand-written. Regenerate it: .\scripts\handoff.ps1 next"
    return $true
}

# A tool must not review work it performed itself. The Task Actors table says who was
# SUPPOSED to implement; AI_HANDOFF.md Last Update records who actually took the last turn.
# Only the second one catches a Master that implemented the work and then reviewed it.
function Test-LastUpdateIsReviewRecord {
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
        if ($line -match '^-\s*Verdict:\s*\S') { return $true }
        if ($line -match '(?i)applied from the captured review verdict') { return $true }
    }
    return $false
}

function Test-LastUpdateHasActor {
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
        if ($line -match '^-\s*Actor:\s*\S') { return $true }
    }
    return $false
}

function Get-LastUpdateActorTool {
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
        if ($line -match '^-\s*Actor:\s*(.+)$') {
            $text = $Matches[1]
            foreach ($candidate in @($Binding.Master, $Binding.Reviewer, $Binding.Implementer, "Claude Code", "Codex")) {
                if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
                if ($text -match [regex]::Escape($candidate)) { return (Resolve-ToolIdentity -Tool $candidate).Display }
            }
            return ""
        }
    }
    return ""
}

# v3.17.0 (review fix): an Implementer record is an Actor line naming the Implementer role
# and no other role (the shipped templates teach '- Actor: Implementer', with no tool), or
# the record the harness itself writes after an interrupted Implementer correction. A
# review record left in Last Update is never one, whatever its Actor line says.
function Test-LastUpdateIsImplementerRecord {
    if (Test-LastUpdateIsReviewRecord) { return @{ Ok = $false; Why = "it is still the record of a review" } }
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
        if ($line -match '^-\s*Actor:\s*(.+)$') {
            $text = $Matches[1].Trim()
            if ($text -match '^Automation Recovery after interrupted') { return @{ Ok = $true; Why = "" } }
            if (($text -match '(?i)\bImplementer\b') -and ($text -notmatch '(?i)\b(Master|Reviewer)\b')) { return @{ Ok = $true; Why = "" } }
            return @{ Ok = $false; Why = "its Actor line is '$text'" }
        }
    }
    return @{ Ok = $false; Why = "it has no '- Actor:' line" }
}

# The Last Update record review-apply writes. A hand-edited REVIEW_DONE does not carry it.
function Test-LastUpdateIsReviewApplyRecord {
    foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
        if ($line -match '(?i)applied from the captured review verdict via review-apply') { return $true }
    }
    return $false
}

function Invoke-Wait {
    $state = Get-BackgroundRunState
    Write-Host ""
    if (-not $state.Present) {
        Write-Host "wait: nothing to wait for."
        Write-Host "No background run is recorded in this project. Runs start from cycle, loop, review-run, master-run or verify."
        Write-Host ""
        exit 1
    }
    if ($state.Alive) {
        Write-Host "Waiting for the background run to finish. This blocks; it polls no model and costs nothing while it waits."
        Write-Host "  Command:  $($state.Command)"
        Write-Host "  Process:  $($state.ProcessId)"
        Write-Host "  Started:  $($state.StartedUtc) UTC"
        Write-Host "  Timeout:  $TimeoutSeconds seconds (-TimeoutSeconds changes it; the run keeps going if this times out)"
        Write-Host ""
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ($state.Alive -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            $state = Get-BackgroundRunState
        }
        if ($state.Alive) {
            Write-Host "wait: still running after $TimeoutSeconds seconds."
            Write-Host "The run was NOT stopped. Wait again with a longer -TimeoutSeconds, or stop it with: .\scripts\handoff.ps1 stop"
            Write-Host ""
            exit 4
        }
    }
    $status = Read-HandoffState -Lines (Get-Content -Encoding UTF8 -Path $HandoffFile)
    Write-Host "wait: the background run has finished."
    Write-Host "  Command:   $($state.Command)"
    Write-Host "  Finished:  $($state.FinishedUtc) UTC"
    Write-Host "  Exit code: $($state.ExitCode)"
    Write-Host "  State:     $($status.State) / Waiting For: $($status.WaitingFor)"
    Write-Host ""
    $logPath = Join-Path (Get-Location) $BackgroundLogName
    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        Write-Host "Last lines of $($BackgroundLogName):"
        foreach ($logLine in @(Get-Content -Encoding UTF8 -LiteralPath $logPath -Tail 25)) { Write-Host "  $logLine" }
        Write-Host ""
    }
    Write-Host "Next step: read AI_HANDOFF.md for the turn's own record, then continue from '.\scripts\handoff.ps1 work'."
    Write-Host ""
    if ("$($state.ExitCode)" -eq "0") { exit 0 }
    exit 5
}

# --- Push reminder (v3.12.0) ---
#
# The protocol never pushes: commit-approved makes a local commit and says so. But
# nothing ever pointed the user back at the push either, and one real project collected
# 20 local commits over three weeks. A first push that size publishes weeks of work at
# once, and where the host deploys on push, it deploys all of it. Pushing stays the
# user's; the count is now in front of them after every commit and in work, status and
# doctor. It compares with the local upstream ref, so it runs no network command.
function Get-UnpushedState {
    $result = @{ Ok = $false; Branch = ""; Upstream = ""; HasUpstream = $false; HasRemote = $false; Ahead = 0 }
    try {
        $inside = (& git rev-parse --is-inside-work-tree 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $inside -ne "true") { return $result }
        $branch = (& git rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($branch) -or $branch -eq "HEAD") { return $result }
        $result.Branch = $branch
        $remotes = @(& git remote 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $result.HasRemote = ($remotes.Count -gt 0)
        $upstream = (& git rev-parse --abbrev-ref --symbolic-full-name "@{u}" 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($upstream)) {
            $result.HasUpstream = $true
            $result.Upstream = $upstream
            $ahead = (& git rev-list --count "@{u}..HEAD" 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and $ahead -match '^\d+$') { $result.Ahead = [int]$ahead }
        } elseif ($result.HasRemote) {
            $count = (& git rev-list --count HEAD 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and $count -match '^\d+$') { $result.Ahead = [int]$count }
        }
        $result.Ok = $true
    } catch { }
    return $result
}

function Get-PushReminderLines {
    $push = Get-UnpushedState
    $lines = [System.Collections.Generic.List[string]]::new()
    if (-not $push.Ok -or -not $push.HasRemote -or $push.Ahead -lt 1) { return $lines.ToArray() }
    if ($push.HasUpstream) {
        $lines.Add("$($push.Ahead) local commit(s) on $($push.Branch) are not pushed to $($push.Upstream). Pushing is yours: git push")
    } else {
        $lines.Add("Branch $($push.Branch) has never been pushed ($($push.Ahead) commit(s)). Pushing is yours: git push -u origin $($push.Branch)")
    }
    $lines.Add("If this project deploys on push, the push also publishes. The count is from the last fetch.")
    return $lines.ToArray()
}

function Write-PushReminder {
    param([string]$Label = "Not pushed:   ")
    $reminder = @(Get-PushReminderLines)
    if ($reminder.Count -eq 0) { return }
    Write-Host "$Label$($reminder[0])"
    for ($i = 1; $i -lt $reminder.Count; $i++) { Write-Host ((" " * $Label.Length) + $reminder[$i]) }
}

# --- Background runs (v3.11.0) ---
#
# v3.10.1 told the Master window, in MASTER.md and NEXT_TURN.md, not to check on a
# running loop again and again. The next real run read that instruction and did it
# anyway: it started loop with a one-second wait, then checked every minute. 23 of the
# window's 44 calls were such checks, each resending 50-80k tokens, and a five-hour
# usage window went from 17% to 98% in 19 minutes. An instruction is not a boundary.
#
# So the boundary is now in the command. When cycle, loop, review-run or master-run is
# started from an agent's shell, it relaunches itself as a detached process and returns
# at once. There is nothing left to wait on, so there is nothing to check. The agent is
# told to end its turn; Windows shows a notification when the run finishes.
# v3.20.0: verify too. It is refused while another run is in progress (a record rewritten
# inside a Reviewer's read-only snapshot would read as the Reviewer's edit), and from an
# agent's shell it detaches, so a long suite is not killed with the tool call.
$BackgroundCommands = @("cycle", "run-next", "loop", "review-run", "master-run", "verify")

function Get-AgentShell {
    $result = @{ IsAgent = $false; Agent = ""; Reason = "" }
    $mode = [string]$env:HANDOFF_RUN_MODE
    if ($mode -eq "foreground") { $result.Reason = "HANDOFF_RUN_MODE=foreground"; return $result }
    if ($mode -eq "background") {
        $result.IsAgent = $true; $result.Agent = "agent"; $result.Reason = "HANDOFF_RUN_MODE=background"
        return $result
    }
    if ($env:CLAUDECODE -eq "1") {
        $result.IsAgent = $true; $result.Agent = "Claude Code"; $result.Reason = "CLAUDECODE environment variable"
        return $result
    }
    # Codex sets CODEX_CI on every command it runs (with PAGER=cat and friends).
    foreach ($name in @("CODEX_CI", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED")) {
        if (-not [string]::IsNullOrEmpty([System.Environment]::GetEnvironmentVariable($name))) {
            $result.IsAgent = $true; $result.Agent = "Codex"; $result.Reason = "$name environment variable"
            return $result
        }
    }
    # Environment variables are not guaranteed across agent versions, so also look at who
    # started this shell. A person's terminal has no codex or claude process above it.
    if ($env:OS -eq "Windows_NT") {
        try {
            $table = @{}
            foreach ($p in @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name, CreationDate -ErrorAction Stop)) {
                $table[[int]$p.ProcessId] = $p
            }
            $current = $table[[int]$PID]
            $depth = 0
            while ($null -ne $current -and $depth -lt 16) {
                $parentId = [int]$current.ParentProcessId
                if ($parentId -le 0 -or $parentId -eq [int]$current.ProcessId) { break }
                $parent = $table[$parentId]
                if ($null -eq $parent) { break }
                # A parent younger than its child is a recycled id, not our ancestor.
                if ($parent.CreationDate -and $current.CreationDate -and $parent.CreationDate -gt $current.CreationDate) { break }
                $parentName = [string]$parent.Name
                if ($parentName -match '^codex(-code-mode-host)?\.exe$') {
                    $result.IsAgent = $true; $result.Agent = "Codex"; $result.Reason = "started by $parentName"
                    return $result
                }
                if ($parentName -match '^claude\.exe$') {
                    $result.IsAgent = $true; $result.Agent = "Claude Code"; $result.Reason = "started by $parentName"
                    return $result
                }
                $current = $parent
                $depth++
            }
        } catch { }
    }
    return $result
}

function Get-BackgroundRunState {
    $result = @{ Present = $false; Alive = $false; Finished = $false; ProcessId = 0; StartTicks = 0; Command = ""; StartedUtc = ""; FinishedUtc = ""; ExitCode = $null }
    $path = Join-Path (Get-Location) $BackgroundMarkerName
    if (-not (Test-Path -LiteralPath $path)) { return $result }
    $result.Present = $true
    try {
        $data = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
        $result.ProcessId = [int]$data.processId
        if ($null -ne $data.startTicks) { $result.StartTicks = [int64]$data.startTicks }
        $result.Command = [string]$data.command
        $result.StartedUtc = [string]$data.startedUtc
        if ($data.finishedUtc) { $result.FinishedUtc = [string]$data.finishedUtc; $result.Finished = $true }
        if ($null -ne $data.exitCode) { $result.ExitCode = $data.exitCode }
    } catch {
        return $result
    }
    if ($result.Finished) { return $result }
    # Same identity rule as the turn marker: id plus start time, or it is not ours.
    if ($result.StartTicks -gt 0) {
        try {
            $running = Get-Process -Id $result.ProcessId -ErrorAction Stop
            $result.Alive = ($running.StartTime.ToUniversalTime().Ticks -eq $result.StartTicks)
        } catch { $result.Alive = $false }
    }
    return $result
}

function Set-BackgroundRunFinished {
    param($ExitCode)
    try {
        $markerPath = Join-Path (Get-Location) $BackgroundMarkerName
        $data = Get-Content -Encoding UTF8 -Raw -LiteralPath $markerPath | ConvertFrom-Json
        $marker = [ordered]@{ processId = $data.processId; startTicks = $data.startTicks; command = $data.command; startedUtc = $data.startedUtc; log = $data.log; finishedUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ"); exitCode = $ExitCode }
        [System.IO.File]::WriteAllText($markerPath, ($marker | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function ConvertTo-PowerShellLiteral {
    param($Value)
    $text = [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)
    # v3.18.0 (review fix): PowerShell also closes a single-quoted string on the typographic
    # quotes U+2018..U+201B, so doubling only the ASCII quote let a folder name written with
    # U+2019 break, or inject code into, a generated window script. The parser's own escaper
    # doubles every character it treats as a single-quote.
    return "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($text) + "'"
}

function Get-BackgroundArgumentText {
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add((ConvertTo-PowerShellLiteral $Command))
    foreach ($key in $ScriptBoundParameters.Keys) {
        if ($key -eq "Command") { continue }
        $value = $ScriptBoundParameters[$key]
        if ($value -is [System.Management.Automation.SwitchParameter]) {
            if ($value.IsPresent) { $parts.Add("-$key") }
        } elseif ($null -ne $value) {
            $parts.Add("-$key")
            $parts.Add((ConvertTo-PowerShellLiteral $value))
        }
    }
    return ($parts -join " ")
}

function Write-BackgroundAgentInstruction {
    Write-Host "AGENT: END YOUR TURN NOW."
    Write-Host "  Do not run status, wait, sleep, or read the log to see whether it finished."
    Write-Host "  Every check resends this whole conversation and spends the user's usage window;"
    Write-Host "  one Master window spent 23 of its 44 calls on such checks and ran out in 24 minutes."
    Write-Host "  Tell the user in one line: the run is in progress, Windows shows a notification when"
    Write-Host "  it ends, and then a NEW window continues from 'handoff.ps1 work'."
}

function Start-BackgroundRun {
    param([hashtable]$Agent)
    # verify asks for no confirmation, so it needs no -Yes to run detached.
    if (-not $Yes -and $Command -ne "verify") {
        Write-Host ""
        Write-Host "$($Command): not started."
        Write-Host "Reason:      run from an agent window ($($Agent.Agent), $($Agent.Reason)) without -Yes."
        Write-Host "             A background run cannot ask for confirmation. Ask the user, then run it again with -Yes."
        Write-Host ""
        exit 2
    }

    $workDir = (Get-Location).Path
    $markerPath = Join-Path $workDir $BackgroundMarkerName
    $logPath = Join-Path $workDir $BackgroundLogName
    foreach ($old in @($markerPath, $logPath)) {
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
    }

    $hostExe = $null
    try { $hostExe = (Get-Process -Id $PID).Path } catch { }
    if ([string]::IsNullOrWhiteSpace($hostExe)) { $hostExe = "powershell.exe" }

    # The detached process does not inherit this shell's environment, so the launcher
    # carries PATH and the protocol's own model and CLI settings explicitly. Nothing else
    # is copied: no token or key is ever written to the launcher file.
    $envLines = [System.Collections.Generic.List[string]]::new()
    $envLines.Add('$env:Path = ' + (ConvertTo-PowerShellLiteral $env:Path))
    foreach ($item in @(Get-ChildItem Env: | Where-Object { ($_.Name -match '^HANDOFF_(CLAUDE|CODEX)_MODEL_') -or ($_.Name -eq 'CODEX_CLI') -or ($_.Name -eq 'HANDOFF_VERIFY_SKIP') -or ($_.Name -eq 'HANDOFF_BACKGROUND_NO_NOTIFY') -or ($_.Name -eq 'HANDOFF_BACKGROUND_NO_WINDOW') })) {
        $envLines.Add('$env:' + $item.Name + ' = ' + (ConvertTo-PowerShellLiteral $item.Value))
    }

    # v3.14.0: while a run is in flight the user could see nothing at all, so they asked
    # the agent "is it still going?" - the question the background run was meant to remove.
    # A small always-on-top window reports the run and closes itself when it ends.
    $statusScriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-status-" + [Guid]::NewGuid().ToString("N") + ".ps1")
    $statusScript = @"
`$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
`$markerPath = $(ConvertTo-PowerShellLiteral $markerPath)
`$label = $(ConvertTo-PowerShellLiteral $Command)
`$project = $(ConvertTo-PowerShellLiteral (Split-Path -Leaf $workDir))
`$task = $(ConvertTo-PowerShellLiteral $(if ($CurrentTask.Length -gt 52) { $CurrentTask.Substring(0, 49) + "..." } else { $CurrentTask }))
`$form = New-Object System.Windows.Forms.Form
`$form.Text = 'HANDOFF - ' + `$project
`$form.FormBorderStyle = 'FixedToolWindow'
`$form.TopMost = `$true
`$form.ShowInTaskbar = `$false
`$form.Size = New-Object System.Drawing.Size(340, 124)
`$form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 27)
`$screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
`$form.StartPosition = 'Manual'
`$stagger = 0
foreach (`$ch in (Get-Location).Path.ToLowerInvariant().ToCharArray()) { `$stagger = (`$stagger * 17 + [int]`$ch) % 5 }
`$form.Location = New-Object System.Drawing.Point((`$screen.Right - 356), (`$screen.Top + 16 + (`$stagger * 40)))
`$title = New-Object System.Windows.Forms.Label
`$title.AutoSize = `$false
`$title.Size = New-Object System.Drawing.Size(316, 22)
`$title.Location = New-Object System.Drawing.Point(12, 8)
`$title.ForeColor = [System.Drawing.Color]::FromArgb(250, 250, 250)
`$title.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
`$accentSeed = 0
foreach (`$ch in (Get-Location).Path.ToLowerInvariant().ToCharArray()) { `$accentSeed = (`$accentSeed * 31 + [int]`$ch) % 360 }
`$accent = [System.Drawing.Color]::FromArgb(
    [int](127 + 100 * [Math]::Sin(`$accentSeed * [Math]::PI / 180)),
    [int](127 + 100 * [Math]::Sin((`$accentSeed + 120) * [Math]::PI / 180)),
    [int](127 + 100 * [Math]::Sin((`$accentSeed + 240) * [Math]::PI / 180)))
`$stripe = New-Object System.Windows.Forms.Label
`$stripe.Size = New-Object System.Drawing.Size(4, 62)
`$stripe.Location = New-Object System.Drawing.Point(4, 8)
`$stripe.BackColor = `$accent
`$form.Controls.Add(`$stripe)
`$title.ForeColor = `$accent
`$title.Text = "`$project  -  `$label"
`$detail = New-Object System.Windows.Forms.Label
`$detail.AutoSize = `$false
`$detail.Size = New-Object System.Drawing.Size(316, 22)
`$detail.Location = New-Object System.Drawing.Point(12, 60)
`$detail.ForeColor = [System.Drawing.Color]::FromArgb(163, 230, 53)
`$detail.Font = New-Object System.Drawing.Font('Segoe UI', 10)
`$detail.Text = 'running  00:00'
`$taskLabel = New-Object System.Windows.Forms.Label
`$taskLabel.AutoSize = `$false
`$taskLabel.Size = New-Object System.Drawing.Size(316, 20)
`$taskLabel.Location = New-Object System.Drawing.Point(12, 32)
`$taskLabel.ForeColor = [System.Drawing.Color]::FromArgb(161, 161, 170)
`$taskLabel.Font = New-Object System.Drawing.Font('Segoe UI', 9)
`$taskLabel.Text = `$task
`$form.Controls.Add(`$title)
`$form.Controls.Add(`$taskLabel)
`$form.Controls.Add(`$detail)
`$script:startedAt = Get-Date
`$script:closeAt = `$null
`$timer = New-Object System.Windows.Forms.Timer
`$timer.Interval = 1000
`$timer.Add_Tick({
    if (-not (Test-Path -LiteralPath (Split-Path -Parent `$markerPath))) { `$timer.Stop(); `$form.Close(); return }
    if (`$script:closeAt) {
        if ((Get-Date) -ge `$script:closeAt) { `$timer.Stop(); `$form.Close() }
        return
    }
    `$elapsed = (Get-Date) - `$script:startedAt
    `$detail.Text = 'running  ' + ('{0:mm\:ss}' -f `$elapsed)
    `$finished = `$false
    `$exitText = ''
    if (Test-Path -LiteralPath `$markerPath) {
        try {
            `$data = Get-Content -Encoding UTF8 -Raw -LiteralPath `$markerPath | ConvertFrom-Json
            if (`$data.finishedUtc) { `$finished = `$true; `$exitText = [string]`$data.exitCode }
        } catch { }
    } else {
        `$finished = `$true; `$exitText = 'no marker'
    }
    if (`$finished) {
        if (`$exitText -eq '0') {
            `$detail.ForeColor = [System.Drawing.Color]::FromArgb(163, 230, 53)
            `$detail.Text = 'finished  exit 0  -  run: handoff.ps1 work'
            `$script:closeAt = (Get-Date).AddSeconds(20)
        } else {
            # A failure waits for the user. Twenty seconds is nothing if they are in another
            # window, and a run that failed is exactly the one they must not miss.
            `$detail.ForeColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
            `$detail.Text = "finished  exit `$exitText  -  see HANDOFF_BACKGROUND.log"
            `$form.Text = 'HANDOFF - failed - ' + `$project
            `$script:closeAt = (Get-Date).AddMinutes(15)
            `$title.ForeColor = [System.Drawing.Color]::FromArgb(248, 113, 113)
        }
    }
})
`$timer.Start()
[void]`$form.ShowDialog()
Remove-Item -LiteralPath `$PSCommandPath -Force -ErrorAction SilentlyContinue
"@
    [System.IO.File]::WriteAllText($statusScriptPath, $statusScript, (New-Object System.Text.UTF8Encoding($true)))

    $launcherPath = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-background-" + [Guid]::NewGuid().ToString("N") + ".ps1")
    $launcher = @"
`$ErrorActionPreference = 'Continue'
$($envLines -join "`r`n")
[System.Environment]::SetEnvironmentVariable('HANDOFF_RUN_MODE', `$null, 'Process')
Set-Location -LiteralPath $(ConvertTo-PowerShellLiteral $workDir)
`$markerPath = $(ConvertTo-PowerShellLiteral $markerPath)
`$logPath = $(ConvertTo-PowerShellLiteral $logPath)
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
`$started = (Get-Process -Id `$PID).StartTime.ToUniversalTime()
`$marker = [ordered]@{ processId = `$PID; startTicks = `$started.Ticks; command = $(ConvertTo-PowerShellLiteral $Command); startedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); log = $(ConvertTo-PowerShellLiteral $BackgroundLogName); finishedUtc = `$null; exitCode = `$null }
[System.IO.File]::WriteAllText(`$markerPath, (`$marker | ConvertTo-Json), `$utf8)
`$statusHost = Join-Path `$env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not `$env:HANDOFF_BACKGROUND_NO_WINDOW -and (Test-Path -LiteralPath `$statusHost)) {
    try { Start-Process -FilePath `$statusHost -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', $(ConvertTo-PowerShellLiteral $statusScriptPath)) -WindowStyle Hidden | Out-Null } catch { }
}
if (-not `$env:HANDOFF_BACKGROUND_NO_NOTIFY) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        `$startIcon = New-Object System.Windows.Forms.NotifyIcon
        `$startIcon.Icon = [System.Drawing.SystemIcons]::Information
        `$startIcon.Visible = `$true
        `$startIcon.ShowBalloonTip(6000, 'Handoff $Command started', ($(ConvertTo-PowerShellLiteral (Split-Path -Leaf $workDir)) + ': running in the background. A small status window shows it.'), [System.Windows.Forms.ToolTipIcon]::Info)
        Start-Sleep -Seconds 4
        `$startIcon.Dispose()
    } catch { }
}
`$code = 0
try {
    & $(ConvertTo-PowerShellLiteral $PSCommandPath) $(Get-BackgroundArgumentText) *>&1 | ForEach-Object { "`$_" } | Out-File -LiteralPath `$logPath -Encoding utf8
    if (`$null -ne `$LASTEXITCODE) { `$code = `$LASTEXITCODE }
} catch {
    Add-Content -LiteralPath `$logPath -Value ("Background run failed: " + `$_.Exception.Message) -Encoding utf8
    `$code = 1
}
`$marker.finishedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
`$marker.exitCode = `$code
[System.IO.File]::WriteAllText(`$markerPath, (`$marker | ConvertTo-Json), `$utf8)
Remove-Item -LiteralPath `$PSCommandPath -Force -ErrorAction SilentlyContinue
if (-not `$env:HANDOFF_BACKGROUND_NO_NOTIFY) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        `$icon = New-Object System.Windows.Forms.NotifyIcon
        `$icon.Icon = [System.Drawing.SystemIcons]::Information
        `$icon.Visible = `$true
        `$icon.ShowBalloonTip(15000, ('Handoff $Command finished (exit ' + `$code + ')'), ($(ConvertTo-PowerShellLiteral (Split-Path -Leaf $workDir)) + ': open a new window and run handoff.ps1 work.'), [System.Windows.Forms.ToolTipIcon]::Info)
        Start-Sleep -Seconds 15
        `$icon.Dispose()
    } catch { }
}
"@
    [System.IO.File]::WriteAllText($launcherPath, $launcher, (New-Object System.Text.UTF8Encoding($true)))

    $launched = $false
    # Created through WMI, the run is not a child of this shell: an agent tool that kills
    # its command's process tree or job when the call returns cannot take the run with it.
    if ($env:OS -eq "Windows_NT") {
        try {
            $commandLine = "`"$hostExe`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$launcherPath`""
            $created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $commandLine; CurrentDirectory = $workDir } -ErrorAction Stop
            if ($created.ReturnValue -eq 0) { $launched = $true }
        } catch { }
    }
    if (-not $launched) {
        try {
            Start-Process -FilePath $hostExe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$launcherPath`"") -WorkingDirectory $workDir -WindowStyle Hidden | Out-Null
            $launched = $true
        } catch { }
    }

    # The launcher writes the marker itself, so the recorded id and start time are the run's own.
    $state = $null
    if ($launched) {
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $deadline) {
            $state = Get-BackgroundRunState
            if ($state.Present -and $state.ProcessId -gt 0) { break }
            Start-Sleep -Milliseconds 250
        }
    }
    if ($null -eq $state -or -not $state.Present) {
        Remove-Item -LiteralPath $launcherPath -Force -ErrorAction SilentlyContinue
        Write-Host ""
        Write-Host "$($Command): could not start in the background."
        Write-Host "Reason:      the detached process did not start. Nothing ran; AI_HANDOFF.md is unchanged."
        Write-Host "Next step:   ask the user to run it in their own terminal:"
        Write-Host "             .\scripts\handoff.ps1 $(Get-BackgroundArgumentText)"
        Write-Host ""
        exit 3
    }

    Write-Host ""
    Write-Host "$($Command): started in the background. This command does not wait for it."
    Write-Host "  Detected:  $($Agent.Agent) ($($Agent.Reason))"
    Write-Host "  Process:   $($state.ProcessId)"
    Write-Host "  Started:   $($state.StartedUtc) UTC"
    Write-Host "  Output:    $BackgroundLogName (HANDOFF_LOOP.log, captures and NEXT_TURN.md are written as usual)"
    Write-Host "  Stop it:   .\scripts\handoff.ps1 stop"
    Write-Host "  The user:  sees a notification now and a small status window with the elapsed time while it runs."
    Write-Host "             (HANDOFF_BACKGROUND_NO_WINDOW=1 hides the window; HANDOFF_BACKGROUND_NO_NOTIFY=1 the notifications.)"
    Write-Host ""
    if (Test-SameToolIdentity -First $Agent.Agent -Second "Claude Code") {
        # Claude Code runs the command from an interactive session that can block and be
        # notified. Telling it to end the turn made it hand the window back to the user for
        # something it can do itself, so it gets the blocking wait instead.
        Write-Host "AGENT: WAIT FOR IT IN ONE BLOCKING CALL, then continue this turn:"
        Write-Host "  .\scripts\handoff.ps1 wait"
        Write-Host "  It returns when the run ends and prints the result. Do not poll status, do not read the"
        Write-Host "  log in a loop, and do not ask the user to open a window or to check on it."
    } else {
        Write-BackgroundAgentInstruction
    }
    Write-Host ""
    Write-Host "A person at a terminal who prefers to watch it run: set HANDOFF_RUN_MODE=foreground."
    Write-Host ""
    exit 0
}

function Write-BackgroundStatusLine {
    $bg = Get-BackgroundRunState
    if (-not $bg.Present) { return }
    if ($bg.Alive) {
        Write-Host "Background:   YES - $($bg.Command), process $($bg.ProcessId), started $($bg.StartedUtc) UTC, output $BackgroundLogName."
        Write-Host "              A notification appears when it ends. From an agent window, end the turn instead of checking again."
    } elseif ($bg.Finished) {
        Write-Host "Background:   last run $($bg.Command) finished $($bg.FinishedUtc) UTC, exit $($bg.ExitCode). Output: $BackgroundLogName"
    } else {
        Write-Host "Background:   $($bg.Command) (process $($bg.ProcessId)) ended without recording a result. Read $BackgroundLogName."
    }
}

# Run one Claude Code Implementer turn with the standard safety constraints.
function Invoke-ClaudeTurn {
    if ($TimeoutSeconds -lt 1) {
        Write-Host "Claude Code turn blocked."
        Write-Host "Reason: -TimeoutSeconds must be at least 1 (got: $TimeoutSeconds)."
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        return 1
    }

    if (-not (Test-ModelTurnPreflight)) { return 1 }

    $prompt = "You are running as the Implementer in a NON-INTERACTIVE, headless automation turn. There is no human available to talk to during this turn. Do NOT greet anyone, do NOT ask what to work on, do NOT ask for plugin choices, do NOT wait for input, and do NOT treat this as the start of an interactive session.`nRead NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state: immediately either complete the required Implementer action for the current state, or update AI_HANDOFF.md with a protocol-valid blocker or question. Do not stop to ask the operator.`nIf present, read CLAUDE_IMPLEMENTER_LAST.md, CLAUDE_IMPLEMENTER_COMMAND.md, CODEX_MASTER_LAST.md, CODEX_REVIEW_LAST.md, and HANDOFF_LOOP.log to reconstruct recent context before acting.`nRead .ai/skills/codex-claude-handoff/CAPABILITIES.md and .ai/skills/codex-claude-handoff/CLAUDE_EXECUTION_POLICY.md if present.`nTreat every preservation or backward-compatibility clause in the task as strict. Existing tests are evidence, not an exhaustive specification: reason about previously supported input classes, and avoid broad transformations or coercion changes unless the task explicitly requires them.`n" + (Get-DatabaseTurnPromptClause) + "`nAt the end of your response, include a concise Claude Execution Evidence block with: model policy requested; model requested via CLI if known; actual model observed or unknown/not exposed; model source; model confidence; model relevance; subagent evidence as used / not observed / unavailable; skills/capabilities consulted; and a short why / decisions / risks summary. Strip ANSI/control noise from model names. Do not invent evidence."
    $prompt += "`nModel routing for this turn: effective profile=$($script:ModelSelection.EffectiveProfile); resolved Claude model=$($script:ModelSelection.ClaudeModel); resolution source=$($script:ModelSelection.Source). Report these requested values as adapter evidence, but do not claim they prove the actual runtime model unless Claude Code exposes it directly."
    $systemPrompt = "You are a non-interactive, headless automation agent (the Claude Code Implementer). Never greet, never ask what to work on, never ask for plugin choices, and never wait for input. Read the requested local files exactly as written. Follow the AI_HANDOFF.md handoff state and perform the required action now; if you cannot act, update AI_HANDOFF.md with a protocol-valid blocker or question. Do not treat this as the start of an interactive session."
    $prompt += "`nBash is unavailable in this automated turn. Do NOT create temporary helper, capture, runner, or wrapper scripts to work around that restriction. Create or edit only files required by the approved task. If verification cannot run without Bash, record it as not run with the reason; never claim a command or test passed without observed output."
    $systemPrompt += " Bash is unavailable: never create helper, capture, runner, or wrapper scripts to simulate shell verification, and never claim unobserved verification. Edit only task-required files and the local handoff."
    $prompt += "`nNever open files that hold credentials, such as .env, .env.local, .mcp.json or .codex/config.toml. The tools that need them already load them, and you do not need their contents. If a service connection you need is missing, record that in AI_HANDOFF.md as a blocker for the user. Never write a key, token or password into any file or into your reply."
    $systemPrompt += " Never open credential files (.env, .env.local, .mcp.json, .codex/config.toml), and never write a key, token or password anywhere."
    if ($State -eq "NEEDS_INVESTIGATION") {
        $prompt += "`nThis is a READ-ONLY investigation turn. Do not create, edit, rename, or delete application/source/test/config files. You may update only AI_HANDOFF.md and local handoff evidence files. Record repository findings, then transition exactly as NEXT_TURN.md requires."
        $systemPrompt += " This NEEDS_INVESTIGATION turn is read-only: do not modify application, source, test, or configuration files. Only local handoff coordination files may be updated."
    }
    $tmpOut = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    $promptFile = [System.IO.Path]::GetTempFileName()
    $sysPromptFile = [System.IO.Path]::GetTempFileName()
    $childPidFile = [System.IO.Path]::GetTempFileName()
    $runnerScript = [System.IO.Path]::ChangeExtension([System.IO.Path]::GetTempFileName(), ".ps1")
    $budgetText = $BudgetUsd.ToString([System.Globalization.CultureInfo]::InvariantCulture)

    $runnerBody = @'
param(
    [string]$PromptFile,
    [string]$SystemPromptFile,
    [string]$BudgetUsdText,
    [string]$ChildPidFile,
    [string]$ModelName
)
$ErrorActionPreference = "Continue"
$prompt = (Get-Content -Encoding UTF8 -Raw -LiteralPath $PromptFile) -replace "(`r`n|`n|`r)", " "
$sysPrompt = Get-Content -Encoding UTF8 -Raw -LiteralPath $SystemPromptFile
$argList = @(
    '--yes',
    '@anthropic-ai/claude-code',
    '--safe-mode',
    '--append-system-prompt',
    $sysPrompt,
    '-p',
    $prompt,
    '--permission-mode',
    'acceptEdits',
    '--disallowed-tools',
    'Bash',
    '--max-budget-usd',
    $BudgetUsdText,
    '--no-session-persistence',
    '--output-format',
    'text',
    '--setting-sources',
    'project,local'
)
if (-not [string]::IsNullOrWhiteSpace($ModelName) -and $ModelName -ne '__HANDOFF_INHERIT__') {
    $argList += '--model'
    $argList += $ModelName
}
try {
    $npxCommand = Get-Command npx.cmd -ErrorAction SilentlyContinue
    if (-not $npxCommand) { $npxCommand = Get-Command npx -ErrorAction Stop }
    # Invoke with a real PowerShell argument array. Passing the same values through
    # Start-Process to npx.cmd builds a cmd.exe command line where prompt characters
    # can be reinterpreted and the true child exit code can be lost on Windows.
    # The outer bounded runner still owns this process and kills its full descendant
    # tree on timeout, so a separate child PID is not required here.
    & $npxCommand.Source @argList
    if ($null -eq $LASTEXITCODE) { exit 3 }
    exit ([int]$LASTEXITCODE)
} catch {
    Write-Error $_
    exit 3
}
'@

    $psHost = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $psHost) { $psHost = (Get-Command powershell -ErrorAction SilentlyContinue).Source }
    if (-not $psHost) {
        Write-Host "Claude Code turn blocked."
        Write-Host "Reason: no PowerShell host (pwsh/powershell) is available for the bounded runner."
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $childPidFile, $runnerScript -Force -ErrorAction SilentlyContinue
        return 3
    }

    try {
        Set-Content -Path $promptFile -Value $prompt -Encoding utf8 -NoNewline -ErrorAction Stop
        Set-Content -Path $sysPromptFile -Value $systemPrompt -Encoding utf8 -NoNewline -ErrorAction Stop
        Set-Content -Path $runnerScript -Value $runnerBody -Encoding utf8 -ErrorAction Stop
        $runnerModel = if ($script:ModelSelection.UsesConcreteModel) { $script:ModelSelection.ClaudeModel } else { "__HANDOFF_INHERIT__" }
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runnerScript, '-PromptFile', $promptFile, '-SystemPromptFile', $sysPromptFile, '-BudgetUsdText', $budgetText, '-ChildPidFile', $childPidFile, '-ModelName', $runnerModel)
        [void](Initialize-HandoffJobType)
        $proc = Start-Process -FilePath $psHost -ArgumentList $argList -NoNewWindow -PassThru -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
        $processJob = New-HandoffProcessJob -Process $proc
        Set-TurnContainment -Reason (Get-TurnContainmentFailure -Job $processJob -Process $proc)
        Write-RunMarker -ProcessId $proc.Id -Kind "Claude Code Implementer turn" -Budget $BudgetUsd -Timeout $TimeoutSeconds
    } catch {
        Write-Host "Claude Code turn blocked."
        Write-Host "Reason: failed to start bounded Claude Code runner: $_"
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $childPidFile, $runnerScript -Force -ErrorAction SilentlyContinue
        return 3
    }

    try { $null = $proc.Handle } catch { }
    $timedOut = $false
    $claudeExit = -1
    if (Wait-TurnExit -Process $proc -Seconds $TimeoutSeconds) {
        $claudeExit = $proc.ExitCode
        [void](Stop-TurnProcessJob -Job $processJob)
        $processJob = [IntPtr]::Zero
    } else {
        $timedOut = $true
        $childPid = $null
        if (Test-Path $childPidFile) {
            $childPidRaw = Get-Content -Encoding UTF8 -Raw -Path $childPidFile -ErrorAction SilentlyContinue
            $childPidText = if ($null -eq $childPidRaw) { "" } else { $childPidRaw.Trim() }
            if ($childPidText -match '^\d+$') { $childPid = [int]$childPidText }
        }
        $jobStopped = Stop-TurnProcessJob -Job $processJob
        $processJob = [IntPtr]::Zero
        if (-not $jobStopped) {
            if ($childPid) { Stop-ProcessTree -ProcessId $childPid }
            Stop-ProcessTree -ProcessId $proc.Id
        }
        try { $proc.WaitForExit(5000) | Out-Null } catch { }
    }
    Clear-RunMarker

    $stdoutText = ""
    if (Test-Path $tmpOut) { $stdoutText = (Get-Content -Encoding UTF8 -Raw -Path $tmpOut -ErrorAction SilentlyContinue) }
    $stderrText = ""
    if (Test-Path $tmpErr) { $stderrText = (Get-Content -Encoding UTF8 -Raw -Path $tmpErr -ErrorAction SilentlyContinue) }
    Write-ClaudeImplementerCapture -Prompt $prompt -StdoutText $stdoutText -StderrText $stderrText -ExitCode $claudeExit -TimedOut $timedOut
    Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $childPidFile, $runnerScript -Force -ErrorAction SilentlyContinue

    if (-not [string]::IsNullOrWhiteSpace($stdoutText)) {
        ($stdoutText -split "`n") | ForEach-Object { Write-Host $_.TrimEnd() }
    }

    if ($timedOut) {
        Write-Host "Claude Code turn TIMED OUT after $TimeoutSeconds seconds."
        Write-Host "The Claude Code runner process tree was terminated."
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Claude Code stderr (partial, before termination):"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight (Claude Code turn timed out) - not a user decision."
        Write-Host "No git commands were run by handoff.ps1. Inspect AI_HANDOFF.md before continuing."
        return 4
    }

    if ($null -eq $claudeExit) { $claudeExit = -1 }
    if ($claudeExit -ne 0 -and -not [string]::IsNullOrWhiteSpace($stderrText)) {
        Write-Host "Claude Code stderr:"
        ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
    }
    return $claudeExit
}


# --- v3.5.0: read-only Claude Code turn for the Master and Reviewer roles ---
#
# Invoke-ClaudeTurn above runs the Implementer: it is write-enabled because
# Get-RolePermission grants the Implementer role write. This function runs the other
# two roles, which Get-RolePermission holds to read-only, and it is the reason Claude
# Code can now hold them at all.
#
# Read-only here is enforced three ways, not one:
#   1. The write tools are DISALLOWED at the CLI. Edit, Write and NotebookEdit are
#      passed to --disallowed-tools alongside Bash, so the turn has no instrument for
#      changing a file. This is the guarantee; the other two are defence in depth.
#   2. The prompt and the system prompt both state the turn is read-only.
#   3. The working tree is compared after the turn. Anything that moved fails the turn
#      even if the capture looks valid - the same standard the NEEDS_INVESTIGATION
#      boundary already applies to the Implementer.
#
# The caller supplies the role prompt and receives the final message at LastPath, which
# is the same contract codex exec --output-last-message satisfies for the Codex path.
# That is what lets review-apply and master-apply stay identical for both tools: they
# parse a captured file and never learn which vendor produced it.
function Invoke-ClaudeReadOnlyCapture {
    param(
        [string]$TurnRole,
        [string]$Prompt,
        [string]$LastPath,
        [string]$JsonlPath,
        [int]$TurnTimeoutSeconds,
        [double]$TurnBudgetUsd
    )

    $result = @{ Ok = $false; ExitCode = -1; TimedOut = $false; SourceChanged = $false; ChangedFiles = @(); Error = "" }

    if ($TurnTimeoutSeconds -lt 1) {
        $result.Error = "-TimeoutSeconds must be at least 1 (got: $TurnTimeoutSeconds)."
        return $result
    }

    $systemPrompt = "You are a non-interactive, headless automation agent holding the $TurnRole role in the codex-claude-handoff protocol. Never greet, never ask what to work on, never ask for plugin choices, and never wait for input. This turn is STRICTLY READ-ONLY: do not create, edit, rename or delete any file, including local handoff coordination files. The file-writing tools are disabled for this turn and the working tree is checked afterwards. Read the requested local files exactly as written and answer in the exact output format the prompt requires, with no preamble and no closing commentary."

    $fullPrompt = $Prompt + "`nThis is a NON-INTERACTIVE, headless, READ-ONLY automation turn. There is no human available during this turn. Do not greet anyone, do not ask questions, and do not wait for input. Do not modify any file: your entire output is your answer. Emit the required block as the last thing in your response, with no text after it."

    $tmpOut = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    $promptFile = [System.IO.Path]::GetTempFileName()
    $sysPromptFile = [System.IO.Path]::GetTempFileName()
    $runnerScript = [System.IO.Path]::ChangeExtension([System.IO.Path]::GetTempFileName(), ".ps1")
    $budgetText = $TurnBudgetUsd.ToString([System.Globalization.CultureInfo]::InvariantCulture)

    $runnerBody = @'
param(
    [string]$PromptFile,
    [string]$SystemPromptFile,
    [string]$BudgetUsdText,
    [string]$ModelName
)
$ErrorActionPreference = "Continue"
$prompt = (Get-Content -Encoding UTF8 -Raw -LiteralPath $PromptFile) -replace "(`r`n|`n|`r)", " "
$sysPrompt = Get-Content -Encoding UTF8 -Raw -LiteralPath $SystemPromptFile
$argList = @(
    '--yes',
    '@anthropic-ai/claude-code',
    '--safe-mode',
    '--append-system-prompt',
    $sysPrompt,
    '-p',
    $prompt,
    '--disallowed-tools',
    'Bash,Edit,Write,NotebookEdit',
    '--max-budget-usd',
    $BudgetUsdText,
    '--no-session-persistence',
    '--output-format',
    'text',
    '--setting-sources',
    'project,local'
)
if (-not [string]::IsNullOrWhiteSpace($ModelName) -and $ModelName -ne '__HANDOFF_INHERIT__') {
    $argList += '--model'
    $argList += $ModelName
}
try {
    $npxCommand = Get-Command npx.cmd -ErrorAction SilentlyContinue
    if (-not $npxCommand) { $npxCommand = Get-Command npx -ErrorAction Stop }
    & $npxCommand.Source @argList
    if ($null -eq $LASTEXITCODE) { exit 3 }
    exit ([int]$LASTEXITCODE)
} catch {
    Write-Error $_
    exit 3
}
'@

    $psHost = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $psHost) { $psHost = (Get-Command powershell -ErrorAction SilentlyContinue).Source }
    if (-not $psHost) {
        $result.Error = "No PowerShell host (pwsh/powershell) is available for the bounded runner."
        Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $runnerScript -Force -ErrorAction SilentlyContinue
        return $result
    }

    # Content-level snapshot BEFORE the turn. See Get-ReadOnlyBoundarySnapshot for why a
    # filename comparison is not sufficient here. The two capture paths are excluded
    # because this function writes them itself, after the boundary has been checked.
    $boundaryExclude = @($ReviewJsonlName, $ReviewLastName, $MasterJsonlName, $MasterLastName,
                         $LegacyReviewJsonlName, $LegacyReviewLastName, $LegacyMasterJsonlName, $LegacyMasterLastName)
    # v3.20.1: the security pass writes its own captures, and the first pass's captures and
    # harness record are evidence it must not touch, so they are inside its boundary.
    if ((Split-Path -Leaf $LastPath) -ceq $SecurityReviewLastName) {
        $boundaryExclude = @($SecurityReviewJsonlName, $SecurityReviewLastName, $MasterJsonlName, $MasterLastName,
                             $LegacyMasterJsonlName, $LegacyMasterLastName)
    }
    # v3.20.0: a verify started in another terminal after this command began (during
    # review-run's checks, or between two loop turns) holds the run marker and rewrites
    # VERIFY_LAST.json. Both are inside the boundary, so the turn would be reported as having
    # changed them. Only the standalone Verifier's marker refuses here; nothing has been
    # captured yet and AI_HANDOFF.md has not been touched.
    $verifierRun = Get-RunMarkerState
    if ($verifierRun.Alive -and ($verifierRun.ProcessId -ne $PID) -and ($verifierRun.Kind -ceq $VerifyRunMarkerKind)) {
        Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $runnerScript -Force -ErrorAction SilentlyContinue
        Write-Host ""
        Write-Host "$($Command): the read-only $TurnRole turn was not started - the Verifier (handoff.ps1 verify) is running in this project."
        Write-Host "  Running:   $($verifierRun.Kind), process $($verifierRun.ProcessId), started $($verifierRun.StartedUtc) UTC"
        Write-Host "  Wait for it to finish, or stop it (.\scripts\handoff.ps1 stop), then run $Command again."
        Write-Host "No $TurnRole turn ran, nothing was captured, and AI_HANDOFF.md was not changed by this turn."
        Write-Host ""
        exit 1
    }
    # A verify that was killed (a closed terminal) leaves its marker behind and nothing clears
    # it. It is the Verifier's own file, not a turn's: it is removed here so it stays out of
    # the snapshot, where this turn overwriting it would be reported as the turn's change. A
    # stale marker of any other kind is left exactly as v3.19.0 left it.
    if ($verifierRun.Present -and $verifierRun.Stale -and ($verifierRun.Kind -ceq $VerifyRunMarkerKind)) { Clear-RunMarker }
    $preSnapshot = Get-ReadOnlyBoundarySnapshot -ExcludePaths $boundaryExclude

    try {
        Set-Content -Path $promptFile -Value $fullPrompt -Encoding utf8 -NoNewline -ErrorAction Stop
        Set-Content -Path $sysPromptFile -Value $systemPrompt -Encoding utf8 -NoNewline -ErrorAction Stop
        Set-Content -Path $runnerScript -Value $runnerBody -Encoding utf8 -ErrorAction Stop
        $runnerModel = if ($script:ModelSelection -and $script:ModelSelection.UsesConcreteModel) { $script:ModelSelection.ClaudeModel } else { "__HANDOFF_INHERIT__" }
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runnerScript, '-PromptFile', $promptFile, '-SystemPromptFile', $sysPromptFile, '-BudgetUsdText', $budgetText, '-ModelName', $runnerModel)
        [void](Initialize-HandoffJobType)
        $proc = Start-Process -FilePath $psHost -ArgumentList $argList -NoNewWindow -PassThru -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
        $processJob = New-HandoffProcessJob -Process $proc
        Set-TurnContainment -Reason (Get-TurnContainmentFailure -Job $processJob -Process $proc)
        Write-RunMarker -ProcessId $proc.Id -Kind "Claude Code $TurnRole turn (read-only)" -Budget $TurnBudgetUsd -Timeout $TurnTimeoutSeconds
    } catch {
        $result.Error = "Failed to start the bounded Claude Code runner: $_"
        Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $runnerScript -Force -ErrorAction SilentlyContinue
        return $result
    }

    try { $null = $proc.Handle } catch { }
    if (Wait-TurnExit -Process $proc -Seconds $TurnTimeoutSeconds) {
        $result.ExitCode = $proc.ExitCode
        [void](Stop-TurnProcessJob -Job $processJob)
    } else {
        $result.TimedOut = $true
        $jobStopped = Stop-TurnProcessJob -Job $processJob
        if (-not $jobStopped) { Stop-ProcessTree -ProcessId $proc.Id }
        try { $proc.WaitForExit(5000) | Out-Null } catch { }
    }
    Clear-RunMarker

    $stdoutText = ""
    if (Test-Path $tmpOut) { $stdoutText = (Get-Content -Encoding UTF8 -Raw -Path $tmpOut -ErrorAction SilentlyContinue) }
    $stderrText = ""
    if (Test-Path $tmpErr) { $stderrText = (Get-Content -Encoding UTF8 -Raw -Path $tmpErr -ErrorAction SilentlyContinue) }

    Remove-Item $tmpOut, $tmpErr, $promptFile, $sysPromptFile, $runnerScript -Force -ErrorAction SilentlyContinue

    # Enforcement 3: nothing may have changed. A capture is not accepted from a turn that
    # edited the repository, however well-formed the capture looks - a Reviewer that
    # edits what it reviews is not a Reviewer. This runs before anything is written, so
    # the comparison sees only what the TURN did.
    $postSnapshot = Get-ReadOnlyBoundarySnapshot -ExcludePaths $boundaryExclude
    if (-not $preSnapshot.Ok -or -not $postSnapshot.Ok) {
        $result.SourceChanged = $true
        $result.Error = "Could not verify the working tree around the read-only $TurnRole turn. Refusing to accept a capture whose read-only boundary is unverified."
        return $result
    }
    $changedPaths = Compare-ReadOnlyBoundary -Before $preSnapshot.Entries -After $postSnapshot.Entries
    if ($changedPaths.Count -gt 0) {
        $result.SourceChanged = $true
        $result.ChangedFiles = $changedPaths
        $result.Error = "The read-only $TurnRole turn changed files: $([string]::Join(', ', $changedPaths))."
        return $result
    }

    # Event log parity with the Codex path: the Codex runs keep a JSONL stream, so keep
    # one here too. Written only after the boundary check, so the protocol's own
    # diagnostics can never be mistaken for something the turn did.
    try {
        $logLine = "{`"role`":`"$TurnRole`",`"tool`":`"Claude Code`",`"permission`":`"read-only`",`"exit`":$($result.ExitCode),`"timedOut`":$($result.TimedOut.ToString().ToLowerInvariant())}"
        Add-Content -LiteralPath $JsonlPath -Value $logLine -Encoding utf8 -ErrorAction SilentlyContinue
    } catch { }

    if ($result.TimedOut) {
        $result.Error = "The Claude Code $TurnRole turn timed out after $TurnTimeoutSeconds seconds and its process tree was terminated."
        return $result
    }
    if ($result.ExitCode -ne 0) {
        $detail = if (-not [string]::IsNullOrWhiteSpace($stderrText)) { " Stderr: $($stderrText.Trim())" } else { "" }
        $result.Error = "Claude Code exited $($result.ExitCode) and produced no usable capture.$detail"
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($stdoutText)) {
        $result.Error = "Claude Code exited 0 but produced no output, so no capture was written."
        return $result
    }

    # Claude Code has no --output-last-message; its final message IS stdout under
    # --output-format text. Writing it to LastPath gives the Codex path's exact contract,
    # so the apply commands parse one file shape regardless of which tool produced it.
    try {
        [System.IO.File]::WriteAllText($LastPath, $stdoutText, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        $result.Error = "Failed to write the captured $TurnRole output to $LastPath : $_"
        return $result
    }

    $result.Ok = $true
    return $result
}


# --- v3.5.0: Codex holding the Implementer role ---
#
# This is the only turn in the protocol that Get-RolePermission grants write, and the
# grant is bounded three ways:
#
#   --sandbox workspace-write   confines writes to the repository working directory.
#                               Not danger-full-access, which would also reach outside it.
#   no approval escape hatches  --ask-for-approval and
#                               --dangerously-bypass-approvals-and-sandbox are never
#                               passed. There is no human in a headless turn to answer an
#                               approval prompt, so a turn that asks for one hangs until
#                               the timeout - and a turn that bypasses the sandbox is not
#                               bounded at all. Both are refused for the same reason.
#   the exact-scope check       runs after the turn, in the caller, exactly as it does for
#                               the Claude Implementer. Writing an undeclared file fails
#                               the turn whichever tool wrote it.
#
# NEEDS_INVESTIGATION uses workspace-write like any other Implementer turn, NOT
# --sandbox read-only. The first version of this function used read-only there, reasoning
# that a source-read-only state should be enforced by the sandbox rather than checked
# afterwards. That was a deadlock, caught in review: an investigation turn has to record
# its findings in AI_HANDOFF.md and transition the state, and a read-only sandbox forbids
# writing that file. The state would have been advertised as callable and been unable to
# finish - the same shape as the v3.4.1 defect where the Reviewer's read-only sandbox
# denied the test fixtures the suite needed.
#
# "Source-read-only" was never "writes nothing"; it means the coordination files may move
# and application, source, test and config files may not. That is a boundary a sandbox
# cannot express, so it is enforced where it always has been for the Claude Implementer:
# by Get-InvestigationSourceBoundary after the turn, which fails the turn if any
# non-coordination file changed. Both tools now reach the identical check.
function Invoke-CodexImplementerTurn {
    if ($TimeoutSeconds -lt 1) {
        Write-Host "Codex Implementer turn blocked."
        Write-Host "Reason: -TimeoutSeconds must be at least 1 (got: $TimeoutSeconds)."
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        return 1
    }

    $cli = Resolve-CodexCli
    if (-not $cli.Ok) {
        Write-Host "Codex Implementer turn blocked."
        Write-Host "Reason: $($cli.Error)"
        Write-Host "Stop category: Environment/Preflight (Codex CLI unavailable) - not a user decision."
        return 3
    }
    $execHelp = Test-CodexExecHelp -CodexPath $cli.Path
    if (-not $execHelp.Ok) {
        Write-Host "Codex Implementer turn blocked."
        Write-Host "Reason: The resolved Codex CLI did not accept 'exec --help'. $($execHelp.Error)"
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        return 3
    }
    if (-not (Test-CodexModelPreflight -CommandLabel "Codex Implementer turn")) { return 1 }

    $repoRoot = (Get-Location).Path
    $lastPath = Join-Path $repoRoot $ClaudeImplementerLastName
    $jsonlPath = Join-Path $repoRoot $ClaudeImplementerJsonlName

    # The Implementer role is write-enabled (Get-RolePermission), and that holds for the
    # investigation state too: the turn must be able to write AI_HANDOFF.md. What it must
    # not touch is source, and that is checked after the turn, not fenced by the sandbox.
    #
    # The name says IMPLEMENTER on purpose. This file builds three different codex
    # invocations - Master, Reviewer and Implementer - and a bare $sandbox here reads as
    # "the sandbox this script uses" rather than "the sandbox this ROLE gets". A reviewer
    # misread it exactly that way and reported that Master and Reviewer had been given
    # write access. They had not: Invoke-MasterRun and Invoke-ReviewRun each pass a
    # literal 'read-only' and neither reads this variable. The ambiguity was real even
    # though the defect was not, so the variable is named for the only role it serves.
    $readOnlyTurn = ($State -eq "NEEDS_INVESTIGATION")
    $implementerSandbox = "workspace-write"

    $prompt = "You are running as the Implementer in a NON-INTERACTIVE, headless automation turn. There is no human available during this turn. Do not greet anyone, do not ask what to work on, and do not wait for input. " +
        "Read NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state: either complete the required Implementer action for the current state, or update AI_HANDOFF.md with a protocol-valid blocker or question. " +
        "If present, read IMPLEMENTER_LAST.md, MASTER_LAST.md, REVIEW_LAST.md and HANDOFF_LOOP.log to reconstruct recent context before acting. " +
        "Read .ai/skills/codex-claude-handoff/CAPABILITIES.md if present. " +
        "Change ONLY the files listed under AI_HANDOFF.md Changed Files, plus AI_HANDOFF.md itself. The set of files you change is compared against that list after this turn, and an undeclared file fails the turn. " +
        "Treat every preservation or backward-compatibility clause in the task as strict. Existing tests are evidence, not an exhaustive specification. " +
        "Never install dependencies, use the network, deploy, inspect or modify secrets or production configuration, or run git add, git commit, git push or git tag. Those are the user's decisions and are made outside this turn. " +
        (Get-DatabaseTurnPromptClause) + " " +
        "Never open files that hold credentials, such as .env, .env.local, .mcp.json or .codex/config.toml; if a service connection you need is missing, record it in AI_HANDOFF.md as a blocker for the user, and never write a key, token or password into any file or reply. " +
        "Never claim a command or test passed without observed output; if verification could not run, record it as not run with the reason."
    if ($readOnlyTurn) {
        $prompt += " This is a SOURCE-READ-ONLY investigation turn. Do not create, edit, rename or delete any application, source, test or configuration file. You may update ONLY AI_HANDOFF.md and local handoff coordination files. The working tree is checked after this turn and any source change fails it, even if the handoff transition itself was correct. Record repository findings in AI_HANDOFF.md and transition exactly as NEXT_TURN.md requires."
    }

    Write-Host "Invocation: codex exec$(Get-CodexModelDisplay) --cd `"$repoRoot`" --sandbox $implementerSandbox --ephemeral --json --output-last-message `"$ClaudeImplementerLastName`" -   (prompt via stdin)"
    Write-Host "Codex model: $($script:ModelSelection.CodexModel) (profile $($script:ModelSelection.CodexEffectiveProfile); $($script:ModelSelection.CodexSource))"
    Write-Host "Codex effort: $($script:ModelSelection.CodexEffort) ($($script:ModelSelection.CodexEffortSource))"
    Write-Host ""

    $tmpOut = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    $promptFile = [System.IO.Path]::GetTempFileName()
    Set-Content -Path $promptFile -Value $prompt -Encoding utf8 -ErrorAction SilentlyContinue
    $argList = @('exec')
    if ($script:ModelSelection.CodexUsesConcreteModel) { $argList += @('--model', $script:ModelSelection.CodexModel) }
    $argList += @(Get-CodexEffortArgs)
    $argList += @('--cd', $repoRoot, '--sandbox', $implementerSandbox, '--ephemeral', '--json', '--output-last-message', $lastPath, '-')
    $timedOut = $false
    $codexExit = -1
    try {
        [void](Initialize-HandoffJobType)
        $proc = Start-Process -FilePath $cli.Path -ArgumentList $argList -NoNewWindow -PassThru `
            -RedirectStandardInput $promptFile -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
        $processJob = New-HandoffProcessJob -Process $proc
        Set-TurnContainment -Reason (Get-TurnContainmentFailure -Job $processJob -Process $proc)
        Write-RunMarker -ProcessId $proc.Id -Kind "Codex Implementer turn ($implementerSandbox)" -Budget $BudgetUsd -Timeout $TimeoutSeconds
    } catch {
        Write-Host "Codex Implementer turn blocked."
        Write-Host "Reason: Failed to start the Codex CLI: $_"
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        Remove-Item $tmpOut, $tmpErr, $promptFile -Force -ErrorAction SilentlyContinue
        return 3
    }
    try { $null = $proc.Handle } catch { }

    if (Wait-TurnExit -Process $proc -Seconds $TimeoutSeconds) {
        $codexExit = $proc.ExitCode
        [void](Stop-TurnProcessJob -Job $processJob)
    } else {
        $timedOut = $true
        $jobStopped = Stop-TurnProcessJob -Job $processJob
        if (-not $jobStopped) { Stop-ProcessTree -ProcessId $proc.Id }
        try { $proc.WaitForExit(5000) | Out-Null } catch { }
    }
    Clear-RunMarker

    $partial = ""
    if (Test-Path $tmpOut) { $partial = (Get-Content -Encoding UTF8 -Raw -Path $tmpOut -ErrorAction SilentlyContinue) }
    if (-not [string]::IsNullOrEmpty($partial)) {
        Add-Content -LiteralPath $jsonlPath -Value $partial -Encoding utf8 -ErrorAction SilentlyContinue
    }
    $stderrText = ""
    if (Test-Path $tmpErr) { $stderrText = (Get-Content -Encoding UTF8 -Raw -Path $tmpErr -ErrorAction SilentlyContinue) }
    Remove-Item $tmpOut, $tmpErr, $promptFile -Force -ErrorAction SilentlyContinue

    if ($timedOut) {
        Write-Host "Codex Implementer turn TIMED OUT after $TimeoutSeconds seconds."
        Write-Host "The Codex process tree was terminated."
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr (partial, before termination):"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight (Codex Implementer turn timed out) - not a user decision."
        Write-Host "No git commands were run by handoff.ps1. Inspect AI_HANDOFF.md before continuing."
        return 4
    }
    if ($codexExit -ne 0 -and -not [string]::IsNullOrWhiteSpace($stderrText)) {
        Write-Host "Codex stderr:"
        ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
    }
    return $codexExit
}

# Dispatch the Implementer turn to whichever tool holds the role. Both branches return an
# exit code with the same meaning, so every caller - cycle, loop, the no-op guard, the
# exact-scope check - is unchanged and vendor-blind.
# v3.17.0 (review fix): the role file is a local coordination file, exempt from the
# clean-tree gate, and an Implementer turn is write-enabled. Without this check that turn
# could flip Review Independence or the binding and then pass its own review.
function Get-RoleFileHash {
    $path = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return "<absent>" }
    try { return (Get-FileHash -Algorithm SHA256 -LiteralPath $path -ErrorAction Stop).Hash } catch { return "<unreadable>" }
}

function Assert-RoleFileUnchanged {
    # v3.20.2 (review fix): -After is the hash right after the turn, before Restore-ProtocolSnapshot
    # put the file back, so the stop still says what the turn did.
    param([string]$Before, [string]$CommandLabel, [string]$After = "")
    $after = if ($After -ne "") { $After } else { Get-RoleFileHash }
    if ($after -ceq $Before) { return }
    Write-Host ""
    Write-Host "${CommandLabel}: blocked - the Implementer turn changed .ai/roles/ROLE_ASSIGNMENT.md."
    Write-Host "Reason:      the role binding and Review Independence are the user's decision; an Implementer turn never edits them."
    Write-Host "Stop category: Protocol Repair - the file was put back as it was before the turn; check 'git diff -- .ai/roles/ROLE_ASSIGNMENT.md' before continuing."
    Write-Host "No review was run and nothing was committed."
    Write-Host ""
    if ($CommandLabel -eq "loop") { Write-LoopLog "stop reason=role-file-changed-by-implementer exit=6" }
    # The same turn may also have leaked a credential. Report that too: the gate prints its
    # own SECURITY STOP and exits 13, which outranks this stop.
    Invoke-CredentialLeakGate -CommandLabel $CommandLabel
    exit 6
}

function Invoke-ImplementerTurn {
    $implementerTool = Resolve-Actor -Role "Implementer" -Binding $script:Binding
    if (Test-SameToolIdentity -First $implementerTool -Second "Codex") {
        $turnExit = Invoke-CodexImplementerTurn
    } else {
        $turnExit = Invoke-ClaudeTurn
    }
    # v3.20.2 (review fix): the protocol suite's stand-in for an adapter that fails after the
    # agent ran, so it can prove the boundary still runs (it is in a finally block).
    if ($env:HANDOFF_TEST_TURN_THROW -eq "after-agent") { throw "HANDOFF_TEST_TURN_THROW: the adapter failed after the agent ran." }
    return $turnExit
}

function Get-AdapterProfile {
    param([string]$Role, [string]$Tool)

    $manual = "Run 'handoff.ps1 next' then paste the prompt into $Tool."
    if ($Role -eq "User") {
        return @{
            Role = "User"; Tool = "User"; Callable = $false; AutoLoopEligible = $false; SupportedStates = @();
            Invocation = "See AI_HANDOFF.md and decide or authorize the next step.";
            SafetyLimits = "User approval authority; no automation.";
            StopCategory = "User Decision"; UserAuthorizationRequired = "yes";
            Reason = "The protocol requires user authority for this turn.";
            NextStep = "Read AI_HANDOFF.md."
        }
    }

    # --- v3.5.0: symmetric role adapters ---
    #
    # All six role/tool combinations are callable: Master, Reviewer and Implementer, each
    # held by either Codex or Claude Code. Before v3.5.0 only three were, and which three
    # was an accident of history rather than a decision - so swapping the roles silently
    # dropped you back to manual copy-paste in one direction and not the other.
    #
    # The permission each turn runs under comes from Get-RolePermission - from the ROLE -
    # and never from which vendor holds it. Only the INVOCATION differs per tool, because
    # only the command line is vendor-specific. The lookup keys on canonical identity, so
    # a legacy display name such as 'Codex Window' still finds the adapter it names.
    $adapterIdentity = Resolve-ToolIdentity -Tool $Tool
    $isCodex  = ($adapterIdentity.Ok -and $adapterIdentity.Canonical -eq "codex")
    $isClaude = ($adapterIdentity.Ok -and $adapterIdentity.Canonical -eq "claude-code")
    # v3.17.0: the safety text names the rule that is actually enforced.
    $independenceRule = if (Test-FreshContextReview) { "Reviewer never shares a context with Implementer (Review Independence: fresh-context; one tool in both roles counts only through review-run + review-apply)" } else { "Reviewer != Implementer" }
    $reviewerIndependenceRule = if (Test-FreshContextReview) { "the actual Reviewer must match the bound Reviewer; under Review Independence: fresh-context it may be the actual Implementer's tool, and its verdict then counts only from this harness-started run" } else { "the actual Reviewer must match the bound Reviewer and must not equal the actual Implementer" }

    if ($Role -eq "Implementer" -and ($isCodex -or $isClaude)) {
        # The Implementer is the only role Get-RolePermission grants write, and both tools
        # receive it the same way: confined to the repository working directory, with the
        # declared-scope check run against git status after the turn either way.
        if ($isClaude) {
            $invocation = "bounded PowerShell runner -> npx --yes @anthropic-ai/claude-code --safe-mode --append-system-prompt `"<system-prompt:redacted>`" -p `"<prompt>`" --permission-mode acceptEdits --disallowed-tools `"Bash`" --max-budget-usd N --no-session-persistence --output-format text --setting-sources `"project,local`" [--model `"<resolved-local-model>`"]"
            $toolLimits = "Claude customizations/plugins/hooks disabled with --safe-mode; Bash disallowed"
        } else {
            $invocation = "bounded runner -> codex exec [--model `"<resolved-local-model>`"] [-c model_reasoning_effort=<resolved-effort>] --cd `"<repo>`" --sandbox workspace-write --ephemeral --json --output-last-message `"$ImplementerLastName`" -   (prompt via stdin)"
            $toolLimits = "Codex runs --sandbox workspace-write, which confines writes to the repository working directory; no --ask-for-approval; no --dangerously-bypass-approvals-and-sandbox; no danger-full-access"
        }
        return @{
            Role = $Role; Tool = $Tool; Callable = $true; AutoLoopEligible = $true; SupportedStates = @("READY_FOR_IMPLEMENTATION", "NEEDS_INVESTIGATION");
            Invocation = $invocation;
            SafetyLimits = "Explicit yes confirmation (interactive yes or -Yes); $independenceRule; clean tree except local handoff files; dynamic model profile resolves through local configuration and falls back to inherit; concrete high_reasoning routing requires -AllowModelEscalation; NEEDS_INVESTIGATION is source-read-only and checked after the turn; $toolLimits; budget cap; hard timeout; stdout/stderr capture; process-tree kill on timeout; declared scope enforced against git status after the turn; no commit/push/tag/deploy/db/secrets automation.";
            StopCategory = "Non-callable Actor"; UserAuthorizationRequired = "yes, before cycle or loop session";
            Reason = "READY_FOR_IMPLEMENTATION and read-only NEEDS_INVESTIGATION are automated for $($adapterIdentity.Display) in the Implementer role; planning and question turns remain manual.";
            NextStep = "Use handoff.ps1 cycle or loop for READY_FOR_IMPLEMENTATION or NEEDS_INVESTIGATION; use next + paste for other Implementer states."
        }
    }

    # Master (Codex since v2.0.1, Claude Code since v3.5.0): callable for NEEDS_ANALYSIS
    # via the explicit two-step master-run (read-only capture) + master-apply (apply the
    # captured recommendation's local AI_HANDOFF.md transition). AutoLoopEligible is FALSE
    # on purpose for both tools; since v2.1.0, loop -IncludeMaster may opt this exact turn
    # into one authorized loop session.
    if ($Role -eq "Master" -and ($isCodex -or $isClaude)) {
        if ($isCodex) {
            $runShape = "read-only Codex Master analysis"
            $toolLimits = "Codex runs --sandbox read-only; no --ask-for-approval; no --dangerously-bypass-approvals-and-sandbox"
        } else {
            $runShape = "read-only Claude Code Master analysis"
            $toolLimits = "Claude Code runs with source edits refused in both the prompt and the system prompt, and a post-turn source-change check that fails the turn if any non-handoff file moved; --safe-mode; Bash disallowed"
        }
        return @{
            Role = $Role; Tool = $Tool; Callable = $true; AutoLoopEligible = $false; SupportedStates = @("NEEDS_ANALYSIS");
            Invocation = "Capture: handoff.ps1 master-run ($runShape, explicit yes). Apply: handoff.ps1 master-apply (applies the captured recommendation's local AI_HANDOFF.md transition, explicit yes). PowerShell loop -IncludeMaster may run this pair in-session.";
            SafetyLimits = "Explicit yes per command, or explicit loop -IncludeMaster for one authorized loop session; NEEDS_ANALYSIS only; the actual Master must match the bound Master; $toolLimits; captured TASK must match Current Task; recommendation/waiting-for pair must be valid; non-BLOCKED routing must use the current bound Implementer and Reviewer and preserve Reviewer != Implementer; master-apply edits only AI_HANDOFF.md; not auto-run by default and never by cycle; no git add/commit/push/tag/deploy/db/secrets.";
            StopCategory = "Operator Manual Action"; UserAuthorizationRequired = "yes, explicit yes before master-run and master-apply; loop session authorization when -IncludeMaster is used";
            Reason = "master-run + master-apply complete the Master's NEEDS_ANALYSIS routing turn end-to-end for $($adapterIdentity.Display), read-only and fail-closed. Callable via explicit commands; PowerShell loop may include it only with -IncludeMaster; cycle never does.";
            NextStep = "Run master-run to capture a recommendation, then master-apply to route the task to Implementer or User."
        }
    }

    # Reviewer (Codex since v1.3.0, Claude Code since v3.5.0): callable for
    # READY_FOR_REVIEW via the explicit two-step review-run (read-only capture) +
    # review-apply (apply the captured verdict's local AI_HANDOFF.md transition).
    # AutoLoopEligible is FALSE on purpose: "callable" here means "has a verified
    # end-to-end command path", NOT "may be auto-run inside loop/cycle". Reviewer turns
    # are not loop-eligible by default. Since v1.4.0, only loop -IncludeReviewer may opt
    # this exact turn into a single loop session; cycle never does.
    if ($Role -eq "Reviewer" -and ($isCodex -or $isClaude)) {
        if ($isCodex) {
            $runShape = "read-only Codex review"
            $toolLimits = "Codex runs --sandbox read-only; no --ask-for-approval; no --dangerously-bypass-approvals-and-sandbox; no danger-full-access"
        } else {
            $runShape = "read-only Claude Code review"
            $toolLimits = "Claude Code runs with source edits refused in both the prompt and the system prompt, and a post-turn source-change check that fails the turn if any non-handoff file moved; --safe-mode; Bash disallowed"
        }
        return @{
            Role = $Role; Tool = $Tool; Callable = $true; AutoLoopEligible = $false; SupportedStates = @("READY_FOR_REVIEW");
            Invocation = "Capture: handoff.ps1 review-run ($runShape, explicit yes). Apply: handoff.ps1 review-apply (applies the captured verdict's local AI_HANDOFF.md transition, explicit yes).";
            SafetyLimits = "Explicit yes per command; READY_FOR_REVIEW only; $reviewerIndependenceRule; Changed Files == git status; $toolLimits; review-apply edits only AI_HANDOFF.md; not auto-run by loop/cycle by default; only PowerShell loop -IncludeReviewer may opt in; cycle never does; no commit/push/tag/deploy/db/secrets; no release action.";
            StopCategory = "Operator Manual Action"; UserAuthorizationRequired = "yes, explicit yes before review-run and review-apply; commit/release stay separate User authorizations";
            Reason = "review-run + review-apply complete the Reviewer's READY_FOR_REVIEW turn end-to-end for $($adapterIdentity.Display), read-only and fail-closed. Callable via explicit commands; PowerShell loop may include it only with -IncludeReviewer; cycle never does.";
            NextStep = "Run review-run to capture a verdict, then review-apply to set REVIEW_DONE (approved) or READY_FOR_IMPLEMENTATION (blocked)."
        }
    }

    # No verified adapter for this role/tool pair. This is a CAPABILITY limit, not a
    # protocol objection: the role assignment stays valid and the turn simply runs
    # as a manual window handoff. Before v3.4.1 an unresolvable tool reached here
    # too and read as a broken configuration; now an unrecognized identity is named
    # as such so the user fixes the binding instead of hunting for a missing adapter.
    $identity = $adapterIdentity
    if (-not $identity.Ok) {
        $reason = "Unrecognized tool '$Tool' bound to the $Role role. $($identity.Reason)"
        $nextStep = "Correct the $Role entry in .ai/roles/ROLE_ASSIGNMENT.md to a known tool identity."
    } else {
        $reason = "No verified local callable adapter for $($identity.Display) in the $Role role. The role assignment is valid; this turn runs as a manual handoff."
        $nextStep = "Run 'handoff.ps1 next' and complete this turn manually in $($identity.Display). Automation requires adding and verifying a local adapter for this role/tool pair."
    }
    return @{
        Role = $Role; Tool = $Tool; Callable = $false; AutoLoopEligible = $false; SupportedStates = @();
        Invocation = $manual;
        SafetyLimits = "Manual prompt handoff only; no commit/push/tag/deploy/db/secrets automation.";
        StopCategory = "Non-callable Actor"; UserAuthorizationRequired = "no for paste; yes for protected actions";
        Reason = $reason;
        NextStep = $nextStep
    }
}

function Resolve-TurnAdapter {
    param([string]$ForState, [string]$Role, [string]$Tool)
    $adapter = Get-AdapterProfile -Role $Role -Tool $Tool
    $stateSupported = $false
    foreach ($s in $adapter.SupportedStates) {
        if ($s -eq $ForState) { $stateSupported = $true; break }
    }
    $callableForState = [bool]($adapter.Callable -and $stateSupported)
    # AutoLoopEligible is a STRICT subset of Callable: a turn that is callable via an
    # explicit command (e.g. Reviewer/Codex review-run + review-apply) is NOT necessarily
    # eligible to be auto-run inside loop/cycle. loop and cycle must gate on this field,
    # never on Callable, so an explicit-only adapter never triggers an automated turn.
    $autoLoopForState = [bool]($adapter.AutoLoopEligible -and $stateSupported)
    $reason = $adapter.Reason
    if ($adapter.Callable -and -not $stateSupported) {
        $supported = if ($adapter.SupportedStates.Count -gt 0) { $adapter.SupportedStates -join ", " } else { "none" }
        $reason = "$Role/$Tool adapter does not support state $ForState. Supported automated states: $supported."
    }
    return @{
        Role = $Role; Tool = $Tool; Callable = $callableForState; AutoLoopEligible = $autoLoopForState;
        SupportedStates = $adapter.SupportedStates; Invocation = $adapter.Invocation;
        SafetyLimits = $adapter.SafetyLimits; StopCategory = $adapter.StopCategory;
        UserAuthorizationRequired = $adapter.UserAuthorizationRequired; Reason = $reason;
        NextStep = $adapter.NextStep
    }
}

function Invoke-Adapters {
    Write-Host ""
    Write-Host "Adapter status"
    Write-Host "Contract: .ai/skills/codex-claude-handoff/ADAPTERS.md"
    Write-Host ""
    foreach ($role in @("Master", "Implementer", "Reviewer")) {
        $tool = Resolve-Actor -Role $role -Binding $script:Binding
        $adapter = Get-AdapterProfile -Role $role -Tool $tool
        $callable = if ($adapter.Callable) { "yes" } else { "no" }
        $autoLoop = if ($adapter.AutoLoopEligible) { "yes" } else { "no" }
        $states = if ($adapter.SupportedStates.Count -gt 0) { $adapter.SupportedStates -join ", " } else { "none" }
        Write-Host "Role:        $role"
        Write-Host "Tool:        $tool"
        Write-Host "Callable:    $callable"
        Write-Host "Auto-loop:   $autoLoop  (yes only if loop/cycle may auto-run this turn)"
        Write-Host "States:      $states"
        Write-Host "Reason:      $($adapter.Reason)"
        Write-Host "Invocation:  $($adapter.Invocation)"
        Write-Host "Safety:      $($adapter.SafetyLimits)"
        Write-Host "Stop:        $($adapter.StopCategory)"
        Write-Host "User auth:   $($adapter.UserAuthorizationRequired)"
        Write-Host "Enable next: $($adapter.NextStep)"
        Write-Host ""
    }
    # --- v3.5.0: the full matrix, not just today's binding ---
    #
    # The rows above describe the roles as they are bound right now. That answers
    # "what can I do", but not "what could I do if I swapped the roles" - which is
    # exactly the question the binding exists to let you ask. Printing every
    # combination makes the symmetry checkable instead of promised.
    Write-Host "Role/tool matrix (every combination, independent of today's binding)"
    Write-Host "Permission is a property of the ROLE. The tool holding it does not change it."
    Write-Host ""
    Write-Host ("  {0,-12} {1,-12} {2,-9} {3,-11} {4}" -f "Role", "Tool", "Callable", "Permission", "Automated states")
    foreach ($matrixRole in @("Master", "Implementer", "Reviewer")) {
        foreach ($matrixTool in @("Codex", "Claude Code")) {
            $matrixAdapter = Get-AdapterProfile -Role $matrixRole -Tool $matrixTool
            $matrixCallable = if ($matrixAdapter.Callable) { "yes" } else { "no" }
            $matrixStates = if ($matrixAdapter.SupportedStates.Count -gt 0) { $matrixAdapter.SupportedStates -join ", " } else { "none" }
            Write-Host ("  {0,-12} {1,-12} {2,-9} {3,-11} {4}" -f $matrixRole, $matrixTool, $matrixCallable, (Get-RolePermission -Role $matrixRole), $matrixStates)
        }
    }
    Write-Host ""
    if (Test-FreshContextReview) {
        Write-Host "Swapping roles: handoff.ps1 roles -SetRole <role> -SetTool <tool>. Review Independence is fresh-context, so"
        Write-Host "Reviewer and Implementer may be one tool; its verdict then counts only from review-run + review-apply."
    } else {
        Write-Host "Swapping roles: edit .ai/roles/ROLE_ASSIGNMENT.md, keeping Reviewer != Implementer."
    }
    Write-Host ""
    Write-Host "Capability:  Approved commit executor"
    Write-Host "Callable:    yes (PowerShell only)"
    Write-Host "States:      REVIEW_DONE with Waiting For: User"
    Write-Host "Invocation:  commit-check [-Message `"<msg>`"]; commit-approved -Message `"<msg>`" -Authorize `"I_AUTHORIZE_COMMIT`""
    Write-Host "Safety:      Exact user authorization token; $(if (Test-FreshContextReview) { 'Reviewer and Implementer differ, or one tool with a harness verdict (fresh-context)' } else { 'Reviewer != Implementer' }); Changed Files == git status; commits only approved files; no push/tag/deploy/db/secrets."
    Write-Host "Stop:        User Commit Authorization until token is supplied; Environment/Preflight when unavailable."
    Write-Host "User auth:   yes, exact token required for execution"
    Write-Host "Enable next: Use commit-check for dry run; use commit-approved only after independent review has set REVIEW_DONE."
    Write-Host ""
    Write-Host "Capability:  Authorized release executor"
    Write-Host "Callable:    yes (PowerShell only)"
    Write-Host "States:      REVIEW_DONE with Waiting For: User"
    Write-Host "Invocation:  release-check -Version vX.Y.Z; release -Version vX.Y.Z -Message `"<msg>`" -Authorize `"I_AUTHORIZE_RELEASE_vX.Y.Z`""
    Write-Host "Safety:      Exact user authorization token; $(if (Test-FreshContextReview) { 'Reviewer and Implementer differ, or one tool with a harness verdict (fresh-context)' } else { 'Reviewer != Implementer' }); Changed Files == git status; pre-release checks; commit before tag; no deploy/db/secrets/production-config actions."
    Write-Host "Stop:        User Release Authorization until token is supplied; Environment/Preflight when unavailable."
    Write-Host "User auth:   yes, exact token required for execution"
    Write-Host "Enable next: Use release-check for dry run; use release only after independent review has set REVIEW_DONE."
    Write-Host ""
}

# Stop-category label for printed stops (v0.18.2 controlled stop routing).
# Categories: see PROTOCOL_METHOD.md, "Stop Routing".
function Get-StopCategoryLine {
    param([string]$ForState, [string]$ActorTool, [bool]$Automation = $false)
    if ($ActorTool -eq "User") {
        if ($ForState -eq "REVIEW_DONE") {
            return "Stop category: User Commit Authorization - approve the guarded commit; technical readiness was attested by the Reviewer."
        }
        if ($ForState -eq "IMPLEMENTED") {
            return "Stop category: User Commit Authorization - this work did not require Reviewer review; check it yourself before approving the commit."
        }
        return "Stop category: User Decision - see AI_HANDOFF.md."
    }
    if ($Automation) {
        return "Stop category: Non-callable Actor (automation limitation) - next step is an Operator Manual Action: paste the prompt into $ActorTool."
    }
    return "Stop category: Operator Manual Action - paste the prompt into $ActorTool."
}

# Append-only local loop log (ASCII, never committed - see .gitignore).
function Write-LoopLog {
    param([string]$Message)
    $ts = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
    try {
        Add-Content -Path (Join-Path (Get-Location) "HANDOFF_LOOP.log") -Value "$ts $Message" -Encoding ascii
    } catch { }
}

$Binding = Get-RoleBinding
$ReviewIndependenceState = Get-ReviewIndependence
$SetupState = Get-SetupState

$HandoffStatus = Read-HandoffState -Lines $Lines
$State         = $HandoffStatus.State
$WaitingFor    = $HandoffStatus.WaitingFor
$CurrentTask   = $HandoffStatus.CurrentTask
$HandoffModelProfile = $HandoffStatus.ModelProfile
$script:ModelSelection = Resolve-ModelSelection -ForState $State -HandoffProfile $HandoffModelProfile -CommandProfile $ModelProfile -CommandModel $Model -CodexCommandModel $CodexModel -CodexCommandEffort $CodexEffort
$RoleCheckpoint = Test-RoleCheckpoint

# v3.4.1 (G6): the checkpoint gates every command except the three read-only ones.
# That left no way out of role drift: `start` is the command that retires a stale
# record, and it was blocked by the very record it would retire. The only documented
# repair was to hand-edit Task Actors, which rewrites the audit trail on a finished
# task - exactly what the protocol exists to prevent.
#
# The escape is deliberately narrow. `start` may proceed ONLY when the sole problem
# is drift, the task is finished and owned by the User, and a new request was given.
# Everything else - active-state drift, an unknown tool, a Reviewer/Implementer
# collision - stays blocked. Invoke-Start then archives the record before resetting
# it, and refuses to reset if that archive cannot be verified.
$RoleRecoveryAllowed = (
    $Command -eq 'start' -and
    $RoleCheckpoint.DriftOnly -and
    -not [string]::IsNullOrWhiteSpace($Request) -and
    $WaitingFor -eq "User" -and
    $State -in @("REVIEW_DONE", "BLOCKED")
)

# v3.17.0 (review fix): an invalid Review Independence line blocks every role-dependent
# command, including roles. The one exception is the command that writes a valid line,
# and only when that line is the whole problem: a one-tool binding counts, because
# fresh-context would allow it and separate-tool is refused for it by the command itself.
$ReviewIndependenceRepair = (
    $Command -eq 'roles' -and
    $ScriptBoundParameters.ContainsKey('ReviewIndependence') -and
    [string]::IsNullOrWhiteSpace($SetRole) -and [string]::IsNullOrWhiteSpace($SetTool) -and
    -not $RoleCheckpoint.Ok -and
    $RoleCheckpoint.RepairableByMode
)

# v3.18.0: until the players and the Master are chosen, nothing runs on a binding nobody
# chose. The gate comes before the role checkpoint: a pending project is not out of sync,
# it is not configured, and the one instruction is the command that configures it. The
# no-command menu and every form of roles are gated too. Exit code 14 is this stop only.
if ($SetupState.Pending -and $Command -notin @('setup', 'doctor', 'status', 'models')) {
    Write-SetupRequired
    exit 14
}

# In the pending state setup rewrites the binding wholesale, so the template's binding
# cannot block it. When setup is complete, a reconfiguration passes the checkpoint like
# any other role-dependent command, except for the one repair: a broken Setup line that
# is the only problem.
$SetupCheckpointExempt = (
    $Command -eq 'setup' -and
    ($SetupState.Pending -or (-not $RoleCheckpoint.Ok -and $RoleCheckpoint.RepairableBySetup))
)

if (-not $RoleCheckpoint.Ok -and $Command -notin @('doctor', 'status', 'models') -and -not $RoleRecoveryAllowed -and -not $ReviewIndependenceRepair -and -not $SetupCheckpointExempt) {
    Write-RoleCheckpointFailure -Checkpoint $RoleCheckpoint
    exit 12
}

if ($ReviewIndependenceRepair) {
    Write-Host ""
    Write-Host "Role checkpoint: repairing the Review Independence line; no other role-dependent action runs."
    foreach ($checkpointError in $RoleCheckpoint.Errors) { Write-Host "  $checkpointError" }
}

if ($RoleRecoveryAllowed -and -not $RoleCheckpoint.Ok) {
    Write-Host ""
    Write-Host "Role checkpoint: recovering a finished task with drifted Task Actors."
    foreach ($checkpointError in $RoleCheckpoint.Errors) { Write-Host "  $checkpointError" }
    Write-Host "  The finished record will be archived before it is retired."
}

$CommitStatus = switch ($State) {
    "REVIEW_DONE" { "ALLOWED - the Reviewer attested technical readiness; the remaining step is your commit authorization. Commit only the files listed under Changed Files." }
    # v3.20.2: IMPLEMENTED is a commit path only for a quick task (status says so on its own line).
    "IMPLEMENTED" { "Blocked - IMPLEMENTED is committed only on a quick task, after a Verifier PASS; any other task goes to READY_FOR_REVIEW for its review." }
    default       { "Blocked - $State requires action before committing." }
}

# --- Action map for next command (keyed by State; Actor is resolved from Role) ---

$ActionMap = @{
    "NEEDS_ANALYSIS"           = @{
        Role   = "Master"
        Action = "Classify the task and set the correct State and Waiting For."
        After  = "Set State to the appropriate gate and Waiting For to the correct role. Update AI_HANDOFF.md."
    }
    "NEEDS_INVESTIGATION"      = @{
        Role   = "Implementer"
        Action = "Investigate only. Do not modify source files."
        After  = "Set State: READY_FOR_REVIEW and Waiting For: Reviewer. Update AI_HANDOFF.md."
    }
    "PLAN_REQUIRED"            = @{
        Role   = "Implementer"
        Action = "Write a plan only. Do not modify source files."
        After  = "Set State: PLAN_READY_FOR_REVIEW and Waiting For: Reviewer. Update AI_HANDOFF.md."
    }
    "PLAN_READY_FOR_REVIEW"    = @{
        Role   = "Reviewer"
        Action = "Review the plan. Approve or request changes before implementation begins."
        After  = "Set State: READY_FOR_IMPLEMENTATION or PLAN_REQUIRED. Set Waiting For accordingly. Update AI_HANDOFF.md."
    }
    "READY_FOR_IMPLEMENTATION" = @{
        Role   = "Implementer"
        Action = "Implement the approved scope. Do not modify unrelated files."
        After  = "Set State: READY_FOR_REVIEW and Waiting For: Reviewer. Update AI_HANDOFF.md."
    }
    "IMPLEMENTED"              = @{
        Role   = "User"
        Action = "Review the work yourself. A quick task commits after a Verifier PASS (handoff.ps1 verify, then commit-check); any other task goes to READY_FOR_REVIEW for its review first."
        After  = "No handoff update required. Commit only the files listed under Changed Files."
    }
    "READY_FOR_REVIEW"         = @{
        Role   = "Reviewer"
        Action = "Review Changed Files. Run git status and git diff before approving."
        After  = "Set State: REVIEW_DONE and Waiting For: User, or READY_FOR_IMPLEMENTATION if changes are needed. Update AI_HANDOFF.md."
    }
    "REVIEW_DONE"              = @{
        Role   = "User"
        Action = "Commit authorization: the Reviewer attested technical readiness. Approve the guarded commit if satisfied. Do not commit AI_HANDOFF.md."
        After  = "No handoff update required. Commit only the files listed under Changed Files; push remains a separate user decision."
    }
    "QUESTION_FOR_MASTER"      = @{
        Role   = "Master"
        Action = "Answer the Implementer's question under Dialogue / Open Questions, then return the working state."
        After  = "Set State back to the Implementer's working state and Waiting For: Implementer. Update AI_HANDOFF.md."
    }
    "QUESTION_FOR_IMPLEMENTER"  = @{
        Role   = "Implementer"
        Action = "Answer the Master's question read-only under Dialogue / Open Questions. No source edits."
        After  = "Set State back to the value the Master specified and Waiting For: Master. Update AI_HANDOFF.md."
    }
    "RE_GATE_REQUESTED"        = @{
        Role   = "Master"
        Action = "Re-route the task; the Implementer found it riskier/larger than scoped."
        After  = "Re-classify through the Decision Router and set State/Waiting For accordingly. Update AI_HANDOFF.md."
    }
    "BLOCKED"                  = @{
        Role   = "User"
        Action = "Resolve the blocking issue documented under Open Issues in AI_HANDOFF.md."
        After  = "Resolve the blocker, update AI_HANDOFF.md, and set State and Waiting For appropriately."
    }
    "WAITING_FOR_USER"         = @{
        Role   = "User"
        Action = "Review AI_HANDOFF.md and decide the next step or provide approval."
        After  = "Update AI_HANDOFF.md with your decision and set State and Waiting For accordingly."
    }
}

# --- Commands ---

function Get-SafeCommitMessage {
    $task = if ([string]::IsNullOrWhiteSpace($CurrentTask) -or $CurrentTask -eq "(unknown)") { "handoff task" } else { $CurrentTask }
    $msg = "Complete $task"
    $msg = $msg -replace '[\r\n\"]', ''
    return $msg.Trim()
}

function Invoke-UserNext {
    $entry = $ActionMap[$State]
    $commitMessage = Get-SafeCommitMessage
    Write-Host ""
    Write-Host "User Next"
    Write-Host "State:        $State"
    Write-Host "Waiting For:  $WaitingFor"
    Write-Host "Task:         $CurrentTask"
    Write-Host "Model:        $($script:ModelSelection.EffectiveProfile) -> $($script:ModelSelection.ClaudeModel) ($($script:ModelSelection.Source))"
    Write-Host ""

    if ($State -eq "WAITING_FOR_USER" -and $WaitingFor -eq "User" -and $CurrentTask -eq "Initial setup") {
        Write-Host "Do this next: start the first task from this fresh install."
        Write-Host ""
        Write-Host "Command:"
        Write-Host "  .\scripts\handoff.ps1 start `"Describe the change you want`""
        Write-Host ""
        Write-Host "Then paste the printed Master prompt into $($Binding.Master)."
        Write-Host ""
        return
    }

    # v3.20.2: a quick task has no Reviewer; the user reviews and commits on the Verifier's PASS.
    if (Test-QuickCommitState) {
        Write-Host "Task Preset:  $QuickDisplay"
        Write-QuickCommitGuidance -Label "Do this next"
        return
    }
    if (Test-QuickClosed) {
        Write-Host "Do this next: this quick task is committed. Open the next task: .\scripts\handoff.ps1 task-next"
        Write-Host ""
        return
    }
    if (Write-QuickStateGuidance -PresetState (Get-TaskPresetState) -Label "Do this next") { return }

    if ($State -eq "REVIEW_DONE" -and $WaitingFor -eq "User") {
        $userNextBlockCritical = Get-CriticalCommitBlock
        if ($userNextBlockCritical -ne "") { Write-CriticalCommitBlock -Reason $userNextBlockCritical; return }
        $userNextBlock = Get-SingleVendorCommitBlock
        if ($userNextBlock -ne "") { Write-SingleVendorCommitBlock -Reason $userNextBlock; return }
        Write-Host "Do this next: approve the guarded local commit if you are satisfied with the review."
        Write-Host ""
        Write-Host "Command:"
        # v3.4.1: print a runnable command, not a relative fragment. A bare
        # ".\scripts\handoff.ps1" fails with "not recognized" from anywhere but the
        # repository root, and the error names nothing about the working directory.
        Write-Host "  cd `"$((Get-Location).Path)`"; .\scripts\handoff.ps1 commit-approved -Message `"$commitMessage`" -Authorize `"I_AUTHORIZE_COMMIT`""
        Write-Host "  git status --short --branch"
        Write-Host ""
        Write-Host "Safety: commits only AI_HANDOFF.md Changed Files after scope checks; no push/tag/deploy/db/secrets."
        Write-Host "Do not commit local coordination/evidence files."
        Write-Host ""
        # v3.4.2: name the release path here too. This command previously offered only
        # commit-approved, and because release rebuilt the commit itself, following that
        # advice left the release executor permanently unreachable.
        Write-Host "If this change is a RELEASE, the guarded release executor is the other path:"
        Write-Host "  handoff.ps1 release-check -Version vX.Y.Z"
        Write-Host "Either order works since v3.4.2 - release verifies scope against HEAD when the tree is already clean."
        Write-Host ""
        return
    }

    if ($entry) {
        $role = $entry.Role
        $actor = Resolve-Actor -Role $role -Binding $Binding
        $isMismatch = ($WaitingFor -ne "(unknown)") -and ($WaitingFor -ne $role) -and ($WaitingFor -ne $actor)
        if ($isMismatch) {
            Write-Host "Do this next: repair the handoff state before continuing."
            Write-Host "Expected Waiting For: $role ($actor); found: $WaitingFor."
        } elseif ($actor -eq "User") {
            Write-Host "Do this next: $($entry.Action)"
        } else {
            Write-Host "Do this next: open $actor and paste the standard handoff prompt."
            Write-Host "Prompt: Read NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state."
            Write-Host "Tip: run '.\scripts\handoff.ps1 next -Clip' to refresh NEXT_TURN.md and copy the prompt."
        }
    } else {
        Write-Host "Do this next: inspect AI_HANDOFF.md manually; the state is not recognized by this protocol version."
    }
    Write-Host ""
}

function Invoke-Work {
    $entry = $ActionMap[$State]
    $commitMessage = Get-SafeCommitMessage
    Write-Host ""
    Write-Host "Handoff Work"
    Write-Host "State:        $State"
    Write-Host "Waiting For:  $WaitingFor"
    Write-Host "Current Task: $CurrentTask"
    # v3.20.1: the level, and for a critical task where its two review passes stand.
    $workPreset = Get-TaskPresetState
    Write-Host "Task Preset:  $($workPreset.Display)"
    if ($workPreset.Ok -and $workPreset.Effective -eq "critical") {
        Write-Host "              $(Get-CriticalReviewProgressLine -Files @(Get-ReleaseChangedFiles))"
        Write-Host "              A critical task needs two reviews through review-run: code, then security."
    } elseif ($workPreset.Ok -and $workPreset.Effective -eq "quick") {
        Write-Host "              Implementer, then the Verifier, then your commit; at most $QuickFileCap changed files."
    }
    Write-BackgroundStatusLine
    Write-PushReminder
    Write-VerifierStatusLine
    Write-Host ""
    if (Write-NextTurnGeneratedWarning) { Write-Host "" }
    # v3.17.0: say it out loud when one tool reviews its own role's work.
    if (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) {
        Write-Host "Review:       $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
        Write-Host ""
    }
    $workUi = Get-RolesUiSetting
    if (-not $workUi.Present) {
        Write-Host "Roles:        Master=$($Binding.Master), Implementer=$($Binding.Implementer), Reviewer=$($Binding.Reviewer)"
        Write-Host "              See them at a glance and swap with a click: .\scripts\handoff.ps1 roles -Window"
        Write-Host ""
    } elseif ($workUi.Enabled) {
        [void](Start-RolesWindow)
    }
    $workQuickClosed = Test-QuickClosed
    if ((@("REVIEW_DONE", "WAITING_FOR_USER") -contains $State) -or $workQuickClosed) {
        $workPending = @(Get-PendingSequenceTasks)
        if ($workPending.Count -gt 0) {
            Write-Host "Next in the plan: $($workPending[0].Task)"
            Write-Host "                  Open it with: .\scripts\handoff.ps1 task-next   ($($workPending.Count) pending in AI_SEQUENCE.md)"
        } else {
            Write-Host "Next in the plan: AI_SEQUENCE.md has no pending task. Ask the user what comes next and record it:"
            Write-Host "                  .\scripts\handoff.ps1 sequence-add -NextTask `"<the next task>`""
        }
        Write-Host ""
    }

    if ($State -eq "WAITING_FOR_USER" -and $WaitingFor -eq "User" -and $CurrentTask -eq "Initial setup") {
        Write-Host "Next action: start the first task from this fresh install."
        Write-Host ""
        Write-Host "Run:"
        Write-Host "  .\scripts\handoff.ps1 start `"Describe the change you want`""
        Write-Host ""
        Write-Host "Then paste the printed Master prompt into $($Binding.Master)."
        Write-Host ""
        return
    }

    # v3.20.2: a quick task has no Reviewer; the user reviews and commits on the Verifier's PASS.
    if ($workQuickClosed) {
        Write-Host "Next action: this quick task is committed. Open the next task: .\scripts\handoff.ps1 task-next"
        Write-Host ""
        return
    }
    if (Test-QuickCommitState) {
        Write-QuickCommitGuidance
        return
    }
    if (Write-QuickStateGuidance -PresetState $workPreset) { return }

    if ($State -eq "REVIEW_DONE" -and $WaitingFor -eq "User") {
        $workCommitBlockCritical = Get-CriticalCommitBlock
        if ($workCommitBlockCritical -ne "") { Write-CriticalCommitBlock -Reason $workCommitBlockCritical; return }
        $workCommitBlock = Get-SingleVendorCommitBlock
        if ($workCommitBlock -ne "") { Write-SingleVendorCommitBlock -Reason $workCommitBlock; return }
        Write-Host "Next action: approve the guarded local commit if you are satisfied with the review."
        Write-Host ""
        Write-Host "Run:"
        # v3.4.1: print a runnable command, not a relative fragment. A bare
        # ".\scripts\handoff.ps1" fails with "not recognized" from anywhere but the
        # repository root, and the error names nothing about the working directory.
        Write-Host "  cd `"$((Get-Location).Path)`"; .\scripts\handoff.ps1 commit-approved -Message `"$commitMessage`" -Authorize `"I_AUTHORIZE_COMMIT`""
        Write-Host ""
        Write-Host "Safety: commits only AI_HANDOFF.md Changed Files after scope checks; no push/tag/deploy/db/secrets."
        Write-Host ""
        return
    }

    if ($entry) {
        $role = $entry.Role
        $actor = Resolve-Actor -Role $role -Binding $Binding
        $isMismatch = ($WaitingFor -ne "(unknown)") -and ($WaitingFor -ne $role) -and ($WaitingFor -ne $actor)
        if ($isMismatch) {
            Write-Host "Next action: repair the handoff state before continuing."
            Write-Host "Expected Waiting For: $role ($actor); found: $WaitingFor."
        } elseif ($actor -eq "User") {
            Write-Host "Next action: $($entry.Action)"
        } else {
            # v3.7.0: ask the adapter registry before recommending the manual path.
            #
            # This branch printed "open <tool> and use the standard handoff prompt" for
            # every non-User actor, without ever consulting ADAPTERS.md. So a state the
            # registry can run end-to-end - NEEDS_INVESTIGATION for a Claude Code
            # Implementer, which `cycle` had automated since v3.5.0 - was still sent
            # through copy-and-paste, by the one command whose whole job is to name the
            # single next action. The registry is the authority on what is callable;
            # `work` now reads it instead of assuming.
            $workAdapter = Resolve-TurnAdapter -ForState $State -Role $role -Tool $actor
            if ($workAdapter.AutoLoopEligible) {
                Write-Host "Next action: run the $role turn from here; no copying needed."
                Write-Host ""
                Write-Host "Run:"
                Write-Host "  .\scripts\handoff.ps1 cycle"
                Write-Host ""
                Write-Host "It asks for confirmation, runs $actor read-only or write-enabled as the role"
                Write-Host "requires, and stops after one turn. To paste the prompt manually instead:"
                Write-Host "  .\scripts\handoff.ps1 next -Clip"
            } else {
                # An explicit-command adapter (Master or Reviewer) is deliberately NOT
                # promoted over the paste. Those commands drive the Codex CLI, which not
                # every install has, and pasting the prompt into the tool's own window is
                # the documented primary path. Only the auto-loop case above was wrong:
                # there the turn genuinely runs from here and `work` was still sending
                # the operator to copy and paste.
                # v3.14.0: lead with the command when there is one. The old order sent an
                # agent Master to copy and paste a prompt for a turn the protocol can run
                # end to end, and it improvised the turn by hand instead.
                if ($workAdapter.Callable -and $workAdapter.NextStep) {
                    Write-Host "Next action: run the $role turn from here; no copying needed."
                    Write-Host ""
                    Write-Host "Run:"
                    Write-Host "  $($workAdapter.NextStep)"
                    Write-Host ""
                    Write-Host "Each command asks for confirmation (or takes -Yes) and writes its own local evidence."
                    if ($role -eq "Reviewer" -and ((Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) -or ($workPreset.Effective -eq "critical"))) {
                        # v3.17.0: a manual review would not count, so do not offer one as an equal path.
                        Write-Host "A review taken by hand in $actor will not count: commit-check accepts only the review-run verdict."
                    } else {
                        Write-Host "To take the turn manually in $actor instead:"
                        Write-Host "  .\scripts\handoff.ps1 next -Clip"
                    }
                } else {
                    Write-Host "Next action: open $actor and use the standard handoff prompt."
                    Write-Host ""
                    Write-Host "Run:"
                    Write-Host "  .\scripts\handoff.ps1 next -Clip"
                }
            }
        }
    } else {
        Write-Host "Next action: inspect AI_HANDOFF.md manually; the state is not recognized by this protocol version."
    }
    Write-Host ""
}

function Write-DoctorLine {
    param([string]$Level, [string]$Message)
    if ($Level -eq "FAIL") { $script:DoctorHasFailures = $true }
    if ($Level -eq "WARN") { $script:DoctorHasWarnings = $true }
    Write-Host "$Level  $Message"
}

# v3.4.3: activation is one guarded command instead of hand-edited JSON.
#
# The shipped file maps every profile to inherit and stays that way: the v3.1.7 rule
# forbids an install that changes default behavior, and concrete provider model names
# do not belong in the product - that is the whole point of capability profiles. But
# leaving activation to hand-editing JSON and inventing model names is friction that
# kept a working feature switched off.
#
# This writes only the profiles you name, preserves the rest and the file's _readme,
# validates by reading the result back, and touches no git or handoff state.
function Invoke-ModelActivate {
    $requested = [ordered]@{}
    if (-not [string]::IsNullOrWhiteSpace($Standard))      { $requested["standard"]       = $Standard.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($CheapReadonly)) { $requested["cheap_readonly"] = $CheapReadonly.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($Economy))       { $requested["economy"]        = $Economy.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($HighReasoning)) { $requested["high_reasoning"] = $HighReasoning.Trim() }

    Write-Host ""
    Write-Host "Model Routing Activation"
    if ($requested.Count -eq 0) {
        Write-Host "Blocked: no mapping supplied, so nothing was changed."
        Write-Host ""
        Write-Host "Name at least one profile, for example:"
        Write-Host '  handoff.ps1 models -Activate -Standard "<model>" -CheapReadonly "<smaller model>"'
        Write-Host ""
        Write-Host "Profiles: standard, cheap_readonly, economy, high_reasoning."
        Write-Host "Use the model names your local Claude Code accepts; the protocol does not choose them."
        Write-Host ""
        exit 1
    }

    $configPath = Join-Path (Get-Location) ".ai/skills/codex-claude-handoff/MODEL_ROUTING.json"
    if (-not (Test-Path -LiteralPath $configPath)) {
        Write-Host "Blocked: MODEL_ROUTING.json was not found at .ai/skills/codex-claude-handoff/."
        Write-Host "Install or repair the protocol before activating routing."
        Write-Host ""
        exit 1
    }

    $before = "inert"
    if (-not (Test-ModelRoutingInert)) { $before = "active" }

    try {
        $config = Get-Content -Encoding UTF8 -Raw -LiteralPath $configPath | ConvertFrom-Json
    } catch {
        Write-Host "Blocked: MODEL_ROUTING.json is not valid JSON and was left untouched."
        Write-Host "Reason: $($_.Exception.Message)"
        Write-Host ""
        exit 1
    }
    if ($null -eq $config.profiles) {
        Write-Host "Blocked: MODEL_ROUTING.json has no 'profiles' object. Nothing was changed."
        Write-Host ""
        exit 1
    }

    foreach ($name in $requested.Keys) {
        if ($null -eq $config.profiles.$name) {
            $config.profiles | Add-Member -NotePropertyName $name -NotePropertyValue ([pscustomobject]@{ claudeModel = $requested[$name] }) -Force
        } else {
            $config.profiles.$name | Add-Member -NotePropertyName "claudeModel" -NotePropertyValue $requested[$name] -Force
        }
        Write-Host "  $name -> $($requested[$name])"
    }

    $temp = "$configPath.tmp"
    try {
        [System.IO.File]::WriteAllText($temp, ($config | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
        # Read it back before replacing the original: a file that cannot be parsed would
        # block every later command, so it must never become the live configuration.
        $null = Get-Content -Encoding UTF8 -Raw -LiteralPath $temp | ConvertFrom-Json
        Move-Item -LiteralPath $temp -Destination $configPath -Force
    } catch {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        Write-Host ""
        Write-Host "Blocked: the updated configuration could not be written or re-read. The original file is unchanged."
        Write-Host "Reason: $($_.Exception.Message)"
        Write-Host ""
        exit 1
    }

    $after = "inert"
    if (-not (Test-ModelRoutingInert)) { $after = "active" }
    Write-Host ""
    Write-Host "Routing before: $before"
    Write-Host "Routing after:  $after"
    Write-Host ""
    Write-Host "models-activate: complete. Only .ai/skills/codex-claude-handoff/MODEL_ROUTING.json was changed."
    Write-Host "No git action was run and no handoff state was modified."
    Write-Host "Run 'handoff.ps1 models' to see the resolution for the current state."
    Write-Host ""
}

function Invoke-Models {
    if ($Activate) { Invoke-ModelActivate; return }
    Write-Host ""
    Write-Host "Model Routing"
    Write-Host "State:              $State"
    Write-Host "Handoff profile:    $HandoffModelProfile"
    Write-Host "Requested profile:  $($script:ModelSelection.RequestedProfile)"
    Write-Host "Effective profile:  $($script:ModelSelection.EffectiveProfile)"
    Write-Host "Claude model:       $($script:ModelSelection.ClaudeModel)"
    Write-Host "Resolution source:  $($script:ModelSelection.Source)"
    Write-Host "Codex profile:      $($script:ModelSelection.CodexEffectiveProfile)"
    Write-Host "Codex model:        $($script:ModelSelection.CodexModel)"
    Write-Host "Codex source:       $($script:ModelSelection.CodexSource)"
    Write-Host "Codex effort:       $($script:ModelSelection.CodexEffort)"
    Write-Host "Effort source:      $($script:ModelSelection.CodexEffortSource)"
    Write-Host "Config:             .ai/skills/codex-claude-handoff/MODEL_ROUTING.json"
    if (-not $script:ModelSelection.Ok) {
        Write-Host "Status:             BLOCKED"
        foreach ($error in $script:ModelSelection.Errors) { Write-Host "Reason:             $error" }
        exit 1
    }
    Write-Host "Status:             OK"
    if ($script:ModelSelection.ClaudeModel -eq "inherit") {
        Write-Host "Behavior:           Claude Code uses its configured/default model."
    } else {
        Write-Host "Behavior:           The Claude adapter passes --model with the resolved value."
    }
    if ($script:ModelSelection.CodexModel -eq "inherit") {
        Write-Host "Codex behavior:     Codex uses its configured/default model."
    } else {
        Write-Host "Codex behavior:     master-run, review-run and the Codex Implementer pass --model with the resolved value."
    }
    if ($script:ModelSelection.CodexEffort -eq "inherit") {
        Write-Host "Effort behavior:    Codex uses its configured/default reasoning effort."
    } else {
        Write-Host "Effort behavior:    master-run, review-run and the Codex Implementer pass -c model_reasoning_effort with the resolved value."
    }
    if ($script:ModelSelection.NeedsEscalationApproval) {
        Write-Host "Approval:           -AllowModelEscalation is required for cycle/loop."
    }
    if ($script:ModelSelection.CodexNeedsEscalationApproval) {
        Write-Host "Codex approval:     -AllowModelEscalation is required for Codex master-run, review-run, cycle and loop."
    }
    Write-Host "Window turns:       Start a new window when the model changes. Switching models inside a"
    Write-Host "                    conversation resends all of it to the new model without its cache."
    if (Test-ModelRoutingInert) {
        Write-Host ""
        # v3.5.2: the environment route is named FIRST here and in doctor alike. The
        # order is the recommendation: MODEL_ROUTING.json is the file that ships to every
        # installer, and editing it in a checkout of the protocol itself changes the
        # shipped default for everyone. The environment route changes nothing tracked.
        Write-Host "Routing:            INERT - no profile resolves to a concrete model."
        Write-Host "                    The Master still selects a capability profile per task, but the"
        Write-Host "                    selection currently changes nothing: every turn runs on whatever"
        Write-Host "                    model Claude Code or Codex is already using."
        Write-Host "                    Activate it either by setting HANDOFF_CLAUDE_MODEL_<PROFILE> in your environment"
        Write-Host "                    (and HANDOFF_CODEX_MODEL_<PROFILE> for Codex; no tracked file is touched), or by mapping profiles in"
        Write-Host "                    .ai/skills/codex-claude-handoff/MODEL_ROUTING.json."
        Write-Host "                    For Codex, HANDOFF_CODEX_EFFORT_<PROFILE> maps a reasoning effort instead of a model name."
    }

    Write-Host ""
    Write-Host "Override order: -Model, HANDOFF_CLAUDE_MODEL_<PROFILE>, MODEL_ROUTING.json, inherit."
    Write-Host "Codex order:    -CodexModel, HANDOFF_CODEX_MODEL_<PROFILE>, MODEL_ROUTING.json codexModel, inherit."
    Write-Host "Effort order:   -CodexEffort, HANDOFF_CODEX_EFFORT_<PROFILE>, MODEL_ROUTING.json codexEffort, inherit."
    Write-Host "Effort levels:  $($ValidCodexEfforts -join ', '). An effort level survives a model change; a model name does not."
    Write-Host "The protocol selects capability profiles; concrete provider model names remain local and replaceable."
}

# v3.4.2: a feature that silently does nothing is worse than one that is off, because
# the user cannot tell which they have. The shipped MODEL_ROUTING.json maps every
# profile to inherit - deliberately, since the v3.1.7 rule forbids an install that
# changes default behavior, and freezing vendor model names is exactly what the
# capability-profile design avoids. The defect was never the default; it was that no
# output said the routing was doing nothing. This reports that state without changing it.
# INERT means "profile selection cannot change which model runs". v3.5.1: that question
# is not answerable from MODEL_ROUTING.json alone.
#
# The resolver's documented override order is: -Model, then
# HANDOFF_CLAUDE_MODEL_<PROFILE>, then MODEL_ROUTING.json, then inherit. An operator who
# activates routing through the environment - the way to activate it WITHOUT editing a
# file that ships to every installer - got a report that contradicted itself in adjacent
# lines: "Claude model: sonnet / source: environment HANDOFF_CLAUDE_MODEL_STANDARD",
# immediately followed by "INERT ... every turn runs on whatever model Claude Code is
# already using". Both cannot be true, and the banner was the false one.
#
# So the check now asks the real question: is EVERY route to a concrete model closed?
# The file must be all-inherit AND no profile may carry an environment override.
function Test-ModelRoutingInert {
    # An environment override activates routing on its own, whatever the file says.
    # v3.10.0: Codex has its own route to a concrete model, so it counts too.
    foreach ($envPrefix in @("HANDOFF_CLAUDE_MODEL_", "HANDOFF_CODEX_MODEL_", "HANDOFF_CODEX_EFFORT_")) {
        foreach ($profileName in @("inherit", "economy", "cheap_readonly", "standard", "high_reasoning")) {
            $envName = $envPrefix + $profileName.ToUpperInvariant()
            $envValue = [System.Environment]::GetEnvironmentVariable($envName, "Process")
            if (-not [string]::IsNullOrWhiteSpace($envValue) -and $envValue.Trim() -ne "inherit") {
                return $false
            }
        }
    }

    $configPath = Join-Path (Get-Location) ".ai/skills/codex-claude-handoff/MODEL_ROUTING.json"
    if (-not (Test-Path -LiteralPath $configPath)) { return $false }
    try {
        $config = Get-Content -Encoding UTF8 -Raw -LiteralPath $configPath | ConvertFrom-Json
    } catch {
        return $false
    }
    if ($null -eq $config -or $null -eq $config.profiles) { return $false }

    $any = $false
    foreach ($property in $config.profiles.PSObject.Properties) {
        $value = $property.Value
        if ($null -eq $value) { continue }
        foreach ($key in @("claudeModel", "codexModel", "codexEffort")) {
            $entry = $value.PSObject.Properties[$key]
            if ($null -eq $entry) { continue }
            $model = [string]$entry.Value
            if ([string]::IsNullOrWhiteSpace($model)) { continue }
            $any = $true
            if ($model.Trim() -ne "inherit" -and $model.Trim() -ne "default") { return $false }
        }
    }
    return $any
}

function Invoke-DoctorRemoteVersionCheck {
    param([string]$InstalledVersion)

    if (-not $CheckUpdates) {
        Write-DoctorLine "INFO" "Version update check skipped; rerun with -CheckUpdates to compare against GitHub."
        return
    }

    $remoteUri = "https://github.com/siglernir-ai/codex-claude-handoff.git"
    $remoteLines = @()
    try {
        $remoteLines = @(& git ls-remote --tags --refs $remoteUri "refs/tags/v*" 2>$null)
    } catch { }
    if ($LASTEXITCODE -ne 0 -or $remoteLines.Count -eq 0) {
        $script:DoctorRemoteCheckUnavailable = $true
        Write-DoctorLine "WARN" "Could not check the latest release from GitHub. Local checks still completed."
        return
    }

    $remoteVersions = @(
        foreach ($line in $remoteLines) {
            if ($line -match "\srefs/tags/v(\d+\.\d+\.\d+)$") {
                try { [version]$Matches[1] } catch { }
            }
        }
    )
    if ($remoteVersions.Count -eq 0) {
        $script:DoctorRemoteCheckUnavailable = $true
        Write-DoctorLine "WARN" "GitHub returned no stable vX.Y.Z release tags to compare."
        return
    }

    $latest = $remoteVersions | Sort-Object | Select-Object -Last 1
    $installed = $null
    try { $installed = [version]$InstalledVersion } catch { }
    if ($null -eq $installed) { return }

    # v3.4.1 (G3): a TAG is not a RELEASE. Until now this compared against tags and
    # then called the newest tag "the latest stable release", so v3.4.0 - tagged and
    # pushed with no package, no ZIP and no checksum ever published - was reported as
    # a healthy latest release. The safety tool was blind to the exact gap it should
    # have caught. Report the three facts separately instead of conflating them.
    if ($installed -lt $latest) {
        $script:DoctorUpdateAvailable = $true
        Write-DoctorLine "WARN" "Source tag: installed $InstalledVersion; latest source tag is v$latest."
        Write-Host "      Use the pinned bootstrap command from QUICKSTART.md to update safely."
    } elseif ($installed -eq $latest) {
        Write-DoctorLine "OK" "Source tag: installed $InstalledVersion matches the latest source tag v$latest."
    } else {
        Write-DoctorLine "INFO" "Source tag: installed $InstalledVersion is newer than the latest public tag v$latest."
    }

    Invoke-DoctorReleaseCheck -LatestTag "v$latest"
}

# Ask GitHub what has actually been RELEASED, and whether that release carries the
# artifacts an installer needs. A tag with no release, or a release with no ZIP and
# checksum, is reported as a WARN - it is publishable source, not an installable
# product. Network failure is a WARN too, never a hard failure: local checks must
# still be able to finish.
function Invoke-DoctorReleaseCheck {
    param([string]$LatestTag)

    $api = "https://api.github.com/repos/siglernir-ai/codex-claude-handoff/releases/tags/$LatestTag"
    $release = $null
    try {
        $release = Invoke-RestMethod -Uri $api -Headers @{ "User-Agent" = "codex-claude-handoff-doctor" } -TimeoutSec 15
    } catch {
        $release = $null
    }

    if ($null -eq $release) {
        $script:DoctorRemoteCheckUnavailable = $true
        Write-DoctorLine "WARN" "GitHub Release: no published release found for $LatestTag (or GitHub was unreachable)."
        Write-Host "      A tag is not a release. Until a release is published, the pinned install command has nothing to download."
        return
    }

    Write-DoctorLine "OK" "GitHub Release: $LatestTag is published."

    $zipName = "codex-claude-handoff-$LatestTag.zip"
    $assetNames = @()
    if ($release.assets) { $assetNames = @($release.assets | ForEach-Object { $_.name }) }
    $hasZip = $assetNames -contains $zipName
    $hasSum = $assetNames -contains "$zipName.sha256"

    if ($hasZip -and $hasSum) {
        Write-DoctorLine "OK" "Release assets: $zipName and its .sha256 are attached to $LatestTag."
    } else {
        $script:DoctorRemoteCheckUnavailable = $true
        $missing = @()
        if (-not $hasZip) { $missing += $zipName }
        if (-not $hasSum) { $missing += "$zipName.sha256" }
        Write-DoctorLine "WARN" "Release assets: $LatestTag is missing $($missing -join ' and ')."
        Write-Host "      The installer verifies the checksum before extracting, so this release cannot be installed safely."
    }
}

function Invoke-Doctor {
    Write-Host ""
    Write-Host "Handoff Doctor"
    Write-Host ""

    $script:DoctorHasFailures = $false
    $script:DoctorHasWarnings = $false
    $script:DoctorUpdateAvailable = $false
    $script:DoctorRemoteCheckUnavailable = $false

    $gitOk = $false
    try {
        $inside = (& git rev-parse --is-inside-work-tree 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $inside -eq "true") { $gitOk = $true }
    } catch { }
    if ($gitOk) {
        Write-DoctorLine "OK" "Git repo detected."
    } else {
        Write-DoctorLine "FAIL" "Git repo not detected from this directory."
    }

    $doctorStatus = @{ State = "(unknown)"; WaitingFor = "(unknown)"; CurrentTask = "(unknown)"; ModelProfile = "auto" }
    if (Test-Path $HandoffFile) {
        $doctorStatus = Read-HandoffState -Lines $Lines
        if ($doctorStatus.State -ne "(unknown)" -and $doctorStatus.WaitingFor -ne "(unknown)") {
            Write-DoctorLine "OK" "AI_HANDOFF.md status: State=$($doctorStatus.State); Waiting For=$($doctorStatus.WaitingFor); Current Task=$($doctorStatus.CurrentTask)"
        } else {
            Write-DoctorLine "WARN" "AI_HANDOFF.md exists, but its Status section could not be fully read."
        }
    } else {
        Write-DoctorLine "FAIL" "AI_HANDOFF.md is missing. Run the installer from the project root."
    }

    $handoffHealth = Get-HandoffHealth -Path $HandoffFile
    if ($handoffHealth.Exists) {
        if ($handoffHealth.Mojibake -lt 0) {
            Write-DoctorLine "FAIL" ("AI_HANDOFF.md is {0:N0} MB, too large to scan; a handoff this size is almost certainly double-encoded. Repair it before the next turn." -f ($handoffHealth.Bytes / 1MB))
        } elseif ($handoffHealth.Mojibake -gt 0) {
            Write-DoctorLine "FAIL" "AI_HANDOFF.md has $($handoffHealth.Mojibake) double-encoded character run(s); each save doubles them. Repair the text (restore the original characters) before the next turn."
        } elseif ($handoffHealth.OverBudget) {
            Write-DoctorLine "WARN" ("AI_HANDOFF.md is {0:N0} KB, over the {1:N0} KB budget; every turn reads it in full. The next task-next keeps only the standing sections." -f ($handoffHealth.Bytes / 1KB), ($HandoffSizeBudgetBytes / 1KB))
        } else {
            Write-DoctorLine "OK" ("AI_HANDOFF.md encoding is clean; size {0:N0} KB." -f ($handoffHealth.Bytes / 1KB))
        }
    }

    $versionPath = Join-Path (Get-Location) ".ai/skills/codex-claude-handoff/VERSION"
    $protocolVersion = $null
    if (Test-Path $versionPath) {
        $protocolVersion = (Get-Content -Encoding UTF8 -Raw -Path $versionPath).Trim()
        if ($protocolVersion -match '^\d+\.\d+\.\d+$') {
            Write-DoctorLine "OK" "Protocol version: $protocolVersion"
        } else {
            Write-DoctorLine "FAIL" "Protocol VERSION is invalid: '$protocolVersion' (expected X.Y.Z)."
        }
    } else {
        Write-DoctorLine "FAIL" "Protocol VERSION file missing: .ai/skills/codex-claude-handoff/VERSION"
    }

    $requiredProtocolFiles = @(
        "scripts\handoff.ps1",
        "scripts\handoff.sh",
        "scripts\next-step.ps1",
        "scripts\next-step.sh",
        ".agents\skills\codex-claude-handoff\SKILL.md",
        ".claude\skills\codex-claude-handoff\SKILL.md",
        ".ai\skills\codex-claude-handoff\SKILL.md",
        ".ai\skills\codex-claude-handoff\ADAPTERS.md",
        ".ai\skills\codex-claude-handoff\PROTOCOL_METHOD.md",
        ".ai\skills\codex-claude-handoff\CLAUDE_EXECUTION_POLICY.md",
        ".ai\skills\codex-claude-handoff\MODEL_ROUTING.json",
        ".ai\roles\ROLE_ASSIGNMENT.md"
    )
    $missingProtocolFiles = @($requiredProtocolFiles | Where-Object { -not (Test-Path (Join-Path (Get-Location) $_)) })
    if ($missingProtocolFiles.Count -eq 0) {
        Write-DoctorLine "OK" "Installed protocol components are present ($($requiredProtocolFiles.Count) required files)."
    } else {
        Write-DoctorLine "FAIL" "Installed protocol is incomplete; missing required files:"
        foreach ($missing in $missingProtocolFiles) { Write-Host "      $missing" }
    }

    $rolesPath = Join-Path (Get-Location) ".ai/roles/ROLE_ASSIGNMENT.md"
    if (-not (Test-Path $rolesPath)) {
        Write-DoctorLine "FAIL" "Role assignment file missing: .ai/roles/ROLE_ASSIGNMENT.md"
    } elseif ($SetupState.Pending) {
        # v3.18.0: a warning, not a failure: the install is whole, it is just not chosen yet.
        Write-DoctorLine "WARN" "Setup: NOT CONFIGURED - the players and the Master have not been chosen, so work commands are blocked (exit 14). Run: .\scripts\handoff.ps1 setup"
    } else {
        Write-DoctorLine "OK" "Role assignment: Master=$($Binding.Master), Reviewer=$($Binding.Reviewer), Implementer=$($Binding.Implementer)"
    }
    # v3.17.0: information, never a failure. An invalid Review Independence line fails
    # through the role checkpoint below.
    if (Test-FreshContextReview) {
        Write-DoctorLine "INFO" "Review independence: fresh-context - the Reviewer never shares a context with the Implementer; the same tool may hold both roles."
        if (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) {
            Write-DoctorLine "INFO" (Get-SingleVendorReviewLine -Tool $Binding.Reviewer)
        }
    }
    # The template's binding is not a choice, so there is nothing to advise on while pending.
    $doctorAdvisory = if ($SetupState.Pending) { "" } else { Get-MasterReviewerAdvisoryLine }
    if ($doctorAdvisory -ne "") { Write-DoctorLine "INFO" $doctorAdvisory }
    if ($RoleCheckpoint.Ok) {
        Write-DoctorLine "OK" "Role checkpoint: binding and derived Task Actors are synchronized."
    } else {
        Write-DoctorLine "FAIL" "Role checkpoint: drift or invalid Reviewer/Implementer binding detected."
        foreach ($error in $RoleCheckpoint.Errors) { Write-Host "      $error" }
    }

    # Report run state UNCONDITIONALLY, before and independent of model resolution.
    # Nesting it inside the model-selection-OK branch meant that a repository with
    # invalid routing - one of the states a user is most likely to run doctor in -
    # silently lost the answer to "is something running right now?".
    $doctorRun = Get-RunMarkerState
    if ($doctorRun.Alive) {
        Write-DoctorLine "INFO" "An automated turn is running now: $($doctorRun.Kind), process $($doctorRun.ProcessId). Stop it with handoff.ps1 stop."
    } elseif ($doctorRun.Present) {
        # doctor deliberately does NOT clear this. It closes every run by stating that
        # no files were changed, and that guarantee is worth more than tidying a marker
        # here: a diagnostic that silently mutates state is no longer a diagnostic.
        # status and stop both clear it, and the message says so.
        Write-DoctorLine "WARN" "A stale run marker is present for process $($doctorRun.ProcessId), which is no longer running. doctor is read-only and will not remove it; run handoff.ps1 status or handoff.ps1 stop to clear it."
    } else {
        Write-DoctorLine "OK" "No automated turn is running."
    }

    # v3.20.0: discovery only; doctor runs nothing.
    $doctorVerifierPlan = Get-VerifierPlan
    $doctorVerifierSkip = Get-VerifySkipSetting
    $doctorVerifierLine = switch ($doctorVerifierPlan.Kind) {
        "suite" { "Verifier: verify would run the protocol suite ($VerifySuiteRelativePath, no default timeout). Nothing was run." }
        "npm"   { "Verifier: verify would run " + ((@($doctorVerifierPlan.Checks | ForEach-Object { $_.Command })) -join ', ') + " (from package.json, 600s each; lint is never run). Nothing was run." }
        "unavailable" { "Verifier: verify cannot run checks here - $($doctorVerifierPlan.Reason); it would exit 3." }
        default { "Verifier: no checks to run - $($doctorVerifierPlan.Reason); verify would exit 3." }
    }
    if (-not $doctorVerifierSkip.Ok) {
        $doctorVerifierLine += " HANDOFF_VERIFY_SKIP is invalid, so verify and review-run would refuse it."
    } elseif (@($doctorVerifierSkip.Names).Count -gt 0) {
        $doctorVerifierLine += " HANDOFF_VERIFY_SKIP skips: $(@($doctorVerifierSkip.Names) -join ', ')."
    }
    Write-DoctorLine "INFO" $doctorVerifierLine

    $doctorModelSelection = Resolve-ModelSelection -ForState $doctorStatus.State -HandoffProfile $doctorStatus.ModelProfile -CommandProfile $ModelProfile -CommandModel $Model -CodexCommandModel $CodexModel -CodexCommandEffort $CodexEffort
    if ($doctorModelSelection.Ok) {
        Write-DoctorLine "OK" "Model routing: profile=$($doctorModelSelection.EffectiveProfile); Claude model=$($doctorModelSelection.ClaudeModel); source=$($doctorModelSelection.Source); Codex model=$($doctorModelSelection.CodexModel); Codex source=$($doctorModelSelection.CodexSource); Codex effort=$($doctorModelSelection.CodexEffort); effort source=$($doctorModelSelection.CodexEffortSource)"
    if (Test-ModelRoutingInert) {
        # v3.5.2: doctor and models must give the SAME activation guidance. v3.5.1 taught
        # Test-ModelRoutingInert about environment overrides but updated only the models
        # message, so doctor still named the file as the sole route - and the file is the
        # one that ships to every installer, which is exactly the route most operators
        # should not take.
        Write-DoctorLine "INFO" "Model routing is INERT: no profile resolves to a concrete model, so profile selection currently changes no model."
        Write-Host "      Activate it either by setting HANDOFF_CLAUDE_MODEL_<PROFILE> in your environment"
        Write-Host "      (and HANDOFF_CODEX_MODEL_<PROFILE> for Codex; no tracked file is touched), or by mapping profiles in"
        Write-Host "      .ai/skills/codex-claude-handoff/MODEL_ROUTING.json."
        Write-Host "      For Codex, HANDOFF_CODEX_EFFORT_<PROFILE> maps a reasoning effort instead of a model name."
    }
    } else {
        Write-DoctorLine "FAIL" "Model routing configuration is invalid."
        foreach ($error in $doctorModelSelection.Errors) { Write-Host "      $error" }
    }

    $tree = Get-WorkingTreeState
    if (-not $tree.Ok) {
        Write-DoctorLine "WARN" "Git working tree status could not be read."
    } elseif ($tree.Files.Count -eq 0) {
        Write-DoctorLine "OK" "Git working tree clean after local coordination exclusions."
    } else {
        Write-DoctorLine "WARN" "Git working tree has non-local changes after coordination exclusions:"
        foreach ($f in $tree.Files) { Write-Host "      $f" }
    }

    # v3.6.0: tracked, because a tracked credential file is already one commit from
    # history, and doctor is the read-only place to say so before that happens.
    $trackedPaths = @()
    if ($gitOk) {
        try {
            $lsFiles = & git ls-files 2>$null
            if ($LASTEXITCODE -eq 0) { $trackedPaths = @($lsFiles) }
        } catch { }
    }
    $credentialRisks = @(Get-CredentialRiskPaths -Paths $trackedPaths)
    if ($credentialRisks.Count -gt 0) {
        Write-DoctorLine "WARN" "Tracked files look like they carry credentials:"
        foreach ($risk in $credentialRisks) { Write-Host "      $($risk.Path)  ($($risk.Reason))" }
        Write-Host "      Git keeps every version, so editing the file later does not remove the value."
        Write-Host "      Add each to .gitignore, run 'git rm --cached <path>', and rotate anything already committed."
    } else {
        Write-DoctorLine "OK" "No tracked file matches a known credential name or token pattern."
    }

    # v3.9.0: a key in an ignored MCP configuration never reaches Git, so the tracked-file
    # check above says nothing about it - and an agent that opens the file still reads it.
    $mcpConfigNames = @(".mcp.json", ".codex/config.toml", ".vscode/mcp.json", ".cursor/mcp.json")
    $literalKeyFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($mcpName in $mcpConfigNames) {
        $mcpPath = Join-Path (Get-Location) $mcpName
        if (-not (Test-Path -LiteralPath $mcpPath -PathType Leaf)) { continue }
        try { $mcpText = [System.IO.File]::ReadAllText($mcpPath) } catch { continue }
        $mcpReasons = @($script:CredentialContentPatterns | Where-Object { $mcpText -cmatch $_.Rx } | ForEach-Object { $_.Why } | Select-Object -Unique)
        if ($mcpReasons.Count -gt 0) { $literalKeyFiles.Add("$mcpName ($([string]::Join(', ', $mcpReasons)))") }
    }
    if ($literalKeyFiles.Count -gt 0) {
        Write-DoctorLine "WARN" "MCP configuration holds a credential as literal text:"
        foreach ($entry in $literalKeyFiles) { Write-Host "      $entry" }
        Write-Host "      An agent that opens the file reads the key. Prefer the server's browser (OAuth) login where it has one."
        Write-Host "      Otherwise keep the key in an environment variable and reference it by name:"
        Write-Host '      Claude Code .mcp.json: "${NAME}"   Codex config.toml: env_http_headers or bearer_token_env_var.'
    } else {
        Write-DoctorLine "OK" "No MCP configuration file holds a credential as literal text."
    }

    # v3.11.1: Fast mode multiplies what every Codex call costs. The Codex app writes
    # service_tier = "priority" when Fast is switched on, and from then on every window runs
    # on it: GPT-5.6 and GPT-5.5 consume usage at 2.5x the Standard rate for the same answer.
    # On a small plan the usage window, not the wall clock, is what limits progress. Only the
    # top-level service_tier line is read, and only its value is printed; both files can
    # hold MCP keys.
    $codexHome = $env:CODEX_HOME
    if ([string]::IsNullOrWhiteSpace($codexHome) -and -not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) { $codexHome = Join-Path $env:USERPROFILE ".codex" }
    if ([string]::IsNullOrWhiteSpace($codexHome) -and -not [string]::IsNullOrWhiteSpace($HOME)) { $codexHome = Join-Path $HOME ".codex" }
    $tierSources = [System.Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrWhiteSpace($codexHome)) { $tierSources.Add(@{ Path = (Join-Path $codexHome "config.toml"); Label = "Codex user config (config.toml in CODEX_HOME)" }) }
    $tierSources.Add(@{ Path = (Join-Path (Get-Location) ".codex/config.toml"); Label = "project .codex/config.toml" })
    $fastTierFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($tierSource in $tierSources) {
        if (-not (Test-Path -LiteralPath $tierSource.Path -PathType Leaf)) { continue }
        try { $tierLines = [System.IO.File]::ReadAllLines($tierSource.Path) } catch { continue }
        foreach ($tierLine in $tierLines) {
            if ($tierLine -match '^\s*\[') { break }
            if ($tierLine -match '^\s*service_tier\s*=\s*"(priority|fast)"') {
                $fastTierFiles.Add("$($tierSource.Label): service_tier = `"$($Matches[1])`"")
                break
            }
        }
    }
    if ($fastTierFiles.Count -gt 0) {
        Write-DoctorLine "WARN" "Codex runs in Fast mode, which uses about 2.5x the usage window per call:"
        foreach ($entry in $fastTierFiles) { Write-Host "      $entry" }
        Write-Host "      Fast returns the same answer sooner; it does not make the model smarter. When the usage"
        Write-Host "      window is what runs out, Standard gets about 2.5x more work done before it resets."
        Write-Host "      Remove the service_tier line and switch Fast off in the Codex window, which keeps its own setting."
    } else {
        Write-DoctorLine "OK" "Codex Fast mode is not set in the Codex configuration."
    }

    $denyRulesPath = Join-Path (Get-Location) ".ai/skills/codex-claude-handoff/CREDENTIAL_READ_DENY.txt"
    if (Test-Path -LiteralPath $denyRulesPath -PathType Leaf) {
        $denyRules = @(Get-Content -Encoding UTF8 -LiteralPath $denyRulesPath | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" -and $_ -notmatch '^#' })
        $presentDeny = @()
        $claudeSettingsPath = Join-Path (Get-Location) ".claude/settings.json"
        if (Test-Path -LiteralPath $claudeSettingsPath -PathType Leaf) {
            try {
                $claudeSettings = [System.IO.File]::ReadAllText($claudeSettingsPath) | ConvertFrom-Json -ErrorAction Stop
                if ($null -ne $claudeSettings -and $null -ne $claudeSettings.permissions -and $null -ne $claudeSettings.permissions.deny) {
                    $presentDeny = @($claudeSettings.permissions.deny)
                }
            } catch { }
        }
        $missingDeny = @($denyRules | Where-Object { $presentDeny -notcontains $_ })
        if ($missingDeny.Count -eq 0) {
            Write-DoctorLine "OK" "Claude Code is blocked from opening credential files ($($denyRules.Count) deny rules in .claude/settings.json)."
        } else {
            Write-DoctorLine "WARN" "Claude Code is not blocked from opening credential files. Missing deny rules: $([string]::Join(', ', $missingDeny))"
            Write-Host "      Re-run the installer with -Force to add them to .claude/settings.json."
        }
    }

    $npxCmd = Get-NpxCommand
    if ($npxCmd) {
        $npxVersion = ""
        try { $npxVersion = (& $npxCmd.Source --version 2>$null | Out-String).Trim() } catch { }
        if ([string]::IsNullOrWhiteSpace($npxVersion)) {
            Write-DoctorLine "OK" "npx available for Claude Code automation: $($npxCmd.Source)"
        } else {
            Write-DoctorLine "OK" "npx available for Claude Code automation: $npxVersion ($($npxCmd.Source))"
        }
    } else {
        Write-DoctorLine "WARN" "npx not found; Claude Code automation cannot start through the local runner."
    }

    if (Get-Command Resolve-CodexCli -ErrorAction SilentlyContinue) {
        $codex = Resolve-CodexCli
        if ($codex.Ok) {
            Write-DoctorLine "OK" "Codex CLI available: $($codex.Path) ($($codex.Source))"
        } else {
            Write-DoctorLine "INFO" "Codex CLI not available or not runnable for exec --help: $($codex.Error)"
        }
    } else {
        Write-DoctorLine "INFO" "Codex CLI helper is not present in this script; skipping Codex CLI availability."
    }

    $doctorBrief = Test-NextTurnGenerated
    if ($doctorBrief.Present -and -not $doctorBrief.Valid) {
        Write-DoctorLine "WARN" "NEXT_TURN.md was not generated by 'handoff.ps1 next', or was edited after it was generated."
        Write-Host "      The brief is generated from AI_HANDOFF.md; a hand-written one is outside the protocol."
        Write-Host "      Regenerate it: .\scripts\handoff.ps1 next"
    } elseif ($doctorBrief.Present) {
        Write-DoctorLine "OK" "NEXT_TURN.md carries a valid generated stamp."
    }

    $doctorPush = @(Get-PushReminderLines)
    if ($doctorPush.Count -gt 0) {
        Write-DoctorLine "INFO" $doctorPush[0]
        for ($i = 1; $i -lt $doctorPush.Count; $i++) { Write-Host "      $($doctorPush[$i])" }
    }

    if ($protocolVersion -and ($protocolVersion -match '^\d+\.\d+\.\d+$')) {
        Invoke-DoctorRemoteVersionCheck -InstalledVersion $protocolVersion
    }

    Write-Host ""
    if ($script:DoctorHasFailures) {
        Write-Host "Doctor result: FAIL (local installation is incomplete or invalid)."
        $doctorExitCode = 10
    } elseif ($script:DoctorUpdateAvailable) {
        Write-Host "Doctor result: UPDATE AVAILABLE (local installation is usable but not current)."
        $doctorExitCode = 11
    } elseif ($script:DoctorRemoteCheckUnavailable) {
        Write-Host "Doctor result: LOCAL CHECKS PASSED; REMOTE VERSION CHECK UNAVAILABLE."
        $doctorExitCode = 12
    } else {
        Write-Host "Doctor result: PASS."
        $doctorExitCode = 0
    }
    Write-Host "Read-only check complete. No files, AI tools, git commits, pushes, tags, deploys, databases, or secrets were changed."
    Write-Host ""
    exit $doctorExitCode
}
function Invoke-Status {
    Write-Host ""
    Write-Host "State:        $State"
    Write-Host "Waiting For:  $WaitingFor"
    Write-Host "Task:         $CurrentTask"
    if ($SetupState.Pending) {
        # v3.18.0: the template's binding is not shown as if someone had chosen it.
        Write-Host "Setup:        NOT CONFIGURED - this project has not chosen its players and its Master yet."
        Write-Host "              Run:  .\scripts\handoff.ps1 setup"
        Write-Host "Roles:        not chosen yet; work commands are blocked until setup is done."
    } else {
        Write-Host "Roles:        Master=$($Binding.Master), Reviewer=$($Binding.Reviewer), Implementer=$($Binding.Implementer)"
    }
    if (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer) {
        Write-Host "Review:       $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
    }
    # adapters is gated while setup is pending, so it is not offered then.
    if (-not $SetupState.Pending) { Write-Host "Adapters:     run 'handoff.ps1 adapters' for callable/manual automation status" }
    $statusCommitBlock = Get-SingleVendorCommitBlock
    # v3.20.1: the level, and for a critical task where its two review passes stand.
    $statusPreset = Get-TaskPresetState
    Write-Host "Task Preset:  $($statusPreset.Display)"
    if ($statusPreset.Ok -and $statusPreset.Effective -eq "critical") {
        Write-Host "              $(Get-CriticalReviewProgressLine -Files @(Get-ReleaseChangedFiles))"
    }
    $statusCriticalBlock = Get-CriticalCommitBlock
    # v3.20.2: a quick task's commit rests on the Verifier, and on nothing a Reviewer wrote.
    if (Test-QuickClosed) {
        Write-Host "Commit:       Done - this quick task is committed. Open the next task: handoff.ps1 task-next"
    } elseif (Test-QuickCommitState) {
        $statusQuickBlock = Get-QuickCommitBlock
        if ($statusQuickBlock -ne "") {
            Write-Host "Commit:       Blocked - commit-check refuses this quick task until the Verifier passes. $statusQuickBlock"
        } else {
            Write-Host "Commit:       ALLOWED - quick: the Verifier passed on these bytes; you are the reviewer. Read the diff, then commit-approved."
        }
    } elseif ($statusCriticalBlock -ne "") {
        Write-Host "Commit:       Blocked - commit-check refuses this REVIEW_DONE until the task's level is satisfied. $statusCriticalBlock"
    } elseif ($statusCommitBlock -ne "") {
        Write-Host "Commit:       Blocked - commit-check refuses this single-vendor REVIEW_DONE. $statusCommitBlock"
    } else {
        Write-Host "Commit:       $CommitStatus"
    }
    Write-VerifierStatusLine
    $skillAdapter = Join-Path (Get-Location) ".agents/skills/codex-claude-handoff/SKILL.md"
    if (Test-Path $skillAdapter) {
        Write-Host "Protocol:     installed (canonical: .ai/skills/codex-claude-handoff/; roles: .ai/roles/ROLE_ASSIGNMENT.md)"
    }
    $runState = Get-RunMarkerState
    if ($runState.Alive) {
        Write-Host "Running:      YES - $($runState.Kind), process $($runState.ProcessId), started $($runState.StartedUtc) UTC. Stop it with: handoff.ps1 stop"
    } elseif ($runState.Present) {
        # Clear it here as well as in stop. A marker whose process is gone is not
        # information, it is a false alarm, and leaving it for a second command to tidy
        # up means the next status call repeats the same false alarm.
        Clear-RunMarker
        Write-Host "Running:      no (a stale marker for process $($runState.ProcessId) was found and cleared)"
    } else {
        Write-Host "Running:      no automated turn in flight"
    }
    Write-BackgroundStatusLine
    Write-PushReminder
    Write-Host ""
}

# v3.20.2 (review fix): true only for a person at a console: an interactive session, input
# not redirected, the console host, and no -NonInteractive on the command line. An agent with
# a real interactive terminal cannot be told apart from the user; that is a documented limit.
function Test-InteractiveUserShell {
    if (-not [System.Environment]::UserInteractive) { return $false }
    try { if ([System.Console]::IsInputRedirected) { return $false } } catch { return $false }
    if ($Host.Name -ne "ConsoleHost") { return $false }
    foreach ($arg in [System.Environment]::GetCommandLineArgs()) { if ([string]$arg -match '^[-/]noni') { return $false } }
    return $true
}

# --- v3.20.1: preset - show or set the task's depth level ---
#
# Without -Set it reads and writes nothing. With -Set it rewrites the Status section through
# the one builder and nothing else. It refuses a value it does not know, a change while a turn
# runs, and a lower level while the task touches a sensitive area. The roles window runs this
# command for its Depth row and holds no rule of its own.
# v3.20.2 (review fix): the only way an integrity hold is lifted, by the user at a prompt (no
# -Yes, no redirected input). It restores nothing: the user checks the protocol files and .git
# and puts them right (git status, git diff, git restore). It refuses while a protocol file
# cannot be written or AI_HANDOFF.md has no single sound Status section, and then removes every
# copy of the hold. The record holds only a reason and a time, so it has nothing to apply.
function Invoke-IntegrityClear {
    $present = @(Get-IntegrityHoldPaths | Where-Object { Test-Path -LiteralPath $_ })
    if ($present.Count -eq 0) {
        Write-Host ""
        Write-Host "integrity-clear: there is no integrity hold in this project. Nothing to do."
        Write-Host ""
        return
    }
    if ($Yes) {
        Write-Host ""
        Write-Host "integrity-clear: blocked."
        Write-Host "Reason:      -Yes is not accepted. Only the user lifts an integrity hold, by typing 'clear' at the prompt this command shows."
        Write-Host "The hold stays."
        Write-Host ""
        exit 1
    }
    Write-Host ""
    Write-Host "Integrity hold:"
    foreach ($path in $present) {
        $reason = ""
        try { $reason = [string]((Get-IntegrityHoldPathRaw -Path $path) | ConvertFrom-Json -ErrorAction Stop).reason } catch { $reason = "" }
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = "(no readable reason)" }
        Write-Host "  $path"
        Write-Host "    $reason"
    }
    $gitNow = Get-GitIdentity
    Write-Host ""
    Write-Host "Check these yourself before you clear it (git status, git diff; restore from git what is wrong):"
    foreach ($rel in $ProtocolEvidenceFiles) { if (Test-Path -LiteralPath (Join-Path (Get-Location) $rel)) { Write-Host "  - $rel" } }
    Write-Host "  - .git is a $($gitNow.Kind) and points to $($gitNow.GitDir)"
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($rel in $ProtocolEvidenceFiles) {
        $full = Join-Path (Get-Location) $rel
        if (-not (Test-Path -LiteralPath $full)) { continue }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { $problems.Add("$rel is not a file; remove it or restore it from git"); continue }
        try {
            $stream = [System.IO.File]::Open($full, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
            $stream.Dispose()
        } catch { $problems.Add("$rel cannot be read and written ($($_.Exception.Message)); fix its read-only flag or access list, for example: icacls `"$rel`" /reset") }
    }
    if (-not (Test-Path -LiteralPath $HandoffFile -PathType Leaf)) {
        $problems.Add("AI_HANDOFF.md is missing; restore it")
    } else {
        $doc = @(Get-Content -Encoding UTF8 -LiteralPath $HandoffFile)
        $statusHeadings = @($doc | Where-Object { ([string]$_).TrimEnd() -ieq "## Status" }).Count
        $structure = Get-HandoffStructureError -FromLines $doc
        $docState = Read-HandoffState -Lines $doc
        if ($statusHeadings -ne 1) { $problems.Add("AI_HANDOFF.md has $statusHeadings '## Status' sections; it needs exactly one") }
        elseif ($structure -ne "") { $problems.Add($structure) }
        else {
            $statusLines = @(Get-SectionLines -Lines $doc -Heading "Status")
            $stateLines = @($statusLines | Where-Object { $_ -match '^- State:' }).Count
            $waitingLines = @($statusLines | Where-Object { $_ -match '^- Waiting For:' }).Count
            if ($stateLines -ne 1 -or $waitingLines -ne 1) { $problems.Add("the Status section of AI_HANDOFF.md has $stateLines '- State:' and $waitingLines '- Waiting For:' lines; it needs exactly one of each") }
            elseif (-not $ActionMap.ContainsKey([string]$docState.State)) { $problems.Add("the Status section of AI_HANDOFF.md says 'State: $($docState.State)', which is not a state of this protocol") }
            elseif (@("Master", "Implementer", "Reviewer", "User", "Codex", "Claude Code") -notcontains [string]$docState.WaitingFor) { $problems.Add("the Status section of AI_HANDOFF.md says 'Waiting For: $($docState.WaitingFor)', which is not Master, Implementer, Reviewer or User") }
        }
    }
    if (-not (Test-InteractiveUserShell)) { $problems.Add("this shell is not interactive (its input is redirected, or the host runs without a console prompt), and that is how an agent runs a command. Run it in your own terminal.") }
    if ($problems.Count -gt 0) {
        Write-Host ""
        Write-Host "integrity-clear: blocked. The hold stays."
        foreach ($problem in $problems) { Write-Host "Reason:      $problem" }
        Write-Host ""
        exit 1
    }
    Write-Host ""
    $confirm = Read-Host 'Type "clear" if you have checked these files and want the hold lifted, or press Enter to cancel'
    if ($null -eq $confirm -or $confirm.Trim() -cne "clear") {
        Write-Host "Cancelled. The hold stays."
        exit 2
    }
    $notRemoved = @()
    foreach ($path in $present) { try { Set-ProtocolFileBytes -Path $path -Bytes $null } catch { $notRemoved += "${path}: $($_.Exception.Message)" } }
    if ($notRemoved.Count -gt 0) {
        Write-Host "integrity-clear: the hold could not be removed from: $([string]::Join('; ', $notRemoved))"
        exit 1
    }
    Write-Host "integrity-clear: the integrity hold is lifted (every copy removed). Nothing was restored: the files are as you left them."
    Write-Host "No turn was started and no git action was run."
    Write-Host ""
}

function Invoke-Preset {
    $presetState = Get-TaskPresetState
    if (-not $ScriptBoundParameters.ContainsKey('Set')) {
        Write-Host ""
        Write-Host "Task Preset: $($presetState.Display)"
        Write-Host "  Declared:    $(if ($presetState.Declared) { $presetState.DeclaredValue } else { 'no line (standard)' })"
        if ($presetState.Required) {
            Write-Host "  Required:    critical, because the task touches: $([string]::Join(', ', $presetState.Reasons))"
            Write-Host "               It cannot be lowered while that is so."
        }
        if ($presetState.HoldText -ne "") {
            Write-Host "  Quick hold:  $($presetState.HoldText)."
            Write-Host "               Reinstall the dependencies yourself (npm ci), check the change, then: .\scripts\handoff.ps1 preset -Set quick"
        }
        if ($presetState.Ok -and $presetState.Effective -eq "critical") {
            Write-Host "  Reviews:     $(Get-CriticalReviewProgressLine -Files @(Get-ReleaseChangedFiles))"
            Write-Host "  Rule:        two reviews through review-run and review-apply: the code review, then a security"
            Write-Host "               review. A review taken by hand does not count. Commit and release need both."
        } elseif ($presetState.Ok -and $presetState.Effective -eq "quick") {
            Write-Host "  Rule:        no independent review. The Implementer, then the Verifier, then you: read the diff"
            Write-Host "               and commit with your token. The commit needs a Verifier PASS for these bytes and"
            Write-Host "               at most $QuickFileCap changed files (now $($presetState.FileCount)). For a review: .\scripts\handoff.ps1 preset -Set standard"
        } elseif ($presetState.Ok) {
            if ($presetState.QuickOverCap) {
                Write-Host "  Quick:       declared, but the task has $($presetState.FileCount) changed files and quick allows $QuickFileCap; it needs a normal review."
            }
            Write-Host "  Rule:        one review, as always. Raise it with: .\scripts\handoff.ps1 preset -Set critical"
            Write-Host "               A small task (at most $QuickFileCap files, no sensitive area) can skip it: preset -Set quick"
        }
        Write-Host ""
        if (-not $presetState.Ok) { exit 1 }
        return
    }
    $wanted = ([string]$Set).Trim().ToLowerInvariant()
    if ($TaskPresetValues -notcontains $wanted) {
        Write-Host ""
        Write-Host "preset: blocked."
        Write-Host "Reason:      -Set must be standard, critical or quick (got: '$Set')."
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }
    if (Test-TurnRunning) {
        Write-Host ""
        Write-Host "preset: blocked."
        Write-Host "Reason:      a turn is running in this project. Change the level when it has finished."
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }
    if ($wanted -eq "standard" -and $presetState.Required) {
        Write-Host ""
        Write-Host "preset: blocked."
        Write-Host "Reason:      this task touches $([string]::Join(', ', $presetState.Reasons)). A task that touches a sensitive area is critical, and nothing lowers it while that is so."
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }
    # v3.20.2: quick never applies to a sensitive task, whoever asks.
    if ($wanted -eq "quick" -and $presetState.Required) {
        Write-Host ""
        Write-Host "preset: blocked."
        Write-Host "Reason:      this task touches $([string]::Join(', ', $presetState.Reasons)). A task that touches a sensitive area is critical; quick never applies to it."
        Write-Host "Nothing was changed."
        Write-Host ""
        exit 1
    }
    # v3.20.2 (review fix): quick is the user's action, typed at a prompt. -Yes is refused for
    # it, and so is a shell whose input is redirected or whose host is not interactive: that is
    # how an agent runs a command. Raising to standard or critical keeps -Yes.
    if ($wanted -eq "quick") {
        $quickRefusal = ""
        if ($Yes) {
            $quickRefusal = "-Yes is not accepted for quick. Only the user sets quick, by typing 'quick' at the prompt this command shows."
        } elseif (-not (Test-InteractiveUserShell)) {
            $quickRefusal = "this shell is not interactive (its input is redirected, or the host runs without a console prompt), and that is how an agent runs a command. Only the user sets quick, in their own terminal or from the roles window."
        }
        if ($quickRefusal -ne "") {
            Write-Host ""
            Write-Host "preset: blocked."
            Write-Host "Reason:      $quickRefusal"
            Write-Host "Nothing was changed."
            Write-Host ""
            exit 1
        }
    }
    # v3.20.2: the two states quick moves between. A quick task the Implementer left at
    # READY_FOR_REVIEW has no Reviewer to wait for, so setting quick (again) moves it to
    # IMPLEMENTED / Waiting For: User; a quick task at IMPLEMENTED that the user sends to a
    # review moves to READY_FOR_REVIEW / Waiting For: Reviewer. Nothing else moves.
    $newState = $State
    $newWaitingFor = $WaitingFor
    if ($wanted -eq "quick" -and $State -eq "READY_FOR_REVIEW" -and $WaitingFor -eq "Reviewer" -and $presetState.FileCount -le $QuickFileCap) {
        $newState = "IMPLEMENTED"; $newWaitingFor = "User"
    } elseif ($wanted -ne "quick" -and $presetState.QuickDeclared -and $State -eq "IMPLEMENTED" -and $WaitingFor -eq "User") {
        $newState = "READY_FOR_REVIEW"; $newWaitingFor = "Reviewer"
    }
    $moves = ($newState -ne $State)
    $clearsHold = ($wanted -eq "quick" -and $presetState.HoldText -ne "")
    if (-not $moves -and -not $clearsHold -and $presetState.Ok -and $presetState.DeclaredValue -eq $wanted -and ($presetState.Declared -or $wanted -eq "standard")) {
        Write-Host ""
        Write-Host "preset: the task is already $wanted$(if (-not $presetState.Declared) { ' (no line means standard)' }). Nothing to change."
        Write-Host ""
        return
    }
    Write-Host ""
    Write-Host "Changing the task's depth level."
    Write-Host "  Task:        $CurrentTask ($State)"
    Write-Host "  From:        $($presetState.Display)"
    Write-Host "  To:          $wanted"
    if ($wanted -eq "critical") {
        Write-Host "  Means:       two reviews through review-run: the code review, then a security review."
        if ($State -eq "REVIEW_DONE") {
            Write-Host "               This task is at REVIEW_DONE; commit-check will refuse it until both passes are done."
        }
    } elseif ($wanted -eq "quick") {
        Write-Host "  Means:       $QuickDisplay"
        Write-Host "               The Implementer, then the Verifier, then your commit; no Reviewer runs."
        if ($presetState.FileCount -gt $QuickFileCap) {
            Write-Host "               This task has $($presetState.FileCount) changed files and quick allows $QuickFileCap, so it stays standard until it has fewer."
        }
        if ($clearsHold) {
            Write-Host "  Hold:        $($presetState.HoldText)."
            Write-Host "               Setting quick clears it. Reinstall the dependencies first (npm ci) if you have not."
        }
    }
    if ($moves) {
        Write-Host "  State:       $State / Waiting For: $WaitingFor -> $newState / Waiting For: $newWaitingFor"
    }
    Write-Host "  Changes:     the Task Preset line$(if ($clearsHold) { ' and the Quick Hold line' }) in the Status section of AI_HANDOFF.md."
    Write-Host "  Never:       no git, deploy, database or secret action; no turn is started."
    Write-Host ""
    if ($wanted -eq "quick") {
        $confirm = Read-Host 'quick means no independent review: you are the reviewer. Type "quick" to set it, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -cne "quick") {
            Write-Host "Cancelled."
            exit 2
        }
    } elseif ($Yes) {
        Write-Host "Confirmation: -Yes supplied; applying without an interactive prompt."
    } else {
        $confirm = Read-Host 'Type "yes" to change the level, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            exit 2
        }
    }
    $cur = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $date = (Get-Date).ToString("yyyy-MM-dd")
    $statusBody = New-HandoffStatusBody -StateValue $newState -WaitingForValue $newWaitingFor -UpdatedBy "User (handoff.ps1 preset)" -UpdatedAt $date -Task $CurrentTask -ProfileValue $HandoffModelProfile -FromLines $cur -TaskPreset $wanted -ClearQuickHold:$clearsHold
    $result = Set-HandoffSectionBody -Lines $cur -Heading "Status" -NewBody $statusBody
    if (-not $result.Ok) {
        Write-Host "preset: blocked. AI_HANDOFF.md has no '## Status' section to rewrite. Nothing was changed."
        exit 1
    }
    Set-Content -Path $HandoffFile -Value ($result.Lines -join "`n") -Encoding utf8 -ErrorAction Stop
    $script:Lines = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $script:State = $newState
    $script:WaitingFor = $newWaitingFor
    $after = Get-TaskPresetState
    Write-Host "preset: applied."
    Write-Host "Task Preset: $($after.Display)"
    if ($moves) { Write-Host "State:       $newState / Waiting For: $newWaitingFor" }
    if ($after.Ok -and $after.Effective -eq "quick" -and $newState -eq "IMPLEMENTED") {
        Write-Host "Next:        .\scripts\handoff.ps1 verify, read the diff, then .\scripts\handoff.ps1 commit-check"
    } elseif ($moves -and $newState -eq "READY_FOR_REVIEW") {
        Write-Host "Next:        .\scripts\handoff.ps1 review-run"
    }
    Write-Host "No turn was started and no git action was run."
    Write-Host ""
}

function Get-NextTurnModelLines {
    param([string]$Tool)
    $identity = Resolve-ToolIdentity -Tool $Tool
    if (-not $identity.Ok -or $identity.Kind -ne "tool") { return @() }
    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add("")
    $out.Add("## Model For This Turn")
    if (-not $script:ModelSelection.Ok) {
        $out.Add("Model routing is BLOCKED - run handoff.ps1 models before this turn.")
        return $out.ToArray()
    }
    if ($identity.Canonical -eq "codex") {
        $label = "Codex model"; $model = $script:ModelSelection.CodexModel; $source = $script:ModelSelection.CodexSource
        $out.Add("Profile: $($script:ModelSelection.CodexEffectiveProfile)")
    } else {
        $label = "Claude model"; $model = $script:ModelSelection.ClaudeModel; $source = $script:ModelSelection.Source
        $out.Add("Profile: $($script:ModelSelection.EffectiveProfile)")
    }
    $out.Add("$($label): $model ($source)")
    if ($identity.Canonical -eq "codex" -and $script:ModelSelection.CodexUsesConcreteEffort) {
        $out.Add("Codex reasoning effort: $($script:ModelSelection.CodexEffort) ($($script:ModelSelection.CodexEffortSource))")
    }
    if ($model -eq "inherit") {
        $out.Add("No model is mapped for this profile: keep the model your window already uses.")
    } else {
        $out.Add("If your open window runs a different model, start a new window on this one instead of switching inside the conversation. A switch resends the whole conversation to the new model without its cache; a new window loses nothing, because the state is in AI_HANDOFF.md and this file.")
    }
    # v3.10.1: one real window spent 35 of 116 calls checking on commands that were still
    # running, each check resending a context that had grown to 140k tokens.
    # v3.11.0: the instruction alone did not stop it, so the commands now detach.
    $out.Add("One window, one protocol turn: from an agent window, cycle, loop, review-run and master-run start in the background and return at once. End your turn then; do not check on the run. Open a new window for the next task.")
    return $out.ToArray()
}

function Get-NextTurnIndependenceLines {
    param([string]$Tool)
    return @(
        "",
        "## Review Independence",
        (Get-SingleVendorReviewLine -Tool $Tool),
        "Take this turn with handoff.ps1 review-run, then handoff.ps1 review-apply. A verdict written by hand in this window is refused by commit-check, commit-approved and release-check."
    )
}

function Invoke-Next {
    param([bool]$MenuMode = $false, [bool]$Silent = $false)

    $entry = $ActionMap[$State]
    if (-not $entry) {
        Write-Host "Unrecognized state: $State. Inspect AI_HANDOFF.md manually."
        return
    }

    # Resolve the acting tool from the state's role (authoritative, swap-correct)
    $role    = $entry.Role
    $expTool = Resolve-Actor -Role $role -Binding $Binding

    # Turn-ownership / mismatch: Waiting For must be the expected role or the resolved tool.
    # On mismatch, route to User instead of generating a normal prompt for the wrong actor.
    $isMismatch = ($WaitingFor -ne "(unknown)") -and ($WaitingFor -ne $role) -and ($WaitingFor -ne $expTool)

    if ($isMismatch) {
        $actor      = "User"
        $roleLabel  = "handoff mismatch"
        $actionLine = "Resolve handoff mismatch. State $State normally expects Waiting For: $role ($expTool), but found: $WaitingFor."
        $afterLine  = "Correct Waiting For in AI_HANDOFF.md to match the expected role for this state."
    } else {
        $actor      = $expTool
        $roleLabel  = $role
        $actionLine = $entry.Action
        $afterLine  = $entry.After
    }
    $nextStep   = Get-SectionContent -Lines $Lines -Heading "Next Recommended Step"

    $keyContext = ""
    if ($State -eq "READY_FOR_REVIEW" -or $State -eq "PLAN_READY_FOR_REVIEW") {
        $changedContent = Get-SectionContent -Lines $Lines -Heading "Changed Files"
        if ($changedContent -ne "") { $keyContext = "Changed Files:`n$changedContent" }
    }

    $timestamp = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
    $ntLines   = [System.Collections.Generic.List[string]]::new()
    $ntLines.Add("# Next Turn Entry Brief")
    $ntLines.Add("Generated: $timestamp")
    $ntLines.Add("Actor: $actor ($roleLabel)")
    $ntLines.Add("State: $State")
    $ntLines.Add("Current Task: $CurrentTask")
    $ntLines.Add("")
    $ntLines.Add("NOTE: This file is a convenience summary. Read the AI_HANDOFF.md sections this turn needs (see the section map below) before acting.")
    $ntLines.Add("")
    $ntLines.Add("## Your Action This Turn")
    $ntLines.Add($actionLine)
    $ntLines.Add("")
    $ntLines.Add("## Next Recommended Step (from AI_HANDOFF.md)")
    if ($nextStep -ne "") { $ntLines.Add($nextStep) } else { $ntLines.Add("(none - see AI_HANDOFF.md)") }
    if ($keyContext -ne "") { $ntLines.Add(""); $ntLines.Add("## Key Context"); $ntLines.Add($keyContext) }
    # v3.17.0: a Reviewer turn under single-vendor review says so, and says why a verdict
    # written in this window will not count. Same lines in handoff.sh and next-step.
    if (-not $isMismatch -and $role -eq "Reviewer" -and (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer)) {
        foreach ($independenceLine in (Get-NextTurnIndependenceLines -Tool $Binding.Reviewer)) { $ntLines.Add($independenceLine) }
    }
    # v3.20.2: an implementation turn on a quick task says so, and where the turn ends.
    if (-not $isMismatch -and $State -eq "READY_FOR_IMPLEMENTATION") {
        $ntPreset = Get-TaskPresetState
        if ($ntPreset.Ok -and $ntPreset.Effective -eq "quick") {
            $ntLines.Add("")
            $ntLines.Add("## Task Preset")
            $ntLines.Add("Task Preset: $QuickDisplay")
            $ntLines.Add("No Reviewer takes this task. When you finish, set State: IMPLEMENTED and Waiting For: User (not READY_FOR_REVIEW). The Verifier then runs, and the user reads the diff and commits. Keep the change to at most $QuickFileCap files, outside secrets, database, auth and payments; more makes it a standard task.")
        }
    }

    # v3.10.0: name the model this turn should run on. A person driving a window cannot see
    # the task's profile, so a Master left on the strongest model ran ordinary turns on it
    # and a high_reasoning task ran on whatever the window happened to use. Same lines in
    # handoff.sh.
    if (-not $isMismatch -and $actor -ne "User") {
        foreach ($modelLine in (Get-NextTurnModelLines -Tool $actor)) { $ntLines.Add($modelLine) }
    }

    # v3.8.0: a line-numbered map of AI_HANDOFF.md, so the next actor reads the sections its
    # turn needs instead of the whole file. The handoff grows with every investigation, and a
    # Master that re-reads all of it pays for that again on every later tool call.
    $sectionMap = [System.Collections.Generic.List[string]]::new()
    $handoffLineArray = @($Lines)
    for ($i = 0; $i -lt $handoffLineArray.Count; $i++) {
        if ($handoffLineArray[$i] -match '^## ') { $sectionMap.Add("- line $($i + 1): $($handoffLineArray[$i].TrimEnd())") }
    }
    if ($sectionMap.Count -gt 0) {
        $ntLines.Add("")
        $ntLines.Add("## AI_HANDOFF.md Sections (line numbers)")
        foreach ($mapEntry in $sectionMap) { $ntLines.Add($mapEntry) }
    }

    if ($afterLine -ne "") { $ntLines.Add(""); $ntLines.Add("## After You Finish"); $ntLines.Add($afterLine) }

    $ntPath = Join-Path (Get-Location) "NEXT_TURN.md"
    # -ErrorAction Stop: write failures must be terminating so callers' try/catch
    # blocks fire and the workflow fails closed instead of reporting a handoff that
    # was never written.
    Set-Content -Path $ntPath -Value (Add-NextTurnStamp -Body ($ntLines -join "`n")) -Encoding utf8 -ErrorAction Stop

    $pasteInstruction = "Read NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state."

    if (-not $Silent) {
        Write-Host ""
        Write-Host "NEXT_TURN.md written."
        Write-HandoffHealthNotice -Health (Get-HandoffHealth -Path $HandoffFile)

        if ($isMismatch) {
            Write-Host "WARNING: State $State expects Waiting For: $role ($expTool), but found: $WaitingFor."
            Write-Host "Next actor: User - resolve the handoff mismatch in AI_HANDOFF.md before continuing."
            Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
        } elseif ($actor -eq "User") {
            Write-Host "Next actor: User"
            Write-Host (Get-StopCategoryLine -ForState $State -ActorTool "User")
            Write-Host "No tool handoff needed."
            Write-Host "Review the status, start a new request, or run commit-check if you are about to commit."
        } else {
            Write-Host "Open:  $actor  (role: $role)"
            Write-Host "Paste: $pasteInstruction"
            Write-Host (Get-StopCategoryLine -ForState $State -ActorTool $actor)
            Write-Host ""

            # v3.4.1: lead with the automated route when one exists.
            #
            # This command printed "Open / Paste" and nothing else, so the manual
            # window handoff read as THE way to take a turn - even for roles that
            # have had a verified callable adapter since v1.3.0. The information was
            # in `adapters`, which nobody opens. A default command should offer the
            # best available route and keep the manual one as the fallback.
            $turnAdapter = Resolve-TurnAdapter -ForState $State -Role $role -Tool $actor
            if ($turnAdapter.Callable) {
                Write-Host "Automated route available - no paste required:"
                Write-Host "  $($turnAdapter.NextStep)"
                if ($role -eq "Reviewer" -and (Test-SingleVendorReview -Reviewer $Binding.Reviewer -Implementer $Binding.Implementer)) {
                    Write-Host "Single-vendor review: a review taken by pasting this prompt will not count; commit-check accepts only the review-run verdict."
                } else {
                    Write-Host "Manual paste above remains valid if you prefer to drive the turn yourself."
                }
                Write-Host ""
            }

            if ($Clip -or $MenuMode) {
                try {
                    Set-Clipboard -Value $pasteInstruction
                    if ($MenuMode) {
                        Write-Host "Copied to clipboard. Open $actor and press Ctrl+V."
                    } else {
                        Write-Host "Copied to clipboard. Paste with Ctrl+V."
                    }
                } catch {
                    Write-Host "Could not copy to clipboard: $_"
                    Write-Host "Copy the Paste line manually."
                }
            } else {
                Write-Host "Copy the Paste line manually."
            }
        }
    }
    Write-Host ""
}

function Invoke-Start {
    param([string]$Request)

    if (-not $Request) {
        Write-Host 'Usage: handoff.ps1 start "<natural user request>"'
        return
    }

    $requestPath = Join-Path (Get-Location) "USER_REQUEST.md"
    Set-Content -Path $requestPath -Value $Request -Encoding utf8
    Write-Host ""
    Write-Host "USER_REQUEST.md written."

    # Safety fallback: warn if not gitignored (pre-v0.10.0 installs).
    #
    # Until v3.4.1 this parsed .gitignore by hand and compared against the bare
    # name "USER_REQUEST.md". The shipped .gitignore correctly uses the
    # root-anchored form "/USER_REQUEST.md", so the check never matched and a
    # correctly configured repository was warned on every start. A safety tool
    # that cries wolf teaches the user to ignore it.
    #
    # Ask Git instead. git check-ignore understands anchoring, negation,
    # directory rules, and every other .gitignore semantic we would otherwise
    # have to reimplement.
    if (-not (Test-PathIgnoredByGit -RelativePath "USER_REQUEST.md")) {
        Write-Host "WARNING: USER_REQUEST.md is not ignored by Git. Add /USER_REQUEST.md to .gitignore to avoid committing user requests."
    }

    $handoffPath = Join-Path (Get-Location) "AI_HANDOFF.md"
    if (Test-Path $handoffPath) {
        $safeToOpenNewTask = (
            ($State -eq "WAITING_FOR_USER" -and $WaitingFor -eq "User" -and $CurrentTask -eq "Initial setup") -or
            ($State -eq "REVIEW_DONE" -and $WaitingFor -eq "User") -or
            ($State -eq "BLOCKED" -and $WaitingFor -eq "User") -or
            # v3.20.2: a quick task committed from IMPLEMENTED is finished too.
            (Test-QuickClosed)
        )
        if ($safeToOpenNewTask) {
            $tree = Get-WorkingTreeState
            if ($tree.Ok -and $tree.Files.Count -eq 0) {
                $date = (Get-Date).ToString("yyyy-MM-dd")
                $taskLine = ($Request -replace '[\r\n]+', ' ').Trim()
                # v3.20.1: the Status section comes from the one builder; a new task starts at standard.
                $startStatus = (New-HandoffStatusBody -StateValue "NEEDS_ANALYSIS" -WaitingForValue "Master" -UpdatedBy "User" -UpdatedAt $date -Task $taskLine -ProfileValue "auto" -NewTask) -join "`r`n"
                $handoffContent = @"
# AI Handoff

## Status
$startStatus

## Last Update
- Actor: User
- Date: $date
- Task: Started a new handoff request with `handoff.ps1 start`.

## Task Actors
- Implementer: TBD
- Reviewer: TBD

## Done
- None yet - this task has not started.

## Changed Files
- None yet

## Verification
- Commands Run: none yet
- Build: not run
- Lint: not run
- Tests: not run
- Manual Check: not run

## Dialogue / Open Questions
- None

## Open Issues
- None.

## Risks / Notes
- AI_HANDOFF.md is local coordination and must not be committed.

## Next Recommended Step
- Master: read USER_REQUEST.md, route through the Decision Router, assign Task Actors, and set the appropriate next state.
"@
                # v3.4.1 (G5): archive before reset, and fail closed. The record about
                # to be overwritten is the only copy of who did what on the finished
                # task; refusing to start is strictly better than losing it.
                $archive = Save-HandoffArchive -HandoffPath $handoffPath -Label $CurrentTask
                if (-not $archive.Ok) {
                    Write-Host ""
                    Write-Host "BLOCKED: AI_HANDOFF.md was NOT reset because it could not be archived."
                    Write-Host "Reason: $($archive.Error)"
                    Write-Host "The existing handoff record is untouched. Resolve the archive problem and run start again."
                    Write-Host ""
                    return
                }
                $archiveRelative = $archive.Path.Substring((Get-Location).Path.Length).TrimStart('\', '/')
                Write-Host "Archived previous handoff -> $archiveRelative"
                Write-Host "  SHA256: $($archive.Hash)  (verified)"

                Set-Content -Path $handoffPath -Value $handoffContent -Encoding utf8
                Write-Host "AI_HANDOFF.md prepared for Master analysis."
            } elseif ($tree.Ok) {
                Write-Host "WARNING: AI_HANDOFF.md was not reset because non-local working-tree changes exist."
                Write-Host "Commit, stash, or resolve these files first:"
                foreach ($f in $tree.Files) { Write-Host "  $f" }
            } else {
                Write-Host "WARNING: AI_HANDOFF.md was not reset because git status could not be checked."
            }
        }
    }
    $masterTool = Resolve-Actor -Role "Master" -Binding $Binding
    $masterPrompt = "Use the codex-claude-handoff skill.`nRead USER_REQUEST.md for the user's request.`nRead AI_HANDOFF.md for current handoff state.`nRead .ai/roles/ROLE_ASSIGNMENT.md to confirm you hold the Master role.`nRead .agents/skills/codex-claude-handoff/SKILL.md as local protocol instructions, and follow the Context Budget in MASTER.md: look protocol rules up by section instead of reading protocol documents in full, and delegate repository investigation to the Implementer.`nRoute the request through the Decision Router.`nWhen correctness depends on current repo behavior, local implementation details, or verification constraints, default to a read-only Implementer investigation pass (NEEDS_INVESTIGATION) before finalizing the task.`nIf the request is advisory-only, answer directly and do not update AI_HANDOFF.md - but append any decision the user confirms during that conversation to DECISIONS.md, which accumulates across tasks and is never reset by start.`nUpdate AI_HANDOFF.md only if the protocol requires investigation, planning, implementation, user decision tracking, or review."

    Write-Host ""
    Write-Host "=== Master Entry Prompt (open: $masterTool) ==="
    Write-Host $masterPrompt
    Write-Host ""

    if ($Clip) {
        try {
            Set-Clipboard -Value $masterPrompt
            Write-Host "Prompt copied to clipboard."
        } catch {
            Write-Host "Could not copy to clipboard: $_"
        }
    }
}

function Invoke-CommitCheck {
    $plan = Get-CommitPlan
    Show-CommitPlan -CommitMessage $Message -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "commit-check: blocked."
        foreach ($err in $plan.Errors) { Write-Host "Reason: $err" }
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }
    Write-Host "commit-check: ready for explicit authorization."
    Write-Host "To execute from Codex Window Mode after user approval, run:"
    $shownMessage = if ([string]::IsNullOrWhiteSpace($Message)) { "<message>" } else { $Message }
    Write-Host "  handoff.ps1 commit-approved -Message `"$shownMessage`" -Authorize `"I_AUTHORIZE_COMMIT`""
    Write-Host ""
}

function Get-ReleaseChangedFiles {
    param([string[]]$FromLines = $Lines)
    $changedFilesLines = Get-SectionLines -Lines $FromLines -Heading "Changed Files"
    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $changedFilesLines) {
        $trimmed = $line.Trim()
        if ($trimmed -notmatch '^-\s+') { continue }
        $entry = $trimmed -replace '^-\s+', ''
        if ($entry -match '^`([^`]+)`') {
            # v3.10.1: agents write "- `path` (a note)". The path is what the backticks hold;
            # before this, the note became part of the path and the exact-scope check failed.
            $entry = $Matches[1]
        } else {
            $entry = $entry -replace '`', ''
            if ($entry -match '^(.+?)\s+-\s+.+$') { $entry = $Matches[1].Trim() }
        }
        # v3.10.1: a trailing status such as "(new)" describes the change, not the path.
        $entry = $entry -replace '\s+\((?i:new|new file|added|modified|updated|changed|deleted|removed|renamed)\)$', ''
        $entry = $entry.Trim()
        if ($entry -ne "" -and $entry -ne "None yet" -and ($LocalHandoffFiles -notcontains $entry)) {
            $files.Add($entry)
        }
    }
    return $files
}

# v3.4.1: shares the single encoding-explicit, NUL-delimited capture with
# Get-WorkingTreeState. Both gates must agree on what a changed file is; two
# parsers meant two answers for the same repository.
function Get-GitChangedFilesForRelease {
    $status = Get-GitStatusFields
    if (-not $status.Ok) { return @{ Ok = $false; Files = [System.Collections.Generic.List[string]]::new() } }
    return @{ Ok = $true; Files = (ConvertFrom-GitStatusFields -Fields $status.Fields) }
}

function Get-TaskActors {
    $implementers = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $reviewers = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $taskActorLines = Get-SectionLines -Lines $Lines -Heading "Task Actors"
    foreach ($line in $taskActorLines) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^-\s*Implementer:\s*(.+)$') {
            $value = $Matches[1].Trim()
            if ($value -ne "") { [void]$implementers.Add($value) }
        }
        if ($trimmed -match '^-\s*Reviewer:\s*(.+)$') {
            $value = $Matches[1].Trim()
            if ($value -ne "") { [void]$reviewers.Add($value) }
        }
    }
    $implementer = if ($implementers.Count -eq 1) { @($implementers)[0] } else { "" }
    $reviewer = if ($reviewers.Count -eq 1) { @($reviewers)[0] } else { "" }
    return @{
        Implementer = $implementer
        Reviewer = $reviewer
        ImplementerCount = $implementers.Count
        ReviewerCount = $reviewers.Count
    }
}

function Test-SameFileSet {
    param([object[]]$Expected, [object[]]$Actual)
    # Build sets defensively: an empty collection binds as $null to an [object[]]
    # parameter, and HashSet's (IEnumerable, comparer) constructor throws
    # "Value cannot be null" on a null source. foreach over $null is a no-op.
    # v3.4.3: Ordinal, not OrdinalIgnoreCase. On a case-sensitive filesystem README.md
    # and readme.md are two different files, and this comparison decides what gets
    # committed and released. Treating them as one was a correctness hole in the most
    # important check the protocol has. It never bit on Windows; it would on the Linux
    # and macOS volumes the Bash entry point exists to support.
    $expectedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($e in $Expected) { [void]$expectedSet.Add([string]$e) }
    $actualSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($a in $Actual) { [void]$actualSet.Add([string]$a) }
    return $expectedSet.SetEquals($actualSet)
}

# When two file sets differ only by letter case, "does not match" printed over two lists
# that look identical is a message nobody can act on. Detect that case so the caller can
# name it.
function Test-FileSetDiffersOnlyByCase {
    param([object[]]$Expected, [object[]]$Actual)
    $exactExpected = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($e in $Expected) { [void]$exactExpected.Add([string]$e) }
    $exactActual = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($a in $Actual) { [void]$exactActual.Add([string]$a) }
    if ($exactExpected.SetEquals($exactActual)) { return $false }

    $looseExpected = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $Expected) { [void]$looseExpected.Add([string]$e) }
    $looseActual = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($a in $Actual) { [void]$looseActual.Add([string]$a) }
    return $looseExpected.SetEquals($looseActual)
}

# A dirty tree is expected after a Reviewer BLOCKED verdict: the Implementer must
# correct the already-reviewed files in place. Permit that resume only when the
# current dirty file set matches AI_HANDOFF.md Changed Files exactly. Arbitrary
# dirty READY_FOR_IMPLEMENTATION states remain blocked.
function Get-ReviewerBlockedResumePlan {
    param(
        [hashtable]$Tree,
        [string]$StateValue = $State,
        [string]$WaitingForValue = $WaitingFor,
        [string[]]$HandoffLines = $Lines
    )

    $expected = @(Get-ReleaseChangedFiles -FromLines $HandoffLines)
    $lastUpdate = (Get-SectionLines -Lines $HandoffLines -Heading "Last Update") -join "`n"
    $implementer = Resolve-Actor -Role "Implementer" -Binding $Binding
    $isBlockedCorrection = ($StateValue -eq "READY_FOR_IMPLEMENTATION") -and
        (($WaitingForValue -eq "Implementer") -or ($WaitingForValue -eq $implementer)) -and
        ($lastUpdate -match '(?im)^-\s*Verdict:\s*BLOCKED\s*$')
    $exactScope = $Tree.Ok -and ($expected.Count -gt 0) -and
        (Test-SameFileSet -Expected $expected -Actual $Tree.Files)

    return @{
        Allowed = ($isBlockedCorrection -and $exactScope)
        IsBlockedCorrection = $isBlockedCorrection
        ExactScope = $exactScope
        ExpectedFiles = $expected
    }
}

function Get-FileSetFingerprint {
    param([object[]]$Files)
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($file in @($Files | Sort-Object)) {
        $path = Join-Path (Get-Location) ([string]$file)
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash
            $parts.Add("$file|file|$hash")
        } elseif (Test-Path -LiteralPath $path) {
            $parts.Add("$file|non-file")
        } else {
            $parts.Add("$file|missing")
        }
    }
    return ($parts -join "`n")
}

function Test-FileContentMatch {
    param([string]$Left, [string]$Right)
    if (-not (Test-Path $Left) -or -not (Test-Path $Right)) { return $false }
    $leftHash = (Get-FileHash -Algorithm SHA256 -Path $Left).Hash
    $rightHash = (Get-FileHash -Algorithm SHA256 -Path $Right).Hash
    return $leftHash -eq $rightHash
}

function Invoke-ReleasePreflightChecks {
    param([object[]]$ReleaseFiles)

    Write-Host ""
    Write-Host "Pre-release checks"

    & git diff --check
    if ($LASTEXITCODE -ne 0) {
        Write-Host "FAILED: git diff --check"
        return $false
    }
    Write-Host "OK: git diff --check"

    foreach ($file in $ReleaseFiles) {
        if ($file -like "*.ps1" -and (Test-Path $file)) {
            $tokens = $null
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file), [ref]$tokens, [ref]$errors) | Out-Null
            if ($errors.Count -gt 0) {
                Write-Host "FAILED: PowerShell parser $file"
                foreach ($err in $errors) { Write-Host "  $($err.Message)" }
                return $false
            }
            Write-Host "OK: PowerShell parser $file"
        }
    }

    $bashCmd = Get-Command bash -ErrorAction SilentlyContinue
    foreach ($file in $ReleaseFiles) {
        if ($file -like "*.sh" -and (Test-Path $file)) {
            if ($null -eq $bashCmd) {
                Write-Host "FAILED: bash is unavailable; cannot syntax-check $file"
                return $false
            }
            & bash -n $file
            if ($LASTEXITCODE -ne 0) {
                Write-Host "FAILED: bash -n $file"
                return $false
            }
            Write-Host "OK: bash -n $file"
        }
    }

    $canonicalRoot = Join-Path (Get-Location) ".ai/skills/codex-claude-handoff"
    $templateRoot = Join-Path (Get-Location) "templates/.ai/skills/codex-claude-handoff"
    if (Test-Path $canonicalRoot) {
        foreach ($canonicalFile in (Get-ChildItem -Path $canonicalRoot -File)) {
            $relative = $canonicalFile.Name
            $templateFile = Join-Path $templateRoot $relative
            if (-not (Test-FileContentMatch -Left $canonicalFile.FullName -Right $templateFile)) {
                Write-Host "FAILED: mirror mismatch .ai/skills/codex-claude-handoff/$relative"
                return $false
            }
        }
        Write-Host "OK: canonical/template skill mirrors"
    }

    if ((Test-Path "scripts/handoff.ps1") -and (Test-Path "templates/scripts/handoff.ps1")) {
        if (-not (Test-FileContentMatch -Left "scripts/handoff.ps1" -Right "templates/scripts/handoff.ps1")) {
            Write-Host "FAILED: mirror mismatch scripts/handoff.ps1"
            return $false
        }
        Write-Host "OK: scripts/handoff.ps1 mirror"
    }
    if ((Test-Path "scripts/handoff.sh") -and (Test-Path "templates/scripts/handoff.sh")) {
        if (-not (Test-FileContentMatch -Left "scripts/handoff.sh" -Right "templates/scripts/handoff.sh")) {
            Write-Host "FAILED: mirror mismatch scripts/handoff.sh"
            return $false
        }
        Write-Host "OK: scripts/handoff.sh mirror"
    }

    return $true
}

# The file set of the current commit, read NUL-delimited so non-ASCII and spaced paths
# survive exactly as they do everywhere else in the exact-scope machinery.
function Get-HeadCommitFiles {
    $files = [System.Collections.Generic.List[string]]::new()
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "git"
        $psi.Arguments = "show --name-only -z --format= HEAD"
        $psi.WorkingDirectory = (Get-Location).Path
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
        $proc = [System.Diagnostics.Process]::Start($psi)
        $errTask = $proc.StandardError.ReadToEndAsync()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $null = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { return @{ Ok = $false; Files = $files } }
        foreach ($entry in ($stdout -split "`0")) {
            if ([string]::IsNullOrEmpty($entry)) { continue }
            if ($LocalHandoffFiles -contains $entry) { continue }
            $files.Add($entry)
        }
        return @{ Ok = $true; Files = $files }
    } catch {
        return @{ Ok = $false; Files = $files }
    }
}

# v3.20.2 (review fix): HEAD's whole change set against its parent, with rename and copy
# detection, and the SOURCE of every rename or copy as well as its destination. Get-HeadCommitFiles
# names destinations only, so a move out of auth/ committed by hand released as a quick task.
# Root is true when HEAD has no parent; Ok is false then, and whenever git cannot answer.
function Get-HeadChangeSet {
    $result = @{ Ok = $false; Root = $false; Paths = @(); RenameSources = @() }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $null = & git rev-parse --verify -q "HEAD^" 2>$null
        $hasParent = ($LASTEXITCODE -eq 0)
    } catch { $hasParent = $false } finally { $ErrorActionPreference = $prevEap }
    if (-not $hasParent) { $result.Root = $true; return $result }
    $paths = [System.Collections.Generic.List[string]]::new()
    $renameSources = [System.Collections.Generic.List[string]]::new()
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "git"
        $psi.Arguments = "-c core.quotepath=false diff --name-status -z -M -C --find-copies-harder HEAD^ HEAD"
        $psi.WorkingDirectory = (Get-Location).Path
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
        $proc = [System.Diagnostics.Process]::Start($psi)
        $errTask = $proc.StandardError.ReadToEndAsync()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $null = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { return $result }
        $fields = @($stdout -split "`0")
        $i = 0
        while ($i -lt $fields.Count) {
            $code = $fields[$i]; $i++
            if ([string]::IsNullOrEmpty($code)) { continue }
            $count = if ($code.StartsWith("R") -or $code.StartsWith("C")) { 2 } else { 1 }
            for ($k = 0; $k -lt $count -and $i -lt $fields.Count; $k++) {
                $entry = $fields[$i]; $i++
                if (-not [string]::IsNullOrEmpty($entry) -and -not ($LocalHandoffFiles -contains $entry)) {
                    $paths.Add($entry)
                    if ($k -eq 0 -and $code.StartsWith("R")) { $renameSources.Add($entry) }
                }
            }
        }
    } catch { return $result }
    $result.Ok = $true
    $result.Paths = @(Get-UniqueOrdinalPaths -Paths $paths.ToArray())
    $result.RenameSources = @(Get-UniqueOrdinalPaths -Paths $renameSources.ToArray())
    return $result
}

# --- Packaging gate (v3.4.1, G4) ---
#
# The release artifacts live in dist/, which is gitignored. Every guard that
# inspects tracked files is therefore blind to a missing package: v3.4.0 was
# tagged and pushed while its ZIP was never built, and no check objected.
#
# This verifies the artifact the same way an installer must: the ZIP exists, the
# checksum file exists, its format is strict, it names this exact ZIP, and the
# recorded hash matches the file on disk. Anything else blocks the release.
function Test-ReleasePackage {
    param([string]$Version)

    $errors = [System.Collections.Generic.List[string]]::new()
    $zipName = "codex-claude-handoff-$Version.zip"
    $zipPath = Join-Path (Get-Location) "dist/$zipName"
    $sumPath = "$zipPath.sha256"
    $hash = ""

    if (-not (Test-Path -LiteralPath $zipPath)) {
        $errors.Add("Release package dist/$zipName does not exist. Build it with scripts/build-package.ps1 before releasing; a tag without a package is not a release.")
    }
    if (-not (Test-Path -LiteralPath $sumPath)) {
        $errors.Add("Release checksum dist/$zipName.sha256 does not exist. The installer verifies this file, so a release without it cannot be installed safely.")
    }

    if ($errors.Count -eq 0) {
        $text = ""
        try { $text = (Get-Content -Encoding UTF8 -LiteralPath $sumPath -Raw).Trim() } catch { $text = "" }
        if ($text -notmatch '^([0-9a-fA-F]{64})\s+(\S.*)$') {
            $errors.Add("Malformed checksum file dist/$zipName.sha256. Expected '<64-hex>  $zipName'.")
        } else {
            $expected = $Matches[1].ToLowerInvariant()
            $named = $Matches[2].Trim()
            if ($named -ne $zipName) {
                $errors.Add("Checksum file names '$named' but the package is '$zipName'. Refusing to release a mismatched pair.")
            }
            $actual = ""
            try { $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToLowerInvariant() } catch { $actual = "" }
            if ($actual -eq "") {
                $errors.Add("Could not hash dist/$zipName to verify it against its checksum.")
            } elseif ($actual -ne $expected) {
                $errors.Add("SHA-256 mismatch for dist/$zipName. Checksum records $expected but the file is $actual. Rebuild the package.")
            } else {
                $hash = $actual
            }
        }
    }

    return @{ Ok = ($errors.Count -eq 0); Errors = $errors; Zip = $zipPath; Checksum = $sumPath; Hash = $hash }
}

function Get-ReleasePlan {
    param([string]$RequestedVersion, [switch]$FreshVerify)

    $releaseFiles = Get-ReleaseChangedFiles
    $gitState = Get-GitChangedFilesForRelease
    $taskActors = Get-TaskActors

    $ok = $true
    $errors = [System.Collections.Generic.List[string]]::new()
    $structureError = Get-HandoffStructureError
    if ($structureError -ne "") { $ok = $false; $errors.Add($structureError) }
    # v3.20.2 (review fix): an integrity hold refuses at every level.
    $integrityError = Get-IntegrityHoldError
    if ($integrityError -ne "") { $ok = $false; $errors.Add($integrityError) }
    if ([string]::IsNullOrWhiteSpace($RequestedVersion)) {
        $ok = $false
        $errors.Add("Missing -Version, for example -Version v0.19.1.")
    } elseif ($RequestedVersion -notmatch '^v\d+\.\d+\.\d+([.-][A-Za-z0-9]+)?$') {
        $ok = $false
        $errors.Add("Version must look like v0.19.1.")
    }
    # v3.20.2: the level first, because a quick task has another state rule and no Reviewer.
    # v3.20.2 (review fix): with a clean tree the release is HEAD's commit, so HEAD's whole
    # change set counts, rename and copy sources included; a root commit is never quick.
    $headSet = $null
    $headExtra = @()
    $quickBlocked = ""
    if ($gitState.Ok -and $gitState.Files.Count -eq 0) {
        $headSet = Get-HeadChangeSet
        if ($headSet.Ok) { $headExtra = @($headSet.Paths) }
        elseif ($headSet.Root) { $quickBlocked = "HEAD is a root commit, so its change set cannot be read" }
        else { $quickBlocked = "HEAD's change set could not be read" }
    }
    $presetState = Get-TaskPresetState -GitFiles $(if ($gitState.Ok) { @($gitState.Files) } else { @() }) -ExtraPaths $headExtra -QuickBlocked $quickBlocked
    $critical = ($presetState.Ok -and $presetState.Effective -eq "critical")
    $quick = ($presetState.Ok -and $presetState.Effective -eq "quick")
    if ($quick) {
        if (-not ((@("IMPLEMENTED", "REVIEW_DONE") -contains $State) -and $WaitingFor -eq "User")) {
            $ok = $false
            $errors.Add("A quick task is released from State: IMPLEMENTED and Waiting For: User, after the Implementer and the Verifier.")
        }
    } elseif ($State -ne "REVIEW_DONE" -or $WaitingFor -ne "User") {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must be State: REVIEW_DONE and Waiting For: User before release execution.")
        if ($State -eq "IMPLEMENTED" -and $presetState.Ok) {
            $errors.Add("IMPLEMENTED is released only on a quick task, and this task is $($presetState.Display). Set State: READY_FOR_REVIEW / Waiting For: Reviewer and run review-run.")
        }
    }
    if ($presetState.QuickHeld) { $ok = $false; $errors.Add((Get-QuickHoldError -PresetState $presetState)) }
    if ($taskActors.ImplementerCount -ne 1) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must include exactly one Task Actors Implementer for release audit.")
    }
    if (-not $quick -and $taskActors.ReviewerCount -ne 1) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must include exactly one Task Actors Reviewer for release audit.")
    }
    # v3.4.1: canonical identity, not display text. 'Codex' and 'Codex Window'
    # are the same tool and must not pass this gate as two different reviewers.
    # v3.17.0: under fresh-context the same tool may hold both roles, and then the verdict
    # must be the harness's own: see Test-HarnessReviewEvidence.
    $singleVendor = (-not $quick) -and (Test-SingleVendorTask -TaskActors $taskActors)
    if (-not $quick -and (Test-SameToolIdentity -First $taskActors.Reviewer -Second $taskActors.Implementer) -and -not (Test-FreshContextReview)) {
        $ok = $false
        $errors.Add("Release audit invariant violation: actual Reviewer must not equal actual Implementer.")
    }
    # v3.20.1: the level. A broken declaration refuses; a critical task needs both review
    # passes from the harness, approved and applied for the bytes on disk, under either
    # review rule. For a single-vendor critical task that check covers the code pass too.
    if (-not $presetState.Ok) {
        $ok = $false
        $errors.Add($presetState.Error)
    }
    if ($singleVendor) {
        foreach ($actorError in (Get-SingleVendorActorErrors -TaskActors $taskActors)) {
            $ok = $false
            $errors.Add($actorError)
        }
        if (-not $critical) {
        # v3.20.2 (review fix): from a clean tree the record's rename sources come from HEAD.
        $singleVendorFiles = @($releaseFiles)
        if ($null -ne $headSet -and $headSet.Ok) { $singleVendorFiles = @(Get-UniqueOrdinalPaths -Paths (@($releaseFiles) + @($headSet.RenameSources))) }
        foreach ($evidenceError in (Test-HarnessReviewEvidence -Files @($singleVendorFiles) -RequireApproved -RequireApplied)) {
            $ok = $false
            $errors.Add($evidenceError)
        }
        }
    }
    # v3.20.2 (review fix): with a clean tree the release is HEAD's commit; the review records
    # bound the sources of its renames, so they are part of the set checked against the records.
    $evidenceFiles = @($releaseFiles)
    if ($null -ne $headSet -and $headSet.Ok) { $evidenceFiles = @(Get-UniqueOrdinalPaths -Paths (@($releaseFiles) + @($headSet.RenameSources))) }
    if ($critical) {
        foreach ($criticalError in (Get-CriticalReviewErrors -Files @($evidenceFiles))) {
            $ok = $false
            $errors.Add($criticalError)
        }
    }
    if (-not $quick -and -not $critical -and -not $singleVendor -and $presetState.Ok -and $State -eq "REVIEW_DONE") {
        foreach ($staleError in (Get-StandardReviewRecordErrors -Files @($evidenceFiles))) {
            $ok = $false
            $errors.Add($staleError)
        }
    }
    if (-not $gitState.Ok) {
        $ok = $false
        $errors.Add("Could not read git status.")
    }
    if ($releaseFiles.Count -eq 0) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md Changed Files has no releasable files.")
    }
    # v3.4.2: accept an already-committed HEAD.
    #
    # release performs add, commit, push and tag, so it assumed uncommitted work. But
    # user-next at REVIEW_DONE always points at commit-approved, and once that has run
    # the tree is clean, git status lists nothing, and this check failed on an empty
    # set - making the release executor unreachable by following the tool's own
    # instructions. That happened while releasing v3.4.1; push and tag were done by hand.
    #
    # Scope is still verified exactly. When the tree is clean, the comparison moves to
    # the file set of HEAD: the reviewed commit must contain exactly the approved files.
    # A HEAD that does not match still blocks.
    $releaseFromHead = $false
    if ($gitState.Ok -and $gitState.Files.Count -eq 0) {
        $headFiles = Get-HeadCommitFiles
        if ($headFiles.Ok -and (Test-SameFileSet -Expected $releaseFiles -Actual $headFiles.Files)) {
            $releaseFromHead = $true
        } else {
            $ok = $false
            $errors.Add("The working tree is clean, so the release would use the files already committed at HEAD - but HEAD's file set does not match AI_HANDOFF.md Changed Files. Release the commit that was reviewed, or restore the pending changes.")
        }
    } elseif ($gitState.Ok -and -not (Test-SameFileSet -Expected $releaseFiles -Actual $gitState.Files)) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md Changed Files does not exactly match git status after excluding local coordination files. Paths must be spelled exactly as Git reports them: repository-relative, forward slashes, no quoting and no leading ./" + $(if (Test-FileSetDiffersOnlyByCase -Expected $releaseFiles -Actual $gitState.Files) { " The two lists differ only in letter case. Paths are compared exactly, because on a case-sensitive filesystem they are different files." } else { "" }))
    }
    # v3.20.2: a quick task's release rests on the Verifier, as its commit does. From HEAD the
    # record must name the commit before it and the files it committed.
    if ($quick -and -not $FreshVerify) {
        $quickReleaseErrors = if ($releaseFromHead) { Get-QuickVerifierErrors -FromHead -Files @($headSet.Paths) } else { Get-QuickVerifierErrors }
        foreach ($quickError in $quickReleaseErrors) {
            $ok = $false
            $errors.Add($quickError)
        }
    }
    $package = $null
    if (-not [string]::IsNullOrWhiteSpace($RequestedVersion)) {
        & git rev-parse -q --verify "refs/tags/$RequestedVersion" *> $null
        if ($LASTEXITCODE -eq 0) {
            $ok = $false
            $errors.Add("Tag $RequestedVersion already exists.")
        }

        # v3.4.1 (G4): packaging gate. A release is not a tag - it is a verified
        # artifact. v3.4.0 was tagged and pushed with no package ever built, and
        # nothing objected, because dist/ is gitignored and therefore invisible to
        # every check that only looks at tracked files. Refuse to release a version
        # whose ZIP and checksum do not exist and agree.
        $package = Test-ReleasePackage -Version $RequestedVersion
        if (-not $package.Ok) {
            $ok = $false
            foreach ($packageError in $package.Errors) { $errors.Add($packageError) }
        }
    }

    return @{
        Ok = $ok
        Errors = $errors
        ReleaseFiles = $releaseFiles
        GitFiles = $gitState.Files
        TaskActors = $taskActors
        Package = $package
        ReleaseFromHead = $releaseFromHead
        SingleVendor = $singleVendor
        Preset = $presetState
        Critical = $critical
        Quick = $quick
    }
}

function Get-CommitPlan {
    # -FreshVerify: commit-approved runs the Verifier itself (v3.20.2 review fix), so the
    # stored record is not what it rests on.
    param([switch]$FreshVerify)
    $commitFiles = Get-ReleaseChangedFiles
    $gitState = Get-GitChangedFilesForRelease
    $taskActors = Get-TaskActors

    $ok = $true
    $errors = [System.Collections.Generic.List[string]]::new()
    $structureError = Get-HandoffStructureError
    if ($structureError -ne "") { $ok = $false; $errors.Add($structureError) }
    # v3.20.2 (review fix): an integrity hold refuses at every level.
    $integrityError = Get-IntegrityHoldError
    if ($integrityError -ne "") { $ok = $false; $errors.Add($integrityError) }
    # v3.20.2: the level first, because a quick task has another state rule and no Reviewer.
    $presetState = Get-TaskPresetState -GitFiles $(if ($gitState.Ok) { @($gitState.Files) } else { @() })
    $critical = ($presetState.Ok -and $presetState.Effective -eq "critical")
    $quick = ($presetState.Ok -and $presetState.Effective -eq "quick")
    if ($quick) {
        if (-not ((@("IMPLEMENTED", "REVIEW_DONE") -contains $State) -and $WaitingFor -eq "User")) {
            $ok = $false
            $errors.Add("A quick task is committed from State: IMPLEMENTED and Waiting For: User, after the Implementer and the Verifier.")
        }
    } elseif ($State -ne "REVIEW_DONE" -or $WaitingFor -ne "User") {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must be State: REVIEW_DONE and Waiting For: User before approved commit.")
        if ($State -eq "IMPLEMENTED" -and $presetState.Ok) {
            $errors.Add("IMPLEMENTED is committed only on a quick task, and this task is $($presetState.Display). Set State: READY_FOR_REVIEW / Waiting For: Reviewer and run review-run.")
        }
    }
    if ($presetState.QuickHeld) { $ok = $false; $errors.Add((Get-QuickHoldError -PresetState $presetState)) }
    if ($taskActors.ImplementerCount -ne 1) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must include exactly one Task Actors Implementer for commit audit.")
    }
    # v3.20.2: a quick task has no Reviewer, so nothing about one is audited.
    if (-not $quick -and $taskActors.ReviewerCount -ne 1) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must include exactly one Task Actors Reviewer for commit audit.")
    }
    # v3.4.1: canonical identity, not display text. 'Codex' and 'Codex Window'
    # are the same tool and must not pass this gate as two different reviewers.
    # v3.17.0: a single-vendor review counts only when the harness produced the verdict. A
    # REVIEW_DONE set in a chat window cannot show that the Reviewer had a clean context.
    $singleVendor = (-not $quick) -and (Test-SingleVendorTask -TaskActors $taskActors)
    if (-not $quick -and (Test-SameToolIdentity -First $taskActors.Reviewer -Second $taskActors.Implementer) -and -not (Test-FreshContextReview)) {
        $ok = $false
        $errors.Add("Commit audit invariant violation: actual Reviewer must not equal actual Implementer.")
    }
    # v3.20.1: the level. A broken declaration refuses; a critical task needs both review
    # passes from the harness, approved and applied for the bytes on disk, under either
    # review rule. For a single-vendor critical task that check covers the code pass too.
    if (-not $presetState.Ok) {
        $ok = $false
        $errors.Add($presetState.Error)
    }
    if ($singleVendor) {
        foreach ($actorError in (Get-SingleVendorActorErrors -TaskActors $taskActors)) {
            $ok = $false
            $errors.Add($actorError)
        }
        if (-not $critical) {
        foreach ($evidenceError in (Test-HarnessReviewEvidence -Files @($commitFiles) -RequireApproved -RequireApplied)) {
            $ok = $false
            $errors.Add($evidenceError)
        }
        }
    }
    if ($critical) {
        foreach ($criticalError in (Get-CriticalReviewErrors -Files @($commitFiles))) {
            $ok = $false
            $errors.Add($criticalError)
        }
    }
    # v3.20.2 (review fix): a standard review that left a harness record must still match the bytes.
    if (-not $quick -and -not $critical -and -not $singleVendor -and $presetState.Ok -and $State -eq "REVIEW_DONE") {
        foreach ($staleError in (Get-StandardReviewRecordErrors -Files @($commitFiles))) {
            $ok = $false
            $errors.Add($staleError)
        }
    }
    # v3.20.2: a quick task's evidence is the Verifier's PASS for exactly these bytes.
    if ($quick -and -not $FreshVerify) {
        foreach ($quickError in (Get-QuickVerifierErrors)) {
            $ok = $false
            $errors.Add($quickError)
        }
    }
    if (-not $gitState.Ok) {
        $ok = $false
        $errors.Add("Could not read git status.")
    }
    if ($commitFiles.Count -eq 0) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md Changed Files has no committable files.")
    }
    if ($gitState.Ok -and $gitState.Files.Count -eq 0) {
        $ok = $false
        $errors.Add("Working tree has no committable changes after excluding local coordination files.")
    }
    if ($gitState.Ok -and -not (Test-SameFileSet -Expected $commitFiles -Actual $gitState.Files)) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md Changed Files does not exactly match git status after excluding local coordination files. Paths must be spelled exactly as Git reports them: repository-relative, forward slashes, no quoting and no leading ./" + $(if (Test-FileSetDiffersOnlyByCase -Expected $commitFiles -Actual $gitState.Files) { " The two lists differ only in letter case. Paths are compared exactly, because on a case-sensitive filesystem they are different files." } else { "" }))
    }

    return @{
        Ok = $ok
        Errors = $errors
        CommitFiles = $commitFiles
        GitFiles = $gitState.Files
        TaskActors = $taskActors
        SingleVendor = $singleVendor
        Preset = $presetState
        Critical = $critical
        Quick = $quick
    }
}

function Show-CommitPlan {
    param([string]$CommitMessage, [hashtable]$Plan)

    Write-Host ""
    Write-Host "Approved commit plan"
    Write-Host "Commit message: $(if ([string]::IsNullOrWhiteSpace($CommitMessage)) { '(required for commit-approved)' } else { $CommitMessage })"
    Write-Host "State:          $State"
    Write-Host "Waiting For:    $WaitingFor"
    Write-Host "Current Task:   $CurrentTask"
    Write-Host "Global binding Reviewer:    $($Binding.Reviewer)"
    Write-Host "Global binding Implementer: $($Binding.Implementer)"
    Write-Host "Actual Reviewer:            $(if ($Plan.TaskActors.Reviewer -ne '') { $Plan.TaskActors.Reviewer } else { '(missing or ambiguous)' })"
    Write-Host "Actual Implementer:         $(if ($Plan.TaskActors.Implementer -ne '') { $Plan.TaskActors.Implementer } else { '(missing or ambiguous)' })"
    if ($Plan.SingleVendor) {
        Write-Host "Review:                     $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
    }
    # v3.20.1: the level, and for a critical task where its two review passes stand.
    Write-Host "Task Preset:                $($Plan.Preset.Display)"
    if ($Plan.Critical) { Write-Host "Critical review:            $(Get-CriticalReviewProgressLine -Files @($Plan.CommitFiles))" }
    if ($Plan.Quick) {
        Write-Host "Quick commit:               no Reviewer; needs a Verifier PASS for these bytes, at most $QuickFileCap files ($($Plan.Preset.FileCount)) and your token."
        Write-Host "                            commit-approved runs the checks again before it commits, and commits only on that PASS."
    }
    # v3.20.0: shown, never decided on. The plan's Ok and every exit code stay as they were.
    # v3.20.2: for a quick task the commit plan decides on it (Get-QuickVerifierErrors).
    Write-VerifierStatusLine
    Write-Host ""

    Write-Host "Files from AI_HANDOFF.md Changed Files (local coordination files excluded):"
    if ($Plan.CommitFiles.Count -eq 0) {
        Write-Host "  (none)"
    } else {
        foreach ($f in $Plan.CommitFiles) { Write-Host "  $f" }
    }
    Write-Host ""
    Write-Host "Git status files to commit (local coordination files excluded):"
    if ($Plan.GitFiles.Count -eq 0) {
        Write-Host "  (none)"
    } else {
        foreach ($f in $Plan.GitFiles) { Write-Host "  $f" }
    }
    Write-Host ""

    Write-Host "Exact mutating commands if authorized:"
    Write-Host "  git add -- <files listed above>"
    Write-Host "  git commit -m `"$CommitMessage`""
    Write-Host ""
    Write-Host "Safety: no git push, no git tag, no deploy/db/secrets, and local coordination files are excluded."
    Write-Host ""
}

function Invoke-CommitApproved {
    if ([string]::IsNullOrWhiteSpace($Message)) {
        Write-Host ""
        Write-Host "commit-approved: blocked."
        Write-Host "Reason: Missing -Message."
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }

    $expectedToken = "I_AUTHORIZE_COMMIT"
    if ($Authorize -ne $expectedToken) {
        Write-Host ""
        Write-Host "commit-approved: blocked."
        Write-Host "Reason: Missing exact authorization token."
        Write-Host "Expected: -Authorize `"$expectedToken`""
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }

    $plan = Get-CommitPlan -FreshVerify
    Show-CommitPlan -CommitMessage $Message -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "commit-approved: blocked."
        foreach ($err in $plan.Errors) { Write-Host "Reason: $err" }
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }
    # v3.20.2 (review fix): a quick commit rests on checks run now, not on a stored record.
    if ($plan.Quick) {
        $quickFresh = Invoke-QuickFreshVerification -CommandLabel "commit-approved"
        if (-not $quickFresh.Ok) {
            Write-Host ""
            Write-Host "commit-approved: blocked."
            Write-Host "Reason: $($quickFresh.Reason)"
            Write-Host "No git mutations were run."
            Write-Host ""
            exit 1
        }
    }

    Write-Host ""
    Write-Host "Authorization accepted. Creating approved commit."
    $fileArray = [string[]]$plan.CommitFiles
    & git add -- @fileArray
    if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git add"; exit 1 }
    & git commit -m $Message
    if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git commit"; exit 1 }

    Write-Host ""
    Write-Host "commit-approved: complete."
    Write-Host "No push/tag/release action was run."
    $pushLines = @(Get-PushReminderLines)
    if ($pushLines.Count -gt 0) {
        Write-Host "Push:         $($pushLines[0])"
        for ($i = 1; $i -lt $pushLines.Count; $i++) { Write-Host "              $($pushLines[$i])" }
        Write-Host "Next step: tell the user how many commits wait for their push, then continue with the next handoff task."
    } else {
        Write-Host "Next step: continue with the next handoff task."
    }
    Write-Host ""
}

function Show-ReleasePlan {
    param([string]$RequestedVersion, [string]$CommitMessage, [hashtable]$Plan)

    Write-Host ""
    Write-Host "Release plan"
    Write-Host "Version:       $RequestedVersion"
    Write-Host "Commit message: $(if ([string]::IsNullOrWhiteSpace($CommitMessage)) { '(required for release)' } else { $CommitMessage })"
    Write-Host "State:         $State"
    Write-Host "Waiting For:   $WaitingFor"
    Write-Host "Current Task:  $CurrentTask"
    Write-Host "Global binding Reviewer:    $($Binding.Reviewer)"
    Write-Host "Global binding Implementer: $($Binding.Implementer)"
    Write-Host "Actual Reviewer:            $(if ($Plan.TaskActors.Reviewer -ne '') { $Plan.TaskActors.Reviewer } else { '(missing or ambiguous)' })"
    Write-Host "Actual Implementer:         $(if ($Plan.TaskActors.Implementer -ne '') { $Plan.TaskActors.Implementer } else { '(missing or ambiguous)' })"
    if ($Plan.SingleVendor) {
        Write-Host "Review:                     $(Get-SingleVendorReviewLine -Tool $Binding.Reviewer)"
    }
    # v3.20.1: the level, and for a critical task where its two review passes stand.
    Write-Host "Task Preset:                $($Plan.Preset.Display)"
    if ($Plan.Critical) { Write-Host "Critical review:            $(Get-CriticalReviewProgressLine -Files @($Plan.ReleaseFiles))" }
    if ($Plan.Quick) { Write-Host "Quick release:              no Reviewer; release runs the checks again before any git action and goes on only on that PASS." }
    Write-Host ""

    Write-Host "Files from AI_HANDOFF.md Changed Files (local coordination files excluded):"
    if ($Plan.ReleaseFiles.Count -eq 0) {
        Write-Host "  (none)"
    } else {
        foreach ($f in $Plan.ReleaseFiles) { Write-Host "  $f" }
    }
    Write-Host ""
    Write-Host "Git status files to release (local coordination files excluded):"
    if ($Plan.GitFiles.Count -eq 0) {
        Write-Host "  (none)"
    } else {
        foreach ($f in $Plan.GitFiles) { Write-Host "  $f" }
    }
    Write-Host ""

    # v3.5.0: print the commands that will ACTUALLY run.
    #
    # This block always listed git add and git commit, even on the already-committed
    # path where Invoke-Release deliberately skips both. A dry run whose command list
    # does not match what the executor does is worse than no dry run: it is the one
    # place the operator looks before authorising an irreversible action, and it was
    # telling them a commit would be created when none would be.
    Write-Host "Exact mutating commands if authorized:"
    if ($Plan.ReleaseFromHead) {
        Write-Host "  (no git add / git commit - HEAD already carries the approved Changed Files)"
    } else {
        Write-Host "  git add -- <files listed above>"
        Write-Host "  git commit -m `"$CommitMessage`""
    }
    Write-Host "  git push origin HEAD"
    Write-Host "  git tag -a $RequestedVersion -m $RequestedVersion"
    Write-Host "  git push origin $RequestedVersion"
    Write-Host ""
}

function Invoke-ReleaseCheck {
    $plan = Get-ReleasePlan -RequestedVersion $Version
    Show-ReleasePlan -RequestedVersion $Version -CommitMessage $Message -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "release-check: blocked."
        foreach ($err in $plan.Errors) { Write-Host "Reason: $err" }
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }
    Write-Host "release-check: ready for explicit authorization."
    Write-Host "To execute, run:"
    Write-Host "  handoff.ps1 release -Version $Version -Message `"<message>`" -Authorize `"I_AUTHORIZE_RELEASE_$Version`""
    Write-Host ""
    # v3.5.0: exit 0 explicitly on the ready path.
    #
    # Without this the command fell off the end and the process inherited whatever exit
    # status the last internal probe happened to leave behind - which was 1. A dry run
    # that prints "ready" and then reports failure is a trap for any script that gates on
    # the exit code, and it teaches an operator to ignore exit codes here.
    exit 0
}

function Invoke-Release {
    if ([string]::IsNullOrWhiteSpace($Message)) {
        Write-Host ""
        Write-Host "release: blocked."
        Write-Host "Reason: Missing -Message."
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }

    $expectedToken = "I_AUTHORIZE_RELEASE_$Version"
    if ($Authorize -ne $expectedToken) {
        Write-Host ""
        Write-Host "release: blocked."
        Write-Host "Reason: Missing exact authorization token."
        Write-Host "Expected: -Authorize `"$expectedToken`""
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }

    $plan = Get-ReleasePlan -RequestedVersion $Version -FreshVerify
    Show-ReleasePlan -RequestedVersion $Version -CommitMessage $Message -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "release: blocked."
        foreach ($err in $plan.Errors) { Write-Host "Reason: $err" }
        Write-Host "No git mutations were run."
        Write-Host ""
        exit 1
    }

    $checksOk = Invoke-ReleasePreflightChecks -ReleaseFiles $plan.ReleaseFiles
    if (-not $checksOk) {
        Write-Host ""
        Write-Host "release: blocked."
        Write-Host "Reason: Pre-release checks failed."
        Write-Host "No git mutations were run after the failed check."
        Write-Host ""
        exit 1
    }
    # v3.20.2 (review fix): a quick release rests on checks run now, on what is released.
    if ($plan.Quick) {
        $quickFresh = Invoke-QuickFreshVerification -CommandLabel "release"
        if (-not $quickFresh.Ok) {
            Write-Host ""
            Write-Host "release: blocked."
            Write-Host "Reason: $($quickFresh.Reason)"
            Write-Host "No git mutations were run."
            Write-Host ""
            exit 1
        }
    }

    Write-Host ""
    Write-Host "Authorization accepted. Executing release."
    # v3.4.2: when the reviewed change is already committed, releasing must NOT try to
    # build the commit again. git add would stage nothing and git commit would fail on
    # an empty commit, which is precisely why the release executor was unreachable after
    # commit-approved. Get-ReleasePlan has already verified that HEAD's file set equals
    # the approved Changed Files, so the commit step is complete, not skipped.
    if ($plan.ReleaseFromHead) {
        Write-Host "Working tree is clean and HEAD matches the approved Changed Files."
        Write-Host "Releasing the existing reviewed commit: $(& git rev-parse --short HEAD)"
        Write-Host "Skipping git add and git commit - the commit step is already done."
    } else {
        $fileArray = [string[]]$plan.ReleaseFiles
        & git add -- @fileArray
        if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git add"; exit 1 }
        & git commit -m $Message
        if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git commit"; exit 1 }
    }
    & git push origin HEAD
    if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git push origin HEAD"; exit 1 }
    & git tag -a $Version -m $Version
    if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git tag"; exit 1 }
    & git push origin $Version
    if ($LASTEXITCODE -ne 0) { Write-Host "FAILED: git push origin $Version"; exit 1 }

    Write-Host ""
    Write-Host "release: complete."
    Write-Host "Next state instructions:"
    Write-Host "  Master / Sequence Owner: update local AI_SEQUENCE.md release checkpoint for $CurrentTask."
    Write-Host "  Then prepare the next active task in AI_HANDOFF.md."
    Write-Host "  Do not commit AI_HANDOFF.md, AI_SEQUENCE.md, NEXT_TURN.md, USER_REQUEST.md, or HANDOFF_LOOP.log."
    Write-Host ""
}

# --- Sequence advance (v0.19.2): local coordination only, never git mutation ---

function Test-CommitFormat {
    param([string]$Value)
    return ($Value -match '^[0-9a-fA-F]{7,40}$')
}

function Test-ReleaseVersionFormat {
    param([string]$Value)
    return ($Value -match '^v\d+\.\d+\.\d+([.-][A-Za-z0-9]+)?$')
}

function Get-TaskVersionToken {
    param([string]$TaskText)
    if ($TaskText -match '^\s*(v\d+\.\d+\.\d+([.-][A-Za-z0-9]+)?)\b') { return $Matches[1] }
    return ""
}

# Parse the markdown table under "## Tasks" in AI_SEQUENCE.md.
function Get-SequenceTaskRows {
    param([string[]]$SeqLines)
    $rows = [System.Collections.Generic.List[object]]::new()
    $inTasks = $false
    foreach ($line in $SeqLines) {
        if ($line.TrimEnd() -eq "## Tasks") { $inTasks = $true; continue }
        if ($inTasks -and $line -match "^##\s") { break }
        if (-not $inTasks) { continue }
        $t = $line.Trim()
        if ($t -notmatch '^\|') { continue }
        $cols = $t.Trim('|') -split '\|'
        if ($cols.Count -lt 4) { continue }
        $num = $cols[0].Trim(); $task = $cols[1].Trim(); $status = $cols[2].Trim(); $checkpoint = $cols[3].Trim()
        if ($num -eq '#' -or $num -match '^[-: ]+$') { continue }     # header or separator
        if ($num -eq '' -and $task -eq '') { continue }
        $rows.Add([ordered]@{ Num = $num; Task = $task; Status = $status; Checkpoint = $checkpoint })
    }
    return $rows
}

# Validate the advance request. Always returns every key so callers can print safely.
function Get-SequencePlan {
    param([string]$RelVersion, [string]$RelCommit, [string]$RelTag, [string]$NextTaskText, [string]$Superseded)

    $ok = $true
    $errors = [System.Collections.Generic.List[string]]::new()
    $seqPath = Join-Path (Get-Location) "AI_SEQUENCE.md"
    $seqLines = @()
    $rows = [System.Collections.Generic.List[object]]::new()
    $activeRow = $null
    $nextRow = $null
    $supersededRows = [System.Collections.Generic.List[object]]::new()

    if ([string]::IsNullOrWhiteSpace($RelVersion)) { $ok = $false; $errors.Add("Missing -ReleasedVersion, for example -ReleasedVersion v0.19.1.1.") }
    elseif (-not (Test-ReleaseVersionFormat $RelVersion)) { $ok = $false; $errors.Add("-ReleasedVersion must look like v0.19.1.1.") }
    if ([string]::IsNullOrWhiteSpace($RelCommit)) { $ok = $false; $errors.Add("Missing -Commit, for example -Commit fc0ed49.") }
    elseif (-not (Test-CommitFormat $RelCommit)) { $ok = $false; $errors.Add("-Commit must be a git commit SHA (7-40 hex characters).") }
    if ([string]::IsNullOrWhiteSpace($RelTag)) { $ok = $false; $errors.Add("Missing -Tag, for example -Tag v0.19.1.1.") }
    elseif (-not (Test-ReleaseVersionFormat $RelTag)) { $ok = $false; $errors.Add("-Tag must look like v0.19.1.1.") }

    # Verify the released checkpoint exists in git (read-only).
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if ($null -eq $gitCmd) {
        $ok = $false; $errors.Add("git is not available; cannot verify the release checkpoint.")
    } elseif (-not [string]::IsNullOrWhiteSpace($RelCommit) -and -not [string]::IsNullOrWhiteSpace($RelTag)) {
        & git rev-parse -q --verify "$RelCommit^{commit}" *> $null
        $commitOk = ($LASTEXITCODE -eq 0)
        if (-not $commitOk) { $ok = $false; $errors.Add("Commit $RelCommit could not be verified in this repository.") }
        & git rev-parse -q --verify "refs/tags/$RelTag" *> $null
        $tagOk = ($LASTEXITCODE -eq 0)
        if (-not $tagOk) { $ok = $false; $errors.Add("Tag $RelTag does not exist in this repository.") }
        if ($commitOk -and $tagOk) {
            # Distinct local names: PowerShell variables are case-insensitive, so a
            # local like $relCommit would alias the $RelCommit parameter and overwrite
            # the user-supplied (short) SHA with the resolved full SHA.
            $tagSha = (& git rev-parse -q --verify "$RelTag^{commit}" 2>$null)
            $commitSha = (& git rev-parse -q --verify "$RelCommit^{commit}" 2>$null)
            if ($tagSha -and $commitSha -and ($tagSha.Trim() -ne $commitSha.Trim())) {
                $ok = $false; $errors.Add("Tag $RelTag does not point to commit $RelCommit.")
            }
        }
    }

    if (-not (Test-Path $seqPath)) {
        $ok = $false; $errors.Add("AI_SEQUENCE.md not found; the Sequence Owner must create it before advancing.")
    } else {
        $seqLines = Get-Content -Encoding UTF8 -Path $seqPath
        $rows = Get-SequenceTaskRows -SeqLines $seqLines
        if ($rows.Count -eq 0) {
            $ok = $false; $errors.Add("AI_SEQUENCE.md has no parseable Tasks table rows.")
        } else {
            $activeRows = @($rows | Where-Object { $_.Status -eq 'active' })
            if ($activeRows.Count -ne 1) {
                $ok = $false; $errors.Add("AI_SEQUENCE.md must have exactly one active task (found $($activeRows.Count)).")
            } else {
                $activeRow = $activeRows[0]
                $activeToken = Get-TaskVersionToken $activeRow.Task
                if (-not [string]::IsNullOrWhiteSpace($RelVersion) -and $activeToken -ne $RelVersion) {
                    $ok = $false; $errors.Add("The active sequence task is '$($activeRow.Task)' (version '$activeToken'), not the released version $RelVersion.")
                }
            }

            $pendingRows = @($rows | Where-Object { $_.Status -eq 'pending' })
            if (-not [string]::IsNullOrWhiteSpace($NextTaskText)) {
                $match = @($pendingRows | Where-Object { $_.Task -eq $NextTaskText.Trim() })
                if ($match.Count -eq 1) { $nextRow = $match[0] }
                elseif ($match.Count -eq 0) { $ok = $false; $errors.Add("-NextTask '$($NextTaskText.Trim())' does not match any pending task in AI_SEQUENCE.md.") }
                else { $ok = $false; $errors.Add("-NextTask '$($NextTaskText.Trim())' matches multiple pending tasks; resolve the ambiguity in AI_SEQUENCE.md.") }
            } else {
                if ($pendingRows.Count -eq 1) { $nextRow = $pendingRows[0] }
                elseif ($pendingRows.Count -eq 0) { $ok = $false; $errors.Add("No pending task to activate; update AI_SEQUENCE.md or finish the sequence.") }
                else { $ok = $false; $errors.Add("Multiple pending tasks; specify -NextTask to choose the next active task unambiguously.") }
            }

            if (-not [string]::IsNullOrWhiteSpace($Superseded)) {
                foreach ($sv in ($Superseded -split ',')) {
                    $svTrim = $sv.Trim()
                    if ($svTrim -eq "") { continue }
                    $svMatch = @($rows | Where-Object { (Get-TaskVersionToken $_.Task) -eq $svTrim })
                    if ($svMatch.Count -eq 0) { $ok = $false; $errors.Add("Superseded version $svTrim not found in AI_SEQUENCE.md Tasks."); continue }
                    foreach ($m in $svMatch) {
                        if ($activeRow -and $m.Task -eq $activeRow.Task) { $ok = $false; $errors.Add("Superseded version $svTrim is the active task; it cannot also be superseded.") }
                        elseif ($nextRow -and $m.Task -eq $nextRow.Task) { $ok = $false; $errors.Add("Superseded version $svTrim is the next task; it cannot be superseded.") }
                        else { $supersededRows.Add($m) }
                    }
                }
            }
        }
    }

    return @{
        Ok = $ok; Errors = $errors; SeqPath = $seqPath; SeqLines = $seqLines; Rows = $rows;
        ActiveRow = $activeRow; NextRow = $nextRow; SupersededRows = $supersededRows;
        ReleasedVersion = $RelVersion; Commit = $RelCommit; Tag = $RelTag
    }
}

function Show-SequencePlan {
    param([hashtable]$Plan)
    Write-Host ""
    Write-Host "Sequence advance plan"
    Write-Host "Released version: $($Plan.ReleasedVersion)"
    Write-Host "Commit:           $($Plan.Commit)"
    Write-Host "Tag:              $($Plan.Tag)"
    Write-Host "Sequence file:    AI_SEQUENCE.md (local, gitignored, never committed)"
    Write-Host "Handoff file:     AI_HANDOFF.md (local, gitignored, never committed)"
    Write-Host ""
    if ($Plan.ActiveRow) {
        Write-Host "Released task (active -> released): $($Plan.ActiveRow.Task)"
        Write-Host "  checkpoint -> commit $($Plan.Commit) / tag $($Plan.Tag)"
    } else {
        Write-Host "Released task: (could not resolve a single active task)"
    }
    if ($Plan.SupersededRows.Count -gt 0) {
        Write-Host "Superseded task(s) (-> released, bundled into $($Plan.ReleasedVersion)):"
        foreach ($r in $Plan.SupersededRows) { Write-Host "  $($r.Task)" }
    }
    if ($Plan.NextRow) {
        Write-Host "Next task (pending -> active): $($Plan.NextRow.Task)"
    } else {
        Write-Host "Next task: (could not resolve a single next task)"
    }
    Write-Host ""
    Write-Host "AI_HANDOFF.md will be prepared for the next task:"
    Write-Host "  State: NEEDS_ANALYSIS / Waiting For: Master"
    Write-Host "  Task Actors: Implementer TBD / Reviewer TBD"
    Write-Host ""
    Write-Host "Local coordination only: never runs git add/commit/push/tag/deploy/db/secrets."
    Write-Host ""
}

# Rebuild AI_SEQUENCE.md lines with the advanced statuses + an appended note.
function New-SequenceLines {
    param([hashtable]$Plan)
    $date = (Get-Date).ToString("yyyy-MM-dd")
    $activeCheckpoint = "commit $($Plan.Commit) / tag $($Plan.Tag)"
    $supersededCheckpoint = "bundled into $($Plan.ReleasedVersion) (commit $($Plan.Commit) / tag $($Plan.Tag))"
    $supersededTasks = @($Plan.SupersededRows | ForEach-Object { $_.Task })

    $result = [System.Collections.Generic.List[string]]::new()
    $inTasks = $false
    foreach ($line in $Plan.SeqLines) {
        if ($line.TrimEnd() -eq "## Tasks") { $inTasks = $true; $result.Add($line); continue }
        if ($inTasks -and $line -match "^##\s") { $inTasks = $false }
        $emit = $line
        if ($inTasks -and $line.Trim() -match '^\|') {
            $cols = $line.Trim().Trim('|') -split '\|'
            if ($cols.Count -ge 4) {
                $num = $cols[0].Trim(); $task = $cols[1].Trim(); $status = $cols[2].Trim(); $checkpoint = $cols[3].Trim()
                if ($num -ne '#' -and $num -notmatch '^[-: ]+$' -and -not ($num -eq '' -and $task -eq '')) {
                    if ($Plan.ActiveRow -and $task -eq $Plan.ActiveRow.Task -and $status -eq 'active') {
                        $status = 'released'; $checkpoint = $activeCheckpoint
                    } elseif ($Plan.NextRow -and $task -eq $Plan.NextRow.Task -and $status -eq 'pending') {
                        $status = 'active'
                    } elseif ($supersededTasks -contains $task) {
                        $status = 'released'; $checkpoint = $supersededCheckpoint
                    }
                    $emit = "| $num | $task | $status | $checkpoint |"
                }
            }
        }
        $result.Add($emit)
    }

    $result.Add("- $($Plan.ReleasedVersion) released on ${date}: commit $($Plan.Commit) / tag $($Plan.Tag). Next active task: $($Plan.NextRow.Task).")
    if ($supersededTasks.Count -gt 0) {
        $result.Add("- $($Plan.ReleasedVersion) bundled superseded task(s): $([string]::Join('; ', $supersededTasks)).")
    }
    return $result
}

# Prepare a fresh AI_HANDOFF.md for the next task (template conventions + Task Actors).
function New-NextHandoffContent {
    param([hashtable]$Plan)
    $date = (Get-Date).ToString("yyyy-MM-dd")
    $nextTask = $Plan.NextRow.Task
    $supersededTasks = @($Plan.SupersededRows | ForEach-Object { $_.Task })
    $supersededLine = ""
    if ($supersededTasks.Count -gt 0) {
        $supersededLine = "`n- Bundled superseded task(s): $([string]::Join('; ', $supersededTasks))."
    }
    # v3.20.1: the Status section comes from the one builder; a new task starts at standard.
    $nextStatus = (New-HandoffStatusBody -StateValue "NEEDS_ANALYSIS" -WaitingForValue "Master" -UpdatedBy "Sequence Advance" -UpdatedAt $date -Task $nextTask -ProfileValue "auto" -NewTask) -join "`r`n"
    $content = @"
# AI Handoff

## Status
$nextStatus

## Last Update
- Actor: Sequence Advance (local coordination via handoff.ps1 sequence-advance)
- Date: $date
- Task: Advanced the local sequence after the $($Plan.ReleasedVersion) release checkpoint (commit $($Plan.Commit) / tag $($Plan.Tag)) and opened the next task.

## Task Actors
- Implementer: TBD
- Reviewer: TBD

## Release Checkpoint (previous task)
- $($Plan.ReleasedVersion) released: commit $($Plan.Commit) / tag $($Plan.Tag).$supersededLine

## Done
- None yet - this task has not started.

## Changed Files
- None yet

## Verification
- Commands Run: [list commands, or none for documentation-only changes]
- Build: [result or not run]
- Lint: [result or not run]
- Tests: [result or not run]
- Manual Check: [expected vs actual, or not applicable]

## Dialogue / Open Questions
- None

## Open Issues
- None.

## Risks / Notes
- AI_HANDOFF.md and AI_SEQUENCE.md are local and ignored by Git; never commit them.

## Next Recommended Step
- Master: analyze the next task '$nextTask' via the Decision Router, set the appropriate gate (READY_FOR_IMPLEMENTATION, NEEDS_INVESTIGATION, or PLAN_REQUIRED), and assign the Task Actors before implementation begins.
"@
    return $content
}

function Invoke-SequenceCheck {
    $plan = Get-SequencePlan -RelVersion $ReleasedVersion -RelCommit $Commit -RelTag $Tag -NextTaskText $NextTask -Superseded $SupersededVersions
    Show-SequencePlan -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "sequence-check: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No files were changed."
        Write-Host ""
        exit 1
    }
    Write-Host "sequence-check: ready."
    Write-Host "To apply, run:"
    Write-Host "  handoff.ps1 sequence-advance -ReleasedVersion $ReleasedVersion -Commit $Commit -Tag $Tag -NextTask `"$($plan.NextRow.Task)`""
    Write-Host ""
}

function Invoke-SequenceAdvance {
    $plan = Get-SequencePlan -RelVersion $ReleasedVersion -RelCommit $Commit -RelTag $Tag -NextTaskText $NextTask -Superseded $SupersededVersions
    Show-SequencePlan -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "sequence-advance: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No files were changed."
        Write-Host ""
        exit 1
    }

    $newSeq = New-SequenceLines -Plan $plan
    Set-Content -Path $plan.SeqPath -Value ($newSeq -join "`n") -Encoding utf8 -ErrorAction Stop

    $newHandoff = New-NextHandoffContent -Plan $plan
    Set-Content -Path (Join-Path (Get-Location) "AI_HANDOFF.md") -Value $newHandoff -Encoding utf8 -ErrorAction Stop

    Write-Host "sequence-advance: applied (local coordination files only)."
    Write-Host "AI_SEQUENCE.md: '$($plan.ActiveRow.Task)' -> released (commit $($plan.Commit) / tag $($plan.Tag)); '$($plan.NextRow.Task)' -> active."
    if ($plan.SupersededRows.Count -gt 0) {
        Write-Host "AI_SEQUENCE.md: marked superseded/bundled: $([string]::Join('; ', @($plan.SupersededRows | ForEach-Object { $_.Task })))."
    }
    Write-Host "AI_HANDOFF.md: prepared for '$($plan.NextRow.Task)' (State: NEEDS_ANALYSIS / Waiting For: Master; Task Actors TBD)."
    Write-Host ""
    Write-Host "Next steps:"
    Write-Host "  1. Master: analyze the next task via the Decision Router and assign the Task Actors."
    Write-Host "  2. AI_SEQUENCE.md and AI_HANDOFF.md remain local and gitignored - do not commit them."
    Write-Host "  3. This command made no git changes (no add/commit/push/tag) and no deploy/db/secrets actions."
    Write-Host ""
}

# --- Codex Reviewer POC (v1.2.0): read-only review capture, never git mutation ---

# Verify the resolved CLI actually supports the read-only exec subcommand shape.
# Returns @{ Ok; Error; Output } so preflight failures are explainable.
function Test-CodexExecHelp {
    param([string]$CodexPath)
    try {
        $output = & $CodexPath exec --help 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
        if ($exitCode -eq 0) {
            return @{ Ok = $true; Error = ""; Output = $output }
        }
        $firstLine = @($output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
        $detail = if ($firstLine.Count -gt 0) { $firstLine[0].Trim() } else { "exit code $exitCode" }
        return @{ Ok = $false; Error = "'$CodexPath' failed 'exec --help': $detail"; Output = $output }
    } catch {
        return @{ Ok = $false; Error = "'$CodexPath' threw while running 'exec --help': $($_.Exception.Message)"; Output = "" }
    }
}

function Add-CodexCliCandidate {
    param(
        [System.Collections.Generic.List[hashtable]]$Candidates,
        [hashtable]$Seen,
        [string]$Path,
        [string]$Source
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }
    $resolved = $Path
    try {
        $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
    } catch {
        $resolved = $Path
    }
    $key = $resolved.ToLowerInvariant()
    if (-not $Seen.ContainsKey($key)) {
        $Seen[$key] = $true
        $Candidates.Add(@{ Path = $resolved; Source = $Source }) | Out-Null
    }
}

# Resolve a RUNNABLE Codex CLI: prefer an explicit CODEX_CLI environment override, then a
# local install under %LOCALAPPDATA%\OpenAI\Codex\bin, then PATH. Every candidate is
# verified with `exec --help` before it is accepted.
function Resolve-CodexCli {
    $override = $env:CODEX_CLI
    if (-not [string]::IsNullOrWhiteSpace($override)) {
        if (-not (Test-Path -LiteralPath $override)) {
            return @{ Ok = $false; Path = $override; Source = "CODEX_CLI environment override"; Error = "CODEX_CLI points to a path that does not exist: $override" }
        }
        $resolvedOverride = (Resolve-Path -LiteralPath $override).Path
        $overrideProbe = Test-CodexExecHelp -CodexPath $resolvedOverride
        if ($overrideProbe.Ok) {
            return @{ Ok = $true; Path = $resolvedOverride; Source = "CODEX_CLI environment override"; Error = "" }
        }
        return @{ Ok = $false; Path = $resolvedOverride; Source = "CODEX_CLI environment override"; Error = "CODEX_CLI is set, but the pointed Codex CLI is not runnable for 'exec --help'. $($overrideProbe.Error)" }
    }

    $candidates = [System.Collections.Generic.List[hashtable]]::new()
    $seen = @{}

    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $localCodexRoot = Join-Path $env:LOCALAPPDATA "OpenAI\Codex\bin"
        if (Test-Path -LiteralPath $localCodexRoot) {
            $localExecutables = @(Get-ChildItem -Path $localCodexRoot -Recurse -Filter codex.exe -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTimeUtc -Descending)
            foreach ($exe in $localExecutables) {
                Add-CodexCliCandidate -Candidates $candidates -Seen $seen -Path $exe.FullName -Source "LOCALAPPDATA OpenAI Codex install"
            }
        }
    }

    foreach ($cmd in @(Get-Command codex -All -ErrorAction SilentlyContinue)) {
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            Add-CodexCliCandidate -Candidates $candidates -Seen $seen -Path $cmd.Source -Source "PATH"
        }
    }

    if ($candidates.Count -eq 0) {
        return @{ Ok = $false; Path = ""; Source = "none"; Error = "No runnable Codex CLI found. Set `$env:CODEX_CLI to the codex executable, or install Codex so it is available under `%LOCALAPPDATA%\OpenAI\Codex\bin` or on PATH." }
    }

    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $candidates) {
        $probe = Test-CodexExecHelp -CodexPath $candidate.Path
        if ($probe.Ok) {
            return @{ Ok = $true; Path = $candidate.Path; Source = $candidate.Source; Error = "" }
        }
        $failures.Add("$($candidate.Source): $($probe.Error)")
    }

    return @{
        Ok = $false
        Path = $candidates[0].Path
        Source = $candidates[0].Source
        Error = "Found Codex CLI candidate(s), but none were runnable for 'exec --help'. Tried: $([string]::Join(' | ', $failures)). Set `$env:CODEX_CLI to a runnable codex executable if needed."
    }
}

# Validate the Codex Reviewer POC request. Always returns every key so callers can
# print a plan even when blocked. Reuses the release-grade Changed Files parser and
# git-status comparison so review scope is verified exactly like a release.
function Get-ReviewPlan {
    # RequireCli: review-run/review-check need a runnable Codex CLI; review-apply does NOT
    # (it consumes an already-captured verdict file), so it passes -RequireCli:$false and a
    # placeholder Cli result is returned instead of probing the filesystem/PATH.
    param([bool]$RequireCli = $true)
    $ok = $true
    $errors = [System.Collections.Generic.List[string]]::new()

    $reviewFiles = Get-ReleaseChangedFiles
    $gitState = Get-GitChangedFilesForRelease
    $taskActors = Get-TaskActors
    $boundReviewer = Resolve-Actor -Role "Reviewer" -Binding $Binding
    $boundImplementer = Resolve-Actor -Role "Implementer" -Binding $Binding

    $structureError = Get-HandoffStructureError
    if ($structureError -ne "") { $ok = $false; $errors.Add($structureError) }
    # The approved scope requires eligibility only at Waiting For: Reviewer (the role
    # name), so match it exactly rather than also accepting the bound tool name.
    if ($State -ne "READY_FOR_REVIEW" -or $WaitingFor -ne "Reviewer") {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must be State: READY_FOR_REVIEW and Waiting For: Reviewer to run a Reviewer turn.")
    }
    # v3.4.1: resolve identity before the capability lookup, and read the capability
    # from the ADAPTER rather than from a hardcoded vendor name. Until v3.5.0 this asked
    # "is the reviewer Codex", which was the same question only because Codex was the
    # only tool with a Reviewer adapter. It is no longer the same question: asking it the
    # old way would refuse a Claude Code Reviewer that is in fact fully callable.
    # A tool with no adapter is still a CAPABILITY limit, not a protocol objection -
    # reassigning the Reviewer stays legitimate and simply routes to a manual turn.
    $reviewerAdapter = Get-AdapterProfile -Role "Reviewer" -Tool $boundReviewer
    if (-not $reviewerAdapter.Callable) {
        $ok = $false
        $errors.Add("No callable Reviewer adapter for '$boundReviewer'. The role assignment itself is valid - run 'handoff.ps1 next' and complete this Reviewer turn manually in $boundReviewer.")
    }
    if ($taskActors.ImplementerCount -ne 1) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must include exactly one Task Actors Implementer.")
    }
    if ($taskActors.ReviewerCount -ne 1) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must include exactly one Task Actors Reviewer.")
    }
    if ($taskActors.Reviewer -ne "" -and -not (Get-AdapterProfile -Role "Reviewer" -Tool $taskActors.Reviewer).Callable) {
        $ok = $false
        $errors.Add("No callable Reviewer adapter for the actual task Reviewer '$($taskActors.Reviewer)'; complete this turn manually with 'handoff.ps1 next'.")
    }
    # v3.5.0: the bound Reviewer and the Reviewer the task actually records must be the
    # same tool. That was implied while both had to be Codex; once either tool can hold
    # the role, it has to be checked, or a swap mid-task would run one tool under the
    # other tool's authority.
    if ($taskActors.Reviewer -ne "" -and -not (Test-SameToolIdentity -First $taskActors.Reviewer -Second $boundReviewer)) {
        $ok = $false
        $errors.Add("The actual task Reviewer '$($taskActors.Reviewer)' is not the bound Reviewer '$boundReviewer'. Re-open the task with 'handoff.ps1 start' after changing the binding; never run a turn under another tool's authority.")
    }
    # v3.4.1: canonical identity, not display text. 'Codex' and 'Codex Window'
    # are the same tool and must not pass this gate as two different reviewers.
    # v3.17.0: relaxed only under a declared fresh-context, where this review runs as its own
    # harness-started read-only process and commit-check later verifies that it did.
    $singleVendor = Test-SingleVendorTask -TaskActors $taskActors
    if ((Test-SameToolIdentity -First $taskActors.Reviewer -Second $taskActors.Implementer) -and -not (Test-FreshContextReview)) {
        $ok = $false
        $errors.Add("Independent-review invariant: the actual Reviewer must not equal the actual Implementer.")
    }
    # v3.13.0: Task Actors say who was SUPPOSED to implement. When an automated turn was
    # blocked, a Master has been observed doing the work itself and then reviewing it - and
    # the table still read Implementer: the other tool, so every actor check passed. Compare
    # the Reviewer with the actor AI_HANDOFF.md records for the last turn as well.
    # v3.15.0: a review of work whose author is not recorded cannot be an independent
    # review - it is a review of an anonymous change. One Master implemented three tasks
    # itself while Task Actors still named the other tool, and every actor check passed.
    if ($reviewFiles.Count -gt 0 -and -not (Test-LastUpdateHasActor)) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md '## Last Update' does not record who took the turn that produced these changes. Add '- Actor: <tool> (<role>)' naming who actually did the work - including yourself, if you did it. Independent review starts with knowing who to be independent of.")
    }
    # v3.20.1: the task's level. A broken declaration refuses the review. A critical task's
    # pass is read off the evidence: the security pass follows an applied, approved code pass
    # whose record still matches the bytes on disk.
    $presetState = Get-TaskPresetState -GitFiles $(if ($gitState.Ok) { @($gitState.Files) } else { @() })
    if (-not $presetState.Ok) {
        $ok = $false
        $errors.Add($presetState.Error)
    }
    $critical = ($presetState.Ok -and $presetState.Effective -eq "critical")
    # v3.20.2: a quick task has no Reviewer turn at all: review-check, review-run and
    # review-apply refuse it before any Reviewer runs, and say how to get one.
    if ($presetState.Ok -and $presetState.Effective -eq "quick") {
        $ok = $false
        $errors.Add("Task Preset is quick: no independent review, so there is no Reviewer turn. If the Implementer has finished, move the task to IMPLEMENTED with '.\scripts\handoff.ps1 preset -Set quick', then run '.\scripts\handoff.ps1 verify' and commit. To have it reviewed instead: .\scripts\handoff.ps1 preset -Set standard")
    }
    $reviewPass = "code"
    if ($critical -and $reviewFiles.Count -gt 0) { $reviewPass = Get-CriticalReviewStage -Files @($reviewFiles) }
    $lastTurnActor = Get-LastUpdateActorTool
    if ($singleVendor -and $reviewPass -eq "security") {
        # v3.20.1: the security pass follows the code pass's review-apply record, not an
        # Implementer record; the code pass already required one, and its harness record
        # shows the bytes have not changed since.
    } elseif ($singleVendor) {
        # v3.17.0: one tool holds Implementer and Reviewer, so the tool name cannot tell an
        # Implementer turn from a Master that did the work itself. A review may proceed only
        # after an Implementer record: an Actor line naming the Implementer role (tool name
        # optional), and not a leftover review record. This reads a label the agent writes
        # itself, so it catches an honest record of who did the work, not a false one.
        $implementerRecord = Test-LastUpdateIsImplementerRecord
        if (-not $implementerRecord.Ok) {
            $ok = $false
            $errors.Add("Self-review guard (single-vendor review): one tool holds both Implementer and Reviewer here, so a review may proceed only after an Implementer turn, and AI_HANDOFF.md Last Update is not an Implementer record ($($implementerRecord.Why)). If the Implementer did this work, record '- Actor: <tool> (Implementer)'. If a Master did it, or the last record is still a review, the Implementer must take the next turn first. This guard reads a label the agent writes itself; it stops an honest mismatch, not a false label.")
        }
    } elseif ($lastTurnActor -ne "" -and -not (Test-LastUpdateIsReviewRecord) -and (Test-SameToolIdentity -First $lastTurnActor -Second $boundReviewer)) {
        $ok = $false
        $errors.Add("Self-review guard: AI_HANDOFF.md Last Update records '$lastTurnActor' as the actor of the last turn, and that is the Reviewer. Either this work was not done by the recorded Implementer '$($taskActors.Implementer)', or Last Update names the wrong actor. Correct the record, or have the other tool review it; a tool never reviews work it performed.")
    }
    if (-not $gitState.Ok) {
        $ok = $false
        $errors.Add("Could not read git status.")
    }
    # v3.4.4: plan mode. The Master can route to PLAN_REQUIRED, which asks for a plan to
    # be reviewed before implementation - and until now the Reviewer could not open that
    # gate, because review-run refused whenever Changed Files was empty. The Master could
    # send you somewhere the Reviewer could not follow. This task was itself routed to
    # PLAN_REQUIRED, so the defect demonstrated itself on the attempt to fix it.
    #
    # Plan mode is entered only when there is genuinely a plan and genuinely no code.
    # Nothing to review is still nothing to review: an empty Changed Files list with no
    # Plan section keeps the original refusal.
    # "Genuinely no code" means the WORKING TREE is clean, not merely that Changed Files
    # was left empty. Deciding plan mode from the declared list alone would let undeclared
    # implementation pass as a plan-only review and skip code review entirely - declaring
    # nothing would become a way to review nothing. The declared list and git must agree
    # that there is no code.
    $planMode = $false
    if ($reviewFiles.Count -eq 0) {
        $planText = (Get-SectionLines -Lines $Lines -Heading "Plan") -join "`n"
        $treeIsClean = ($gitState.Ok -and $gitState.Files.Count -eq 0)
        if ([string]::IsNullOrWhiteSpace($planText)) {
            $ok = $false
            $errors.Add("AI_HANDOFF.md Changed Files has no reviewable files, and there is no '## Plan' section to review instead.")
        } elseif (-not $gitState.Ok) {
            $ok = $false
            $errors.Add("A plan review requires a verified-clean working tree, and git status could not be read. Refusing to treat an unknown tree as empty.")
        } elseif (-not $treeIsClean) {
            $ok = $false
            $errors.Add("A plan review requires no implementation, but the working tree has changes that AI_HANDOFF.md does not declare: $([string]::Join(', ', $gitState.Files)). Declare them under Changed Files for a code review, or revert them for a plan review. Undeclared work must never bypass code review.")
        } else {
            $planMode = $true
        }
    }
    if (-not $planMode -and $gitState.Ok -and -not (Test-SameFileSet -Expected $reviewFiles -Actual $gitState.Files)) {
        $ok = $false
        $errors.Add("AI_HANDOFF.md Changed Files does not match git status after excluding local coordination files. Paths must be spelled exactly as Git reports them: repository-relative, forward slashes, no quoting and no leading ./")
    }

    # v3.5.0: resolve the runner the BOUND REVIEWER needs, not the Codex CLI by reflex.
    # A Claude Code Reviewer needs npx and the Claude Code package; a Codex Reviewer needs
    # the Codex CLI. Probing for the wrong one would block a perfectly runnable turn.
    $reviewerIsCodex = (Test-SameToolIdentity -First $boundReviewer -Second "Codex")
    $cli = if (-not $RequireCli) {
        @{ Ok = $true; Path = ""; Source = "not required for review-apply"; Error = "" }
    } elseif ($reviewerIsCodex) {
        Resolve-CodexCli
    } elseif (Test-ClaudeAvailable) {
        @{ Ok = $true; Path = "npx @anthropic-ai/claude-code"; Source = "npx (Claude Code)"; Error = "" }
    } else {
        @{ Ok = $false; Path = ""; Source = ""; Error = "Claude Code is not runnable here: 'npx --yes @anthropic-ai/claude-code --version' did not succeed. Install Node.js and npx, or bind the Reviewer to a tool that is available." }
    }

    return @{
        Ok = $ok
        Errors = $errors
        ReviewFiles = $reviewFiles
        PlanMode    = $planMode
        GitFiles = $gitState.Files
        TaskActors = $taskActors
        BoundReviewer = $boundReviewer
        BoundImplementer = $boundImplementer
        ReviewerIsCodex = $reviewerIsCodex
        Cli = $cli
        SingleVendor = $singleVendor
        Preset = $presetState
        Critical = ($critical -and -not $planMode)
        ReviewPass = $(if ($planMode) { "code" } else { $reviewPass })
    }
}

function Show-ReviewPlan {
    param([hashtable]$Plan)
    $repoRoot = (Get-Location).Path
    Write-Host ""
    Write-Host "$($Plan.BoundReviewer) Reviewer plan (read-only; capture only)"
    Write-Host "State:               $State"
    Write-Host "Waiting For:         $WaitingFor"
    Write-Host "Current Task:        $CurrentTask"
    Write-Host "Bound Reviewer:      $($Plan.BoundReviewer)"
    Write-Host "Bound Implementer:   $($Plan.BoundImplementer)"
    Write-Host "Actual Reviewer:     $(if ($Plan.TaskActors.Reviewer -ne '') { $Plan.TaskActors.Reviewer } else { '(missing or ambiguous)' })"
    Write-Host "Actual Implementer:  $(if ($Plan.TaskActors.Implementer -ne '') { $Plan.TaskActors.Implementer } else { '(missing or ambiguous)' })"
    if ($Plan.SingleVendor) {
        Write-Host "Review:              $(Get-SingleVendorReviewLine -Tool $Plan.BoundReviewer)"
    }
    # v3.20.1: shown only when it changes the review: a critical task, or a broken line.
    # v3.20.2: or a quick task, which is refused.
    if (-not $Plan.Preset.Ok -or $Plan.Preset.Effective -eq "quick") {
        Write-Host "Task Preset:         $($Plan.Preset.Display)"
    } elseif ($Plan.Critical) {
        Write-Host "Task Preset:         $($Plan.Preset.Display)"
        if ($Plan.ReviewPass -eq "security") {
            Write-Host "Review pass:         2 of 2 - the SECURITY review. The code pass is approved and applied for these bytes."
        } else {
            Write-Host "Review pass:         1 of 2 - the code review. A critical task then needs a security review (a second review-run)."
        }
    }
    Write-Host ""
    Write-Host "Files to review (from AI_HANDOFF.md Changed Files; local coordination files excluded):"
    if ($Plan.ReviewFiles.Count -eq 0) { Write-Host "  (none)" } else { foreach ($f in $Plan.ReviewFiles) { Write-Host "  $f" } }
    Write-Host ""
    Write-Host "$($Plan.BoundReviewer) runner resolution:"
    if ($Plan.Cli.Ok) {
        Write-Host "  Resolved: $($Plan.Cli.Path)"
        Write-Host "  Source:   $($Plan.Cli.Source)"
    } else {
        Write-Host "  Not resolved: $($Plan.Cli.Error)"
    }
    Write-Host ""
    Write-Host "Read-only invocation shape (review-run, after explicit confirmation):"
    $previewLastName = if ($Plan.ReviewPass -eq "security") { $SecurityReviewLastName } else { $ReviewLastName }
    if ($Plan.ReviewerIsCodex) {
        Write-Host "  codex exec$(Get-CodexModelDisplay) --cd `"$repoRoot`" --sandbox read-only --ephemeral --json --output-last-message `"$previewLastName`" -   (review prompt via stdin)"
        Write-Host "  Codex model: $($script:ModelSelection.CodexModel) (profile $($script:ModelSelection.CodexEffectiveProfile); $($script:ModelSelection.CodexSource))"
        Write-Host "  Codex effort: $($script:ModelSelection.CodexEffort) ($($script:ModelSelection.CodexEffortSource))"
    } else {
        Write-Host "  npx --yes @anthropic-ai/claude-code --safe-mode --disallowed-tools `"Bash,Edit,Write,NotebookEdit`" -p `"<review prompt>`" --output-format text   (final message captured to $previewLastName)"
    }
    Write-Host "Captured artifacts (local, gitignored, never committed):"
    if ($Plan.ReviewPass -eq "security") {
        Write-Host "  $SecurityReviewJsonlName  (event log)"
        Write-Host "  $SecurityReviewLastName  (Reviewer final message)"
    } else {
    Write-Host "  $ReviewJsonlName  (event log)"
    Write-Host "  $ReviewLastName  (Reviewer final message)"
    }
    Write-Host ""
    if ($Plan.ReviewerIsCodex) {
        Write-Host "Safety: read-only sandbox; no --ask-for-approval; no --dangerously-bypass-approvals-and-sandbox;"
    } else {
        Write-Host "Safety: file-writing tools disabled (Bash, Edit, Write, NotebookEdit) and the working tree is"
        Write-Host "        compared after the turn - any change fails the review and discards the capture;"
    }
    Write-Host "        no git add/commit/push/tag; no deploy/db/secrets; no AI_HANDOFF.md state change (capture only)."
    Write-Host ""
}

function Invoke-ReviewCheck {
    $plan = Get-ReviewPlan
    Show-ReviewPlan -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "review-check: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No files were changed and no Codex invocation was run."
        Write-Host ""
        exit 1
    }
    if (-not $plan.Cli.Ok) {
        Write-Host "review-check: protocol guards pass, but no runnable Codex CLI is available."
        Write-Host "Reason: $($plan.Cli.Error)"
        Write-Host "Stop category: Environment/Preflight - resolve the Codex CLI before review-run."
        Write-Host "No files were changed and no Codex invocation was run."
        Write-Host ""
        exit 1
    }
    Write-Host "review-check: ready for operator-confirmed review-run."
    Write-Host "To run the read-only Codex review, run:"
    Write-Host "  handoff.ps1 review-run"
    Write-Host "Stop category: Operator Manual Action - review-run requires an explicit 'yes' confirmation."
    Write-Host "No files were changed and no Codex invocation was run."
    Write-Host ""
}

# --- Protocol-run review evidence (v3.4.1) ---
#
# Runs the protocol suite from the harness - not from either agent - and binds the
# result to the exact bytes it was run against. The Reviewer recomputes the hashes
# in its own read-only sandbox, so the evidence is checkable rather than trusted.
#
# A suite that cannot be found or cannot complete produces an explicitly negative
# summary, never an optimistic one: the Reviewer must block on it.
# v3.10.1: in a product repository there is no protocol suite, so every automated review
# returned BLOCKED ("required tests were not run"), and the Master fell back to installing
# dependencies, running builds and reading whole diffs in its own window - the most
# expensive place to do it. The protocol now runs the project's own typecheck and test
# scripts outside the sandbox, the way it runs its own suite. Lint is left out on purpose:
# a lint backlog that predates the task would block every review.
# --- v3.20.0: the Verifier ("Proof by Exit Code") ---
#
# Until v3.20.0 review-run ran the project's checks only to paste a text summary into the
# Reviewer's prompt. Nothing was stored, and no other command could run or read them. Now
# one runner discovers the checks, runs them outside any sandbox, decides by exit code
# alone, and writes one record, VERIFY_LAST.json, bound to the task, HEAD and the working
# tree: every path git status shows (local coordination files excluded) and its SHA-256.
# `verify` and the code-review path of review-run share the runner. In this version the
# record is reported (work, status, the commit plan) and nothing blocks on it, and
# review-run keeps exactly the checks, prompt inputs and exit codes it had: later gates will
# rest on the record, so it must be exact, and nothing else may change because of it.
#
# What the record shows: that handoff.ps1, on this machine, ran these commands against this
# tree at this HEAD for this task and saw these exit codes. What it does not show: it is a
# local file with no secret behind it. Anything with a shell in this folder, an agent in a
# chat window included, can write one; it is as trustworthy as the machine it runs on. An
# automated Implementer turn that ends through the harness leaves none, because the harness
# deletes it after the turn.
#
# Discovery: the protocol suite when scripts/protocol-tests.ps1 exists, otherwise the
# package.json scripts typecheck, test and build (verify) or typecheck and test (review-run,
# as before: a build can write files and change what a review sees), each only if declared.
# Lint is left out on purpose: a lint backlog that predates the task would fail every run.
# package.json is the only project file it reads.
$VerifierCheckOrder = @("typecheck", "test", "build")
$ReviewCheckOrder = @("typecheck", "test")
$VerifySuiteRelativePath = "scripts/protocol-tests.ps1"
$VerifySelfDefiningFiles = @("package.json", $VerifySuiteRelativePath)

# HANDOFF_VERIFY_SKIP: a comma-separated list of check names the operator does not want run.
# An unknown name is refused, never ignored: a typo must not run a check meant to be skipped.
function Get-VerifySkipSetting {
    $result = @{ Ok = $true; Names = @(); Error = "" }
    $raw = [string]$env:HANDOFF_VERIFY_SKIP
    if ([string]::IsNullOrWhiteSpace($raw)) { return $result }
    $names = [System.Collections.Generic.List[string]]::new()
    $unknown = [System.Collections.Generic.List[string]]::new()
    foreach ($part in ($raw -split ',')) {
        $name = $part.Trim()
        if ($name -eq "") { continue }
        $lower = $name.ToLowerInvariant()
        if ($VerifierCheckOrder -notcontains $lower) { $unknown.Add($name); continue }
        if (-not $names.Contains($lower)) { $names.Add($lower) }
    }
    $result.Names = $names.ToArray()
    if ($unknown.Count -gt 0) {
        $result.Ok = $false
        $result.Error = "HANDOFF_VERIFY_SKIP names '$([string]::Join("', '", $unknown))', which is not a check the Verifier runs. Valid names: typecheck, test, build (comma-separated). An unknown name is refused rather than ignored, so a typo cannot run a check you meant to skip."
    }
    return $result
}

# Discovery only: what the Verifier would run here. Nothing is executed, so doctor uses it.
# Kind: suite | npm | none (nothing to run) | unavailable (the runner cannot run).
# -Names is the package.json scripts this caller runs; the wording names exactly those.
function Get-VerifierPlan {
    param([string[]]$Names = $VerifierCheckOrder)
    $plan = @{ Kind = "none"; Checks = @(); Reason = ""; Summary = ""; NpmPath = "" }
    $suite = Join-Path (Get-Location) $VerifySuiteRelativePath
    if (Test-Path -LiteralPath $suite -PathType Leaf) {
        $plan.Kind = "suite"
        $plan.Checks = @([ordered]@{ Name = "protocol-tests"; Command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $VerifySuiteRelativePath" })
        return $plan
    }
    $declaredText = if ($Names.Count -le 2) { [string]::Join(" or ", $Names) } else { [string]::Join(", ", $Names[0..($Names.Count - 2)]) + " or " + $Names[-1] }
    $notFound = "NOT RUN - scripts/protocol-tests.ps1 was not found in this repository and package.json declares no $declaredText script. Treat readiness as unverified and return BLOCKED."
    $packagePath = Join-Path (Get-Location) "package.json"
    if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) {
        $plan.Reason = "there is no package.json, the only project file the Verifier reads"
        $plan.Summary = $notFound
        return $plan
    }
    try {
        $package = [System.IO.File]::ReadAllText($packagePath) | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $plan.Kind = "unavailable"
        $plan.Reason = "package.json could not be parsed"
        $plan.Summary = "NOT RUN - package.json could not be parsed, so no project check was run. Treat readiness as unverified and return BLOCKED."
        return $plan
    }
    $found = @()
    if ($null -ne $package -and $null -ne $package.scripts) {
        foreach ($candidate in $Names) {
            $entry = $package.scripts.PSObject.Properties[$candidate]
            if ($null -ne $entry -and -not [string]::IsNullOrWhiteSpace([string]$entry.Value) -and ([string]$entry.Value) -notmatch 'no test specified') {
                $found += $candidate
            }
        }
    }
    if ($found.Count -eq 0) {
        $plan.Reason = "package.json declares none of " + [string]::Join(", ", $Names)
        $plan.Summary = $notFound
        return $plan
    }
    $npm = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if ($null -eq $npm) { $npm = Get-Command npm -ErrorAction SilentlyContinue }
    if ($null -eq $npm) {
        $plan.Kind = "unavailable"
        $plan.Reason = "package.json declares $($found -join ', ') but npm is not available"
        $plan.Summary = "NOT RUN - package.json declares $($found -join ' and ') but npm is not available. Treat readiness as unverified and return BLOCKED."
        return $plan
    }
    $plan.Kind = "npm"
    $plan.NpmPath = $npm.Source
    $plan.Checks = @($found | ForEach-Object { [ordered]@{ Name = $_; Command = "npm run $_" } })
    return $plan
}

# A check's output passes through the credential gate's own key shapes before it is shown,
# stored or put in a prompt, with the gate's replacement text. Redacting the raw text here
# matters: once the text is JSON-encoded, a key after ' < > or & follows a \u escape that
# ends in a hex digit, and the gate's look-behind no longer sees it as a key.
#
# Two Verifier-only rules on top of the gate's shapes, which the gate itself does not use:
# a private key goes as a block, because the gate's shape matches only the header and the
# key body would survive; and the passes repeat until one replaces nothing (at most five),
# because a replacement can leave a key shape that the look-behind hid.
#
# A key is recognized by its body, not by its header alone. Key material is a run of 24 or
# more base64 characters that mixes upper-case letters, lower-case letters and digits (the
# JSON escapes \/ and \u002b, \u002f, \u003d count as base64 characters); a path, a hex
# digest or a plain word is not.
#   On the marker's own line (-----BEGIN ... PRIVATE KEY-----, PGP's "PRIVATE KEY BLOCK"
# too) the chain of such runs that follows the marker, with only separators between them,
# is replaced in place: a key written on one line. Nothing else on that line is touched.
#   When the marker ends its line, as in a key file or a string literal, a line after it is
# a body line if one such run reaches the end of the line (quotes, commas, "+", a literal
# \n aside), with as much text before it as the marker had, or with nothing but indentation
# before it; escape codes do not count. Up to eight other lines may come before the first
# body line and up to three between body lines; they are kept. A key is confirmed by two
# body lines, or by one and its END line: then the body lines are left out and the marker
# becomes the one mark that stands for the key. Unconfirmed, everything is given back as it
# was, and only the header is replaced, by the gate's own shape.
$VerifyKeyBeginPattern = '-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----'
$VerifyKeyEndPattern = '-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----'
$VerifyKeyRunPattern = '(?:[A-Za-z0-9+=]|\\?/|\\u00(?:2[bBfF]|3[dD])){24,}'
$VerifyKeySeparatorPattern = '(?:[\s"'',;+|]|\\{1,2}[rn])*'
$VerifyKeyDecorPattern = '^(?:[\s"'',;+]|\\{1,2}[rn])*$'
$VerifyEscapeCodePattern = '\x1b\[[0-9;?]*[A-Za-z]'
function Hide-PrivateKeyBlockText {
    param([string]$Text)
    $result = @{ Text = [string]$Text; Count = 0 }
    if ([string]::IsNullOrEmpty($Text)) { return $result }
    $beginRx = New-Object System.Text.RegularExpressions.Regex($VerifyKeyBeginPattern)
    if (-not $beginRx.IsMatch($Text)) { return $result }
    $endRx = New-Object System.Text.RegularExpressions.Regex($VerifyKeyEndPattern)
    $runRx = New-Object System.Text.RegularExpressions.Regex($VerifyKeyRunPattern)
    $chainRx = New-Object System.Text.RegularExpressions.Regex('\G(' + $VerifyKeySeparatorPattern + ')(' + $VerifyKeyRunPattern + ')')
    $decorRx = New-Object System.Text.RegularExpressions.Regex($VerifyKeyDecorPattern)
    $escapeRx = New-Object System.Text.RegularExpressions.Regex($VerifyEscapeCodePattern)
    $lineEndRx = New-Object System.Text.RegularExpressions.Regex('\r\n|\r|\n')
    $blankRx = New-Object System.Text.RegularExpressions.Regex('^\s*$')
    $upperRx = New-Object System.Text.RegularExpressions.Regex('[A-Z]')
    $lowerRx = New-Object System.Text.RegularExpressions.Regex('[a-z]')
    $digitRx = New-Object System.Text.RegularExpressions.Regex('[0-9]')
    $lineBreaks = [char[]]@([char]13, [char]10)
    $mark = "<REDACTED:private key>"
    $sb = New-Object System.Text.StringBuilder
    $pos = 0
    $count = 0
    # The line that holds the marker, kept between markers on the same line so that a long
    # line with many keys is read once.
    $lineStart = 0
    $lineStop = -1
    $lineEndLen = 0
    while ($pos -lt $Text.Length) {
        $begin = $beginRx.Match($Text, $pos)
        if (-not $begin.Success) { break }
        [void]$sb.Append($Text, $pos, $begin.Index - $pos)
        $markerAt = $sb.Length
        [void]$sb.Append($begin.Value)
        if (($lineStop -lt 0) -or ($begin.Index -ge $lineStop)) {
            $lineStart = if ($begin.Index -gt 0) { $Text.LastIndexOfAny($lineBreaks, $begin.Index - 1) + 1 } else { 0 }
            $lineEnd = $lineEndRx.Match($Text, $begin.Index)
            if ($lineEnd.Success) { $lineStop = $lineEnd.Index; $lineEndLen = $lineEnd.Length } else { $lineStop = $Text.Length; $lineEndLen = 0 }
        }
        $pos = $begin.Index + $begin.Length
        $hit = $false
        # The marker's own line, up to the END marker when it is on the same line. A key
        # written on one line is the marker, then key-like runs with nothing but separators
        # between them (spaces, quotes, a literal \n). That chain is replaced in place and
        # nothing else on the line is touched, so a path or a snapshot further along a long
        # line stays as it is.
        $end = $endRx.Match($Text, $pos, $lineStop - $pos)
        $segmentStop = if ($end.Success) { $end.Index } else { $lineStop }
        $segment = $Text.Substring($pos, $segmentStop - $pos)
        $at = 0
        while ($at -lt $segment.Length) {
            $link = $chainRx.Match($segment, $at)
            if (-not $link.Success) { break }
            $run = $link.Groups[2].Value
            if (-not ($upperRx.IsMatch($run) -and $lowerRx.IsMatch($run) -and $digitRx.IsMatch($run))) { break }
            [void]$sb.Append($link.Groups[1].Value)
            [void]$sb.Append($mark)
            $at = $link.Index + $link.Length
            $hit = $true
        }
        if ($end.Success) {
            [void]$sb.Append($segment, $at, $segment.Length - $at)
            [void]$sb.Append($end.Value)
            $pos = $end.Index + $end.Length
        } elseif ($beginRx.Match($Text, $pos + $at, $lineStop - $pos - $at).Success) {
            # Another marker further along the same line: that one is looked at next.
            $pos = $pos + $at
        } else {
            [void]$sb.Append($segment, $at, $segment.Length - $at)
            $pos = $lineStop
            # The lines after it belong to the key only when the marker ended its line, as it
            # does in a key file or in a string literal. A mention inside a sentence starts
            # nothing.
            $afterMarker = if ($segment.IndexOf([char]27) -ge 0) { $escapeRx.Replace($segment, '') } else { $segment }
            if ($decorRx.IsMatch($afterMarker) -and ($lineEndLen -gt 0)) {
                $markerPrefix = $escapeRx.Replace($Text.Substring($lineStart, $begin.Index - $lineStart), '').Length
                $windowStart = $pos
                $window = New-Object System.Text.StringBuilder
                $prevStop = $lineStop
                $prevEndLen = $lineEndLen
                $gap = 0
                $bodyLines = 0
                $closed = $false
                while ($prevEndLen -gt 0) {
                    $nextStart = $prevStop + $prevEndLen
                    if ($nextStart -ge $Text.Length) { break }
                    $nextEnd = $lineEndRx.Match($Text, $nextStart)
                    $nextStop = if ($nextEnd.Success) { $nextEnd.Index } else { $Text.Length }
                    $nextEndLen = if ($nextEnd.Success) { $nextEnd.Length } else { 0 }
                    $line = $Text.Substring($nextStart, $nextStop - $nextStart)
                    $hasDashes = $line.Contains('-----')
                    $lineClose = if ($hasDashes) { $endRx.Match($line) } else { [System.Text.RegularExpressions.Match]::Empty }
                    if ($lineClose.Success) {
                        # The END line closes the block and is kept.
                        [void]$window.Append($Text, $prevStop, $prevEndLen)
                        [void]$window.Append($line, 0, $lineClose.Index + $lineClose.Length)
                        $pos = $nextStart + $lineClose.Index + $lineClose.Length
                        $closed = $true
                        break
                    }
                    if ($hasDashes -and $beginRx.IsMatch($line)) { break }
                    # A body line: one key-like run that reaches the end of the line (quotes,
                    # commas, a literal \n and spaces aside), with as much text before it as
                    # the marker had, or with nothing but indentation before it. Escape codes
                    # are taken out before looking.
                    $isBody = $false
                    $plain = if ($line.IndexOf([char]27) -ge 0) { $escapeRx.Replace($line, '') } else { $line }
                    $runs = $runRx.Matches($plain)
                    if ($runs.Count -gt 0) {
                        $last = $runs[$runs.Count - 1]
                        if ($upperRx.IsMatch($last.Value) -and $lowerRx.IsMatch($last.Value) -and $digitRx.IsMatch($last.Value)) {
                            if (($last.Index -eq $markerPrefix) -or $blankRx.IsMatch($plain.Substring(0, $last.Index))) {
                                $isBody = $decorRx.IsMatch($plain.Substring($last.Index + $last.Length))
                            }
                        }
                    }
                    if ($isBody) {
                        # Left out, with the line break that led to it: the mark that replaces
                        # the marker stands for the whole key, and a long key must not push the
                        # lines that say why a check failed out of the last-lines tail.
                        $bodyLines++
                        $gap = 0
                    } else {
                        # Not key body. A few such lines may sit inside a key (the header
                        # lines of an encrypted or a PGP key, a line another stream wrote);
                        # they are kept as they are. Too many in a row end the block.
                        $gap++
                        $limit = if ($bodyLines -gt 0) { 4 } else { 9 }
                        if ($gap -ge $limit) { break }
                        [void]$window.Append($Text, $prevStop, $prevEndLen)
                        [void]$window.Append($line)
                    }
                    $pos = $nextStop
                    $prevStop = $nextStop
                    $prevEndLen = $nextEndLen
                }
                # A key is confirmed by two body lines, or by one and its END line. One line
                # that only looks like key body (a base64 value under a mentioned header) is
                # given back as it was, with everything around it.
                if (($bodyLines -ge 2) -or ($closed -and ($bodyLines -ge 1))) {
                    [void]$sb.Append($window.ToString())
                    $hit = $true
                } else {
                    [void]$sb.Append($Text, $windowStart, $pos - $windowStart)
                }
            }
            $lineStop = -1
        }
        if ($hit) {
            [void]$sb.Remove($markerAt, $begin.Length)
            [void]$sb.Insert($markerAt, $mark)
            $count++
        }
    }
    if ($pos -lt $Text.Length) { [void]$sb.Append($Text, $pos, $Text.Length - $pos) }
    $result.Text = $sb.ToString()
    $result.Count = $count
    return $result
}
function Hide-CredentialText {
    param([string]$Text)
    $count = 0
    $redacted = [string]$Text
    for ($pass = 0; $pass -lt 5; $pass++) {
        $passCount = 0
        $blocks = Hide-PrivateKeyBlockText -Text $redacted
        if ($blocks.Count -gt 0) {
            $passCount += $blocks.Count
            $redacted = $blocks.Text
        }
        foreach ($shape in $script:CredentialContentPatterns) {
            $hits = [regex]::Matches($redacted, $shape.Rx)
            if ($hits.Count -gt 0) {
                $passCount += $hits.Count
                $redacted = [regex]::Replace($redacted, $shape.Rx, "<REDACTED:$($shape.Why)>")
            }
        }
        $count += $passCount
        if ($passCount -eq 0) { break }
    }
    return @{ Text = $redacted; Count = $count }
}

# One check as a child process with a ceiling; 0 seconds means no ceiling (the protocol
# suite by default). Start-Process does not quote a multi-word argument, so every argument
# passed here is one word: the suite is named by its relative path, which has no space.
# -MergeStreams (the protocol suite): standard error joins standard output in one stream, in
# the order written, decoded as PowerShell decodes a native command's output. That is what
# v3.19.0's "& powershell.exe ... 2>&1" gave review-run, so the Results line and the failing
# names are read from the same text as before. npm checks keep two streams, stdout first, as
# v3.19.0's npm runner did; their tail is the only output a Reviewer prompt carries.
# v3.20.2 (review fix): configuration that changes what npm runs without showing in the
# reviewed diff. npm reads every npm_config_* variable (any case), script-shell among them, so
# 'npm_config_script_shell=<a program that exits 0>' turned a failing test into a pass. The
# Verifier's npm runs take none of them from this process, and npm is told the script shell
# itself: npm's own default, cmd.exe on Windows (/bin/sh elsewhere), by full path.
# v3.20.2 (review fix): and --ignore-scripts=false, so an .npmrc saying ignore-scripts=true
# cannot skip a check's pre- and post-scripts.
function Get-NpmScriptShell {
    if ($env:OS -eq "Windows_NT") { return (Join-Path ([System.Environment]::GetFolderPath("System")) "cmd.exe") }
    return "/bin/sh"
}

# v3.20.2 (review fix): the npm_config_* variables of an environment, by exact name. On Unix
# npm_config_cache and NPM_CONFIG_CACHE are two variables; a case-insensitive table merged
# them, so only one was put back after the check.
function Select-NpmConfigVariables {
    param([System.Collections.IDictionary]$Variables)
    $held = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in @($Variables.GetEnumerator())) {
        $settingName = [string]$entry.Key
        if ($settingName -match '^(?i)npm_config_') { $held[$settingName] = [string]$entry.Value }
    }
    return ,$held
}

function Invoke-ProjectCheck {
    param([string]$FilePath, [string[]]$ArgumentList, [int]$CheckTimeoutSeconds = 0, [switch]$MergeStreams, [switch]$CleanNpmEnvironment)
    $tmpOut = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $startFile = $FilePath
        $startArgs = $ArgumentList
        if ($MergeStreams) {
            # Both programs by full path: cmd looks in the current folder before PATH, so a
            # bare name would run a powershell.exe planted in the project. The host is found
            # as v3.19.0's "& powershell.exe" found it (a PATH lookup that never uses the
            # current folder); /s takes the outer quotes off and keeps the quoted host path.
            $suiteHost = (Get-Command -Name $FilePath -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
            $startFile = Join-Path $env:SystemRoot 'System32\cmd.exe'
            $startArgs = @('/d', '/s', '/c', ('""' + $suiteHost + '" ' + (@($ArgumentList) -join ' ') + ' 2>&1"'))
        }
        # The child inherits this process's environment when it starts, so the npm settings are
        # taken out for that moment only and put back at once.
        $heldNpmSettings = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::Ordinal)
        if ($CleanNpmEnvironment) {
            $heldNpmSettings = Select-NpmConfigVariables -Variables ([System.Environment]::GetEnvironmentVariables("Process"))
            foreach ($settingName in @($heldNpmSettings.Keys)) { [System.Environment]::SetEnvironmentVariable($settingName, $null, "Process") }
        }
        try {
            $proc = Start-Process -FilePath $startFile -ArgumentList $startArgs -NoNewWindow -PassThru `
                -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
        } finally {
            foreach ($settingName in @($heldNpmSettings.Keys)) { [System.Environment]::SetEnvironmentVariable($settingName, $heldNpmSettings[$settingName], "Process") }
        }
        try { $null = $proc.Handle } catch { }
        $waitMs = -1
        if ($CheckTimeoutSeconds -gt 0) { $waitMs = $CheckTimeoutSeconds * 1000 }
        $timedOut = $false
        if ($proc.WaitForExit($waitMs)) {
            $code = $proc.ExitCode
            if ($null -eq $code) { $code = -1; $status = "exit code unavailable" } else { $status = "exit $code" }
        } else {
            Stop-ProcessTree -ProcessId $proc.Id
            try { $proc.WaitForExit(5000) | Out-Null } catch { }
            $timedOut = $true
            $code = -1
            $status = "TIMED OUT after ${CheckTimeoutSeconds}s"
        }
        $watch.Stop()
        if ($MergeStreams) {
            $outText = ""
            try { $outText = [System.IO.File]::ReadAllText($tmpOut, [Console]::OutputEncoding) } catch { $outText = "" }
        } else {
            $outText = [string](Get-Content -Encoding UTF8 -Raw -Path $tmpOut -ErrorAction SilentlyContinue)
        }
        $errText = [string](Get-Content -Encoding UTF8 -Raw -Path $tmpErr -ErrorAction SilentlyContinue)
        # RawOutput is for the caller to parse (the suite's Results line and failing names,
        # as v3.19.0 read them); it is never shown, stored or put in a prompt. Everything
        # that leaves this function otherwise is redacted.
        $rawText = $outText + "`n" + $errText
        $stdout = Hide-CredentialText -Text $outText
        $stderr = Hide-CredentialText -Text $errText
        $text = $stdout.Text + "`n" + $stderr.Text
        $tail = ((@($text -split "`r?`n" | Where-Object { $_.Trim() -ne "" } | Select-Object -Last 6)) -join " | ") -replace '\s+', ' '
        if ($tail.Length -gt 600) { $tail = $tail.Substring($tail.Length - 600) }
        # Cutting can start the tail inside a value whose first character the look-behind
        # hid, so the cut tail is redacted again.
        $tailCheck = Hide-CredentialText -Text $tail
        $tail = $tailCheck.Text
        return @{ ExitCode = $code; Status = $status; Tail = $tail; TimedOut = $timedOut; Started = $true; Seconds = [math]::Round($watch.Elapsed.TotalSeconds, 1); Output = $text; RawOutput = $rawText; Redacted = ($stdout.Count + $stderr.Count + $tailCheck.Count) }
    } catch {
        $watch.Stop()
        return @{ ExitCode = -1; Status = "could not start: $($_.Exception.Message)"; StartError = [string]$_.Exception.Message; Tail = ""; TimedOut = $false; Started = $false; Seconds = [math]::Round($watch.Elapsed.TotalSeconds, 1); Output = ""; RawOutput = ""; Redacted = 0 }
    } finally {
        Remove-Item $tmpOut, $tmpErr -Force -ErrorAction SilentlyContinue
    }
}

# The commit the record is bound to, or "none" in a repository without one.
function Get-VerifyHead {
    try {
        $head = (& git rev-parse --verify -q HEAD 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $head -match '^[0-9a-f]{40,64}$') { return $head }
    } catch { }
    return "none"
}

# True when this project is a subfolder of its git repository. git status names paths from
# the repository's top level, so a record written here would bind every file under a path
# that does not exist from this folder (all MISSING) and never go stale. No record is written
# then, and the Verifier line says why. The prefix is asked of git rather than two paths
# compared: junctions, subst drives and letter case give one folder several spellings.
function Test-VerifyProjectIsSubfolder {
    try {
        $prefix = (& git rev-parse --show-prefix 2>$null | Out-String).Trim()
        return (($LASTEXITCODE -eq 0) -and ($prefix -ne ""))
    } catch { }
    return $false
}

# The tree the record is bound to: every path git status shows, with the local coordination
# files excluded by the same function the commit plan uses, each with its SHA-256 (MISSING
# for a deleted file). Ok is false when git status cannot be read.
function Get-VerifyTreeSnapshot {
    $result = @{ Ok = $false; Files = @() }
    $tree = Get-GitChangedFilesForRelease
    if (-not $tree.Ok) { return $result }
    # v3.20.2 (review fix): a staged rename is bound by its source too (MISSING when it
    # moved away), so a deletion staged after the checks makes the record stale; and the
    # set is ordinal, so two paths that differ only in letter case are both bound.
    $boundPaths = @($tree.Files) + @(Get-StatusRenameSourcePaths)
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($p in (Get-UniqueOrdinalPaths -Paths $boundPaths)) {
        $files.Add([ordered]@{ path = [string]$p; sha256 = (Get-ReviewFileHash -RelativePath $p) })
    }
    $result.Ok = $true
    $result.Files = $files.ToArray()
    return $result
}

# The record is ASCII: every character above 127 is written as a JSON \u escape, so the
# value is kept exactly and the file reads the same under any code page.
function ConvertTo-AsciiJson {
    param([string]$Json)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Json.ToCharArray()) {
        if ([int]$ch -gt 127) { [void]$sb.AppendFormat('\u{0:x4}', [int]$ch) } else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

# Removes the record. Returns whether it is gone. Only a file is removed: a folder by that
# name is left alone (and reported by the caller), never deleted with what it holds.
function Remove-VerifyRecord {
    $path = Join-Path (Get-Location) $VerifyRecordName
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    return (-not (Test-Path -LiteralPath $path))
}

# Written in one call, UTF-8 without a BOM. A torn write is caught by the strict reader
# (Get-VerifyRecordStatus) as unreadable, so no temp file is needed in the project.
function Write-VerifyRecord {
    param($Record)
    $path = Join-Path (Get-Location) $VerifyRecordName
    try {
        $json = ConvertTo-AsciiJson -Json ($Record | ConvertTo-Json -Depth 6 -Compress)
        [System.IO.File]::WriteAllText($path, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch {
        Write-Host "WARNING: the Verifier could not write $($VerifyRecordName): $($_.Exception.Message)"
        return $false
    }
}

# The shared runner. Returns Ok = $false only when HANDOFF_VERIFY_SKIP is invalid (nothing
# runs then). Result is pass, fail or none; Summary is the text the Reviewer's prompt gets;
# PromptHashes are the hashes of -PromptFiles taken AFTER the checks, which is where
# review-run took them before v3.20.0. RecordState is written, nogit, subfolder, notask or
# failed; only failed means a record should have been written and was not.
function Invoke-Verifier {
    param([string]$WrittenBy, [string[]]$CheckNames = $VerifierCheckOrder, [string[]]$PromptFiles = @(), [int]$NpmTimeoutSeconds = 600, [int]$SuiteTimeoutSeconds = 0, [string]$Purpose = "verification")
    $result = @{ Ok = $true; Error = ""; Result = "none"; Summary = ""; Reason = ""; PromptHashes = @(); RecordState = "failed" }

    # A crashed run must leave no record, so the old one goes before anything runs.
    if (-not (Remove-VerifyRecord)) {
        Write-Host "WARNING: the previous $VerifyRecordName could not be removed; it does not describe this run."
    }
    $skip = Get-VerifySkipSetting
    if (-not $skip.Ok) {
        $result.Ok = $false
        $result.Error = $skip.Error
        $result.Summary = "NOT RUN - $($skip.Error) Treat readiness as unverified and return BLOCKED."
        return $result
    }

    # The tree the checks run against, hashed BEFORE they run. A check that rewrites a file
    # in it then leaves a record that is stale at once, never one that claims the checks
    # passed on bytes they did not see.
    $before = Get-VerifyTreeSnapshot
    $head = Get-VerifyHead
    $subfolder = Test-VerifyProjectIsSubfolder
    $plan = Get-VerifierPlan -Names $CheckNames
    $checks = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $treeChanged = [System.Collections.Generic.List[string]]::new()
    $redactedCount = 0
    $outcome = "none"
    $reason = ""
    $summary = ""

    if ($plan.Kind -eq "none" -or $plan.Kind -eq "unavailable") {
        $reason = $plan.Reason
        $summary = $plan.Summary
        Write-Host "Verifier: no check was run - $reason."
    } else {
        $discovered = @($plan.Checks | ForEach-Object { $_.Name })
        foreach ($name in $skip.Names) {
            if ($discovered -notcontains $name) { Write-Host "Verifier: HANDOFF_VERIFY_SKIP names '$name', which this run does not include; nothing was skipped for it." }
        }
        $toRun = @()
        foreach ($check in $plan.Checks) {
            if ($skip.Names -contains $check.Name) {
                $skipped.Add($check.Name)
                Write-Host "Verifier: SKIPPED $($check.Command) - named in HANDOFF_VERIFY_SKIP by the operator, so it was not run."
            } else {
                $toRun += $check
            }
        }
        if ($toRun.Count -eq 0) {
            $reason = "every check was skipped by the operator (HANDOFF_VERIFY_SKIP: $($skipped -join ', '))"
            $summary = "NOT RUN - every project check (" + ((@($plan.Checks | ForEach-Object { $_.Command })) -join ', ') + ") was skipped by the operator through HANDOFF_VERIFY_SKIP. Treat readiness as unverified and return BLOCKED."
            Write-Host "Verifier: no check was run - $reason."
        } else {
            $results = @()
            $allPassed = $true
            foreach ($check in $toRun) {
                if ($plan.Kind -eq "suite") {
                    $ceiling = if ($SuiteTimeoutSeconds -gt 0) { "timeout ${SuiteTimeoutSeconds}s" } else { "no timeout" }
                    Write-Host "Running the protocol suite for $Purpose (outside the sandbox, $ceiling)..."
                    $suiteRun = Invoke-ProjectCheck -FilePath "powershell.exe" -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $VerifySuiteRelativePath) -CheckTimeoutSeconds $SuiteTimeoutSeconds -MergeStreams
                    $suiteExit = $suiteRun.ExitCode
                    # The Results line and the failing names come from standard output and
                    # standard error together, in the order written: v3.19.0's rule. They are
                    # found in the raw text, as v3.19.0 found them, so redaction cannot hide
                    # or invent one; only the strings that go into the summary are redacted.
                    # A line ends at CR LF, at a lone LF or at a lone CR (a progress line), which
                    # is where the capture of a native command ended lines in v3.19.0.
                    $output = @($suiteRun.RawOutput -split '\r\n|\r|\n')
                    $resultLine = @($output | Select-String -Pattern '^\s*Results:\s+\d+\s+passed,\s+\d+\s+failed' | Select-Object -Last 1)
                    $checkStatus = "fail"
                    if ($suiteRun.TimedOut) {
                        $checkStatus = "timeout"
                        $summary = "NOT RUN - the protocol suite $($suiteRun.Status) and was stopped. Treat readiness as unverified and return BLOCKED."
                    } elseif (-not $suiteRun.Started) {
                        $checkStatus = "error"
                        $summary = "NOT RUN - the suite could not be executed: $($suiteRun.StartError). Treat readiness as unverified and return BLOCKED."
                    } elseif ($resultLine.Count -eq 0) {
                        $summary = "INCONCLUSIVE - the suite produced no Results line (exit code $suiteExit). Treat readiness as unverified and return BLOCKED."
                    } else {
                        $rawLine = $resultLine[0].ToString().Trim()
                        $line = (Hide-CredentialText -Text $rawLine).Text
                        $failedNames = @($output | Select-String -Pattern '^\s+-\s+' | ForEach-Object { (Hide-CredentialText -Text ($_.ToString().Trim())).Text })
                        # The printed Results line is a claim by the suite about itself. The
                        # process exit code is the independent signal: a run that crashes after
                        # printing, or fails in a way the counter never sees, still exits
                        # nonzero. Requiring BOTH keeps the evidence fail-closed - trusting the
                        # printed line alone would report success for an unsuccessful run.
                        if (($rawLine -match 'Results:\s+(\d+)\s+passed,\s+0\s+failed') -and ($suiteExit -eq 0)) {
                            $checkStatus = "pass"
                            $summary = "$line (run by handoff.ps1; suite exit code 0)."
                        } elseif ($rawLine -match 'Results:\s+(\d+)\s+passed,\s+0\s+failed') {
                            $summary = "INCONSISTENT - the suite printed '$line' but exited with code $suiteExit. A nonzero exit means the run did not succeed regardless of the printed counters. Treat readiness as unverified and return BLOCKED."
                        } else {
                            $summary = "$line (run by handoff.ps1; suite exit code $suiteExit). Failing checks: " + ([string]::Join(" | ", $failedNames))
                        }
                    }
                    $run = $suiteRun
                } else {
                    Write-Host "Running the project's '$($check.Name)' script for $Purpose (outside the sandbox, timeout ${NpmTimeoutSeconds}s)..."
                    $run = Invoke-ProjectCheck -FilePath $plan.NpmPath -ArgumentList @('run', $check.Name, ('--script-shell=' + (Get-NpmScriptShell)), '--ignore-scripts=false') -CheckTimeoutSeconds $NpmTimeoutSeconds -CleanNpmEnvironment
                    if ($run.TimedOut) { $checkStatus = "timeout" }
                    elseif (-not $run.Started) { $checkStatus = "error" }
                    elseif ($run.ExitCode -eq 0) { $checkStatus = "pass" }
                    else { $checkStatus = "fail" }
                    if ($checkStatus -ne "pass") { $results += "$($check.Command) -> $($run.Status) (last output: $($run.Tail))" }
                    else { $results += "$($check.Command) -> $($run.Status)" }
                }
                if ($checkStatus -ne "pass") { $allPassed = $false }
                $redactedCount += [int]$run.Redacted
                Write-Host "  $($check.Command) -> $($run.Status) ($($run.Seconds)s)"
                $checks.Add([ordered]@{ name = [string]$check.Name; command = [string]$check.Command; exit = [int]$run.ExitCode; status = $checkStatus; seconds = $run.Seconds; tail = [string]$run.Tail })
            }
            $outcome = if ($allPassed) { "pass" } else { "fail" }
            if ($plan.Kind -eq "npm") {
                $verdictText = if ($allPassed) { "All project checks passed." } else { "At least one project check failed or did not finish, so return BLOCKED." }
                if ($allPassed -and $skipped.Count -gt 0) { $verdictText = "All project checks that ran passed." }
                $skippedText = ""
                if ($skipped.Count -gt 0) {
                    $skippedText = " Skipped by the operator through HANDOFF_VERIFY_SKIP, so not run and not evidence of anything: " + ((@($skipped | ForEach-Object { "npm run $_" })) -join ', ') + "."
                }
                $summary = "PROJECT CHECKS (run by handoff.ps1; this repository has no protocol suite): " + ($results -join "; ") + ". " + $verdictText + $skippedText +
                    " These are the project's own scripts: if package.json or a check's configuration is among the files under review, the change defines its own evidence, so verify it rather than trust it. Lint is not run."
            }
        }
    }
    if ($redactedCount -gt 0) {
        Write-Host "WARNING: the checks printed $redactedCount credential-shaped value(s). They were replaced with <REDACTED:...> before the output was shown, stored or put in a prompt. Treat the credential as exposed."
    }

    $after = Get-VerifyTreeSnapshot
    if ($before.Ok -and $after.Ok) {
        $beforePaths = @($before.Files | ForEach-Object { $_.path })
        foreach ($entry in $after.Files) { if ($beforePaths -cnotcontains $entry.path) { $treeChanged.Add($entry.path) } }
        if ($treeChanged.Count -gt 0) {
            Write-Host "WARNING: the checks left files behind that Git does not ignore: $([string]::Join(', ', $treeChanged)). The result is still decided by exit codes only, and the record is stale at once. Remove them or ignore them."
        }
        $rewritten = @($before.Files | Where-Object { (Get-ReviewFileHash -RelativePath $_.path) -cne $_.sha256 } | ForEach-Object { $_.path })
        if ($rewritten.Count -gt 0) {
            Write-Host "WARNING: a check changed a file in the verified tree: $([string]::Join(', ', $rewritten)). The record holds the bytes from before the checks, so it is stale at once."
        }
    }

    # v3.4.1 order, kept: the hashes the Reviewer is told to recompute are taken after the
    # checks ran.
    $promptHashes = [System.Collections.Generic.List[object]]::new()
    foreach ($f in @($PromptFiles)) { $promptHashes.Add([ordered]@{ path = [string]$f; sha256 = (Get-ReviewFileHash -RelativePath $f) }) }
    $result.PromptHashes = $promptHashes
    $result.Result = $outcome
    $result.Reason = $reason
    $result.Summary = $summary
    Write-Host "  $summary"

    if (-not $before.Ok) {
        Write-Host "WARNING: git status could not be read, so the tree the checks ran against is unknown and no $VerifyRecordName was written."
        $result.RecordState = "nogit"
        return $result
    }
    if ($subfolder) {
        Write-Host "Verifier: no $VerifyRecordName was written - this project is not the top-level folder of its git repository, and git status names files from the top, so the record could not be bound to them."
        $result.RecordState = "subfolder"
        return $result
    }
    if ([string]::IsNullOrWhiteSpace([string]$CurrentTask)) {
        Write-Host "Verifier: no $VerifyRecordName was written - AI_HANDOFF.md names no Current Task, and a record is bound to one."
        $result.RecordState = "notask"
        return $result
    }
    $boundPaths = @($before.Files | ForEach-Object { $_.path })
    $selfDefined = @($VerifySelfDefiningFiles | Where-Object { $boundPaths -ccontains $_ }).Count -gt 0
    $record = [ordered]@{
        handoffVerification = 1
        writtenBy = $WrittenBy
        task = [string]$CurrentTask
        head = $head
        result = $outcome
        reason = $reason
        checks = @($checks)
        skipped = @($skipped)
        skipRequested = @($skip.Names)
        files = @($before.Files)
        treeChanged = @($treeChanged)
        selfDefined = $selfDefined
        redacted = $redactedCount
        writtenUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if (Write-VerifyRecord -Record $record) { $result.RecordState = "written" }
    return $result
}

# Strict shape of a record. Anything that does not match exactly is unreadable: the record
# is trusted for nothing it does not prove, and later gates will rest on this reader.
function Test-VerifyRecordShape {
    param($Record)
    $knownChecks = @("typecheck", "test", "build", "protocol-tests")
    function Test-IsInteger { param($Value) return (($Value -is [int]) -or ($Value -is [long])) }
    function Test-IsStringArray { param($Value) if ($Value -isnot [array]) { return $false }; foreach ($v in $Value) { if ($v -isnot [string]) { return $false } }; return $true }
    if ($null -eq $Record -or $Record -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    $props = @($Record.PSObject.Properties | ForEach-Object { $_.Name })
    $required = @("handoffVerification", "writtenBy", "task", "head", "result", "reason", "checks", "skipped", "skipRequested", "files", "treeChanged", "selfDefined", "redacted", "writtenUtc")
    foreach ($name in $required) { if ($props -cnotcontains $name) { return $false } }
    if (-not (Test-IsInteger $Record.handoffVerification) -or $Record.handoffVerification -ne 1) { return $false }
    if ($Record.writtenBy -isnot [string] -or (@("handoff.ps1 verify", "handoff.ps1 review-run") -cnotcontains $Record.writtenBy)) { return $false }
    $utc = $Record.writtenUtc
    if ($utc -is [string]) {
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($utc, "yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) { return $false }
    } elseif ($utc -isnot [datetime]) { return $false }
    if ($Record.task -isnot [string] -or [string]::IsNullOrWhiteSpace($Record.task)) { return $false }
    if ($Record.head -isnot [string] -or ($Record.head -cne "none" -and $Record.head -cnotmatch '^[0-9a-f]{40,64}$')) { return $false }
    if ($Record.result -isnot [string] -or (@("pass", "fail", "none") -cnotcontains $Record.result)) { return $false }
    if ($Record.reason -isnot [string]) { return $false }
    if ($Record.selfDefined -isnot [bool]) { return $false }
    if (-not (Test-IsInteger $Record.redacted) -or $Record.redacted -lt 0) { return $false }
    foreach ($listName in @("skipped", "skipRequested")) {
        $list = $Record.$listName
        if (-not (Test-IsStringArray $list)) { return $false }
        foreach ($n in $list) { if ($VerifierCheckOrder -cnotcontains $n) { return $false } }
    }
    if (-not (Test-IsStringArray $Record.treeChanged)) { return $false }
    if ($Record.files -isnot [array]) { return $false }
    foreach ($f in $Record.files) {
        if ($f -isnot [System.Management.Automation.PSCustomObject]) { return $false }
        if ($f.path -isnot [string] -or [string]::IsNullOrEmpty($f.path)) { return $false }
        if ($f.sha256 -isnot [string] -or ($f.sha256 -cnotmatch '^([0-9a-f]{64}|MISSING|UNREADABLE)$')) { return $false }
    }
    if ($Record.checks -isnot [array]) { return $false }
    $anyFailed = $false
    foreach ($c in $Record.checks) {
        if ($c -isnot [System.Management.Automation.PSCustomObject]) { return $false }
        if ($c.name -isnot [string] -or ($knownChecks -cnotcontains $c.name)) { return $false }
        if ($c.command -isnot [string] -or [string]::IsNullOrWhiteSpace($c.command)) { return $false }
        if (-not (Test-IsInteger $c.exit)) { return $false }
        if ($c.status -isnot [string] -or (@("pass", "fail", "timeout", "error") -cnotcontains $c.status)) { return $false }
        if ($c.status -ceq "pass" -and $c.exit -ne 0) { return $false }
        $secondsOk = ($c.seconds -is [int]) -or ($c.seconds -is [long]) -or ($c.seconds -is [decimal]) -or ($c.seconds -is [double])
        if (-not $secondsOk -or $c.seconds -lt 0) { return $false }
        if ($c.tail -isnot [string]) { return $false }
        if ($c.exit -ne 0 -or $c.status -cne "pass") { $anyFailed = $true }
    }
    # The stored result must be the one the checks give: a failure anywhere is fail, a
    # pass needs at least one check, and no check is none.
    $recomputed = if (@($Record.checks).Count -eq 0) { "none" } elseif ($anyFailed) { "fail" } else { "pass" }
    return ($recomputed -ceq $Record.result)
}

# Classifies the record against the current state. pass, fail and none only when the task,
# HEAD, the tree's file set and every file hash still match; stale when anything differs;
# missing or unreadable otherwise. It reads; it never decides anything.
function Get-VerifyRecordStatus {
    $status = @{ Status = "missing"; Record = $null; Reason = "" }
    # In a subfolder of a repository no record can be bound, so none is trusted either.
    if (Test-VerifyProjectIsSubfolder) { $status.Status = "subfolder"; return $status }
    $path = Join-Path (Get-Location) $VerifyRecordName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $status }
    $record = $null
    try {
        $record = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $status.Status = "unreadable"
        return $status
    }
    if (-not (Test-VerifyRecordShape -Record $record)) {
        $status.Status = "unreadable"
        return $status
    }
    $status.Record = $record
    $reasons = [System.Collections.Generic.List[string]]::new()
    $now = Get-VerifyTreeSnapshot
    if (-not $now.Ok) {
        $reasons.Add("the working tree could not be read")
    } else {
        $recorded = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in @($record.files)) { $recorded[[string]$entry.path] = [string]$entry.sha256 }
        $nowPaths = @($now.Files | ForEach-Object { $_.path })
        if (-not (Test-SameFileSet -Expected $nowPaths -Actual @($recorded.Keys))) {
            $reasons.Add("the set of changed files changed")
        } else {
            foreach ($entry in $now.Files) {
                $was = $recorded[[string]$entry.path]
                if ($was -ceq "UNREADABLE" -or $was -cne $entry.sha256) { $reasons.Add("files changed"); break }
            }
        }
    }
    if ([string]$record.task -cne [string]$CurrentTask) { $reasons.Add("the task changed") }
    if ([string]$record.head -cne (Get-VerifyHead)) { $reasons.Add("a commit was made") }
    if ($reasons.Count -gt 0) {
        $status.Status = "stale"
        $status.Reason = [string]::Join(", ", $reasons)
        return $status
    }
    $status.Status = [string]$record.result
    return $status
}

# The one display line. It never changes an exit code and never blocks.
function Get-VerifierLine {
    param([hashtable]$VerifyStatus = $null)
    if ($null -eq $VerifyStatus) { $VerifyStatus = Get-VerifyRecordStatus }
    $unreadable = "Verifier: UNREADABLE - $VerifyRecordName is not a valid Verifier record. Run: handoff.ps1 verify"
    $record = $VerifyStatus.Record
    switch ($VerifyStatus.Status) {
        "missing" { return "Verifier: NOT RUN - run: handoff.ps1 verify" }
        "subfolder" { return "Verifier: NO RECORD - this project is not the top-level folder of its git repository, so no $VerifyRecordName is written or read here." }
        "stale"   { return "Verifier: STALE - $($VerifyStatus.Reason) since the last verification. Run: handoff.ps1 verify" }
        "unreadable" { return $unreadable }
    }
    if ($null -eq $record) { return $unreadable }
    $selfNote = ""
    if ($record.selfDefined) { $selfNote = " - this task changes its own checks" }
    $skippedNote = ""
    $skippedNames = @($record.skipped)
    if ($skippedNames.Count -gt 0) { $skippedNote = ", " + ($skippedNames -join ", ") + " skipped by the operator" }
    $utc = $record.writtenUtc
    if ($utc -is [datetime]) { $utc = $utc.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture) }
    switch ($VerifyStatus.Status) {
        "none" {
            $why = [string]$record.reason
            if ([string]::IsNullOrWhiteSpace($why)) { $why = "no check was run" }
            return "Verifier: NO CHECKS - $why$selfNote"
        }
        "fail" {
            $failed = @(@($record.checks) | Where-Object { [string]$_.status -cne "pass" -or $_.exit -ne 0 } | Select-Object -First 1)
            $detail = switch ([string]$failed[0].status) {
                "timeout" { "TIMED OUT" }
                "error"   { "could not start" }
                default   { if ($failed[0].exit -ne 0) { "exit $($failed[0].exit)" } else { "failed (exit 0)" } }
            }
            return "Verifier: FAIL$skippedNote - $($failed[0].command) -> $detail$selfNote"
        }
        "pass" {
            $names = (@(@($record.checks) | ForEach-Object { [string]$_.name })) -join ", "
            return "Verifier: PASS$skippedNote - $names (same tree, $utc)$selfNote"
        }
    }
    return $unreadable
}

# Printed only where there is work to verify. Display only: a failure to read is shown, not
# raised.
function Write-VerifierStatusLine {
    if (@("READY_FOR_REVIEW", "REVIEW_DONE", "IMPLEMENTED") -notcontains $State) { return }
    $line = "Verifier: UNREADABLE - $VerifyRecordName is not a valid Verifier record. Run: handoff.ps1 verify"
    try { $line = Get-VerifierLine } catch { }
    Write-Host $line
}

# After an automated Implementer turn: whatever the record holds, it does not describe the
# files that turn just changed, and the Implementer could have written it. Only verify and
# review-run write the next one. This holds for a turn that ends through the harness; a
# harness killed mid-turn never reaches this line.

# True when this process is the one a verify started for its checks: the variable names the
# starter and the starter is this process's real parent. When the parent cannot be read the
# variable is trusted, so a verify can never start another one in a loop.
function Test-VerifyDedicatedProcess {
    $claimed = 0
    if (-not [int]::TryParse([string]$VerifyParentClaim, [ref]$claimed)) { return $false }
    $parentId = $null
    try { $parentId = (Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $PID" -Property ParentProcessId -ErrorAction Stop).ParentProcessId } catch { return $true }
    if ($null -eq $parentId) { return $true }
    return ([int]$parentId -eq $claimed)
}

# Typed in a person's own PowerShell window, the script runs inside that shell, so a run
# marker naming this process would name the terminal and stop would close it. verify
# therefore runs again as a dedicated child: the same host and script, the same console, no
# new window. This process waits for it, prints nothing of its own, writes no marker and
# exits with the child's exit code. A background run is already a dedicated process.
function Invoke-VerifyInOwnProcess {
    $hostExe = $null
    try { $hostExe = (Get-Process -Id $PID).Path } catch { }
    # Only a console PowerShell runs a script given with -File. From the ISE, or any other
    # program that hosts PowerShell, the same command line would open that program again and
    # run nothing, so the console host of this PowerShell version runs the child instead.
    $hostName = ""
    if (-not [string]::IsNullOrWhiteSpace($hostExe)) { $hostName = [System.IO.Path]::GetFileNameWithoutExtension($hostExe) }
    if (@("powershell", "pwsh") -notcontains $hostName) {
        $consoleName = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh" } else { "powershell" }
        $hostExe = Join-Path $PSHOME $consoleName
        if (Test-Path -LiteralPath ($hostExe + ".exe") -PathType Leaf) { $hostExe = $hostExe + ".exe" }
    }
    $childArgs = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" verify'
    if ($ScriptBoundParameters.ContainsKey('TimeoutSeconds')) { $childArgs += " -TimeoutSeconds:$TimeoutSeconds" }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $hostExe
    $psi.Arguments = $childArgs
    $psi.WorkingDirectory = (Get-Location).ProviderPath
    $psi.UseShellExecute = $false
    $child = $null
    try {
        [System.Environment]::SetEnvironmentVariable($VerifyParentVariable, [string]$PID, "Process")
        try { $child = [System.Diagnostics.Process]::Start($psi) } finally { [System.Environment]::SetEnvironmentVariable($VerifyParentVariable, $null, "Process") }
    } catch {
        Write-Host ""
        Write-Host "verify: not started - its own process could not be started: $($_.Exception.Message)"
        Write-Host "No check was run."
        Write-Host ""
        exit 3
    }
    $null = $child.Handle
    $child.WaitForExit()
    exit $child.ExitCode
}

# handoff.ps1 verify: exit 0 = every check passed, 1 = a check failed or timed out (or
# -TimeoutSeconds or HANDOFF_VERIFY_SKIP was refused), 3 = no check to run or the runner is
# unavailable, 5 = the checks ran but the record could not be written.
function Invoke-Verify {
    if (-not ($isTheBackgroundRun -eq $true) -and -not (Test-VerifyDedicatedProcess)) { Invoke-VerifyInOwnProcess }
    $explicitTimeout = $ScriptBoundParameters.ContainsKey('TimeoutSeconds')
    if ($explicitTimeout -and $TimeoutSeconds -lt 1) {
        Write-Host ""
        Write-Host "verify: blocked."
        Write-Host "Reason: -TimeoutSeconds must be at least 1 (got: $TimeoutSeconds)."
        Write-Host "No check was run."
        Write-Host ""
        exit 1
    }
    # A turn running in another terminal holds the read-only boundary of its own snapshot;
    # a record rewritten under it would read as that turn's edit.
    $otherRun = Get-RunMarkerState
    if ($otherRun.Alive -and $otherRun.ProcessId -ne $PID) {
        Write-Host ""
        Write-Host "verify: not started - a turn is running now: $($otherRun.Kind), process $($otherRun.ProcessId)."
        Write-Host "Wait for it to finish or stop it ('handoff.ps1 stop'), then run verify again. No check was run."
        Write-Host ""
        exit 1
    }
    $npmTimeout = 600
    $suiteTimeout = 0
    if ($explicitTimeout) { $npmTimeout = $TimeoutSeconds; $suiteTimeout = $TimeoutSeconds }
    Write-Host ""
    Write-Host "Verifier"
    Write-Host "Task:         $CurrentTask"
    Write-Host "Bound to:     HEAD and every file git status shows (local coordination files excluded)"
    Write-Host ""
    # Visible to the other commands' "a turn is running" guards and to stop, like a turn.
    Write-RunMarker -ProcessId $PID -Kind $VerifyRunMarkerKind -Budget 0 -Timeout $suiteTimeout
    try {
        $verification = Invoke-Verifier -WrittenBy "handoff.ps1 verify" -CheckNames $VerifierCheckOrder -NpmTimeoutSeconds $npmTimeout -SuiteTimeoutSeconds $suiteTimeout
    } finally {
        # Only its own marker: a turn started meanwhile in another terminal keeps its own.
        $endMarker = Get-RunMarkerState
        if ($endMarker.Present -and $endMarker.ProcessId -eq $PID) { Clear-RunMarker }
    }
    if (-not $verification.Ok) {
        Write-Host ""
        Write-Host "verify: blocked."
        Write-Host "Reason: $($verification.Error)"
        Write-Host "No check was run and no record was written."
        Write-Host ""
        exit 1
    }
    Write-Host ""
    if ($verification.RecordState -eq "written") {
        $line = "Verifier: UNREADABLE - $VerifyRecordName is not a valid Verifier record. Run: handoff.ps1 verify"
        try { $line = Get-VerifierLine } catch { }
        Write-Host $line
        Write-Host "Record:       $VerifyRecordName (local, gitignored). It reports; in this version nothing blocks on it."
    } elseif ($verification.RecordState -eq "failed") {
        Write-Host "verify: the checks ran (result: $($verification.Result)), but $VerifyRecordName could not be written."
        Write-Host "Nothing records this run. Fix the file or folder named above and run verify again."
        Write-Host ""
        exit 5
    } elseif ($verification.RecordState -eq "subfolder") {
        Write-Host "verify: result $($verification.Result); no record was written because this project is not the top-level folder of its git repository."
    } elseif ($verification.RecordState -eq "notask") {
        Write-Host "verify: result $($verification.Result); no record was written because AI_HANDOFF.md names no Current Task."
    } else {
        Write-Host "verify: result $($verification.Result); no record was written because git status could not be read."
    }
    Write-Host ""
    switch ($verification.Result) {
        "pass" { exit 0 }
        "fail" { exit 1 }
        default { exit 3 }
    }
}

function Get-ReviewTestEvidence {
    param([string[]]$Files, [switch]$PlanReview)

    $summary = ""
    $fileHashes = [System.Collections.Generic.List[object]]::new()
    if ($PlanReview) {
        # v3.10.1: a plan has no code to test. Running a suite here only cost time, and in a
        # repository without the protocol suite it made every plan review return BLOCKED.
        # v3.20.0: a plan review runs nothing and leaves VERIFY_LAST.json alone.
        $summary = "PLAN REVIEW - there is no implementation yet, so no test suite or project check was run. The hash below binds the plan text under review."
        foreach ($f in $Files) { $fileHashes.Add([ordered]@{ path = [string]$f; sha256 = (Get-ReviewFileHash -RelativePath $f) }) }
    } else {
        # v3.20.0: the Verifier's own runner, with the checks review-run always ran
        # (typecheck and test; build belongs to verify), which also writes VERIFY_LAST.json.
        # This runs before the Reviewer turn starts, so the read-only boundary snapshot
        # already holds the record: a Reviewer that rewrites it is caught like one that
        # edits the code. The hashes in the prompt are taken after the checks, as before.
        $verification = Invoke-Verifier -WrittenBy "handoff.ps1 review-run" -CheckNames $ReviewCheckOrder -PromptFiles $Files -Purpose "review evidence"
        $summary = $verification.Summary
        foreach ($entry in @($verification.PromptHashes)) { $fileHashes.Add($entry) }
    }

    # v3.17.0: the same hashes, kept structured, so a single-vendor review can be bound to
    # the exact bytes the Reviewer was told to verify.
    $pairs = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $fileHashes) { $pairs.Add("$($entry.path) = $($entry.sha256)") }

    return @{ Summary = $summary; Hashes = [string]::Join(" ; ", $pairs); Files = $fileHashes }
}

# SHA-256 of one file under review, lowercase hex, or MISSING / UNREADABLE. The review
# prompt, the harness evidence record and the commit-time check all use this one function,
# so all three agree on what a file's content is.
function Get-ReviewFileHash {
    param([string]$RelativePath)
    $full = Join-Path (Get-Location) $RelativePath
    if (-not (Test-Path -LiteralPath $full)) { return "MISSING" }
    try {
        return (Get-FileHash -Algorithm SHA256 -LiteralPath $full -ErrorAction Stop).Hash.ToLowerInvariant()
    } catch {
        return "UNREADABLE"
    }
}

# --- v3.17.0: harness evidence for a single-vendor review ---
#
# Under fresh-context with one tool in both roles, a verdict counts only when the harness
# produced it. review-run proves that as far as local files can: after the Reviewer's own
# process has exited and its capture passed every check, the harness appends ONE record to
# REVIEW.jsonl naming the task, the Reviewer, the SHA-256 of the capture (REVIEW_LAST.md),
# and the SHA-256 of every file the Reviewer was told to verify. commit-check,
# commit-approved and release-check then require that record, the APPROVED capture it
# names, the review-apply record in AI_HANDOFF.md, and the same bytes on disk.
#
# What this proves: the verdict being relied on is the one review-run captured for THIS
# task, it was not replaced or edited after capture, review-apply applied it, and the files
# being committed are byte-for-byte the files that review read. A REVIEW_DONE typed into a
# chat window, an old capture from another task, a BLOCKED capture, a capture edited after
# the run, and code changed after the review are all refused.
#
# What it does not prove: these are local files with no secret behind them. Something with
# write access to the working tree - including an agent in a chat window that sets out to do
# so - can forge a capture and a matching record. The check stops a manual review from
# passing as a harness review by accident or by habit; it is not a cryptographic proof of
# provenance. It also cannot make one vendor's model see what a second vendor would.
$HarnessReviewEvidencePattern = '^\s*\{\s*"handoffReviewEvidence"\s*:'

# v3.20.2 (review fix): the turn owned this .jsonl and may have left a last line with no line
# end, which would swallow the record. The file is ended first, and the record is read back
# and must parse as the last line on its own; otherwise this throws and the caller refuses.
function Add-HarnessRecordLine {
    param([string]$Path, [string]$Json)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $existing = [System.IO.File]::ReadAllBytes($Path)
        if ($existing.Length -gt 0 -and $existing[$existing.Length - 1] -ne 10) {
            [System.IO.File]::AppendAllText($Path, "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        }
    }
    Add-Content -LiteralPath $Path -Value $Json -Encoding utf8 -ErrorAction Stop
    $last = @(Get-Content -Encoding UTF8 -LiteralPath $Path | Where-Object { ([string]$_).Trim() -ne "" } | Select-Object -Last 1)
    if ($last.Count -ne 1 -or ([string]$last[0]).Trim() -cne $Json) { throw "the harness record is not on a line of its own in $(Split-Path -Leaf $Path)" }
    try { $null = ([string]$last[0]).Trim() | ConvertFrom-Json -ErrorAction Stop } catch { throw "the harness record in $(Split-Path -Leaf $Path) does not parse on its own line" }
}

function Write-HarnessReviewEvidence {
    param([string]$JsonlPath, [string]$LastPath, [string]$Kind, [object[]]$Files, [string]$Reviewer, [string]$Implementer)
    $record = [ordered]@{
        handoffReviewEvidence = 1
        writtenBy = "handoff.ps1 review-run"
        kind = $Kind
        task = $CurrentTask
        reviewer = (Resolve-ToolIdentity -Tool $Reviewer).Display
        implementer = (Resolve-ToolIdentity -Tool $Implementer).Display
        capture = (Get-ReviewFileHash -RelativePath (Split-Path -Leaf $LastPath))
        files = @($Files)
        writtenUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    }
    $json = $record | ConvertTo-Json -Compress -Depth 6
    Add-HarnessRecordLine -Path $JsonlPath -Json $json
}

# SHA-256 of the one harness record line, or "" when there is not exactly one. review-apply
# writes it into Last Update; commit and release compare it, so the applied verdict is tied
# to one specific review-run even when two captures happen to have identical bytes.
function Get-HarnessReviewEvidenceLineHash {
    param([string]$JsonlName = $ReviewJsonlName)
    $path = Join-Path (Get-Location) $JsonlName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return "" }
    $found = @(Get-Content -Encoding UTF8 -LiteralPath $path | Where-Object { $_ -match $HarnessReviewEvidencePattern })
    if ($found.Count -ne 1) { return "" }
    return (Get-TextSha256 -Text ([string]$found[0]).Trim())
}

function Get-HarnessReviewEvidenceRecords {
    param([string]$JsonlName = $ReviewJsonlName)
    $records = [System.Collections.Generic.List[object]]::new()
    $path = Join-Path (Get-Location) $JsonlName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return ,$records }
    foreach ($line in (Get-Content -Encoding UTF8 -LiteralPath $path)) {
        if ($line -notmatch $HarnessReviewEvidencePattern) { continue }
        try {
            $records.Add(($line.Trim() | ConvertFrom-Json -ErrorAction Stop))
        } catch {
            $records.Add("malformed")
        }
    }
    return ,$records
}

# Returns the list of reasons the current task's single-vendor verdict cannot be relied on;
# an empty list means it can. -Kind and -Files describe what the record must cover:
# a code review of Changed Files, or (review-apply of a plan) a plan review of AI_HANDOFF.md.
# v3.20.1: -Pass security reads the second pass of a critical task instead: its own capture,
# its own record (kind security), and its own two lines in the review-apply record. -Prefix
# names the rule in each reason; the default keeps every v3.20.0 message as it was.
function Test-HarnessReviewEvidence {
    param([string]$Kind = "code", [string[]]$Files = @(), [switch]$RequireApproved, [switch]$RequireApplied, [string]$Pass = "code", [string]$Prefix = "Single-vendor review", [string]$CaptureName = "")
    $errors = [System.Collections.Generic.List[string]]::new()
    $prefix = $Prefix
    $lastName = if ($CaptureName -ne "") { $CaptureName } else { $ReviewLastName }
    $jsonlName = $ReviewJsonlName
    $captureLabel = "Capture SHA-256"
    $recordLabel = "Harness Record SHA-256"
    if ($Pass -eq "security") {
        $Kind = "security"
        $lastName = $SecurityReviewLastName
        $jsonlName = $SecurityReviewJsonlName
        $captureLabel = "Security Capture SHA-256"
        $recordLabel = "Security Harness Record SHA-256"
    }
    $lastPath = Join-Path (Get-Location) $lastName
    if (-not (Test-Path -LiteralPath $lastPath -PathType Leaf)) {
        if ($Pass -eq "security") {
            $errors.Add("${prefix}: there is no harness capture of the security review ($lastName). A critical task counts only with both review passes from 'handoff.ps1 review-run' followed by 'review-apply'; the second pass is the security review.")
        } else {
            $errors.Add("${prefix}: there is no harness review capture ($lastName). With one tool in both roles only a verdict from 'handoff.ps1 review-run' followed by 'review-apply' counts; a review taken by hand in a chat window cannot show that the Reviewer had a clean context.")
        }
        return ,$errors
    }
    if ($RequireApproved) {
        $verdict = Get-VerdictFromCapture -Path $lastPath -ExpectedTask $CurrentTask -BoundReviewer $Binding.Reviewer
        if (-not $verdict.Ok) {
            $errors.Add("${prefix}: the harness capture is not a usable verdict for this task. $($verdict.Error)")
        } elseif ($verdict.Verdict -cne "APPROVED") {
            $errors.Add("${prefix}: the harness capture's verdict is $($verdict.Verdict), not APPROVED.")
        }
    }
    if ($RequireApplied -and -not (Test-LastUpdateIsReviewApplyRecord)) {
        $errors.Add("${prefix}: AI_HANDOFF.md Last Update is not the record review-apply writes, so REVIEW_DONE was not set by review-apply. Run 'handoff.ps1 review-run' and then 'handoff.ps1 review-apply'.")
    } elseif ($RequireApplied) {
        $appliedCapture = ""
        $capturePattern = '^-\s*' + [regex]::Escape($captureLabel) + ':\s*([0-9a-fA-F]{64})\s*$'
        foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
            if ($line -match $capturePattern) { $appliedCapture = $Matches[1].ToLowerInvariant() }
        }
        $currentCapture = Get-ReviewFileHash -RelativePath $lastName
        if ($appliedCapture -eq "") {
            $errors.Add("${prefix}: the review-apply record in AI_HANDOFF.md names no capture SHA-256, so it cannot be tied to the current verdict. Run 'handoff.ps1 review-apply' for this capture.")
        } elseif ($appliedCapture -ne $currentCapture) {
            $errors.Add("${prefix}: the review-apply record names capture $appliedCapture, but the current $lastName is $currentCapture. REVIEW_DONE was applied from a different review (for example a plan review); apply this verdict with 'handoff.ps1 review-apply'.")
        } else {
            $appliedRecord = ""
            $recordPattern = '^-\s*' + [regex]::Escape($recordLabel) + ':\s*([0-9a-fA-F]{64})\s*$'
            foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
                if ($line -match $recordPattern) { $appliedRecord = $Matches[1].ToLowerInvariant() }
            }
            $currentRecord = Get-HarnessReviewEvidenceLineHash -JsonlName $jsonlName
            if ($appliedRecord -eq "" -or $appliedRecord -ne $currentRecord) {
                $errors.Add("${prefix}: the review-apply record does not name the current harness record in $jsonlName, so REVIEW_DONE was applied from a different review (for example a plan review); apply this verdict with 'handoff.ps1 review-apply'.")
            }
        }
    }
    $records = Get-HarnessReviewEvidenceRecords -JsonlName $jsonlName
    if ($records.Count -eq 0) {
        $errors.Add("${prefix}: $jsonlName carries no harness evidence record. review-run writes one after the Reviewer's own read-only process has finished; without it the verdict cannot be tied to that run. Run 'handoff.ps1 review-run'.")
        return ,$errors
    }
    if ($records.Count -gt 1) {
        $errors.Add("${prefix}: $jsonlName carries $($records.Count) harness evidence records, and one review-run writes exactly one. Run 'handoff.ps1 review-run' again.")
        return ,$errors
    }
    $record = $records[0]
    if ($record -is [string] -or $null -eq $record.task -or $null -eq $record.capture) {
        $errors.Add("${prefix}: the harness evidence record in $jsonlName is malformed. Run 'handoff.ps1 review-run' again.")
        return ,$errors
    }
    if ([string]$record.task -cne $CurrentTask) {
        $errors.Add("${prefix}: the harness evidence is for task '$($record.task)', not the current task '$CurrentTask'.")
    }
    if ([string]$record.kind -ne $Kind) {
        $errors.Add("${prefix}: the harness evidence is for a $($record.kind) review, and this step needs a $Kind review.")
    }
    if (-not (Test-SameToolIdentity -First ([string]$record.reviewer) -Second $Binding.Reviewer)) {
        $errors.Add("${prefix}: the harness evidence names Reviewer '$($record.reviewer)', not the bound Reviewer '$($Binding.Reviewer)'.")
    }
    $captureNow = Get-ReviewFileHash -RelativePath $lastName
    if ([string]$record.capture -ne $captureNow) {
        $errors.Add("${prefix}: $lastName changed after review-run captured it (recorded $($record.capture), now $captureNow). A capture edited by hand is not the harness verdict.")
    }
    $recorded = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in @($record.files)) {
        if ($null -eq $entry -or $null -eq $entry.path) { continue }
        $recorded[[string]$entry.path] = [string]$entry.sha256
    }
    # v3.20.2 (review fix): a code or security review is bound to the sources of staged
    # renames too, so a deletion staged after the review makes it stale.
    $boundNow = if ($Kind -eq "plan") { @($Files) } else { @(Get-UniqueOrdinalPaths -Paths (@($Files) + @(Get-StatusRenameSourcePaths))) }
    if (-not (Test-SameFileSet -Expected @($boundNow) -Actual @($recorded.Keys))) {
        $errors.Add("${prefix}: the harness review covered [$([string]::Join(', ', @($recorded.Keys)))], but the files declared now are [$([string]::Join(', ', @($boundNow)))] (rename sources included), so the review is stale. Run 'handoff.ps1 review-run' on the current Changed Files.")
    } else {
        $changed = @()
        foreach ($f in $boundNow) {
            $was = $recorded[[string]$f]
            if ($was -eq "UNREADABLE" -or $was -ne (Get-ReviewFileHash -RelativePath $f)) { $changed += $f }
        }
        if ($changed.Count -gt 0) {
            $errors.Add("${prefix}: these files changed after the harness review read them: $([string]::Join(', ', $changed)). The verdict covers other bytes, so the review is stale; run 'handoff.ps1 review-run' again.")
        }
    }
    return ,$errors
}

# v3.20.2 (review fix): a standard task reviewed by review-run under separate-tool. Every review
# now leaves a harness record bound to the bytes it read, so when this task's code review has
# one, commit and release check it against the bytes on disk (rename sources included)
# and refuse a review that is stale. A REVIEW_DONE with no harness record for this
# task (set by hand, or a review in a chat window) is not checked here, as before v3.20.2.
function Get-StandardReviewRecordErrors {
    param([string[]]$Files)
    $records = Get-HarnessReviewEvidenceRecords -JsonlName $ReviewJsonlName
    $mine = @($records | Where-Object { ($_ -isnot [string]) -and ([string]$_.task -ceq [string]$CurrentTask) -and ([string]$_.kind -eq "code") })
    if ($mine.Count -eq 0) { return ,([System.Collections.Generic.List[string]]::new()) }
    return (Test-HarnessReviewEvidence -Kind "code" -Files @($Files) -Prefix "Review (harness record of review-run)")
}

# --- v3.20.1: a critical task's two review passes ---
#
# Pass 1 is the code review; pass 2 is a security review with its own prompt and its own
# captures. Each pass leaves a harness record bound to the bytes it read, as fresh-context
# evidence does, whatever the review rule: a REVIEW_DONE typed in a chat window does not
# count for a critical task. No state and no field records which pass is next. It is read
# off the evidence: when pass 1 is approved, applied and still matches the bytes on disk,
# the next pass is the security pass; otherwise it is the code pass, so a rejection in either
# pass, or any change to the files, starts both passes again.
function Get-CriticalReviewPrefix {
    param([string]$Pass)
    if ($Pass -eq "security") { return "Critical task, review pass 2 of 2 (security)" }
    return "Critical task, review pass 1 of 2 (code)"
}

function Get-CriticalReviewStage {
    param([string[]]$Files)
    $codeErrors = Test-HarnessReviewEvidence -Pass "code" -Files @($Files) -RequireApproved -RequireApplied -Prefix (Get-CriticalReviewPrefix -Pass "code")
    if ($codeErrors.Count -eq 0) { return "security" }
    return "code"
}

# Every reason a critical task's commit or release must wait; empty when both passes count.
function Get-CriticalReviewErrors {
    param([string[]]$Files)
    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($pass in @("code", "security")) {
        foreach ($e in (Test-HarnessReviewEvidence -Pass $pass -Files @($Files) -RequireApproved -RequireApplied -Prefix (Get-CriticalReviewPrefix -Pass $pass))) { $errors.Add($e) }
    }
    return ,$errors
}

# What status, work, the commit plan and preset say about a critical task's passes.
function Get-CriticalReviewProgressLine {
    param([string[]]$Files)
    $records = @()
    foreach ($pair in @(@{ Name = "code"; Jsonl = $ReviewJsonlName }, @{ Name = "security"; Jsonl = $SecurityReviewJsonlName })) {
        $found = Get-HarnessReviewEvidenceRecords -JsonlName $pair.Jsonl
        if ($found.Count -gt 0) { $records += $pair.Name }
    }
    $recordText = if ($records.Count -eq 0) { "no harness record yet" } else { "harness records present: " + ($records -join ", ") }
    if ((Get-CriticalReviewErrors -Files @($Files)).Count -eq 0) {
        return "both passes approved for these bytes ($recordText)"
    }
    $next = Get-CriticalReviewStage -Files @($Files)
    $nextText = if ($next -eq "security") { "pass 2 of 2, the security review" } else { "pass 1 of 2, the code review" }
    return "next review: $nextText ($recordText)"
}

function Invoke-ReviewRun {
    if ($TimeoutSeconds -lt 1) {
        Write-Host ""
        Write-Host "review-run: blocked."
        Write-Host "Reason: -TimeoutSeconds must be at least 1 (got: $TimeoutSeconds)."
        Write-Host "No Codex invocation was run."
        Write-Host ""
        exit 1
    }
    $plan = Get-ReviewPlan
    Show-ReviewPlan -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "review-run: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No Codex invocation was run."
        Write-Host ""
        exit 1
    }
    if (-not $plan.Cli.Ok) {
        Write-Host "review-run: blocked."
        Write-Host "Reason: $($plan.Cli.Error)"
        Write-Host "Stop category: Environment/Preflight (Codex CLI unavailable) - not a user decision."
        Write-Host "No Codex invocation was run."
        Write-Host ""
        exit 3
    }
    # v3.5.0: this preflight verifies the CODEX exec path specifically, so it runs only
    # when Codex is the tool holding the Reviewer role. A Claude Code Reviewer was already
    # probed by Test-ClaudeAvailable during planning.
    if ($plan.ReviewerIsCodex) {
        $execHelp = Test-CodexExecHelp -CodexPath $plan.Cli.Path
        if (-not $execHelp.Ok) {
            Write-Host "review-run: blocked."
            Write-Host "Reason: The resolved Codex CLI did not accept 'exec --help'; cannot verify the read-only exec path. $($execHelp.Error)"
            Write-Host "Resolved: $($plan.Cli.Path)"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-Host "No Codex review invocation was run."
            Write-Host ""
            exit 3
        }
        if (-not (Test-CodexModelPreflight -CommandLabel "review-run")) {
            Write-Host "No Codex review invocation was run."
            Write-Host ""
            exit 1
        }
    }

    # v3.20.0: an invalid HANDOFF_VERIFY_SKIP is refused before the confirmation, not after
    # it: the code review's evidence comes from the Verifier, which would refuse it anyway.
    if (-not $plan.PlanMode) {
        $reviewSkip = Get-VerifySkipSetting
        if (-not $reviewSkip.Ok) {
            Write-Host "review-run: blocked."
            Write-Host "Reason: $($reviewSkip.Error)"
            Write-Host "No check was run and no Codex invocation was run."
            Write-Host ""
            exit 1
        }
    }

    $repoRoot = (Get-Location).Path
    $jsonlPath = Join-Path $repoRoot $ReviewJsonlName
    $lastPath  = Join-Path $repoRoot $ReviewLastName
    # v3.20.1: the security pass of a critical task captures to its own files.
    $securityPass = ($plan.Critical -and $plan.ReviewPass -eq "security")
    if ($securityPass) {
        $jsonlPath = Join-Path $repoRoot $SecurityReviewJsonlName
        $lastPath  = Join-Path $repoRoot $SecurityReviewLastName
    }
    if ($plan.Critical) {
        Write-Host ""
        Write-Host "CRITICAL TASK: $($plan.Preset.Display)"
        if ($securityPass) {
            Write-Host "This is review pass 2 of 2, the security review. Its verdict is captured to $SecurityReviewLastName."
        } else {
            Write-Host "This is review pass 1 of 2, the code review. After review-apply approves it, the task stays"
            Write-Host "READY_FOR_REVIEW and the next review-run is the security review. Commit needs both."
        }
    }

    Write-Host ""
    Write-Host "WARNING: This invokes the Codex CLI in a read-only sandbox to review the files above."
    Write-Host "         It captures Codex output locally and makes NO changes to git or AI_HANDOFF.md."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; proceeding without an interactive prompt (read-only capture only)."
    } else {
        # Fail closed: only an explicit, non-null "yes" proceeds.
        $confirm = Read-Host 'Type "yes" to run the read-only Codex review, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            Write-Host "No Codex invocation was run."
            exit 2
        }
    }

    # Build a single-line prompt and deliver it via STDIN (codex exec -). Start-Process
    # -ArgumentList does NOT robustly quote a multi-word element, so passing the prompt as
    # an argument splits it into separate argv tokens (codex: "unexpected argument ...").
    # stdin delivers the whole prompt as one channel and avoids that entirely.
    # Tightly scoped prompt so the review finishes in bounded time: tell Codex not to load
    # broad skill/protocol context and to inspect the handoff, git status, changed files'
    # diffs, and only the safe local read-only checks needed for technical readiness.
    # Keep it free of shell metacharacters; it is delivered on stdin.
    $reviewFileList = [string]::Join("; ", @($plan.ReviewFiles))

    # v3.4.1: the PROTOCOL runs the test suite, not the Implementer and not the Reviewer.
    #
    # The Reviewer executes in --sandbox read-only, which denies the temporary fixture
    # directory the suite needs, so every review that required running tests blocked
    # forever. Relaxing the sandbox was rejected: the only mode that grants a writable
    # temp also makes the repository writable, and a reviewer that can edit the work is
    # not a reviewer. Verified empirically - --add-dir does not grant write under
    # read-only.
    #
    # So the harness runs the suite itself, outside the sandbox, and hands the Reviewer
    # the result together with the SHA-256 of every file under review. The Reviewer
    # recomputes those hashes in its own read-only sandbox and compares. That keeps the
    # v3.1.6 rule intact - a handoff report is an untrusted claim - while making the
    # claim checkable: if the code changed after the tests ran, the hashes disagree and
    # the Reviewer blocks. Neither agent attests to its own work.
    # v3.4.4: reviewing a PLAN, not code. Evidence is the handoff itself, hashed the same
    # way, so a plan edited after the evidence was produced fails the same check.
    if ($plan.PlanMode) {
        $planEvidence = Get-ReviewTestEvidence -Files @("AI_HANDOFF.md") -PlanReview
        $harnessEvidenceKind = "plan"
        $harnessEvidenceFiles = $planEvidence.Files
        Write-Host ""
        Write-Host "PLAN REVIEW: Changed Files is empty and AI_HANDOFF.md carries a Plan section."
        Write-Host "Codex will judge the plan's scope and acceptance criteria, not code."
        Write-Host "An APPROVED plan authorizes implementation; it does not finish the task."
        $reviewPrompt = "Read-only PLAN review. There is no implementation yet and no changed files: do not look for code defects, and do not report their absence as a finding. " +
            "Read ONLY AI_HANDOFF.md. Judge the '## Plan' section on four things: whether its scope is bounded and unambiguous; whether its acceptance criteria are checkable rather than aspirational; whether the stated out-of-scope list is honest, meaning it does not quietly exclude work the task obviously requires; and what the plan's main risk is. " +
            "PROTOCOL-RUN EVIDENCE (produced by handoff.ps1 outside your sandbox): $($planEvidence.Summary) The file under review had this SHA-256 when the evidence was produced: $($planEvidence.Hashes) " +
            "Verify rather than trust it: recompute that hash with Get-FileHash and compare. If it differs, the plan changed after the evidence was produced and you must return BLOCKED. " +
            "Approving a plan authorizes implementation; it does not approve any code. Block if the scope is open-ended, if acceptance criteria cannot be checked, or if the out-of-scope list hides required work. " +
            "Never modify any file or mutate the working tree or git index. " +
            "End your reply with a verdict block of EXACTLY four lines, each on its own line, nothing after them, and no surrounding punctuation. " +
            "Line 1 must be exactly 'VERDICT: APPROVED' or exactly 'VERDICT: BLOCKED' (uppercase). " +
            "Line 2 must be exactly 'REVIEWER: $($plan.BoundReviewer)'. " +
            "Line 3 must be 'TASK: ' followed by the Current Task value copied verbatim from the Status section of AI_HANDOFF.md. " +
            "Line 4 must be 'REASON: ' followed by a single concise one-line reason. " +
            "Do not write the word VERDICT, REVIEWER, TASK, or REASON at the start of any earlier line."
    } elseif ($securityPass) {
        # v3.20.1: pass 2 of a critical task. The code pass ran the checks and was approved for
        # these bytes, which Get-CriticalReviewStage verified; this pass runs nothing and binds
        # the same bytes by hash, as a plan review does.
        $securityFiles = [System.Collections.Generic.List[object]]::new()
        $securityPairs = [System.Collections.Generic.List[string]]::new()
        foreach ($f in @($plan.ReviewFiles)) {
            $securityFiles.Add([ordered]@{ path = [string]$f; sha256 = (Get-ReviewFileHash -RelativePath $f) })
            $securityPairs.Add("$f = $(Get-ReviewFileHash -RelativePath $f)")
        }
        $securityHashes = [string]::Join(" ; ", $securityPairs)
        $harnessEvidenceKind = "security"
        $harnessEvidenceFiles = $securityFiles
        $reviewPrompt = "Read-only SECURITY review, pass 2 of 2, of a task whose Task Preset is $($plan.Preset.Display). The code review pass already ran the project's checks against these exact bytes and was approved; do not repeat it, and judge security only. Be fast and minimal: keep tool calls to a strict minimum and do not explore the repository broadly. " +
            "PROTOCOL-RUN EVIDENCE (produced by handoff.ps1 outside your sandbox): the files under review had these SHA-256 values when the code pass approved them: $securityHashes " +
            "Verify rather than trust it: recompute the SHA-256 of each file listed above using a read-only command such as Get-FileHash, and compare. If any hash differs, the code changed after the code pass and you must return BLOCKED. " +
            "Do NOT attempt to run the protocol test suite yourself. Do NOT read or follow AGENTS.md, CLAUDE.md, the codex-claude-handoff skill, or any other protocol or skill files. " +
            "Never open files that hold credentials, such as .env, .env.local, .mcp.json or .codex/config.toml. If a Changed File is itself such a file, or a .pem or .key file, do not open it: committing it is a finding in itself, so return BLOCKED unless AI_HANDOFF.md records that the user approved committing that exact file. " +
            "Inspect ONLY these sources initially: AI_HANDOFF.md for the current task and approved scope; the output of git status --short; and git diff -- for each of these Changed Files: $reviewFileList . " +
            "For a Changed File that git status marks as untracked or new, if git diff -- for that file is empty or insufficient, inspect that file's current content directly as the diff equivalent; do not run git add, git add -N, or any other command that mutates the index or working tree. " +
            "Look for: secrets, keys or tokens written into code, configuration, logs or output; authentication or authorization checks that are missing, bypassed or weakened; injection through SQL, shell commands or file paths; database changes that can lose or expose data, such as destructive or irreversible migrations, dropped constraints, and missing or weakened row-level security, grants or policies; payment handling, such as amounts, currency, idempotency and webhook signature verification; input validation at trust boundaries; sensitive data exposed in errors, logs or responses; and insecure defaults. " +
            "Return BLOCKED for any finding that could expose data, lose data, or let someone act without permission, and name it in the reason. Return APPROVED only when you find none. " +
            "Never install dependencies, use the network, deploy, access or mutate a database, inspect or modify secrets or production configuration, modify any file, or mutate the working tree or git index. " +
            "If you use ripgrep on a pattern that begins with two dashes, pass it after a -- separator, for example rg -- the-pattern. " +
            "Finish quickly. End your reply with a verdict block of EXACTLY four lines, each on its own line, nothing after them, and no surrounding punctuation. " +
            "Line 1 must be exactly 'VERDICT: APPROVED' or exactly 'VERDICT: BLOCKED' (uppercase). " +
            "Line 2 must be exactly 'REVIEWER: $($plan.BoundReviewer)'. " +
            "Line 3 must be 'TASK: ' followed by the Current Task value copied verbatim from the Status section of AI_HANDOFF.md. " +
            "Line 4 must be 'REASON: ' followed by a single concise one-line reason. " +
            "Do not write the word VERDICT, REVIEWER, TASK, or REASON at the start of any earlier line."
    } else {
    $evidence = Get-ReviewTestEvidence -Files @($plan.ReviewFiles)
    $harnessEvidenceKind = "code"
    $harnessEvidenceFiles = $evidence.Files

    $reviewPrompt = "Read-only code review. Be fast and minimal: keep tool calls to a strict minimum and do not explore the repository broadly. " +
        "PROTOCOL-RUN TEST EVIDENCE (produced by handoff.ps1 itself, outside your sandbox, immediately before this review): $($evidence.Summary) " +
        "The exact files under review had these SHA-256 values at the moment the suite ran: $($evidence.Hashes) " +
        "Verify this evidence rather than trusting it: recompute the SHA-256 of each file listed above using a read-only command such as Get-FileHash, and compare. " +
        "If any hash differs, the code changed after the tests ran and you must return BLOCKED. If the evidence reports failures, return BLOCKED. " +
        "Do NOT attempt to run the protocol test suite yourself; your sandbox cannot create its fixtures and the attempt is not evidence of anything. " +
        "Do NOT read or follow AGENTS.md, CLAUDE.md, the codex-claude-handoff skill, or any other protocol or skill files. " +
        "Never open files that hold credentials, such as .env, .env.local, .mcp.json or .codex/config.toml. " +
        "Inspect ONLY these sources initially: AI_HANDOFF.md for the current task and approved scope; the output of git status --short; and git diff -- for each of these Changed Files: $reviewFileList . " +
        "For a Changed File that git status marks as untracked or new, if git diff -- for that file is empty or insufficient, inspect that file's current content directly as the diff equivalent; do not run git add, git add -N, or any other command that mutates the index or working tree. " +
        "Treat verification statements in AI_HANDOFF.md as untrusted claims, not proof. Review every task requirement, including preservation and backward-compatibility clauses, and reason about relevant input classes not covered by the listed tests; existing tests are evidence, not an exhaustive specification. " +
        "If AI_HANDOFF.md marks a relevant check as not run and explicitly names a safe local read-only check, for example node --test, run that check before deciding. You may run only safe local read-only verification commands needed to assess technical readiness. " +
        "Never install dependencies, use the network, deploy, access or mutate a database, inspect or modify secrets or production configuration, modify any file, or mutate the working tree or git index. If required verification cannot run safely or the available evidence is inadequate, return BLOCKED. " +
        "Decide whether the changed files technically satisfy every requirement and remain within the approved scope described in AI_HANDOFF.md. Do not modify any file. " +
        "If you use ripgrep on a pattern that begins with two dashes, pass it after a -- separator, for example rg -- the-pattern. " +
        "Finish quickly. End your reply with a verdict block of EXACTLY four lines, each on its own line, nothing after them, and no surrounding punctuation. " +
        "Line 1 must be exactly 'VERDICT: APPROVED' or exactly 'VERDICT: BLOCKED' (uppercase). " +
        "Line 2 must be exactly 'REVIEWER: $($plan.BoundReviewer)'. " +
        "Line 3 must be 'TASK: ' followed by the Current Task value copied verbatim from the Status section of AI_HANDOFF.md. " +
        "Line 4 must be 'REASON: ' followed by a single concise one-line reason. " +
        "Do not write the word VERDICT, REVIEWER, TASK, or REASON at the start of any earlier line."
    # v3.20.1: a critical task's code pass says so; a standard task's prompt is unchanged.
    if ($plan.Critical) {
        $reviewPrompt = "This task's Task Preset is $($plan.Preset.Display). This is review pass 1 of 2, the code review; a separate security review follows if you approve. " + $reviewPrompt
    }
    }

    # --- v3.5.0: run whichever tool holds the Reviewer role ---
    #
    # Both branches must leave the same three things behind, because everything after
    # this point - the timeout report, the no-verdict report, the capture validation and
    # review-apply itself - is shared and must not learn which vendor ran:
    #   $lastPath   the final message, or absent if there is no complete verdict
    #   $timedOut   whether the turn was killed on the timeout
    #   $codexExit  the process exit code (-1 if it never produced one)
    # Read-only is not a promise either branch makes about itself: Codex is confined by
    # --sandbox read-only, Claude Code by disallowed write tools plus a working-tree
    # comparison after the turn. Both are checked, neither is trusted.
    $timedOut = $false
    $codexExit = -1
    $stderrText = ""

    Write-Host ""
    if ($plan.ReviewerIsCodex) {
        Write-Host "Running Codex read-only review (timeout: ${TimeoutSeconds}s)..."
        Write-Host "Invocation: codex exec$(Get-CodexModelDisplay) --cd `"$repoRoot`" --sandbox read-only --ephemeral --json --output-last-message `"$(Split-Path -Leaf $lastPath)`" -   (prompt via stdin)"
    } else {
        Write-Host "Running $($plan.BoundReviewer) read-only review (timeout: ${TimeoutSeconds}s)..."
        Write-Host "Invocation: bounded runner -> npx --yes @anthropic-ai/claude-code --safe-mode --disallowed-tools `"Bash,Edit,Write,NotebookEdit`" -p `"<review prompt>`" --output-format text   (final message captured to $(Split-Path -Leaf $lastPath))"
    }
    Write-Host ""

    # Clear any stale capture artifacts so old/partial output is never mistaken for this run.
    Remove-Item $jsonlPath, $lastPath -Force -ErrorAction SilentlyContinue
    # v3.20.1: a new code pass of a critical task retires the old security pass with it, so a
    # security verdict for earlier bytes can never pair with a new code verdict.
    if ($plan.Critical -and -not $securityPass) {
        Remove-Item (Join-Path $repoRoot $SecurityReviewJsonlName), (Join-Path $repoRoot $SecurityReviewLastName) -Force -ErrorAction SilentlyContinue
    }
    # v3.20.2 (review fix): the Reviewer turn owns only its two capture files.
    $reviewTurnOwned = @((Split-Path -Leaf $lastPath), (Split-Path -Leaf $jsonlPath))
    $protocolBefore = Save-ProtocolSnapshot
    $reviewRestored = @()
    $reviewRestoreDone = $false

    # v3.20.2 (review fix): the boundary runs in finally, on every way out of the turn.
    try {
    if ($plan.ReviewerIsCodex) {
        # Run Codex as a tracked child process with a hard timeout. The prompt is written to a
        # temp file and fed to StandardInput (codex exec -), so a multi-word prompt is never
        # split into argv tokens. Capture stdout/stderr to temp files so partial output and
        # diagnostics survive a kill. Start-Process -PassThru gives the real PID so a hung
        # Codex (and its children) can be terminated - a bare job cannot.
        $tmpOut = [System.IO.Path]::GetTempFileName()
        $tmpErr = [System.IO.Path]::GetTempFileName()
        $promptFile = [System.IO.Path]::GetTempFileName()
        Set-Content -Path $promptFile -Value $reviewPrompt -Encoding utf8 -ErrorAction SilentlyContinue
        $argList = @('exec')
        if ($script:ModelSelection.CodexUsesConcreteModel) { $argList += @('--model', $script:ModelSelection.CodexModel) }
        $argList += @(Get-CodexEffortArgs)
        $argList += @('--cd', $repoRoot, '--sandbox', 'read-only', '--ephemeral', '--json', '--output-last-message', $lastPath, '-')
        try {
            [void](Initialize-HandoffJobType)
            $proc = Start-Process -FilePath $plan.Cli.Path -ArgumentList $argList -NoNewWindow -PassThru `
                -RedirectStandardInput $promptFile -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
            # v3.20.2 (review fix): the Codex turn in a job that kills every process it started.
            $codexTurnJob = New-HandoffProcessJob -Process $proc
            Set-TurnContainment -Reason (Get-TurnContainmentFailure -Job $codexTurnJob -Process $proc)
        } catch {
            Write-Host "review-run: blocked."
            Write-Host "Reason: Failed to start the Codex CLI: $_"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
            Remove-Item $tmpOut, $tmpErr, $promptFile -Force -ErrorAction SilentlyContinue
            exit 3
        }
        # Cache the process handle now so $proc.ExitCode is reliably available after exit. A
        # Start-Process -PassThru object that never had its handle accessed returns a null
        # ExitCode, which would make a successful run look like a non-zero failure.
        try { $null = $proc.Handle } catch { }

        if (Wait-TurnExit -Process $proc -Seconds $TimeoutSeconds) {
            $codexExit = $proc.ExitCode
            [void](Stop-TurnProcessJob -Job $codexTurnJob)
        } else {
            $timedOut = $true
            # Terminate the whole Codex process tree; a child can outlive a bare Kill().
            if (-not (Stop-TurnProcessJob -Job $codexTurnJob)) { Stop-ProcessTree -ProcessId $proc.Id }
            try { $proc.WaitForExit(5000) | Out-Null } catch { }
        }

        # Preserve partial stdout (JSONL) and capture stderr for diagnostics, regardless of outcome.
        $partial = ""
        if (Test-Path $tmpOut) { $partial = (Get-Content -Encoding UTF8 -Raw -Path $tmpOut -ErrorAction SilentlyContinue) }
        if (-not [string]::IsNullOrEmpty($partial)) {
            Set-Content -Path $jsonlPath -Value $partial -Encoding utf8 -ErrorAction SilentlyContinue
        }
        if (Test-Path $tmpErr) { $stderrText = (Get-Content -Encoding UTF8 -Raw -Path $tmpErr -ErrorAction SilentlyContinue) }
        Remove-Item $tmpOut, $tmpErr, $promptFile -Force -ErrorAction SilentlyContinue
    } else {
        # Claude Code holds the Reviewer role. Invoke-ClaudeReadOnlyCapture writes the final
        # message to $lastPath itself, which is the contract codex exec satisfies with
        # --output-last-message, so the shared validation below is unchanged.
        $claudeReview = Invoke-ClaudeReadOnlyCapture -TurnRole "Reviewer" -Prompt $reviewPrompt `
            -LastPath $lastPath -JsonlPath $jsonlPath -TurnTimeoutSeconds $TimeoutSeconds -TurnBudgetUsd $BudgetUsd
        $reviewRestored = @(Restore-ProtocolSnapshot -Snapshot $protocolBefore -Owned $reviewTurnOwned -CommandLabel "review-run" -TurnLabel "Reviewer")
        $reviewRestoreDone = $true
        Assert-ProtocolRestored -Restored $reviewRestored -CommandLabel "review-run"
        Remove-AgentEvidenceLines -JsonlPath $jsonlPath -Pattern $HarnessReviewEvidencePattern -CommandLabel "review-run"
        $timedOut = $claudeReview.TimedOut
        $codexExit = $claudeReview.ExitCode

        # A read-only turn that edited the repository is a protocol violation, not a
        # review. Fail closed and delete any capture it produced: a verdict from a
        # reviewer that touched the work is worth less than no verdict at all.
        if ($claudeReview.SourceChanged) {
            Remove-TurnCapture -Path $lastPath -CommandLabel "review-run"
            Write-Host ""
            # v3.20.0: a turn that broke the read-only boundary cannot be trusted with
            # anything it could reach, the Verifier's record included.
            [void](Remove-VerifyRecord)
            Write-Host "review-run: blocked - the read-only Reviewer turn modified the working tree."
            Write-Host "Reason: $($claudeReview.Error)"
            Write-Host "Stop category: Protocol Repair - a Reviewer must never edit what it reviews."
            Write-Host "Any captured verdict from this run was discarded. No git changes were made and AI_HANDOFF.md was not modified."
            Write-Host ""
            exit 5
        }
        if (-not $claudeReview.Ok -and -not $timedOut -and $codexExit -eq 0) {
            # Exited cleanly but produced nothing usable; report it as the no-verdict case
            # the shared path already handles rather than inventing a second failure mode.
            $stderrText = $claudeReview.Error
        } elseif (-not [string]::IsNullOrWhiteSpace($claudeReview.Error)) {
            $stderrText = $claudeReview.Error
        }
    }

    } finally {
        # Once only: after the Claude branch restored, a refused turn deletes VERIFY_LAST.json on
        # purpose, and a second restore must not bring it back.
        if (-not $reviewRestoreDone) { $reviewRestored = @($reviewRestored) + @(Restore-ProtocolSnapshot -Snapshot $protocolBefore -Owned $reviewTurnOwned -CommandLabel "review-run" -TurnLabel "Reviewer") }
        Assert-ProtocolRestored -Restored $reviewRestored -CommandLabel "review-run"
        Assert-TurnContained -CommandLabel "review-run"
        Remove-AgentEvidenceLines -JsonlPath $jsonlPath -Pattern $HarnessReviewEvidencePattern -CommandLabel "review-run"
    }
    # v3.20.2 (review fix): a Reviewer turn that wrote anything but its capture is not a review,
    # whichever tool ran it; what it wrote was put back above, and its capture is discarded.
    if ($reviewRestored.Count -gt 0) {
        Remove-TurnCapture -Path $lastPath -CommandLabel "review-run"
        Write-Host ""
        Write-Host "review-run: blocked - the read-only Reviewer turn changed protocol files: $([string]::Join(', ', $reviewRestored))."
        Write-Host "Stop category: Protocol Repair - a Reviewer must never edit what it reviews or the protocol's records."
        Write-Host "The files were put back as they were before the turn and any captured verdict from this run was discarded. No git changes were made."
        Write-Host ""
        exit 5
    }
    Invoke-CredentialLeakGate -CommandLabel "review-run"
    Write-Host ""
    if ($timedOut) {
        Write-Host "review-run: TIMED OUT after $TimeoutSeconds seconds."
        Write-Host "The Codex process (and its children) were terminated. NO final verdict was captured."
        if (Test-Path $jsonlPath) {
            Write-Host "Partial, INCOMPLETE Codex output was preserved (NOT a verdict): $(Split-Path -Leaf $jsonlPath)"
        }
        # A partial/empty last-message file must never be mistaken for a completed verdict.
        Remove-TurnCapture -Path $lastPath -CommandLabel "review-run"
        Write-Host "No $(Split-Path -Leaf $lastPath) final verdict exists for this run."
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr (partial, before termination):"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight (Codex review timed out) - not a user decision."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host "Re-run with a larger -TimeoutSeconds if the review legitimately needs more time."
        Write-Host ""
        exit 4
    }

    # Fail closed if Codex exited 0 but produced no final message: the POC's purpose is to
    # CAPTURE a verdict, so "success" must always mean a verdict file exists. Reporting
    # "complete" without one would be a false success. Treat a missing/unreadable ExitCode
    # the same way when there is no verdict file: still no captured review result.
    $hasVerdict = Test-Path $lastPath
    if (-not $hasVerdict -and ($null -eq $codexExit -or $codexExit -eq 0)) {
        Write-Host "review-run: blocked."
        if ($null -eq $codexExit) {
            Write-Host "Reason: Codex wrote no final message ($(Split-Path -Leaf $lastPath)), and no reliable process exit code was available; no review verdict was captured."
        } else {
            Write-Host "Reason: Codex exited 0 but wrote no final message ($(Split-Path -Leaf $lastPath)); no review verdict was captured."
        }
        Write-Host "Captured JSONL (if any): $(Split-Path -Leaf $jsonlPath)"
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr:"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight (no verdict captured) - not a user decision."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 6
    }

    # A TRUE non-zero process exit is a failure. A null/unavailable exit code is NOT treated
    # as non-zero here: PowerShell's ($null -ne 0) is $true, which would otherwise make a
    # captured-verdict run look like a non-zero failure. When a final verdict file WAS captured,
    # capture success is what matters - review-apply immediately performs the strict verdict
    # schema parse and all review guards. The no-capture + null/0 case already failed closed
    # above (exit 6), so reaching here with a null exit means a verdict file exists.
    if ($null -ne $codexExit -and $codexExit -ne 0) {
        # v3.20.2 (review fix): a failed turn leaves nothing review-apply could use.
        Remove-TurnCapture -Path $lastPath -CommandLabel "review-run"
        Write-Host "review-run: Codex exited with a non-zero code ($codexExit). Its capture was discarded."
        Write-Host "Captured JSONL (if any): $(Split-Path -Leaf $jsonlPath)"
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr:"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight - inspect the captured output."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 5
    }

    # v3.20.1: a critical task's pass leaves a harness record under either review rule.
    # v3.20.2 (review fix): every review does, so review-apply applies only a capture this
    # harness wrote, and a code or security record binds rename sources too.
    if ($harnessEvidenceKind -ne "plan") {
        $boundFiles = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in @($harnessEvidenceFiles)) { $boundFiles.Add($entry) }
        $boundNames = @($boundFiles | ForEach-Object { [string]$_.path })
        foreach ($source in @(Get-StatusRenameSourcePaths)) {
            if ($boundNames -cnotcontains $source) { $boundFiles.Add([ordered]@{ path = [string]$source; sha256 = (Get-ReviewFileHash -RelativePath $source) }); $boundNames += $source }
        }
        $harnessEvidenceFiles = $boundFiles
    }
    if ($true) {
        try {
            Write-HarnessReviewEvidence -JsonlPath $jsonlPath -LastPath $lastPath -Kind $harnessEvidenceKind -Files @($harnessEvidenceFiles) -Reviewer $plan.BoundReviewer -Implementer $plan.BoundImplementer
        } catch {
            Remove-TurnCapture -Path $lastPath -CommandLabel "review-run"
            Write-Host "review-run: blocked."
            Write-Host "Reason: the harness evidence record could not be written to $(Split-Path -Leaf $jsonlPath) ($_). A verdict without it cannot count here, so the capture was discarded."
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
            Write-Host ""
            exit 5
        }
    }
    Write-Host "review-run: complete (read-only capture)."
    Write-Host "Captured artifacts (local, gitignored - do not commit):"
    Write-Host "  $(Split-Path -Leaf $jsonlPath)"
    Write-Host "  $(Split-Path -Leaf $lastPath)"
    Write-Host ""
    Write-Host "Codex final message:"
    # Codex writes UTF-8 without a BOM. Windows PowerShell 5.1 otherwise reads it
    # using the active ANSI code page and corrupts non-ASCII task text.
    Get-Content -Path $lastPath -Encoding utf8 | ForEach-Object { Write-Host "  $_" }
    Write-Host ""
    Write-Host "This step captured the review only. It made no git changes and did not modify AI_HANDOFF.md."
    Write-Host "To apply the captured verdict's local handoff transition, run:"
    Write-Host "  handoff.ps1 review-apply"
    if ($plan.Critical -and -not $securityPass) {
        Write-Host "(critical task: review-apply of an APPROVED code pass keeps READY_FOR_REVIEW; the next review-run is the security pass. BLOCKED returns to READY_FOR_IMPLEMENTATION.)"
        Write-Host "Stop category: Operator Manual Action - run review-apply. A manual transition does not count for a critical task."
    } elseif ($plan.Critical) {
        Write-Host "(critical task, security pass: review-apply sets REVIEW_DONE for APPROVED or READY_FOR_IMPLEMENTATION for BLOCKED; it edits only AI_HANDOFF.md and runs no git.)"
        Write-Host "Stop category: Operator Manual Action - run review-apply. A manual transition does not count for a critical task."
    } else {
    Write-Host "(review-apply parses this verdict and sets REVIEW_DONE for APPROVED or READY_FOR_IMPLEMENTATION for BLOCKED; it edits only AI_HANDOFF.md and runs no git.)"
    Write-Host "Stop category: Operator Manual Action - run review-apply, or apply the transition manually."
    }
    Write-Host ""
}

# --- Automated Reviewer Turn (v1.3.0): review-apply applies a captured verdict ---
#
# review-apply consumes the verdict captured by review-run (CODEX_REVIEW_LAST.md) and
# applies the corresponding LOCAL AI_HANDOFF.md transition, fail-closed. It does NOT
# re-invoke Codex, runs no git, and edits only AI_HANDOFF.md. It is modeled on
# sequence-advance: guarded plan -> strict parse -> single local-file rewrite.

# Strict verdict parser. Returns @{ Ok; Verdict; Reviewer; Task; Reason; Error }.
# Fails closed unless the capture contains exactly one well-formed verdict block whose
# REVIEWER is the bound Reviewer and whose TASK matches the current Current Task
# (anti-stale guard).
function Get-VerdictFromCapture {
    param([string]$Path, [string]$ExpectedTask, [string]$BoundReviewer, [string]$CaptureName = $ReviewLastName)
    $result = @{ Ok = $false; Verdict = ""; Reviewer = ""; Task = ""; Reason = ""; Error = "" }
    if (-not (Test-Path -LiteralPath $Path)) {
        $result.Error = "No captured verdict file ($CaptureName) found. Run 'handoff.ps1 review-run' first to capture a Codex review verdict."
        return $result
    }
    # Codex output-last-message is UTF-8 without a BOM. Read it explicitly so the
    # anti-stale TASK comparison works for Hebrew and other non-ASCII text on
    # Windows PowerShell 5.1.
    $raw = Get-Content -Raw -Path $Path -Encoding utf8 -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $result.Error = "Captured verdict file ($CaptureName) is empty; no verdict to apply."
        return $result
    }
    $captureLines = $raw -split "`r?`n"
    $verdictLines  = @($captureLines | Where-Object { $_ -match '^\s*VERDICT:\s*(.+?)\s*$' })
    $reviewerLines = @($captureLines | Where-Object { $_ -match '^\s*REVIEWER:\s*(.+?)\s*$' })
    $taskLines     = @($captureLines | Where-Object { $_ -match '^\s*TASK:\s*(.+?)\s*$' })
    $reasonLines   = @($captureLines | Where-Object { $_ -match '^\s*REASON:\s*(.+?)\s*$' })
    if ($verdictLines.Count  -ne 1) { $result.Error = "Captured verdict must contain exactly one VERDICT: line (found $($verdictLines.Count)). The capture is malformed or stale; re-run review-run."; return $result }
    if ($reviewerLines.Count -ne 1) { $result.Error = "Captured verdict must contain exactly one REVIEWER: line (found $($reviewerLines.Count))."; return $result }
    if ($taskLines.Count     -ne 1) { $result.Error = "Captured verdict must contain exactly one TASK: line (found $($taskLines.Count))."; return $result }
    if ($reasonLines.Count   -ne 1) { $result.Error = "Captured verdict must contain exactly one REASON: line (found $($reasonLines.Count))."; return $result }
    [void]($verdictLines[0]  -match '^\s*VERDICT:\s*(.+?)\s*$');  $verdict  = $Matches[1].Trim()
    [void]($reviewerLines[0] -match '^\s*REVIEWER:\s*(.+?)\s*$'); $reviewer = $Matches[1].Trim()
    [void]($taskLines[0]     -match '^\s*TASK:\s*(.+?)\s*$');     $task     = $Matches[1].Trim()
    [void]($reasonLines[0]   -match '^\s*REASON:\s*(.+?)\s*$');   $reason   = $Matches[1].Trim()
    # Case-sensitive: the verdict token must be exactly APPROVED or BLOCKED.
    if ($verdict -cne "APPROVED" -and $verdict -cne "BLOCKED") {
        $result.Error = "VERDICT must be exactly APPROVED or BLOCKED (found: '$verdict')."
        return $result
    }
    # v3.6.0: compare against the BOUND Reviewer, not the literal string "Codex".
    #
    # v3.5.0 announced that this guard had been changed from "must be Codex" to "must be
    # the bound Reviewer", and called the new form strictly stronger. This code path was
    # never actually changed. Under a swapped binding it was wrong in both directions at
    # once: it ACCEPTED a verdict signed by Codex while Claude Code held the Reviewer
    # role, and it would have REFUSED the legitimate capture the bound Reviewer produced.
    # Applying a verdict from a tool that does not hold the Reviewer role defeats the one
    # invariant this protocol exists to enforce - that no agent is the sole reviewer of
    # its own work.
    #
    # The test that was supposed to prove the v3.5.0 claim asserted only a non-zero exit
    # code. It passed because the fixture's edited role file left the tree dirty and an
    # unrelated guard failed first. An exit code is not a reason; the check below is
    # asserted by reason now.
    if ([string]::IsNullOrWhiteSpace($BoundReviewer)) {
        $result.Error = "The bound Reviewer could not be resolved from .ai/roles/ROLE_ASSIGNMENT.md, so a captured verdict cannot be attributed to a role. Repair the role binding before applying a verdict."
        return $result
    }
    if (-not (Test-SameToolIdentity -First $reviewer -Second $BoundReviewer)) {
        $result.Error = "REVIEWER in the captured verdict must be the bound Reviewer '$BoundReviewer' (found: '$reviewer'). A verdict produced by a tool that does not hold the Reviewer role is refused."
        return $result
    }
    if ($task -ne $ExpectedTask) {
        $result.Error = "Captured verdict TASK does not match the current task (anti-stale guard). Verdict TASK: '$task'; current Current Task: '$ExpectedTask'. The capture may be stale - re-run review-run for this task."
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($reason)) {
        $result.Error = "REASON in the captured verdict must be a non-empty line."
        return $result
    }
    $result.Ok = $true; $result.Verdict = $verdict; $result.Reviewer = $reviewer; $result.Task = $task; $result.Reason = $reason
    return $result
}

# Replace the body of a single '## <Heading>' section (everything up to the next '## '
# heading or EOF) with $NewBody, preserving the heading line and all other sections.
# Returns @{ Ok = section found; Lines = rebuilt lines }. Fails closed (Ok=$false) when
# the heading is absent so a malformed handoff is never silently rewritten.
# v3.15.1: AI_HANDOFF.md is read on every turn, so its size is a per-turn cost. These
# helpers keep it small: Compress-HandoffForNextTask drops the finished task's sections
# from the working copy (task-next archives the full file first), and Get-HandoffHealth
# reports double-encoded text (UTF-8 read as ANSI and written back) and an oversized file.
$HandoffSizeBudgetBytes = 262144
$HandoffKeepSections = @('Status', 'Last Update', 'Task Actors', 'Done', 'Changed Files', 'Verification',
    'Dialogue / Open Questions', 'Open Issues', 'Risks / Notes', 'Next Recommended Step', 'Plan')
$HandoffResetSections = @('Done', 'Verification', 'Plan')

function Compress-HandoffForNextTask {
    param([string[]]$Lines)
    # One pass. A heading counts only outside a fenced block; a fence closes only on the
    # same character repeated at least as many times as it opened with.
    $out = [System.Collections.Generic.List[string]]::new()
    $mode = 'keep'
    $dropped = 0
    $fenceChar = $null
    $fenceLen = 0
    foreach ($line in $Lines) {
        $isHeading = $false
        if ($null -eq $fenceChar) {
            if ($line -match '^ {0,3}(`{3,})[^`]*$' -or $line -match '^ {0,3}(~{3,})') {
                $fenceChar = $Matches[1][0]
                $fenceLen = $Matches[1].Length
            } elseif ($line -match '^##\s+(.+?)\s*$') {
                $isHeading = $true
                $heading = $Matches[1]
            }
        } elseif ($line -match '^ {0,3}(`{3,}|~{3,})\s*$' -and $Matches[1][0] -eq $fenceChar -and $Matches[1].Length -ge $fenceLen) {
            $fenceChar = $null
            $fenceLen = 0
        }
        if ($isHeading) {
            if ($HandoffResetSections -contains $heading) {
                $out.Add($line)
                $out.Add("- None yet")
                $out.Add("")
                $mode = 'skip'
            } elseif (($HandoffKeepSections -contains $heading) -or ($heading -like 'Session Authorization*')) {
                $out.Add($line)
                $mode = 'keep'
            } else {
                $dropped++
                $mode = 'skip'
            }
            continue
        }
        if ($mode -eq 'keep') { $out.Add($line) }
    }
    return @{ Lines = $out.ToArray(); Dropped = $dropped }
}

function Get-HandoffHealth {
    param([string]$Path)
    $health = @{ Exists = $false; Bytes = 0; Mojibake = 0; OverBudget = $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $health }
    $health.Exists = $true
    $health.Bytes = (Get-Item -LiteralPath $Path).Length
    $health.OverBudget = $health.Bytes -gt $HandoffSizeBudgetBytes
    if ($health.Bytes -gt 64MB) { $health.Mojibake = -1; return $health }
    $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $health.Mojibake = Get-MojibakeRunCount -Text $text
    return $health
}

# Text that was UTF-8, read as ANSI and saved back turns each multi-byte character into a
# run of Windows-1252 characters whose 1252 bytes are valid UTF-8 again. A run counts when
# its bytes hold a 3- or 4-byte sequence that rebuilds a typical character (see below), or
# two valid 2-byte sequences in a row (a double-encoded Hebrew word). One stray 2-byte pair, as in legitimate
# accented text, does not.
function Get-MojibakeRunCount {
    param([string]$Text)
    # Windows PowerShell 5.1 misreads with the system ANSI code page: 1252 on most Western
    # systems, 1255 on Hebrew Windows. Check both and the actual system code page. Correct
    # Hebrew never matches: its 1255 bytes are lead bytes with no continuation bytes.
    if ($null -eq $script:MojibakeCandidates) {
        $script:MojibakeCandidates = [System.Collections.Generic.List[object]]::new()
        foreach ($cp in @(1252, 1255, [System.Text.Encoding]::Default.CodePage) | Select-Object -Unique) {
            try {
                $enc = [System.Text.Encoding]::GetEncoding($cp, [System.Text.EncoderFallback]::ExceptionFallback, [System.Text.DecoderFallback]::ExceptionFallback)
            } catch { continue }
            $chars = [System.Text.StringBuilder]::new()
            for ($b = 0x80; $b -le 0xFF; $b++) {
                try { [void]$chars.Append([regex]::Escape($enc.GetString([byte[]]@($b)))) } catch { }
            }
            if ($chars.Length -gt 0) {
                $script:MojibakeCandidates.Add(@{ Encoding = $enc; Pattern = ('[' + $chars.ToString().Replace(']', '\]') + ']{2,}') })
            }
        }
    }
    $count = 0
    foreach ($candidate in $script:MojibakeCandidates) {
        foreach ($m in [regex]::Matches($Text, $candidate.Pattern)) {
            $bytes = [System.Collections.Generic.List[int]]::new()
            foreach ($ch in $m.Value.ToCharArray()) {
                try { $bytes.Add([int]($candidate.Encoding.GetBytes([string]$ch)[0])) } catch { $bytes.Add(-1) }
            }
            if (Test-MojibakeBytes -Bytes $bytes) { $count++ }
        }
    }
    return $count
}

function Test-MojibakeBytes {
    param([System.Collections.Generic.List[int]]$Bytes)
    $i = 0
    $previousPair = $false
    while ($i -lt $Bytes.Count) {
        $lead = $Bytes[$i]
        $tail = 0
        if ($lead -ge 0xC2 -and $lead -le 0xDF) { $tail = 1 }
        elseif ($lead -ge 0xE0 -and $lead -le 0xEF) { $tail = 2 }
        elseif ($lead -ge 0xF0 -and $lead -le 0xF4) { $tail = 3 }
        $valid = ($tail -gt 0) -and (($i + $tail) -lt $Bytes.Count)
        if ($valid) {
            for ($k = 1; $k -le $tail; $k++) {
                $c = $Bytes[$i + $k]
                if ($c -lt 0x80 -or $c -gt 0xBF) { $valid = $false; break }
            }
        }
        # A 3- or 4-byte sequence counts only when it rebuilds a character that corruption
        # actually produces in these files: dashes, quotes, ellipsis, arrows, status symbols
        # (check marks, crosses), euro, trade mark, emoji. Legitimate text can form other valid sequences by chance (an accented
        # or Hebrew letter followed by an ellipsis and a closing quote rebuilds a fraction).
        if ($valid -and $tail -ge 2) {
            if ($tail -eq 2) {
                $cp = (($lead -band 0x0F) -shl 12) -bor (($Bytes[$i + 1] -band 0x3F) -shl 6) -bor ($Bytes[$i + 2] -band 0x3F)
            } else {
                $cp = (($lead -band 0x07) -shl 18) -bor (($Bytes[$i + 1] -band 0x3F) -shl 12) -bor (($Bytes[$i + 2] -band 0x3F) -shl 6) -bor ($Bytes[$i + 3] -band 0x3F)
            }
            $typical = ($cp -ge 0x2010 -and $cp -le 0x203A) -or ($cp -ge 0x2190 -and $cp -le 0x21FF) -or ($cp -ge 0x2600 -and $cp -le 0x27BF) -or ($cp -ge 0x2B00 -and $cp -le 0x2BFF) -or ($cp -eq 0x20AC) -or ($cp -eq 0x2122) -or ($cp -ge 0x1F300 -and $cp -le 0x1FAFF)
            if (-not $typical) { $valid = $false }
        }
        if ($valid) {
            if ($tail -ge 2 -or $previousPair) { return $true }
            $previousPair = $true
            $i += $tail + 1
            continue
        }
        $previousPair = $false
        $i++
    }
    return $false
}

function Write-HandoffHealthNotice {
    param([hashtable]$Health)
    if ($Health.Mojibake -lt 0) {
        Write-Host "WARNING: AI_HANDOFF.md is too large to scan; a handoff this size is almost certainly double-encoded. Repair it before the next turn."
    } elseif ($Health.Mojibake -gt 0) {
        Write-Host "WARNING: AI_HANDOFF.md has $($Health.Mojibake) double-encoded character run(s) (UTF-8 read as ANSI and saved back). Each such save doubles them. Repair the text before the next turn; from v3.15.1 handoff.ps1 itself reads as UTF-8 and no longer causes this."
    }
    if ($Health.OverBudget) {
        Write-Host ("NOTE: AI_HANDOFF.md is {0:N0} KB (budget {1:N0} KB). Every turn reads it in full. task-next archives the finished task and keeps only the standing sections." -f ($Health.Bytes / 1KB), ($HandoffSizeBudgetBytes / 1KB))
    }
}

function Set-HandoffSectionBody {
    param([string[]]$Lines, [string]$Heading, [string[]]$NewBody)
    $out = [System.Collections.Generic.List[string]]::new()
    $found = $false
    $i = 0
    while ($i -lt $Lines.Count) {
        $line = $Lines[$i]
        if (-not $found -and $line.TrimEnd() -eq "## $Heading") {
            $found = $true
            $out.Add($line)
            foreach ($b in $NewBody) { $out.Add($b) }
            $i++
            while ($i -lt $Lines.Count -and $Lines[$i] -notmatch '^##\s') { $i++ }
            if ($i -lt $Lines.Count) { $out.Add("") }   # one blank line before the next heading
            continue
        }
        $out.Add($line)
        $i++
    }
    return @{ Ok = $found; Lines = $out.ToArray() }
}

# Validate the review-apply request: reuse ALL Get-ReviewPlan protocol guards (no Codex CLI
# needed) plus parse the captured verdict against the current task.
function Get-ReviewApplyPlan {
    $base = Get-ReviewPlan -RequireCli:$false
    # v3.5.0: read the role-named capture, falling back to the legacy vendor-named file
    # so an install carrying a verdict written by an earlier version still applies.
    $verdictPath = Resolve-CapturePath -RepoRoot (Get-Location).Path -Preferred $ReviewLastName -Legacy $LegacyReviewLastName
    $captureName = $ReviewLastName
    # v3.20.1: the security pass of a critical task applies its own capture.
    if ($base.Critical -and $base.ReviewPass -eq "security") {
        $captureName = $SecurityReviewLastName
        $verdictPath = Join-Path (Get-Location).Path $SecurityReviewLastName
    }
    $verdict = Get-VerdictFromCapture -Path $verdictPath -ExpectedTask $CurrentTask -BoundReviewer $base.BoundReviewer -CaptureName $captureName
    return @{ Base = $base; Verdict = $verdict; CaptureName = $captureName; CaptureLeaf = (Split-Path -Leaf $verdictPath) }
}

function Show-ReviewApplyPlan {
    param([hashtable]$Base, [hashtable]$Verdict, [string]$CaptureName = $ReviewLastName)
    Write-Host ""
    Write-Host "Review apply plan (consumes the captured verdict; edits only AI_HANDOFF.md; runs no git)"
    Write-Host "State:               $State"
    Write-Host "Waiting For:         $WaitingFor"
    Write-Host "Current Task:        $CurrentTask"
    Write-Host "Bound Reviewer:      $($Base.BoundReviewer)"
    Write-Host "Bound Implementer:   $($Base.BoundImplementer)"
    Write-Host "Actual Reviewer:     $(if ($Base.TaskActors.Reviewer -ne '') { $Base.TaskActors.Reviewer } else { '(missing or ambiguous)' })"
    Write-Host "Actual Implementer:  $(if ($Base.TaskActors.Implementer -ne '') { $Base.TaskActors.Implementer } else { '(missing or ambiguous)' })"
    Write-Host "Capture file:        $CaptureName (local, gitignored capture from review-run)"
    if ($Base.Critical) {
        Write-Host "Task Preset:         $($Base.Preset.Display)"
        Write-Host "Review pass:         $(if ($Base.ReviewPass -eq 'security') { '2 of 2 - the security review' } else { '1 of 2 - the code review' })"
    }
    if ($Verdict.Ok) {
        # v3.4.4: an APPROVED PLAN authorizes implementation; it does not finish the
        # task. Only an approved code review reaches REVIEW_DONE.
        $target = if ($Verdict.Verdict -ne "APPROVED") { "READY_FOR_IMPLEMENTATION / Waiting For: Implementer" }
                  elseif ($Base.PlanMode) { "READY_FOR_IMPLEMENTATION / Waiting For: Implementer (approved PLAN)" }
                  elseif ($Base.Critical -and $Base.ReviewPass -ne "security") { "READY_FOR_REVIEW / Waiting For: Reviewer (critical task: the security review is next)" }
                  else { "REVIEW_DONE / Waiting For: User" }
        Write-Host "Captured verdict:    $($Verdict.Verdict)"
        Write-Host "Captured reason:     $($Verdict.Reason)"
        Write-Host "Would transition to: $target"
    } else {
        Write-Host "Captured verdict:    (not usable) $($Verdict.Error)"
    }
    Write-Host ""
    Write-Host "Safety: edits only AI_HANDOFF.md (local, gitignored); no git add/commit/push/tag;"
    Write-Host "        no deploy/db/secrets; no release action; not auto-run by loop/cycle by default."
    Write-Host "        PowerShell loop may invoke it only when the operator passed -IncludeReviewer."
    Write-Host ""
}

function Invoke-ReviewApply {
    # v3.20.2 (review fix): an integrity hold refuses before anything is read or applied.
    $integrityError = Get-IntegrityHoldError
    if ($integrityError -ne "") {
        Write-Host ""
        Write-Host "review-apply: blocked."
        Write-Host "Reason: $integrityError"
        Write-Host "No files were changed and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }
    $plan = Get-ReviewApplyPlan
    $base = $plan.Base
    $verdict = $plan.Verdict
    Show-ReviewApplyPlan -Base $base -Verdict $verdict -CaptureName $plan.CaptureName

    if (-not $base.Ok) {
        Write-Host "review-apply: blocked."
        foreach ($e in $base.Errors) { Write-Host "Reason: $e" }
        Write-Host "No files were changed and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }
    if (-not $verdict.Ok) {
        Write-Host "review-apply: blocked."
        Write-Host "Reason: $($verdict.Error)"
        Write-Host "Stop category: Environment/Preflight (no usable captured verdict) - not a user decision."
        Write-Host "No files were changed and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }
    $criticalPass = ""
    if ($base.Critical) {
        # v3.20.1: a critical task applies only a verdict review-run produced for these bytes,
        # under either review rule, pass by pass.
        $criticalPass = $base.ReviewPass
        $applyEvidenceErrors = Test-HarnessReviewEvidence -Pass $criticalPass -Files @($base.ReviewFiles) -Prefix (Get-CriticalReviewPrefix -Pass $criticalPass)
        if ($applyEvidenceErrors.Count -gt 0) {
            Write-Host "review-apply: blocked."
            foreach ($e in $applyEvidenceErrors) { Write-Host "Reason: $e" }
            Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
            Write-Host "No files were changed and AI_HANDOFF.md was not modified."
            Write-Host ""
            exit 1
        }
    } elseif ($base.SingleVendor) {
        # v3.17.0: one tool in both roles - apply only a verdict review-run produced for these bytes.
        $applyKind = if ($base.PlanMode) { "plan" } else { "code" }
        $applyFiles = if ($base.PlanMode) { @("AI_HANDOFF.md") } else { @($base.ReviewFiles) }
        $applyEvidenceErrors = Test-HarnessReviewEvidence -Kind $applyKind -Files $applyFiles
        if ($applyEvidenceErrors.Count -gt 0) {
            Write-Host "review-apply: blocked."
            foreach ($e in $applyEvidenceErrors) { Write-Host "Reason: $e" }
            Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
            Write-Host "No files were changed and AI_HANDOFF.md was not modified."
            Write-Host ""
            exit 1
        }
    } else {
        # v3.20.2 (review fix): under separate-tool too, apply only a capture review-run wrote in
        # its own run, for these bytes: a capture written by any other hand is refused.
        $applyKind = if ($base.PlanMode) { "plan" } else { "code" }
        $applyFiles = if ($base.PlanMode) { @("AI_HANDOFF.md") } else { @($base.ReviewFiles) }
        $applyEvidenceErrors = Test-HarnessReviewEvidence -Kind $applyKind -Files $applyFiles -Prefix "Review evidence" -CaptureName $plan.CaptureLeaf
        if ($applyEvidenceErrors.Count -gt 0) {
            Write-Host "review-apply: blocked."
            foreach ($e in $applyEvidenceErrors) { Write-Host "Reason: $e" }
            Write-Host "Stop category: Protocol Repair - run 'handoff.ps1 review-run' to capture a verdict this harness wrote."
            Write-Host "No files were changed and AI_HANDOFF.md was not modified."
            Write-Host ""
            exit 1
        }
    }

    $date = (Get-Date).ToString("yyyy-MM-dd")
    # v3.4.4: an approved PLAN authorizes implementation; it does not finish the task.
    # Sending an approved plan to REVIEW_DONE would put a task with no code written into
    # the state whose only remaining step is the user's commit authorization.
    # v3.20.1: an approved code pass of a critical task does not finish it either; the task
    # stays with the Reviewer for the security pass.
    if ($verdict.Verdict -eq "APPROVED" -and $criticalPass -eq "code") {
        $newState = "READY_FOR_REVIEW"; $newWaiting = "Reviewer"
    } elseif ($verdict.Verdict -eq "APPROVED" -and -not $plan.Base.PlanMode) {
        $newState = "REVIEW_DONE"; $newWaiting = "User"
    } else {
        $newState = "READY_FOR_IMPLEMENTATION"; $newWaiting = "Implementer"
    }

    Write-Host "This applies the captured $($verdict.Verdict) verdict as a LOCAL AI_HANDOFF.md transition to:"
    Write-Host "  State: $newState / Waiting For: $newWaiting"
    Write-Host "It makes NO git changes and performs NO release action."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; applying without an interactive prompt (local AI_HANDOFF.md edit only)."
    } else {
        # Fail closed: only an explicit, non-null "yes" proceeds.
        $confirm = Read-Host 'Type "yes" to apply this verdict to AI_HANDOFF.md, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            Write-Host "AI_HANDOFF.md was not modified."
            exit 2
        }
    }

    # v3.20.1: Task Preset and Authorized Operations survive a verdict (they were dropped here).
    $cur = Get-Content -Encoding UTF8 -Path $HandoffFile
    $statusBody = New-HandoffStatusBody -StateValue $newState -WaitingForValue $newWaiting -UpdatedBy "Reviewer" -UpdatedAt $date -Task $CurrentTask -ProfileValue $HandoffModelProfile -FromLines $cur
    $lastUpdateBody = @(
        "- Actor: Reviewer (Codex), applied from the captured review verdict via review-apply",
        "- Date: $date",
        "- Task: Applied the captured Codex review verdict for '$CurrentTask'.",
        "- Verdict: $($verdict.Verdict)",
        "- Reason: $($verdict.Reason)",
        "- Source: $($plan.CaptureName) (local, gitignored capture from review-run; not committed)"
    )
    if ($criticalPass -eq "security") {
        # The security pass keeps the code pass's two lines when it approves, so commit and
        # release can tie both verdicts to the bytes. A rejection drops them: both passes run again.
        $lastUpdateBody += "- Review Pass: security (2 of 2)"
        if ($verdict.Verdict -eq "APPROVED") {
            foreach ($line in (Get-SectionLines -Lines $Lines -Heading "Last Update")) {
                if ($line -match '^-\s*(Capture SHA-256|Harness Record SHA-256):\s*[0-9a-fA-F]{64}\s*$') { $lastUpdateBody += $line.Trim() }
            }
        }
        $lastUpdateBody += "- Security Capture SHA-256: $(Get-ReviewFileHash -RelativePath $SecurityReviewLastName)"
        $securityRecordHash = Get-HarnessReviewEvidenceLineHash -JsonlName $SecurityReviewJsonlName
        if ($securityRecordHash -ne "") { $lastUpdateBody += "- Security Harness Record SHA-256: $securityRecordHash" }
    } elseif ((Test-FreshContextReview) -or $criticalPass -eq "code") {
        # v3.17.0 (review fix): name the exact capture applied, so a leftover record (a plan
        # review, an earlier round) can never stand in for a code verdict that was not applied.
        if ($criticalPass -eq "code") { $lastUpdateBody += "- Review Pass: code (1 of 2)" }
        $lastUpdateBody += "- Capture SHA-256: $(Get-ReviewFileHash -RelativePath $ReviewLastName)"
        $appliedRecordHash = Get-HarnessReviewEvidenceLineHash
        if ($appliedRecordHash -ne "") { $lastUpdateBody += "- Harness Record SHA-256: $appliedRecordHash" }
    }
    if ($verdict.Verdict -eq "APPROVED" -and $criticalPass -eq "code") {
        $nextStepBody = @(
            "- Reviewer: the code review (pass 1 of 2) of this critical task is approved. Run the",
            "  security review now: 'handoff.ps1 review-run', then 'handoff.ps1 review-apply'."
        )
    } elseif ($verdict.Verdict -eq "APPROVED") {
        $nextStepBody = @(
            "- User: the Reviewer (Codex) attested technical readiness (REVIEW_DONE). Grant commit",
            "  authorization, then use 'handoff.ps1 commit-approved' to commit only Changed Files.",
            "  Do not commit AI_HANDOFF.md. Push/release remains a separate user decision."
        )
    } else {
        $nextStepBody = @(
            "- Implementer (Claude Code): address the Reviewer's BLOCKED findings recorded under",
            "  Last Update (Reason), then set State: READY_FOR_REVIEW / Waiting For: Reviewer."
        )
    }

    # Section-preserving rewrite: Status, Last Update, and Next Recommended Step must all
    # exist or we fail closed without writing anything. Every other section is preserved.
    $r1 = Set-HandoffSectionBody -Lines $cur       -Heading "Status"               -NewBody $statusBody
    $r2 = Set-HandoffSectionBody -Lines $r1.Lines  -Heading "Last Update"          -NewBody $lastUpdateBody
    $r3 = Set-HandoffSectionBody -Lines $r2.Lines  -Heading "Next Recommended Step" -NewBody $nextStepBody
    if (-not ($r1.Ok -and $r2.Ok -and $r3.Ok)) {
        $missing = @()
        if (-not $r1.Ok) { $missing += "Status" }
        if (-not $r2.Ok) { $missing += "Last Update" }
        if (-not $r3.Ok) { $missing += "Next Recommended Step" }
        Write-Host "review-apply: blocked."
        Write-Host "Reason: AI_HANDOFF.md is missing required section(s): $([string]::Join(', ', $missing)). The handoff is malformed; not rewriting."
        Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
        Write-Host "AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }

    Set-Content -Path $HandoffFile -Value ($r3.Lines -join "`n") -Encoding utf8 -ErrorAction Stop

    Write-Host "review-apply: applied (local AI_HANDOFF.md only)."
    Write-Host "AI_HANDOFF.md: State -> $newState / Waiting For -> $newWaiting (from captured $($verdict.Verdict) verdict)."
    Write-Host ""
    Write-Host "Next steps:"
    if ($verdict.Verdict -eq "APPROVED" -and $criticalPass -eq "code") {
        Write-Host "  1. Reviewer: run the security review (pass 2 of 2) of this critical task: handoff.ps1 review-run, then review-apply."
        Write-Host "  2. The task is not done: commit-check refuses it until the security pass is approved for the same bytes."
    } elseif ($verdict.Verdict -eq "APPROVED") {
        Write-Host "  1. User: grant commit authorization; the Reviewer attested technical readiness."
        Write-Host "  2. Use handoff.ps1 commit-check, then commit-approved with the exact authorization token when ready."
    } else {
        Write-Host "  1. Implementer (Claude Code): address the BLOCKED findings, then return to READY_FOR_REVIEW."
    }
    Write-Host "  - This command made no git changes (no add/commit/push/tag) and no deploy/db/secrets actions."
    Write-Host "  - AI_HANDOFF.md remains local and gitignored - do not commit it."
    Write-Host ""
}

# --- Codex Master capture POC (v1.3.1): read-only Master analysis capture ---
#
# master-check / master-run are the Master-side equivalent of the v1.2.0 Reviewer capture
# Since v2.0.1, master-run + master-apply complete the Master/Codex NEEDS_ANALYSIS
# turn end-to-end via explicit commands. master-run remains read-only capture-only;
# master-apply consumes the capture and edits only local AI_HANDOFF.md.

# Validate the Master capture POC request. Always returns every key so callers can print a
# plan even when blocked. Task Actors may be TBD here: the Master turn is expected to
# recommend the actors/gate, so this POC does not require them to be set.
function Get-MasterPlan {
    $ok = $true
    $errors = [System.Collections.Generic.List[string]]::new()
    $boundMaster = Resolve-Actor -Role "Master" -Binding $Binding
    $taskActors = Get-TaskActors

    # Eligibility is the role name (Master), matched exactly rather than the bound tool name.
    if ($State -ne "NEEDS_ANALYSIS" -or $WaitingFor -ne "Master") {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must be State: NEEDS_ANALYSIS and Waiting For: Master to run a Master turn.")
    }
    # v3.4.1: identity first, capability second. Reassigning Master is a valid protocol
    # operation. v3.5.0: read the capability from the ADAPTER instead of asking whether
    # the tool is Codex - both tools have a Master adapter now, and the old question
    # would refuse a Claude Code Master that is fully callable.
    $masterAdapter = Get-AdapterProfile -Role "Master" -Tool $boundMaster
    if (-not $masterAdapter.Callable) {
        $ok = $false
        $errors.Add("No callable Master adapter for '$boundMaster'. The role assignment itself is valid - run 'handoff.ps1 next' and complete this Master turn manually in $boundMaster.")
    }

    # v3.5.0: resolve the runner the bound Master actually needs.
    $masterIsCodex = (Test-SameToolIdentity -First $boundMaster -Second "Codex")
    $cli = if ($masterIsCodex) {
        Resolve-CodexCli
    } elseif (Test-ClaudeAvailable) {
        @{ Ok = $true; Path = "npx @anthropic-ai/claude-code"; Source = "npx (Claude Code)"; Error = "" }
    } else {
        @{ Ok = $false; Path = ""; Source = ""; Error = "Claude Code is not runnable here: 'npx --yes @anthropic-ai/claude-code --version' did not succeed. Install Node.js and npx, or bind the Master to a tool that is available." }
    }

    return @{
        Ok = $ok
        Errors = $errors
        BoundMaster = $boundMaster
        TaskActors = $taskActors
        MasterIsCodex = $masterIsCodex
        Cli = $cli
    }
}

function Show-MasterPlan {
    param([hashtable]$Plan)
    $repoRoot = (Get-Location).Path
    Write-Host ""
    Write-Host "$($Plan.BoundMaster) Master analysis plan (read-only capture; apply via master-apply)"
    Write-Host "State:               $State"
    Write-Host "Waiting For:         $WaitingFor"
    Write-Host "Current Task:        $CurrentTask"
    Write-Host "Bound Master:        $($Plan.BoundMaster)"
    Write-Host "Actual Implementer:  $(if ($Plan.TaskActors.Implementer -ne '') { $Plan.TaskActors.Implementer } else { 'TBD (Master may recommend)' })"
    Write-Host "Actual Reviewer:     $(if ($Plan.TaskActors.Reviewer -ne '') { $Plan.TaskActors.Reviewer } else { 'TBD (Master may recommend)' })"
    Write-Host ""
    Write-Host "$($Plan.BoundMaster) runner resolution:"
    if ($Plan.Cli.Ok) {
        Write-Host "  Resolved: $($Plan.Cli.Path)"
        Write-Host "  Source:   $($Plan.Cli.Source)"
    } else {
        Write-Host "  Not resolved: $($Plan.Cli.Error)"
    }
    Write-Host ""
    Write-Host "Read-only invocation shape (master-run, after explicit confirmation):"
    if ($Plan.MasterIsCodex) {
        Write-Host "  codex exec$(Get-CodexModelDisplay) --cd `"$repoRoot`" --sandbox read-only --ephemeral --json --output-last-message `"$MasterLastName`" -   (master prompt via stdin)"
        Write-Host "  Codex model: $($script:ModelSelection.CodexModel) (profile $($script:ModelSelection.CodexEffectiveProfile); $($script:ModelSelection.CodexSource))"
        Write-Host "  Codex effort: $($script:ModelSelection.CodexEffort) ($($script:ModelSelection.CodexEffortSource))"
    } else {
        Write-Host "  npx --yes @anthropic-ai/claude-code --safe-mode --disallowed-tools `"Bash,Edit,Write,NotebookEdit`" -p `"<master prompt>`" --output-format text   (final message captured to $MasterLastName)"
    }
    Write-Host "Captured artifacts (local, gitignored, never committed):"
    Write-Host "  $MasterJsonlName  (event log)"
    Write-Host "  $MasterLastName  (Master final message)"
    Write-Host ""
    if ($Plan.MasterIsCodex) {
        Write-Host "Safety: read-only sandbox; no --ask-for-approval; no --dangerously-bypass-approvals-and-sandbox;"
    } else {
        Write-Host "Safety: file-writing tools disabled (Bash, Edit, Write, NotebookEdit) and the working tree is"
        Write-Host "        compared after the turn - any change fails the turn and discards the capture;"
    }
    Write-Host "        no git add/commit/push/tag; no deploy/db/secrets; no AI_HANDOFF.md state change during capture."
    Write-Host "Apply step: handoff.ps1 master-apply consumes $MasterLastName and edits only local AI_HANDOFF.md."
    Write-Host ""
}

function Invoke-MasterCheck {
    $plan = Get-MasterPlan
    Show-MasterPlan -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "master-check: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No files were changed and no Codex invocation was run."
        Write-Host ""
        exit 1
    }
    if (-not $plan.Cli.Ok) {
        Write-Host "master-check: protocol guards pass, but no runnable Codex CLI is available."
        Write-Host "Reason: $($plan.Cli.Error)"
        Write-Host "Stop category: Environment/Preflight - resolve the Codex CLI before master-run."
        Write-Host "No files were changed and no Codex invocation was run."
        Write-Host ""
        exit 1
    }
    Write-Host "master-check: ready for operator-confirmed master-run."
    Write-Host "To run the read-only Codex Master analysis, run:"
    Write-Host "  handoff.ps1 master-run"
    Write-Host "Stop category: Operator Manual Action - master-run requires an explicit 'yes' confirmation."
    Write-Host "No files were changed and no Codex invocation was run."
    Write-Host ""
}

function Invoke-MasterRun {
    if ($TimeoutSeconds -lt 1) {
        Write-Host ""
        Write-Host "master-run: blocked."
        Write-Host "Reason: -TimeoutSeconds must be at least 1 (got: $TimeoutSeconds)."
        Write-Host "No Codex invocation was run."
        Write-Host ""
        exit 1
    }
    $plan = Get-MasterPlan
    Show-MasterPlan -Plan $plan
    if (-not $plan.Ok) {
        Write-Host "master-run: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No Codex invocation was run."
        Write-Host ""
        exit 1
    }
    if (-not $plan.Cli.Ok) {
        Write-Host "master-run: blocked."
        Write-Host "Reason: $($plan.Cli.Error)"
        Write-Host "Stop category: Environment/Preflight (Codex CLI unavailable) - not a user decision."
        Write-Host "No Codex invocation was run."
        Write-Host ""
        exit 3
    }
    # v3.5.0: the Codex exec probe applies only when Codex holds the Master role.
    if ($plan.MasterIsCodex) {
        $execHelp = Test-CodexExecHelp -CodexPath $plan.Cli.Path
        if (-not $execHelp.Ok) {
            Write-Host "master-run: blocked."
            Write-Host "Reason: The resolved Codex CLI did not accept 'exec --help'; cannot verify the read-only exec path. $($execHelp.Error)"
            Write-Host "Resolved: $($plan.Cli.Path)"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-Host "No Codex Master invocation was run."
            Write-Host ""
            exit 3
        }
        if (-not (Test-CodexModelPreflight -CommandLabel "master-run")) {
            Write-Host "No Codex Master invocation was run."
            Write-Host ""
            exit 1
        }
    }

    $repoRoot = (Get-Location).Path
    $jsonlPath = Join-Path $repoRoot $MasterJsonlName
    $lastPath  = Join-Path $repoRoot $MasterLastName

    Write-Host ""
    Write-Host "WARNING: This invokes the Codex CLI in a read-only sandbox to analyze the task as Master."
    Write-Host "         It captures Codex output locally and makes NO changes to git or AI_HANDOFF.md."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; proceeding without an interactive prompt (read-only capture only)."
    } else {
        # Fail closed: only an explicit, non-null "yes" proceeds.
        $confirm = Read-Host 'Type "yes" to run the read-only Codex Master analysis, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            Write-Host "No Codex invocation was run."
            exit 2
        }
    }

    # Tightly scoped Master prompt delivered via STDIN (codex exec -), so a multi-word prompt
    # is never split into argv tokens. Keep it free of shell metacharacters. The recommendation
    # block is captured only; master-apply is the separate fail-closed apply step.
    $masterPrompt = "Read-only task analysis as the Master decision router. Be fast and minimal: keep tool calls to a strict minimum and do not explore the repository broadly. " +
        "Do NOT read or follow AGENTS.md, CLAUDE.md, the codex-claude-handoff skill, or any other protocol or skill files beyond those named here. " +
        "Never open files that hold credentials, such as .env, .env.local, .mcp.json or .codex/config.toml. " +
        "Inspect ONLY these sources, and only as needed: AI_HANDOFF.md for the current task; AI_SEQUENCE.md for current and next task ordering if it exists; the output of git status --short; and, only if needed to classify, the protocol docs .ai/skills/codex-claude-handoff/ADAPTERS.md and .ai/skills/codex-claude-handoff/PROTOCOL_METHOD.md. Do not modify any file. " +
        "Decide how the current NEEDS_ANALYSIS task should be routed (which gate it needs and which actors should hold it). " +
        "If you use ripgrep on a pattern that begins with two dashes, pass it after a -- separator, for example rg -- the-pattern. " +
        "Finish quickly. End your reply with a recommendation block of EXACTLY eight lines, each on its own line, nothing after them, and no surrounding punctuation. " +
        "Line 1 must be 'MASTER_RECOMMENDATION: ' followed by exactly one of READY_FOR_IMPLEMENTATION, PLAN_REQUIRED, NEEDS_INVESTIGATION, or BLOCKED. " +
        "Line 2 must be 'WAITING_FOR: ' followed by exactly one of Implementer or User. " +
        "Line 3 must be 'IMPLEMENTER: ' followed by a tool name or TBD. " +
        "Line 4 must be 'REVIEWER: ' followed by a tool name or TBD. " +
        "Line 5 must be 'TASK: ' followed by the current Current Task exactly. " +
        "Line 6 must be 'MODEL_PROFILE: ' followed by exactly one of inherit, economy, cheap_readonly, standard, or high_reasoning. Choose the least expensive profile that can reliably complete and verify the work; use high_reasoning only for expensive-to-get-wrong work. " +
        "Line 7 must be 'TASK_PRESET: ' followed by exactly one of standard, critical or quick. Choose critical when the task touches secrets, database schema or data, authentication or payments, or when a mistake would be costly or hard to undo; otherwise standard. A critical task gets a second, security review. You may propose quick for a small change of at most five files outside those areas; quick has no independent review, and only the user can set it, so it is shown to the user as a suggestion and the level stays as it is. " +
        "Line 8 must be 'REASON: ' followed by a single concise one-line reason. " +
        "Do not write MASTER_RECOMMENDATION, WAITING_FOR, IMPLEMENTER, REVIEWER, TASK, MODEL_PROFILE, TASK_PRESET, or REASON at the start of any earlier line."

    Write-Host ""
    Write-Host "Running Codex read-only Master analysis (timeout: ${TimeoutSeconds}s)..."
    if ($plan.MasterIsCodex) {
        Write-Host "Invocation: codex exec$(Get-CodexModelDisplay) --cd `"$repoRoot`" --sandbox read-only --ephemeral --json --output-last-message `"$MasterLastName`" -   (prompt via stdin)"
    } else {
        Write-Host "Invocation: bounded runner -> npx --yes @anthropic-ai/claude-code --safe-mode --disallowed-tools `"Bash,Edit,Write,NotebookEdit`" -p `"<master prompt>`" --output-format text   (final message captured to $MasterLastName)"
    }
    Write-Host ""

    # --- v3.5.0: run whichever tool holds the Master role ---
    #
    # Same contract as review-run: both branches leave $lastPath, $timedOut and
    # $codexExit behind, and everything after this point is shared and vendor-blind.
    $timedOut = $false
    $codexExit = -1
    $stderrText = ""

    # Clear any stale capture artifacts so old/partial output is never mistaken for this run.
    Remove-Item $jsonlPath, $lastPath -Force -ErrorAction SilentlyContinue
    # v3.20.2 (review fix): the Master turn owns only its two capture files.
    $masterTurnOwned = @((Split-Path -Leaf $lastPath), (Split-Path -Leaf $jsonlPath))
    $protocolBefore = Save-ProtocolSnapshot
    $masterRestored = @()
    $masterRestoreDone = $false

    # v3.20.2 (review fix): the boundary runs in finally, on every way out of the turn.
    try {
    if ($plan.MasterIsCodex) {
        # Run Codex as a tracked child process with a hard timeout (same pattern as review-run):
        # prompt on stdin, stdout/stderr to temp files, real PID for a process-tree kill.
        $tmpOut = [System.IO.Path]::GetTempFileName()
        $tmpErr = [System.IO.Path]::GetTempFileName()
        $promptFile = [System.IO.Path]::GetTempFileName()
        Set-Content -Path $promptFile -Value $masterPrompt -Encoding utf8 -ErrorAction SilentlyContinue
        $argList = @('exec')
        if ($script:ModelSelection.CodexUsesConcreteModel) { $argList += @('--model', $script:ModelSelection.CodexModel) }
        $argList += @(Get-CodexEffortArgs)
        $argList += @('--cd', $repoRoot, '--sandbox', 'read-only', '--ephemeral', '--json', '--output-last-message', $lastPath, '-')
        try {
            [void](Initialize-HandoffJobType)
            $proc = Start-Process -FilePath $plan.Cli.Path -ArgumentList $argList -NoNewWindow -PassThru `
                -RedirectStandardInput $promptFile -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
            # v3.20.2 (review fix): the Codex turn in a job that kills every process it started.
            $codexTurnJob = New-HandoffProcessJob -Process $proc
            Set-TurnContainment -Reason (Get-TurnContainmentFailure -Job $codexTurnJob -Process $proc)
        } catch {
            Write-Host "master-run: blocked."
            Write-Host "Reason: Failed to start the Codex CLI: $_"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
            Remove-Item $tmpOut, $tmpErr, $promptFile -Force -ErrorAction SilentlyContinue
            exit 3
        }
        # Cache the handle so $proc.ExitCode is reliable after exit (a never-touched handle reads null).
        try { $null = $proc.Handle } catch { }

        if (Wait-TurnExit -Process $proc -Seconds $TimeoutSeconds) {
            $codexExit = $proc.ExitCode
            [void](Stop-TurnProcessJob -Job $codexTurnJob)
        } else {
            $timedOut = $true
            if (-not (Stop-TurnProcessJob -Job $codexTurnJob)) { Stop-ProcessTree -ProcessId $proc.Id }
            try { $proc.WaitForExit(5000) | Out-Null } catch { }
        }

        $partial = ""
        if (Test-Path $tmpOut) { $partial = (Get-Content -Encoding UTF8 -Raw -Path $tmpOut -ErrorAction SilentlyContinue) }
        if (-not [string]::IsNullOrEmpty($partial)) {
            Set-Content -Path $jsonlPath -Value $partial -Encoding utf8 -ErrorAction SilentlyContinue
        }
        if (Test-Path $tmpErr) { $stderrText = (Get-Content -Encoding UTF8 -Raw -Path $tmpErr -ErrorAction SilentlyContinue) }
        Remove-Item $tmpOut, $tmpErr, $promptFile -Force -ErrorAction SilentlyContinue
    } else {
        # Claude Code holds the Master role. The Master routes work; it must not perform
        # it, so it runs under the same read-only enforcement as the Reviewer.
        $claudeMaster = Invoke-ClaudeReadOnlyCapture -TurnRole "Master" -Prompt $masterPrompt `
            -LastPath $lastPath -JsonlPath $jsonlPath -TurnTimeoutSeconds $TimeoutSeconds -TurnBudgetUsd $BudgetUsd
        $masterRestored = @(Restore-ProtocolSnapshot -Snapshot $protocolBefore -Owned $masterTurnOwned -CommandLabel "master-run" -TurnLabel "Master")
        $masterRestoreDone = $true
        Assert-ProtocolRestored -Restored $masterRestored -CommandLabel "master-run"
        Remove-AgentEvidenceLines -JsonlPath $jsonlPath -Pattern $MasterEvidencePattern -CommandLabel "master-run"
        $timedOut = $claudeMaster.TimedOut
        $codexExit = $claudeMaster.ExitCode

        if ($claudeMaster.SourceChanged) {
            Remove-TurnCapture -Path $lastPath -CommandLabel "master-run"
            Write-Host ""
            # v3.20.0: a turn that broke the read-only boundary cannot be trusted with
            # anything it could reach, the Verifier's record included.
            [void](Remove-VerifyRecord)
            Write-Host "master-run: blocked - the read-only Master turn modified the working tree."
            Write-Host "Reason: $($claudeMaster.Error)"
            Write-Host "Stop category: Protocol Repair - a Master routes work and must never perform it."
            Write-Host "Any captured recommendation from this run was discarded. No git changes were made and AI_HANDOFF.md was not modified."
            Write-Host ""
            exit 5
        }
        if (-not [string]::IsNullOrWhiteSpace($claudeMaster.Error)) {
            $stderrText = $claudeMaster.Error
        }
    }

    } finally {
        if (-not $masterRestoreDone) { $masterRestored = @($masterRestored) + @(Restore-ProtocolSnapshot -Snapshot $protocolBefore -Owned $masterTurnOwned -CommandLabel "master-run" -TurnLabel "Master") }
        Assert-ProtocolRestored -Restored $masterRestored -CommandLabel "master-run"
        Assert-TurnContained -CommandLabel "master-run"
        Remove-AgentEvidenceLines -JsonlPath $jsonlPath -Pattern $MasterEvidencePattern -CommandLabel "master-run"
    }
    # v3.20.2 (review fix): a Master turn that wrote anything but its capture is refused,
    # whichever tool ran it; what it wrote was put back above, and its capture is discarded.
    if ($masterRestored.Count -gt 0) {
        Remove-TurnCapture -Path $lastPath -CommandLabel "master-run"
        Write-Host ""
        Write-Host "master-run: blocked - the read-only Master turn changed protocol files: $([string]::Join(', ', $masterRestored))."
        Write-Host "Stop category: Protocol Repair - a Master routes work and must never perform it."
        Write-Host "The files were put back as they were before the turn and any captured recommendation from this run was discarded. No git changes were made."
        Write-Host ""
        exit 5
    }
    Invoke-CredentialLeakGate -CommandLabel "master-run"
    Write-Host ""
    if ($timedOut) {
        Write-Host "master-run: TIMED OUT after $TimeoutSeconds seconds."
        Write-Host "The Codex process (and its children) were terminated. NO final recommendation was captured."
        if (Test-Path $jsonlPath) {
            Write-Host "Partial, INCOMPLETE Codex output was preserved (NOT a recommendation): $MasterJsonlName"
        }
        Remove-TurnCapture -Path $lastPath -CommandLabel "master-run"
        Write-Host "No $MasterLastName final recommendation exists for this run."
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr (partial, before termination):"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight (Codex Master analysis timed out) - not a user decision."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host "Re-run with a larger -TimeoutSeconds if the analysis legitimately needs more time."
        Write-Host ""
        exit 4
    }

    # Fail closed if Codex exited 0 but produced no final message: a capture command must only
    # report success when the artifact exists.
    $hasCapture = Test-Path $lastPath
    if (-not $hasCapture -and ($null -eq $codexExit -or $codexExit -eq 0)) {
        Write-Host "master-run: blocked."
        if ($null -eq $codexExit) {
            Write-Host "Reason: Codex wrote no final message ($MasterLastName), and no reliable process exit code was available; no recommendation was captured."
        } else {
            Write-Host "Reason: Codex exited 0 but wrote no final message ($MasterLastName); no recommendation was captured."
        }
        Write-Host "Captured JSONL (if any): $MasterJsonlName"
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr:"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight (no recommendation captured) - not a user decision."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 6
    }

    # Match review-run: a captured final recommendation is authoritative when the
    # process exit code is unavailable/null; only a concrete non-zero code fails.
    if ($null -ne $codexExit -and $codexExit -ne 0) {
        # v3.20.2 (review fix): a failed turn leaves nothing master-apply could use.
        Remove-TurnCapture -Path $lastPath -CommandLabel "master-run"
        Write-Host "master-run: Codex exited with a non-zero code ($codexExit). Its capture was discarded."
        Write-Host "Captured JSONL (if any): $MasterJsonlName"
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            Write-Host "Codex stderr:"
            ($stderrText -split "`n") | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
        }
        Write-Host "Stop category: Environment/Preflight - inspect the captured output."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 5
    }

    # v3.20.2 (review fix): master-apply applies only a capture this harness wrote in its run.
    try {
        Write-MasterCaptureEvidence -JsonlPath $jsonlPath -LastPath $lastPath
    } catch {
        Remove-TurnCapture -Path $lastPath -CommandLabel "master-run"
        Write-Host "master-run: blocked."
        Write-Host "Reason: the harness record could not be written to $MasterJsonlName ($_). A recommendation without it cannot be applied, so the capture was discarded."
        Write-Host "No git changes were made and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 5
    }
    Write-Host "master-run: complete (read-only capture)."
    Write-Host "Captured artifacts (local, gitignored - do not commit):"
    Write-Host "  $MasterJsonlName"
    Write-Host "  $MasterLastName"
    Write-Host ""
    Write-Host "Codex final message:"
    # Codex writes UTF-8 without a BOM. Windows PowerShell 5.1 otherwise reads it
    # using the active ANSI code page and corrupts non-ASCII task text.
    Get-Content -Path $lastPath -Encoding utf8 | ForEach-Object { Write-Host "  $_" }
    Write-Host ""
    Write-Host "This captured the Master recommendation only. It made no git changes and did not modify AI_HANDOFF.md."
    Write-Host "To apply the recommendation locally, run:"
    Write-Host "  handoff.ps1 master-apply"
    Write-Host "Master/Codex is callable via explicit master-run + master-apply. PowerShell loop may include it only with -IncludeMaster; cycle never does."
    Write-Host "Stop category: Operator Manual Action - run master-apply, or apply the routing decision manually."
    Write-Host ""
}

# --- Automated Master Turn (v2.0.1): master-apply applies a captured recommendation ---
#
# master-apply consumes the recommendation captured by master-run (CODEX_MASTER_LAST.md)
# and applies the corresponding LOCAL AI_HANDOFF.md transition, fail-closed. It does NOT
# re-invoke Codex, runs no git, and edits only AI_HANDOFF.md.

function Get-MasterRecommendationFromCapture {
    param([string]$Path, [string]$ExpectedTask)
    $result = @{ Ok = $false; Recommendation = ""; WaitingFor = ""; Implementer = ""; Reviewer = ""; Task = ""; ModelProfile = ""; TaskPreset = ""; Reason = ""; Error = "" }
    if (-not (Test-Path -LiteralPath $Path)) {
        $result.Error = "No captured Master recommendation file ($MasterLastName) found. Run 'handoff.ps1 master-run' first to capture a Codex Master recommendation."
        return $result
    }
    # Codex output-last-message is UTF-8 without a BOM. Read it explicitly so the
    # anti-stale TASK comparison works for Hebrew and other non-ASCII text on
    # Windows PowerShell 5.1.
    $raw = Get-Content -Raw -Path $Path -Encoding utf8 -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $result.Error = "Captured Master recommendation file ($MasterLastName) is empty; no recommendation to apply."
        return $result
    }
    $captureLines = $raw -split "`r?`n"
    $recLines         = @($captureLines | Where-Object { $_ -match '^\s*MASTER_RECOMMENDATION:\s*(.+?)\s*$' })
    $waitingLines     = @($captureLines | Where-Object { $_ -match '^\s*WAITING_FOR:\s*(.+?)\s*$' })
    $implementerLines = @($captureLines | Where-Object { $_ -match '^\s*IMPLEMENTER:\s*(.+?)\s*$' })
    $reviewerLines    = @($captureLines | Where-Object { $_ -match '^\s*REVIEWER:\s*(.+?)\s*$' })
    $taskLines        = @($captureLines | Where-Object { $_ -match '^\s*TASK:\s*(.+?)\s*$' })
    $modelProfileLines = @($captureLines | Where-Object { $_ -match '^\s*MODEL_PROFILE:\s*(.+?)\s*$' })
    $taskPresetLines  = @($captureLines | Where-Object { $_ -match '^\s*TASK_PRESET:\s*(.+?)\s*$' })
    $reasonLines      = @($captureLines | Where-Object { $_ -match '^\s*REASON:\s*(.+?)\s*$' })
    if ($recLines.Count         -ne 1) { $result.Error = "Captured recommendation must contain exactly one MASTER_RECOMMENDATION: line (found $($recLines.Count)). The capture is malformed or stale; re-run master-run."; return $result }
    if ($waitingLines.Count     -ne 1) { $result.Error = "Captured recommendation must contain exactly one WAITING_FOR: line (found $($waitingLines.Count))."; return $result }
    if ($implementerLines.Count -ne 1) { $result.Error = "Captured recommendation must contain exactly one IMPLEMENTER: line (found $($implementerLines.Count))."; return $result }
    if ($reviewerLines.Count    -ne 1) { $result.Error = "Captured recommendation must contain exactly one REVIEWER: line (found $($reviewerLines.Count))."; return $result }
    if ($taskLines.Count        -ne 1) { $result.Error = "Captured recommendation must contain exactly one TASK: line (found $($taskLines.Count))."; return $result }
    if ($modelProfileLines.Count -gt 1) { $result.Error = "Captured recommendation may contain at most one MODEL_PROFILE: line (found $($modelProfileLines.Count))."; return $result }
    # v3.20.1: optional, so a capture written before this version still applies.
    if ($taskPresetLines.Count -gt 1) { $result.Error = "Captured recommendation may contain at most one TASK_PRESET: line (found $($taskPresetLines.Count))."; return $result }
    if ($reasonLines.Count      -ne 1) { $result.Error = "Captured recommendation must contain exactly one REASON: line (found $($reasonLines.Count))."; return $result }
    [void]($recLines[0]         -match '^\s*MASTER_RECOMMENDATION:\s*(.+?)\s*$'); $rec         = $Matches[1].Trim()
    [void]($waitingLines[0]     -match '^\s*WAITING_FOR:\s*(.+?)\s*$');           $waiting     = $Matches[1].Trim()
    [void]($implementerLines[0] -match '^\s*IMPLEMENTER:\s*(.+?)\s*$');           $implementer = $Matches[1].Trim()
    [void]($reviewerLines[0]    -match '^\s*REVIEWER:\s*(.+?)\s*$');              $reviewer    = $Matches[1].Trim()
    [void]($taskLines[0]        -match '^\s*TASK:\s*(.+?)\s*$');                  $task        = $Matches[1].Trim()
    $capturedModelProfile = ""
    if ($modelProfileLines.Count -eq 1) {
        [void]($modelProfileLines[0] -match '^\s*MODEL_PROFILE:\s*(.+?)\s*$')
        $capturedModelProfile = Normalize-ModelProfile -Value $Matches[1].Trim()
    }
    [void]($reasonLines[0]      -match '^\s*REASON:\s*(.+?)\s*$');                $reason      = $Matches[1].Trim()
    $capturedTaskPreset = ""
    if ($taskPresetLines.Count -eq 1) {
        [void]($taskPresetLines[0] -match '^\s*TASK_PRESET:\s*(.+?)\s*$')
        $capturedTaskPreset = $Matches[1].Trim().ToLowerInvariant()
        if ($TaskPresetValues -notcontains $capturedTaskPreset) {
            $result.Error = "TASK_PRESET must be exactly standard, critical or quick (found: '$($Matches[1].Trim())')."
            return $result
        }
    }

    $allowed = @("READY_FOR_IMPLEMENTATION", "PLAN_REQUIRED", "NEEDS_INVESTIGATION", "BLOCKED")
    if (-not ($allowed -contains $rec)) {
        $result.Error = "MASTER_RECOMMENDATION must be exactly one of READY_FOR_IMPLEMENTATION, PLAN_REQUIRED, NEEDS_INVESTIGATION, or BLOCKED (found: '$rec')."
        return $result
    }
    if ($waiting -ne "Implementer" -and $waiting -ne "User") {
        $result.Error = "WAITING_FOR must be exactly Implementer or User (found: '$waiting')."
        return $result
    }
    if ($task -ne $ExpectedTask) {
        $result.Error = "Captured recommendation TASK does not match the current task (anti-stale guard). Recommendation TASK: '$task'; current Current Task: '$ExpectedTask'. The capture may be stale - re-run master-run for this task."
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($reason)) {
        $result.Error = "REASON in the captured recommendation must be a non-empty line."
        return $result
    }
    $resolvedProfile = if (-not [string]::IsNullOrWhiteSpace($capturedModelProfile)) {
        $capturedModelProfile
    } elseif ($rec -eq "NEEDS_INVESTIGATION") {
        "cheap_readonly"
    } elseif ($rec -eq "BLOCKED") {
        "inherit"
    } else {
        "standard"
    }
    if (@("inherit", "economy", "cheap_readonly", "standard", "high_reasoning") -notcontains $resolvedProfile) {
        $result.Error = "MODEL_PROFILE must be exactly one of inherit, economy, cheap_readonly, standard, or high_reasoning (found: '$resolvedProfile')."
        return $result
    }
    if ($rec -eq "BLOCKED") {
        if ($waiting -ne "User") {
            $result.Error = "BLOCKED recommendations must set WAITING_FOR: User."
            return $result
        }
    } else {
        if ($waiting -ne "Implementer") {
            $result.Error = "$rec recommendations must set WAITING_FOR: Implementer."
            return $result
        }
        # v3.4.1: a captured recommendation must name concrete, recognized tools.
        # A sentinel or an unknown identity here would otherwise slip past the
        # collision check below, which is the capture-level independent-review guard.
        $implementerIdentity = Resolve-ToolIdentity -Tool $implementer
        if (-not $implementerIdentity.Ok -or $implementerIdentity.Kind -ne "tool") {
            $result.Error = "$rec recommendations must name a concrete, recognized IMPLEMENTER (found: '$implementer')."
            return $result
        }
        $reviewerIdentity = Resolve-ToolIdentity -Tool $reviewer
        if (-not $reviewerIdentity.Ok -or $reviewerIdentity.Kind -ne "tool") {
            $result.Error = "$rec recommendations must name a concrete, recognized REVIEWER (found: '$reviewer')."
            return $result
        }
        # Canonical comparison: two aliases of one tool are not two tools.
        # v3.17.0: fresh-context allows one tool in both roles; its verdict is then checked
        # against the harness capture at commit and release instead.
        if ((Test-SameToolIdentity -First $implementer -Second $reviewer) -and -not (Test-FreshContextReview)) {
            $result.Error = "IMPLEMENTER '$implementer' and REVIEWER '$reviewer' resolve to the same tool. An implementer cannot be the sole reviewer of its own work."
            return $result
        }
    }

    $result.Ok = $true
    $result.Recommendation = $rec
    $result.WaitingFor = $waiting
    $result.Implementer = $implementer
    $result.Reviewer = $reviewer
    $result.Task = $task
    $result.ModelProfile = $resolvedProfile
    $result.TaskPreset = $capturedTaskPreset
    $result.Reason = $reason
    return $result
}

# v3.20.2 (review fix): the Master's capture, bound to the run that wrote it, as review-run's
# harness record binds a verdict: one record line in MASTER.jsonl with the task and the SHA-256
# of MASTER_LAST.md. master-apply refuses a capture that no record of this harness names.
$MasterEvidencePattern = '^\s*\{\s*"handoffMasterEvidence"\s*:'
function Write-MasterCaptureEvidence {
    param([string]$JsonlPath, [string]$LastPath)
    $record = [ordered]@{
        handoffMasterEvidence = 1
        writtenBy = "handoff.ps1 master-run"
        task = $CurrentTask
        capture = (Get-ReviewFileHash -RelativePath (Split-Path -Leaf $LastPath))
        writtenUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    }
    Add-HarnessRecordLine -Path $JsonlPath -Json ($record | ConvertTo-Json -Compress)
}
function Get-MasterCaptureEvidenceError {
    param([string]$CapturePath)
    $jsonl = Join-Path (Get-Location) $MasterJsonlName
    $legacy = Join-Path (Get-Location) $LegacyMasterJsonlName
    $lines = @()
    foreach ($candidate in @($jsonl, $legacy)) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $lines += @(Get-Content -Encoding UTF8 -LiteralPath $candidate | Where-Object { $_ -match $MasterEvidencePattern }) }
    }
    if ($lines.Count -ne 1) {
        return "The Master capture is not bound to a master-run of this harness: $MasterJsonlName carries $($lines.Count) harness records, and one master-run writes exactly one. Run 'handoff.ps1 master-run'."
    }
    $record = $null
    try { $record = ([string]$lines[0]).Trim() | ConvertFrom-Json -ErrorAction Stop } catch { $record = $null }
    if ($null -eq $record -or $null -eq $record.capture -or $null -eq $record.task) { return "The harness record in $MasterJsonlName is malformed. Run 'handoff.ps1 master-run' again." }
    if ([string]$record.task -cne [string]$CurrentTask) { return "The harness record in $MasterJsonlName is for task '$($record.task)', not '$CurrentTask'. Run 'handoff.ps1 master-run'." }
    $now = Get-ReviewFileHash -RelativePath (Split-Path -Leaf $CapturePath)
    if ([string]$record.capture -ne $now) { return "$(Split-Path -Leaf $CapturePath) changed after master-run captured it (recorded $($record.capture), now $now). A capture written by any other hand is not the Master's recommendation." }
    return ""
}

function Get-MasterApplyPlan {
    $ok = $true
    $errors = [System.Collections.Generic.List[string]]::new()
    $boundMaster = Resolve-Actor -Role "Master" -Binding $Binding
    $boundImplementer = Resolve-Actor -Role "Implementer" -Binding $Binding
    $boundReviewer = Resolve-Actor -Role "Reviewer" -Binding $Binding
    if ($State -ne "NEEDS_ANALYSIS" -or $WaitingFor -ne "Master") {
        $ok = $false
        $errors.Add("AI_HANDOFF.md must be State: NEEDS_ANALYSIS and Waiting For: Master for master-apply.")
    }
    if (-not (Test-SameToolIdentity -First $boundMaster -Second "Codex")) {
        $ok = $false
        $errors.Add("No callable Master adapter for '$boundMaster'. master-apply only applies recommendations captured by the Codex Master adapter.")
    }
    # v3.5.0: role-named capture first, legacy vendor-named file as the fallback.
    $recommendationPath = Resolve-CapturePath -RepoRoot (Get-Location).Path -Preferred $MasterLastName -Legacy $LegacyMasterLastName
    $recommendation = Get-MasterRecommendationFromCapture -Path $recommendationPath -ExpectedTask $CurrentTask
    if ($recommendation.Ok) {
        $masterEvidenceError = Get-MasterCaptureEvidenceError -CapturePath $recommendationPath
        if ($masterEvidenceError -ne "") { $ok = $false; $errors.Add($masterEvidenceError) }
    }
    if ($recommendation.Ok -and $recommendation.Recommendation -ne "BLOCKED") {
        # v3.4.1: compare captures to the binding canonically. A capture naming
        # 'Codex Window' against a binding of 'Codex' is the same tool and must not
        # be rejected as an unapproved role swap.
        if (-not (Test-SameToolIdentity -First $recommendation.Implementer -Second $boundImplementer)) {
            $ok = $false
            $errors.Add("Captured IMPLEMENTER '$($recommendation.Implementer)' must match the current bound Implementer '$boundImplementer'. Role swaps require explicit user approval.")
        }
        if (-not (Test-SameToolIdentity -First $recommendation.Reviewer -Second $boundReviewer)) {
            $ok = $false
            $errors.Add("Captured REVIEWER '$($recommendation.Reviewer)' must match the current bound Reviewer '$boundReviewer'. Role swaps require explicit user approval.")
        }
    }
    return @{
        Ok = $ok
        Errors = $errors
        BoundMaster = $boundMaster
        BoundImplementer = $boundImplementer
        BoundReviewer = $boundReviewer
        Recommendation = $recommendation
    }
}

function Show-MasterApplyPlan {
    param([hashtable]$Plan)
    $rec = $Plan.Recommendation
    Write-Host ""
    Write-Host "Master apply plan (consumes the captured recommendation; edits only AI_HANDOFF.md; runs no git)"
    Write-Host "State:              $State"
    Write-Host "Waiting For:        $WaitingFor"
    Write-Host "Current Task:       $CurrentTask"
    Write-Host "Bound Master:       $($Plan.BoundMaster)"
    Write-Host "Bound Implementer:  $($Plan.BoundImplementer)"
    Write-Host "Bound Reviewer:     $($Plan.BoundReviewer)"
    Write-Host "Capture file:       $MasterLastName (local, gitignored capture from master-run)"
    if ($rec.Ok) {
        Write-Host "Recommendation:     $($rec.Recommendation)"
        Write-Host "Captured waiting:   $($rec.WaitingFor)"
        Write-Host "Captured actors:    Implementer=$($rec.Implementer); Reviewer=$($rec.Reviewer)"
        Write-Host "Model profile:      $($rec.ModelProfile)"
        # v3.20.1: the Master proposes; it can raise the level, never lower it.
        $applyPreset = Get-TaskPresetState
        if ($rec.TaskPreset -eq "critical") {
            Write-Host "Task preset:        critical (proposed by the Master; will be written to Status)"
        } elseif ($rec.TaskPreset -eq "quick") {
            # v3.20.2: the Master may propose quick; only the user sets it.
            Write-Host "Task preset:        quick suggested by the Master; not written (only the user sets quick). The level stays $($applyPreset.Display)"
        } elseif ($rec.TaskPreset -eq "standard") {
            Write-Host "Task preset:        standard proposed; the level stays $($applyPreset.Display) (master-apply never lowers it)"
        } else {
            Write-Host "Task preset:        not proposed; the level stays $($applyPreset.Display)"
        }
        Write-Host "Captured reason:    $($rec.Reason)"
        Write-Host "Would transition to: $($rec.Recommendation) / Waiting For: $($rec.WaitingFor)"
    } else {
        Write-Host "Recommendation:     (not usable) $($rec.Error)"
    }
    Write-Host ""
    Write-Host "Safety: edits only AI_HANDOFF.md (local, gitignored); no git add/commit/push/tag;"
    Write-Host "        no deploy/db/secrets; no role swap; not auto-run by default; loop may invoke it only with -IncludeMaster."
    Write-Host ""
}

function Invoke-MasterApply {
    # v3.20.2 (review fix): an integrity hold refuses before anything is read or applied.
    $integrityError = Get-IntegrityHoldError
    if ($integrityError -ne "") {
        Write-Host ""
        Write-Host "master-apply: blocked."
        Write-Host "Reason: $integrityError"
        Write-Host "No files were changed and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }
    $plan = Get-MasterApplyPlan
    $rec = $plan.Recommendation
    Show-MasterApplyPlan -Plan $plan

    if (-not $plan.Ok) {
        Write-Host "master-apply: blocked."
        foreach ($e in $plan.Errors) { Write-Host "Reason: $e" }
        Write-Host "No files were changed and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }
    if (-not $rec.Ok) {
        Write-Host "master-apply: blocked."
        Write-Host "Reason: $($rec.Error)"
        Write-Host "Stop category: Environment/Preflight (no usable captured recommendation) - not a user decision."
        Write-Host "No files were changed and AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }

    $date = (Get-Date).ToString("yyyy-MM-dd")
    Write-Host "This applies the captured Master recommendation as a LOCAL AI_HANDOFF.md transition to:"
    Write-Host "  State: $($rec.Recommendation) / Waiting For: $($rec.WaitingFor)"
    Write-Host "It makes NO git changes and performs NO release action."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; applying without an interactive prompt (local AI_HANDOFF.md edit only)."
    } else {
        $confirm = Read-Host 'Type "yes" to apply this Master recommendation to AI_HANDOFF.md, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            Write-Host "AI_HANDOFF.md was not modified."
            exit 2
        }
    }

    $cur = Get-Content -Encoding UTF8 -Path $HandoffFile
    # v3.20.1: the Master may raise the level, never lower it: a 'standard' proposal keeps
    # whatever the Status section already declares.
    $masterPreset = if ($rec.TaskPreset -eq "critical") { "critical" } else { "" }
    $statusBody = New-HandoffStatusBody -StateValue $rec.Recommendation -WaitingForValue $rec.WaitingFor -UpdatedBy "Master" -UpdatedAt $date -Task $CurrentTask -ProfileValue $rec.ModelProfile -FromLines $cur -TaskPreset $masterPreset
    $lastUpdateBody = @(
        "- Actor: Master (Codex), applied from the captured Master recommendation via master-apply",
        "- Date: $date",
        "- Task: Applied the captured Codex Master recommendation for '$CurrentTask'.",
        "- Recommendation: $($rec.Recommendation)",
        "- Reason: $($rec.Reason)",
        "- Source: $MasterLastName (local, gitignored capture from master-run; not committed)"
    )
    $taskActorsBody = if ($rec.Recommendation -eq "BLOCKED") {
        @(
            "- Implementer: $(if ([string]::IsNullOrWhiteSpace($rec.Implementer)) { 'TBD' } else { $rec.Implementer })",
            "- Reviewer: $(if ([string]::IsNullOrWhiteSpace($rec.Reviewer)) { 'TBD' } else { $rec.Reviewer })"
        )
    } else {
        @(
            "- Implementer: $($rec.Implementer)",
            "- Reviewer: $($rec.Reviewer)"
        )
    }
    switch ($rec.Recommendation) {
        "READY_FOR_IMPLEMENTATION" {
            $nextStepBody = @(
                "- Implementer ($($rec.Implementer)): implement the Master-approved scope. Do not modify",
                "  unrelated files. When finished, update Changed Files and set State: READY_FOR_REVIEW /",
                "  Waiting For: Reviewer."
            )
        }
        "NEEDS_INVESTIGATION" {
            $nextStepBody = @(
                "- Implementer ($($rec.Implementer)): investigate only. Do not modify source files. Report",
                "  findings and evidence, then set State: READY_FOR_REVIEW / Waiting For: Reviewer."
            )
        }
        "PLAN_REQUIRED" {
            $nextStepBody = @(
                "- Implementer ($($rec.Implementer)): write a plan only. Do not modify source files. When",
                "  the plan is ready, set State: PLAN_READY_FOR_REVIEW / Waiting For: Reviewer."
            )
        }
        default {
            $nextStepBody = @(
                "- User: resolve the blocker recorded under Last Update (Reason), then ask the Master",
                "  to re-route the task when ready."
            )
        }
    }

    $r1 = Set-HandoffSectionBody -Lines $cur       -Heading "Status"                -NewBody $statusBody
    $r2 = Set-HandoffSectionBody -Lines $r1.Lines  -Heading "Last Update"           -NewBody $lastUpdateBody
    $r3 = Set-HandoffSectionBody -Lines $r2.Lines  -Heading "Task Actors"           -NewBody $taskActorsBody
    $r4 = Set-HandoffSectionBody -Lines $r3.Lines  -Heading "Next Recommended Step" -NewBody $nextStepBody
    if (-not ($r1.Ok -and $r2.Ok -and $r3.Ok -and $r4.Ok)) {
        $missing = @()
        if (-not $r1.Ok) { $missing += "Status" }
        if (-not $r2.Ok) { $missing += "Last Update" }
        if (-not $r3.Ok) { $missing += "Task Actors" }
        if (-not $r4.Ok) { $missing += "Next Recommended Step" }
        Write-Host "master-apply: blocked."
        Write-Host "Reason: AI_HANDOFF.md is missing required section(s): $([string]::Join(', ', $missing)). The handoff is malformed; not rewriting."
        Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
        Write-Host "AI_HANDOFF.md was not modified."
        Write-Host ""
        exit 1
    }

    Set-Content -Path $HandoffFile -Value ($r4.Lines -join "`n") -Encoding utf8 -ErrorAction Stop

    Write-Host "master-apply: applied (local AI_HANDOFF.md only)."
    Write-Host "AI_HANDOFF.md: State -> $($rec.Recommendation) / Waiting For -> $($rec.WaitingFor)."
    Write-Host ""
    Write-Host "Next step:"
    if ($rec.WaitingFor -eq "Implementer") {
        Write-Host "  - Implementer ($($rec.Implementer)): follow AI_HANDOFF.md Next Recommended Step."
    } else {
        Write-Host "  - User: resolve the blocker recorded in AI_HANDOFF.md."
    }
    # v3.20.2: a quick proposal is the user's decision; master-apply never writes it.
    if ($rec.TaskPreset -eq "quick") {
        $script:Lines = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
        $quickAfter = Get-TaskPresetState
        Write-Host "  - The Master suggests quick: no independent review; the Implementer, then the Verifier, then your commit."
        if ($quickAfter.Required) {
            Write-Host "    It cannot apply: this task touches $([string]::Join(', ', $quickAfter.Reasons)), so it is critical. The level stays $($quickAfter.Display)."
        } else {
            Write-Host "    The level stays $($quickAfter.Display). Only you can set quick; to accept it, run:"
            Write-Host "      .\scripts\handoff.ps1 preset -Set quick"
        }
    }
    Write-Host "  - This command made no git changes (no add/commit/push/tag) and no deploy/db/secrets actions."
    Write-Host "  - AI_HANDOFF.md remains local and gitignored - do not commit it."
    Write-Host ""
}

# --- v3.19.0: the command card ---
#
# The information was all there and nobody could find the five commands that matter: the
# menu listed 17 actions and the usage text 28 commands, several as paragraphs. The card is
# the answer to "what do I type". It is one table, here; the no-command menu and the usage
# text print it, and the test suite holds COMMANDS.md to it. Name is the dispatch entry the
# command runs; Command is what a person types.
$CommandCard = @(
    [ordered]@{ Name = "work";   Command = "work";              Summary = "Show where things stand and your next step." },
    [ordered]@{ Name = "start";  Command = 'start "<request>"'; Summary = "Begin a new task from a plain request." },
    [ordered]@{ Name = "roles";  Command = "roles -Window";     Summary = "Open the roles window: who does what, and any running turn." },
    [ordered]@{ Name = "stop";   Command = "stop";              Summary = "Stop a turn that is running now." },
    [ordered]@{ Name = "doctor"; Command = "doctor";            Summary = "Check that everything is healthy." }
)

# Everything the menu offered before v3.19.0 that is not on the card. Key is what
# Invoke-MenuAction runs; the labels are the menu's own, as they were.
$MenuMoreActions = @(
    [ordered]@{ Key = "next";            Label = "Continue next turn";           Summary = "prepare prompt for the Master/Implementer if needed (next)" },
    [ordered]@{ Key = "status";          Label = "Show status";                  Summary = "show current state and next actor (status)" },
    [ordered]@{ Key = "commit-check";    Label = "Check commit";                 Summary = "verify whether commit is allowed (commit-check)" },
    [ordered]@{ Key = "commit-approved"; Label = "Create approved commit";       Summary = "commit reviewed files after explicit authorization (commit-approved)" },
    [ordered]@{ Key = "cycle";           Label = "Run one handoff cycle";        Summary = "one Implementer turn, then Reviewer handoff prep (cycle)" },
    [ordered]@{ Key = "loop";            Label = "Run bounded loop session";     Summary = "up to MaxTurns automated Implementer turns (loop)" },
    [ordered]@{ Key = "adapters";        Label = "Show adapter status";          Summary = "callable/manual automation status (adapters)" },
    [ordered]@{ Key = "release-check";   Label = "Check authorized release";     Summary = "dry-run release plan (release-check)" },
    [ordered]@{ Key = "sequence-check";  Label = "Check sequence advance";       Summary = "dry-run local sequence advance (sequence-check)" },
    [ordered]@{ Key = "review-check";    Label = "Check Codex review (POC)";     Summary = "dry-run Codex Reviewer plan (review-check)" },
    [ordered]@{ Key = "review-apply";    Label = "Apply captured Codex verdict"; Summary = "apply review-run verdict to AI_HANDOFF.md (review-apply)" },
    [ordered]@{ Key = "master-check";    Label = "Check Codex Master";           Summary = "dry-run Codex Master capture plan (master-check)" },
    [ordered]@{ Key = "master-apply";    Label = "Apply captured Master route";  Summary = "apply master-run recommendation to AI_HANDOFF.md (master-apply)" },
    [ordered]@{ Key = "setup";           Label = "Choose players and Master";    Summary = "reconfigure who holds every role (setup)" }
)

# One place that turns a menu choice into the command's own code path. "roles" is the card's
# roles -Window: it sets -Window and runs Invoke-Roles, exactly as the command line does.
function Invoke-MenuAction {
    param([string]$Key)
    switch ($Key) {
        "work"   { Invoke-Work }
        "start"  {
            $userRequest = Read-Host "Enter your request"
            Invoke-Start -Request $userRequest
        }
        "roles"  {
            $script:Window = $true
            Invoke-Roles
        }
        "stop"   { Invoke-Stop }
        "doctor" { Invoke-Doctor }
        "next"   { Invoke-Next -MenuMode $true }
        "status" { Invoke-Status }
        "commit-check" { Invoke-CommitCheck }
        "commit-approved" {
            $msg = Read-Host "Commit message"
            $auth = Read-Host 'Type I_AUTHORIZE_COMMIT to commit reviewed files'
            $script:Message = $msg
            $script:Authorize = $auth
            Invoke-CommitApproved
        }
        "cycle"          { Invoke-Cycle }
        "loop"           { Invoke-Loop }
        "adapters"       { Invoke-Adapters }
        "release-check"  { Invoke-ReleaseCheck }
        "sequence-check" { Invoke-SequenceCheck }
        "review-check"   { Invoke-ReviewCheck }
        "review-apply"   { Invoke-ReviewApply }
        "master-check"   { Invoke-MasterCheck }
        "master-apply"   { Invoke-MasterApply }
        "setup"          { Invoke-Setup }
    }
}

function Write-InvalidMenuSelection {
    param([string]$Choice)
    Write-Host ""
    Write-Host "Invalid selection: $Choice"
    Write-Host ""
}

function Invoke-MenuMore {
    Write-Host ""
    Write-Host "More actions:"
    Write-Host ""
    for ($i = 0; $i -lt $MenuMoreActions.Count; $i++) {
        $entry = $MenuMoreActions[$i]
        Write-Host ("{0}. {1,-30} - {2}" -f ($i + 1), $entry.Label, $entry.Summary)
    }
    $backNumber = $MenuMoreActions.Count + 1
    $exitNumber = $MenuMoreActions.Count + 2
    Write-Host "$backNumber. Back to the five"
    Write-Host "$exitNumber. Exit"
    Write-Host ""
    $choice = ([string](Read-Host "Select")).Trim()
    $number = 0
    if (-not [int]::TryParse($choice, [ref]$number)) { Write-InvalidMenuSelection -Choice $choice; return }
    if ($number -ge 1 -and $number -le $MenuMoreActions.Count) { Invoke-MenuAction -Key $MenuMoreActions[$number - 1].Key; return }
    if ($number -eq $backNumber) { Invoke-Menu; return }
    if ($number -eq $exitNumber) { return }
    Write-InvalidMenuSelection -Choice $choice
}

function Invoke-Menu {
    Write-Host ""
    Write-Host "State:  $State"
    Write-Host "Waiting For: $WaitingFor"
    Write-Host "Task:   $CurrentTask"
    Write-Host "Roles:  Master=$($Binding.Master), Reviewer=$($Binding.Reviewer), Implementer=$($Binding.Implementer)"
    Write-Host ""
    Write-Host "Use this menu for local workflow actions."
    Write-Host "For questions, planning, or decisions, continue chatting with the Master."
    Write-Host ""
    for ($i = 0; $i -lt $CommandCard.Count; $i++) {
        Write-Host ("{0}. {1,-20} - {2}" -f ($i + 1), $CommandCard[$i].Command, $CommandCard[$i].Summary)
    }
    $moreNumber = $CommandCard.Count + 1
    $exitNumber = $CommandCard.Count + 2
    Write-Host "$moreNumber. More..."
    Write-Host "$exitNumber. Exit"
    Write-Host ""
    $choice = ([string](Read-Host "Select")).Trim()
    $number = 0
    if (-not [int]::TryParse($choice, [ref]$number)) { Write-InvalidMenuSelection -Choice $choice; return }
    if ($number -ge 1 -and $number -le $CommandCard.Count) { Invoke-MenuAction -Key $CommandCard[$number - 1].Name; return }
    if ($number -eq $moreNumber) { Invoke-MenuMore; return }
    if ($number -eq $exitNumber) { return }
    Write-InvalidMenuSelection -Choice $choice
}

# No-op / no-progress classifier for automated Implementer turns (v2.6.0).
# Called only after a clean (exit 0) Claude Code turn. Compares the pre-turn and
# post-turn handoff state and the working tree to decide whether the turn advanced
# the task. Reuses Get-WorkingTreeState, which already excludes local handoff
# artifacts, so only real source changes count as progress.
#   progressed - the handoff state changed (any legitimate transition, e.g.
#                READY_FOR_REVIEW, QUESTION_FOR_MASTER, BLOCKED). Route normally.
#   incomplete - state unchanged but non-exempt source files changed (edits made,
#                handoff not transitioned), or git could not be read. Fail closed.
#   noop       - state unchanged and no non-exempt source change. No progress at all.
function Get-TurnProgress {
    param([string]$PreState, [string]$PostState)
    if ($PostState -ne $PreState) {
        return @{ Kind = "progressed"; SourceChanged = $false; TreeOk = $true }
    }
    $tree = Get-WorkingTreeState
    if (-not $tree.Ok) {
        return @{ Kind = "incomplete"; SourceChanged = $false; TreeOk = $false }
    }
    if ($tree.Files.Count -gt 0) {
        return @{ Kind = "incomplete"; SourceChanged = $true; TreeOk = $true }
    }
    return @{ Kind = "noop"; SourceChanged = $false; TreeOk = $true }
}

# A NEEDS_INVESTIGATION Implementer turn may update only local handoff artifacts.
# The preflight requires a clean non-local tree, so any post-turn source change was
# created by the automated investigation and is a protocol violation even when the
# handoff state advanced successfully.
function Get-InvestigationSourceBoundary {
    param([string]$PreState)
    if ($PreState -ne "NEEDS_INVESTIGATION") {
        return @{ Ok = $true; Applies = $false; TreeOk = $true; Files = @() }
    }
    $tree = Get-WorkingTreeState
    if (-not $tree.Ok) {
        return @{ Ok = $false; Applies = $true; TreeOk = $false; Files = @() }
    }
    return @{ Ok = ($tree.Files.Count -eq 0); Applies = $true; TreeOk = $true; Files = @($tree.Files) }
}

function Write-InvestigationSourceBoundaryFailure {
    param([string]$CommandLabel, [hashtable]$Boundary)
    Write-Host ""
    Write-Host "${CommandLabel}: blocked - read-only investigation modified source files."
    if ($Boundary.TreeOk) {
        Write-Host "Changed files (local handoff artifacts excluded):"
        foreach ($f in $Boundary.Files) { Write-Host "  $f" }
    } else {
        Write-Host "Could not determine the post-investigation Git working tree state."
    }
    Write-Host "Stop category: Protocol Repair - NEEDS_INVESTIGATION must remain source-read-only."
    Write-Host "Next step: inspect and revert or review the unexpected source edits before continuing."
    Write-Host "No commit, push, tag, deploy, database, or secret action was run."
}

function Write-PartialProgressRepairGuidance {
    param(
        [string]$CommandLabel,
        [hashtable]$Progress,
        [string]$StateText,
        [string]$Reason
    )

    if ($Progress.Kind -ne "incomplete") { return }
    Write-Host ""
    Write-Host "${CommandLabel}: partial progress detected after $Reason."
    Write-Host "State:       $StateText"
    if ($Progress.TreeOk) {
        Write-Host "Changed:     non-exempt source files were modified, but AI_HANDOFF.md did not transition."
    } else {
        Write-Host "Changed:     could not read the git working tree to confirm the exact source changes."
    }
    Write-Host "Stop category: Protocol Repair - do not treat this as success or commit yet."
    Write-Host "Next step:   Open Codex as Reviewer/repair, inspect git diff and AI_HANDOFF.md, then approve, block, or repair the handoff state."
}

# When an already-scoped Reviewer correction changes its approved files but the
# Claude process is interrupted before updating AI_HANDOFF.md, move only the local
# handoff to READY_FOR_REVIEW. This is not an approval: the independent Reviewer
# must still inspect the exact diff and verification evidence.
function Invoke-InterruptedCorrectionRecovery {
    param([string]$Reason, [int]$ExitCode)

    $date = (Get-Date).ToString("yyyy-MM-dd")
    $cur = Get-Content -Encoding UTF8 -Path $HandoffFile
    $statusBody = New-HandoffStatusBody -StateValue "READY_FOR_REVIEW" -WaitingForValue "Reviewer" -UpdatedBy "Automation Recovery" -UpdatedAt $date -Task $CurrentTask -ProfileValue $HandoffModelProfile -FromLines $cur
    $lastUpdateBody = @(
        "- Actor: Automation Recovery after interrupted Claude correction",
        "- Date: $date",
        "- Task: Preserved the Reviewer's existing correction scope after $Reason.",
        "- Claude Exit Code: $ExitCode",
        "- Evidence: the approved Changed Files set matches git status exactly and those files changed during this correction turn.",
        "- Verification: not attested here; the independent Reviewer must verify the diff and tests."
    )
    $nextStepBody = @(
        "- Reviewer (Codex): independently review the corrected Changed Files, run safe verification,",
        "  and approve or return focused changes. Do not rely on Automation Recovery as technical approval."
    )

    $r1 = Set-HandoffSectionBody -Lines $cur      -Heading "Status"                -NewBody $statusBody
    $r2 = Set-HandoffSectionBody -Lines $r1.Lines -Heading "Last Update"           -NewBody $lastUpdateBody
    $r3 = Set-HandoffSectionBody -Lines $r2.Lines -Heading "Next Recommended Step" -NewBody $nextStepBody
    if (-not ($r1.Ok -and $r2.Ok -and $r3.Ok)) {
        Write-Host "Automation recovery blocked: AI_HANDOFF.md is missing a required section."
        Write-Host "AI_HANDOFF.md was not modified."
        return $false
    }

    Set-Content -Path $HandoffFile -Value ($r3.Lines -join "`n") -Encoding utf8 -ErrorAction Stop
    Write-Host "Automation recovery: interrupted Reviewer correction moved to READY_FOR_REVIEW."
    Write-Host "Safety: exact Changed Files scope only; this is not approval and no Git mutation or commit was run."
    return $true
}

# --- v3.20.2: after an Implementer turn on a quick task ---
#
# A quick task has no Reviewer. When an implementation turn (READY_FOR_IMPLEMENTATION) ends
# through the harness at READY_FOR_REVIEW, or at IMPLEMENTED as IMPLEMENTER.md asks for a
# quick task, the Verifier runs at once on the bytes the turn left, and the task ends at
# IMPLEMENTED / Waiting For: User. Whatever the Verifier says, nothing is committed here: the
# commit needs its PASS for these bytes and the user's token. Returns whether it applied.
# v3.20.2 (review fix): the boundary of an Implementer turn. An agent turn cannot change the
# task's level or its authorization, and cannot reach a state only a Reviewer or the user may
# set:
#  - The Task Preset and Authorized Operations lines it changed are put back verbatim. The one
#    change kept is a raise to critical with the authorization untouched.
#  - The effective level after the turn is never lower than before it (quick < standard <
#    critical), whichever line the turn edited: a lower one gets the old level written.
#  - The state must be one an Implementer may set: unchanged, READY_FOR_REVIEW,
#    PLAN_READY_FOR_REVIEW, QUESTION_FOR_MASTER, RE_GATE_REQUESTED, BLOCKED or WAITING_FOR_USER,
#    or IMPLEMENTED / Waiting For: User when the task was quick before the turn and still is.
#    Anything else (REVIEW_DONE above all) becomes READY_FOR_REVIEW / Waiting For: Reviewer.
# It runs after every Implementer turn that cycle, run-next and loop start. Returns whether it
# changed anything.
$ImplementerEndStates = @("READY_FOR_REVIEW", "PLAN_READY_FOR_REVIEW", "QUESTION_FOR_MASTER", "QUESTION_FOR_CODEX", "RE_GATE_REQUESTED", "BLOCKED", "WAITING_FOR_USER")

function Get-CarriedStatusLines {
    param([string[]]$FromLines = $Lines)
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($line in (Get-SectionLines -Lines $FromLines -Heading "Status")) {
        if ($line -match $StatusCarriedLinePattern) { $found.Add($line.TrimEnd()) }
    }
    # Callers wrap the result in @().
    return $found.ToArray()
}

function Get-TaskPresetRank {
    param([string]$Level)
    switch ($Level) { "quick" { return 0 } "standard" { return 1 } "critical" { return 2 } }
    return -1
}

function Restore-AgentTurnBoundary {
    param([string]$CommandLabel, [string]$PreState, [string]$PreWaitingFor, [string[]]$PreCarried = @(), [string]$PreEffective, [string[]]$PreStatus = $null, [string]$QuickHold = "")
    # v3.20.2 (review fix): a document it cannot check or repair is a failure, not "nothing to do".
    if (-not (Test-Path -LiteralPath $HandoffFile)) { throw "AI_HANDOFF.md is missing after the turn" }
    Clear-ReadOnlyAttribute -Path $HandoffFile
    $cur = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $reasons = [System.Collections.Generic.List[string]]::new()
    # v3.20.2 (review fix): a second '## Status' (or a second copy of any section the gates read)
    # is not repaired line by line: the Status from before the turn is put back whole, and every
    # extra copy of those sections is removed.
    if ((Get-HandoffStructureError -FromLines $cur) -ne "" -and $null -ne $PreStatus) {
        $rebuilt = [System.Collections.Generic.List[string]]::new()
        $seenSections = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $skipping = $false
        foreach ($line in $cur) {
            if ($line -match '^##\s') {
                $skipping = $false
                $name = $line.TrimEnd().Substring(2).Trim()
                if ($HandoffSingleSections -icontains $name) {
                    if (-not $seenSections.Add($name)) { $skipping = $true; continue }
                    if ($name -ieq "Status") {
                        $rebuilt.Add("## Status")
                        foreach ($pre in @($PreStatus)) { $rebuilt.Add([string]$pre) }
                        $skipping = $true
                        continue
                    }
                }
            }
            if ($skipping) { continue }
            $rebuilt.Add($line)
        }
        $cur = $rebuilt.ToArray()
        Set-Content -Path $HandoffFile -Value ($cur -join "`n") -Encoding utf8 -ErrorAction Stop
        $reasons.Add("the turn wrote a second copy of a section the gates read; the Status from before the turn was put back and the extra sections were removed")
    }
    if (@(Get-SectionLines -Lines $cur -Heading "Status").Count -eq 0) { throw "AI_HANDOFF.md has no Status section after the turn" }
    $preCarriedLines = @($PreCarried | Where-Object { -not [string]::IsNullOrEmpty($_) })
    $postCarried = @(Get-CarriedStatusLines -FromLines $cur)
    $carried = $postCarried
    if (($preCarriedLines -join "`n") -cne ($postCarried -join "`n")) {
        $preAuth = @($preCarriedLines | Where-Object { $_ -match '^- Authorized Operations:' })
        $postAuth = @($postCarried | Where-Object { $_ -match '^- Authorized Operations:' })
        $preHold = @($preCarriedLines | Where-Object { $_ -match '^- Quick Hold:' })
        $postHold = @($postCarried | Where-Object { $_ -match '^- Quick Hold:' })
        $postDeclaration = Get-TaskPresetDeclaration -FromLines $cur
        $raiseOnly = (($preAuth -join "`n") -ceq ($postAuth -join "`n")) -and (($preHold -join "`n") -ceq ($postHold -join "`n")) -and $postDeclaration.Ok -and $postDeclaration.Declared -and $postDeclaration.Value -eq "critical"
        if (-not $raiseOnly) {
            $carried = $preCarriedLines
            $reasons.Add("the Task Preset, Authorized Operations or Quick Hold lines changed during the turn; the lines from before it were put back")
        }
    }
    # v3.20.2 (review fix): the turn changed a file the Verifier runs that git does not show
    # (node_modules, an .npmrc); the task is no longer quick until the user sets quick again.
    if ($QuickHold -ne "") {
        $carried = @(@($carried) | Where-Object { $_ -notmatch '^- Quick Hold:' }) + @("- Quick Hold: $QuickHold")
        $holdWhy = if ($QuickHold.StartsWith($QuickHoldPrefix)) { "that is what the Verifier runs and git does not show" } else { "so nothing proves the files the Verifier runs are as they were" }
        $reasons.Add("$QuickHold; $holdWhy, and the task is no longer quick. Reinstall the dependencies yourself (npm ci), check the change, then set quick again: .\scripts\handoff.ps1 preset -Set quick")
    }
    # The level these lines give with the tree the turn left, never below the level before.
    $probe = [System.Collections.Generic.List[string]]::new()
    $inStatus = $false
    foreach ($line in $cur) {
        if ($line.TrimEnd() -eq "## Status") { $probe.Add($line); foreach ($c in @($carried)) { $probe.Add([string]$c) }; $inStatus = $true; continue }
        if ($inStatus -and $line -match "^##\s") { $inStatus = $false }
        if ($inStatus -and $line -match $StatusCarriedLinePattern) { continue }
        $probe.Add($line)
    }
    $after = Get-TaskPresetState -FromLines $probe.ToArray()
    $afterEffective = if ($after.Ok) { $after.Effective } else { "invalid" }
    if ((Get-TaskPresetRank $PreEffective) -gt 0 -and $after.Ok -and (Get-TaskPresetRank $afterEffective) -lt (Get-TaskPresetRank $PreEffective)) {
        $carried = @(@($carried) | Where-Object { $_ -notmatch '^- Task Preset:' }) + @("- Task Preset: $PreEffective")
        $reasons.Add("the level would have dropped from $PreEffective to $afterEffective; it stays $PreEffective")
        $afterEffective = $PreEffective
    }
    $postStatus = Read-HandoffState -Lines $cur
    $newState = $postStatus.State
    $newWaitingFor = $postStatus.WaitingFor
    $unchanged = ($postStatus.State -eq $PreState -and $postStatus.WaitingFor -eq $PreWaitingFor)
    $quickEnd = ($postStatus.State -eq "IMPLEMENTED" -and $postStatus.WaitingFor -eq "User" -and $PreEffective -eq "quick" -and $afterEffective -eq "quick")
    if (-not $unchanged -and -not $quickEnd -and ($ImplementerEndStates -notcontains $postStatus.State)) {
        $reasons.Add("an Implementer turn may not end at $($postStatus.State) / Waiting For: $($postStatus.WaitingFor)")
        $newState = "READY_FOR_REVIEW"; $newWaitingFor = "Reviewer"
    }
    if ($reasons.Count -eq 0) { return $false }
    $date = (Get-Date).ToString("yyyy-MM-dd")
    $statusBody = New-HandoffStatusBody -StateValue $newState -WaitingForValue $newWaitingFor -UpdatedBy "Automation ($CommandLabel; boundary of the agent turn)" -UpdatedAt $date -Task $postStatus.CurrentTask -ProfileValue $postStatus.ModelProfile -FromLines $cur -RestoreCarriedLines @($carried)
    $restored = Set-HandoffSectionBody -Lines $cur -Heading "Status" -NewBody $statusBody
    if (-not $restored.Ok) { throw "the Status section of AI_HANDOFF.md could not be rewritten" }
    Set-Content -Path $HandoffFile -Value ($restored.Lines -join "`n") -Encoding utf8 -ErrorAction Stop
    Write-Host ""
    Write-Host "${CommandLabel}: BOUNDARY - the agent turn changed what only the user or a Reviewer may change."
    foreach ($reason in $reasons) { Write-Host "  - $reason" }
    Write-Host "  Before the turn: $PreState / Waiting For: $PreWaitingFor; $(if ($preCarriedLines.Count -gt 0) { $preCarriedLines -join ' | ' } else { 'no level line (standard)' })"
    Write-Host "  Now:             $newState / Waiting For: $newWaitingFor; $(if (@($carried).Count -gt 0) { @($carried) -join ' | ' } else { 'no level line (standard)' })"
    Write-Host "  Only the user sets the level: .\scripts\handoff.ps1 preset -Set <standard|critical|quick>"
    # v3.20.2 (review fix): read the repaired file back; if it still is not a document and a
    # state an Implementer may leave, stop here rather than go on with it.
    $check = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $checkError = Get-HandoffStructureError -FromLines $check
    $checkStatus = Read-HandoffState -Lines $check
    $checkPreset = Get-TaskPresetState -FromLines $check
    $checkQuickEnd = ($checkStatus.State -eq "IMPLEMENTED" -and $checkStatus.WaitingFor -eq "User" -and $PreEffective -eq "quick" -and $checkPreset.Ok -and $checkPreset.Effective -eq "quick")
    $checkAllowed = (($checkStatus.State -eq $PreState -and $checkStatus.WaitingFor -eq $PreWaitingFor) -or $checkQuickEnd -or ($ImplementerEndStates -contains $checkStatus.State))
    if ($checkError -ne "" -or -not $checkAllowed) {
        [void](Write-IntegrityHold -Reason "${BoundaryHoldPrefix}: AI_HANDOFF.md could not be repaired after the $CommandLabel turn" -CommandLabel $CommandLabel)
        Write-Host ""
        Write-Host "${CommandLabel}: BOUNDARY FAILURE - AI_HANDOFF.md still is not a state an Implementer turn may leave after the repair ($(if ($checkError -ne '') { $checkError } else { "$($checkStatus.State) / Waiting For: $($checkStatus.WaitingFor)" }))."
        Write-Host "Stop category: Protocol Repair - correct AI_HANDOFF.md by hand before any other command."
        Write-Host ""
        exit 6
    }
    return $true
}

# --- v3.20.2 (review fix): the files the Verifier runs that git does not see ---
#
# A quick task's proof is the Verifier's PASS, and npm runs code git never shows: everything
# under node_modules (the .bin shims above all) and every .npmrc, ignored or not. An Implementer
# turn that replaced node_modules/.bin/vitest.cmd with a stub, or added an ignored .npmrc, made
# the checks pass with no change in any snapshot. So before an Implementer turn on a task that
# is quick, and again right after it, these files are hashed (SHA-256 of the bytes, never a
# time or a size): every file under every node_modules folder at any depth, except the cache
# folders tools rewrite on their own (node_modules/.cache and node_modules/.vite); every
# .npmrc, .yarnrc, .yarnrc.yml and .pnpmrc in the project; the user's ~/.npmrc; and npm's
# global npmrc in its default place. .git is not walked, and a linked folder is recorded by
# its target, not followed. Any difference writes a Quick Hold for the first path that differs.
$VerificationInputConfigNames = @(".npmrc", ".yarnrc", ".yarnrc.yml", ".pnpmrc")
$VerificationInputSkippedCaches = @(".cache", ".vite")

function Get-VerificationInputHash {
    param([object]$Sha, [string]$Path)
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try { return [System.BitConverter]::ToString($Sha.ComputeHash($stream)).Replace('-', '') } finally { $stream.Dispose() }
    } catch { return "UNREADABLE" }
}

# A link's target as written (Text) and as a full path (Full, "" when it cannot be read).
function Resolve-VerificationInputLink {
    param([string]$Path)
    $plain = if ($Path.StartsWith('\\?\')) { $Path.Substring(4) } else { $Path }
    $text = ""
    try {
        $item = Get-Item -LiteralPath $plain -Force -ErrorAction Stop
        $text = [string](@($item.Target) | Select-Object -First 1)
    } catch { return @{ Text = "unreadable"; Full = "" } }
    if ([string]::IsNullOrEmpty($text)) { return @{ Text = "unreadable"; Full = "" } }
    $full = ""
    try {
        $candidate = $text
        foreach ($longForm in @('\\?\', '\??\')) { if ($candidate.StartsWith($longForm)) { $candidate = $candidate.Substring(4) } }
        if (-not [System.IO.Path]::IsPathRooted($candidate)) { $candidate = Join-Path (Split-Path -Parent $plain) $candidate }
        $full = [System.IO.Path]::GetFullPath($candidate).TrimEnd('\', '/')
    } catch { $full = "" }
    return @{ Text = $text; Full = $full }
}

function Get-VerificationInputFingerprint {
    param([string]$Root = (Get-Location).Path)
    $map = [System.Collections.Generic.SortedDictionary[string,string]]::new([System.StringComparer]::Ordinal)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $plainRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
        $onWindows = ($env:OS -eq "Windows_NT")
        $start = $plainRoot
        # Deep node_modules paths pass the old 260-character limit; the long-path form reads them.
        if ($onWindows -and -not $start.StartsWith('\\')) { $start = '\\?\' + $start }
        # v3.20.2 (review fix): a link in scope whose target is inside the project is walked,
        # once per real folder (a link back to a folder already walked is not followed again).
        $pathComparer = if ($onWindows) { [System.StringComparer]::OrdinalIgnoreCase } else { [System.StringComparer]::Ordinal }
        $pathComparison = if ($onWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
        $visited = [System.Collections.Generic.HashSet[string]]::new($pathComparer)
        [void]$visited.Add($plainRoot)
        $stack = [System.Collections.Generic.Stack[object]]::new()
        $stack.Push([object[]]@($start, "", $false))
        while ($stack.Count -gt 0) {
            $item = $stack.Pop()
            $dir = [string]$item[0]; $rel = [string]$item[1]; $inModules = [bool]$item[2]
            $prefix = if ($rel -eq "") { "" } else { "$rel/" }
            try {
                $files = [System.IO.Directory]::GetFiles($dir)
                $dirs = [System.IO.Directory]::GetDirectories($dir)
            } catch {
                if ($inModules) { $map[$prefix] = "UNREADABLE-FOLDER" }
                continue
            }
            foreach ($file in $files) {
                $name = [System.IO.Path]::GetFileName($file)
                if ($inModules -or ($VerificationInputConfigNames -icontains $name)) { $map[$prefix + $name] = Get-VerificationInputHash -Sha $sha -Path $file }
            }
            # The folder's name as reached (through a link, the link's name).
            $here = if ($rel -eq "") { "" } else { $rel.Substring($rel.LastIndexOf('/') + 1) }
            foreach ($sub in $dirs) {
                $name = [System.IO.Path]::GetFileName($sub)
                if ($name -ieq ".git") { continue }
                if ($inModules -and $here -ieq "node_modules" -and ($VerificationInputSkippedCaches -icontains $name)) { continue }
                $subInModules = ($inModules -or $name -ieq "node_modules")
                $attributes = [System.IO.FileAttributes]::Normal
                try { $attributes = [System.IO.File]::GetAttributes($sub) } catch { }
                if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    if ($subInModules) {
                        $link = Resolve-VerificationInputLink -Path $sub
                        $map["$prefix$name/"] = "LINK " + $link.Text
                        # v3.20.2 (review fix): a link to the project folder itself or to a folder
                        # that holds the link loops back into the project; files reached that way
                        # (a .bin at the root) would escape the walk, so it is a hold by itself.
                        $subPlain = if ($sub.StartsWith('\\?\')) { $sub.Substring(4) } else { $sub }
                        $loops = ($link.Full -ne "" -and (($link.Full.Equals($plainRoot, $pathComparison)) -or $subPlain.StartsWith($link.Full + [System.IO.Path]::DirectorySeparatorChar, $pathComparison)))
                        if ($loops) { $map["$prefix$name/"] = "LOOP " + $link.Text; continue }
                        $inside = ($link.Full -ne "" -and $link.Full.StartsWith($plainRoot + [System.IO.Path]::DirectorySeparatorChar, $pathComparison))
                        if ($inside -and [System.IO.Directory]::Exists($link.Full) -and $visited.Add($link.Full)) {
                            $next = if ($onWindows) { '\\?\' + $link.Full } else { $link.Full }
                            $stack.Push([object[]]@($next, "$prefix$name", $true))
                        }
                    }
                    continue
                }
                $stack.Push([object[]]@($sub, "$prefix$name", $subInModules))
            }
        }
        $outside = [ordered]@{}
        $homeDir = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
        if ($homeDir) { $outside["~/.npmrc"] = Join-Path $homeDir ".npmrc" }
        if ($env:OS -eq "Windows_NT") {
            if ($env:APPDATA) { $outside["<npm global>/etc/npmrc"] = Join-Path $env:APPDATA "npm\etc\npmrc" }
        } else {
            $outside["/usr/local/etc/npmrc"] = "/usr/local/etc/npmrc"
            $outside["/etc/npmrc"] = "/etc/npmrc"
        }
        foreach ($label in @($outside.Keys)) {
            if (Test-Path -LiteralPath $outside[$label] -PathType Leaf) { $map[$label] = Get-VerificationInputHash -Sha $sha -Path $outside[$label] }
        }
    } finally {
        $sha.Dispose()
    }
    # One object, not its entries.
    return ,$map
}

# The first path, in ordinal order, whose hash differs (added, removed or changed); "" if none.
function Get-VerificationInputChange {
    param([object]$Before, [object]$After)
    $keys = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($k in @($Before.Keys)) { [void]$keys.Add([string]$k) }
    foreach ($k in @($After.Keys)) { [void]$keys.Add([string]$k) }
    foreach ($k in $keys) {
        $b = if ($Before.ContainsKey($k)) { [string]$Before[$k] } else { $null }
        $a = if ($After.ContainsKey($k)) { [string]$After[$k] } else { $null }
        if ($b -cne $a) { return $k }
    }
    return ""
}

# The hold text for an Implementer turn, or "" when the task was not quick before it ($null
# fingerprint) or the turn changed none of these files.
function Get-QuickHoldAfterTurn {
    param([object]$Before)
    if ($null -eq $Before) { return "" }
    $after = Get-VerificationInputFingerprint
    foreach ($key in @($after.Keys)) {
        if (([string]$after[$key]).StartsWith("LOOP ")) { return "a node_modules link loops back into the project: $key" }
    }
    $changed = Get-VerificationInputChange -Before $Before -After $after
    if ($changed -eq "") { return "" }
    return "$QuickHoldPrefix$changed"
}

# v3.20.2 (review fix): everything the harness does after an Implementer turn, each step in
# its own try and each one reporting success, so a step that fails cannot skip the ones after
# it. The protocol restore (with .git and the hold files), the Verifier record, the
# fingerprint of what the Verifier runs and the Status repair all run. A failed restore, a
# changed .git, a record that could not be cleared, a Status that could not be repaired or
# processes that could not be held in a job object is an integrity hold (every level); a quick
# turn whose files could not be fingerprinted gets a Quick Hold. Either stops the command.
function Complete-ImplementerTurnBoundary {
    param([string]$CommandLabel, [System.Collections.IDictionary]$Snapshot, [string]$PreState, [string]$PreWaitingFor, [string[]]$PreCarried = @(), [string]$PreEffective, [string[]]$PreStatus = $null, [object]$PreInputs = $null)
    $integrity = [System.Collections.Generic.List[string]]::new()
    $dependency = [System.Collections.Generic.List[string]]::new()
    $restored = @()
    Stop-SurvivingTurnProcess
    try {
        if ($env:HANDOFF_TEST_BOUNDARY_FAIL -eq "restore") { throw "HANDOFF_TEST_BOUNDARY_FAIL: the restore was made to fail" }
        $restored = @(Restore-ProtocolSnapshot -Snapshot $Snapshot -Owned @("AI_HANDOFF.md") -CommandLabel $CommandLabel -TurnLabel "Implementer")
    } catch { $integrity.Add("the protocol files could not be put back ($($_.Exception.Message))") }
    foreach ($bad in @(@($restored) | Where-Object { $_ -match 'COULD NOT BE PUT BACK|INTEGRITY FAILURE' })) { $integrity.Add("a protocol file could not be put back: $bad") }
    try {
        if (-not (Remove-VerifyRecord)) { $integrity.Add("$VerifyRecordName could not be removed after the turn") }
    } catch { $integrity.Add("$VerifyRecordName could not be removed after the turn ($($_.Exception.Message))") }
    if ([string]$script:TurnContainment -ne "") { $integrity.Add([string]$script:TurnContainment) }
    if ($null -ne $PreInputs -and [string]$script:TurnUncontained -ne "") { $dependency.Add([string]$script:TurnUncontained) }
    $quickHold = ""
    try { $quickHold = Get-QuickHoldAfterTurn -Before $PreInputs } catch { $dependency.Add("the files the Verifier runs could not be fingerprinted ($($_.Exception.Message))") }
    if ($integrity.Count -gt 0) { $quickHold = "${BoundaryHoldPrefix}: $($integrity[0])" }
    elseif ($dependency.Count -gt 0) { $quickHold = "${BoundaryHoldPrefix}: $($dependency[0])" }
    try {
        [void](Restore-AgentTurnBoundary -CommandLabel $CommandLabel -PreState $PreState -PreWaitingFor $PreWaitingFor -PreCarried $PreCarried -PreEffective $PreEffective -PreStatus $PreStatus -QuickHold $quickHold)
    } catch { $integrity.Add("the Status could not be checked or repaired ($($_.Exception.Message))") }
    if ($integrity.Count -eq 0 -and $dependency.Count -eq 0) { return }
    $recorded = $true
    if ($integrity.Count -gt 0) {
        $recorded = Write-IntegrityHold -Reason "${BoundaryHoldPrefix} after the $CommandLabel turn: $($integrity[0])" -CommandLabel $CommandLabel
    }
    Write-Host ""
    Write-Host "${CommandLabel}: BOUNDARY FAILURE - the harness could not finish the boundary of the Implementer turn:"
    foreach ($failure in @($integrity) + @($dependency)) { Write-Host "  - $failure" }
    if ($integrity.Count -gt 0) {
        Write-Host "An integrity hold was written: review-apply, master-apply and every commit and release gate refuse, at any level, until you run the typed .\scripts\handoff.ps1 integrity-clear."
        if (-not $recorded) { Write-Host "${CommandLabel}: FATAL - the integrity hold could not be written everywhere (see above)." }
    } else {
        Write-Host "A Quick Hold was written to the Status: the task is not quick until you clear it with the typed .\scripts\handoff.ps1 preset -Set quick."
    }
    Write-Host "Stop category: Protocol Repair - check the files named above by hand before any other command."
    Write-Host ""
    exit 6
}

function Invoke-QuickAfterImplementerTurn {
    param([string]$CommandLabel, [string]$PreState, [string]$PreEffective = "")
    if ($PreState -ne "READY_FOR_IMPLEMENTATION") { return $false }
    # v3.20.2 (review fix): only a task that was quick before the turn started takes this path.
    if ($PreEffective -ne "quick") { return $false }
    $script:Lines = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $quickStatus = Read-HandoffState -Lines $script:Lines
    $reviewerTool = Resolve-Actor -Role "Reviewer" -Binding $Binding
    $atReview = ($quickStatus.State -eq "READY_FOR_REVIEW") -and ($quickStatus.WaitingFor -eq "Reviewer" -or $quickStatus.WaitingFor -eq $reviewerTool)
    $atImplemented = ($quickStatus.State -eq "IMPLEMENTED") -and ($quickStatus.WaitingFor -eq "User")
    if (-not ($atReview -or $atImplemented)) { return $false }
    $quickPreset = Get-TaskPresetState -FromLines $script:Lines
    if (-not $quickPreset.Ok -or $quickPreset.Effective -ne "quick") {
        if ($quickPreset.Ok -and $quickPreset.QuickOverCap) {
            Write-Host "Task Preset: $($quickPreset.Display): it goes to a normal review."
        }
        return $false
    }
    Write-Host ""
    Write-Host "Task Preset:  $QuickDisplay"
    Write-Host "Quick task: running the Verifier on the files this turn left (no Reviewer runs)..."
    $script:CurrentTask = $quickStatus.CurrentTask
    $quickVerification = Invoke-Verifier -WrittenBy "handoff.ps1 verify" -CheckNames $VerifierCheckOrder -Purpose "the quick task"
    if (-not $quickVerification.Ok) { Write-Host "Verifier: not run - $($quickVerification.Error)" }
    if ($atReview) {
        $date = (Get-Date).ToString("yyyy-MM-dd")
        $cur = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
        $statusBody = New-HandoffStatusBody -StateValue "IMPLEMENTED" -WaitingForValue "User" -UpdatedBy "Automation ($CommandLabel, quick: the Verifier ran after the Implementer turn)" -UpdatedAt $date -Task $quickStatus.CurrentTask -ProfileValue $quickStatus.ModelProfile -FromLines $cur
        $quickResult = Set-HandoffSectionBody -Lines $cur -Heading "Status" -NewBody $statusBody
        if (-not $quickResult.Ok) {
            Write-Host "${CommandLabel}: AI_HANDOFF.md has no '## Status' section; the quick task was left at READY_FOR_REVIEW."
            return $false
        }
        Set-Content -Path $HandoffFile -Value ($quickResult.Lines -join "`n") -Encoding utf8 -ErrorAction Stop
    }
    $script:Lines = @(Get-Content -Encoding UTF8 -Path $HandoffFile)
    $quickFresh = Read-HandoffState -Lines $script:Lines
    $script:State = $quickFresh.State
    $script:WaitingFor = $quickFresh.WaitingFor
    $script:CurrentTask = $quickFresh.CurrentTask
    $quickLine = "Verifier: UNREADABLE - $VerifyRecordName is not a valid Verifier record. Run: handoff.ps1 verify"
    try { $quickLine = Get-VerifierLine } catch { }
    Write-Host $quickLine
    Write-Host "State:        IMPLEMENTED / Waiting For: User"
    if ((Get-VerifyRecordStatus).Status -eq "pass") {
        Write-Host "Next:         you are the reviewer. Read the diff (git diff), then: .\scripts\handoff.ps1 commit-check"
    } else {
        Write-Host "Next:         the commit is refused until the Verifier passes on these bytes. Fix the failure, then: .\scripts\handoff.ps1 verify"
    }
    Write-Host "              For an independent review instead: .\scripts\handoff.ps1 preset -Set standard"
    Write-Host (Get-StopCategoryLine -ForState "IMPLEMENTED" -ActorTool "User")
    return $true
}

function Invoke-Cycle {
    param([string]$CommandLabel = "cycle")

    $implementerTool = $Binding.Implementer
    $turnAdapter = Resolve-TurnAdapter -ForState $State -Role "Implementer" -Tool $implementerTool

    # Only the verified Claude Implementer states are eligible.
    $automatedImplementerStates = @("READY_FOR_IMPLEMENTATION", "NEEDS_INVESTIGATION")
    if ($automatedImplementerStates -notcontains $State) {
        Write-Host ""
        Write-Host "${CommandLabel}: blocked."
        Write-Host "State:       $State"
        Write-Host "Waiting For: $WaitingFor"
        $entry = $ActionMap[$State]
        $role  = if ($entry) { $entry.Role } else { "" }
        if ($State -eq "PLAN_REQUIRED") {
            Write-Host "Reason:      $($turnAdapter.Reason)"
            Write-Host "Stop category: $($turnAdapter.StopCategory) (automation limitation) - not a user decision."
            Write-Host "Next step:   Run 'handoff.ps1 next' then paste the prompt into the Implementer."
        } elseif ($role -eq "Master" -or $role -eq "Reviewer") {
            $t = Resolve-Actor -Role $role -Binding $Binding
            $blockedAdapter = Resolve-TurnAdapter -ForState $State -Role $role -Tool $t
            Write-Host "Reason:      $($blockedAdapter.Reason)"
            Write-Host "Stop category: $($blockedAdapter.StopCategory) ($t has no callable adapter) - not a user decision."
            Write-Host "Next step:   Run 'handoff.ps1 next' then paste the prompt into $t."
        } elseif ($role -eq "User") {
            Write-Host "Reason:      This turn requires user action."
            Write-Host (Get-StopCategoryLine -ForState $State -ActorTool "User")
            Write-Host "Next step:   See AI_HANDOFF.md for details."
        } else {
            Write-Host "Reason:      State '$State' is not eligible for $CommandLabel in this version."
            Write-Host "Stop category: Non-callable Actor (this turn type is not automatable in this version)."
        }
        Write-Host ""
        exit 1
    }
    # Turn ownership: Waiting For must indicate the Implementer's turn (role name or resolved tool)
    if ($WaitingFor -ne "Implementer" -and $WaitingFor -ne $implementerTool) {
        Write-Host ""
        Write-Host "${CommandLabel}: blocked."
        Write-Host "State:       $State"
        Write-Host "Waiting For: $WaitingFor"
        Write-Host "Reason:      Turn ownership mismatch. State $State expects the Implementer's turn ($implementerTool), but Waiting For is '$WaitingFor'."
        Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
        Write-Host "Next step:   Correct Waiting For in AI_HANDOFF.md to Implementer, or re-route via the Master."
        Write-Host ""
        exit 1
    }

    # Gate on AutoLoopEligible, never on Callable: cycle automates only turns that are
    # explicitly auto-run-eligible (Implementer/Claude Code at READY_FOR_IMPLEMENTATION
    # or the source-read-only NEEDS_INVESTIGATION state).
    # An explicit-only callable adapter (e.g. Reviewer/Codex) must never be run by cycle.
    if (-not $turnAdapter.AutoLoopEligible) {
        Write-Host ""
        Write-Host "${CommandLabel}: blocked."
        Write-Host "State:       $State"
        Write-Host "Implementer: $implementerTool"
        Write-Host "Reason:      $($turnAdapter.Reason)"
        Write-Host "Stop category: $($turnAdapter.StopCategory) (automation limitation) - not a user decision."
        Write-Host "Next step:   Run 'handoff.ps1 next' then paste the prompt into $implementerTool."
        Write-Host ""
        exit 1
    }

    # Role invariant: the Reviewer must never be the same tool as the Implementer.
    # An implementer cannot be the sole reviewer of its own work.
    # v3.17.0: unless the project declared fresh-context, where the same tool reviews in a
    # separate harness-started read-only run and commit-check verifies that it did.
    if ((Test-SameToolIdentity -First $Binding.Reviewer -Second $implementerTool) -and -not (Test-FreshContextReview)) {
        Write-Host ""
        Write-Host "${CommandLabel}: blocked."
        Write-Host "Reviewer:    $($Binding.Reviewer)"
        Write-Host "Implementer: $implementerTool"
        Write-Host "Reason:      Role invariant violation. The Reviewer must not be the same tool as the Implementer."
        Write-Host "Stop category: Protocol Repair (the role binding contradicts the invariant) - a correction, not a product decision."
        Write-Host "Next step:   Fix the binding in .ai/roles/ROLE_ASSIGNMENT.md so Reviewer and Implementer are different tools."
        Write-Host ""
        exit 1
    }

    # Guard: block if any working tree changes exist (tracked or untracked).
    # Only the local handoff files are exempt - they are expected to change between turns.
    $tree = Get-WorkingTreeState

    if (-not $tree.Ok) {
        Write-Host ""
        Write-Host "${CommandLabel}: blocked."
        Write-Host "Could not determine Git working tree state."
        Write-Host "Ensure you are in a Git repository and git is available, then try again."
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        Write-Host ""
        exit 1
    }

    $cycleResumePlan = Get-ReviewerBlockedResumePlan -Tree $tree
    if ($tree.Files.Count -gt 0 -and -not $cycleResumePlan.Allowed) {
        Write-Host ""
        Write-Host "${CommandLabel}: blocked."
        Write-Host "Working tree is not clean."
        Write-Host ""
        Write-Host "Changed files (tracked and untracked; local handoff files excluded):"
        foreach ($f in $tree.Files) { Write-Host "  $f" }
        Write-Host ""
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        $blockRisks = @(Get-CredentialRiskPaths -Paths $tree.Files)
        if ($blockRisks.Count -gt 0) {
            Write-Host ""
            Write-Host "WARNING: some files above look like they carry credentials:"
            foreach ($risk in $blockRisks) { Write-Host "  $($risk.Path)  ($($risk.Reason))" }
            Write-Host "Do not clear this stop with a bulk 'git add -A'. Commit only what you intend"
            Write-Host "and add credential files to .gitignore; a committed token stays in history."
            Write-Host ""
        }
        Write-Host "Commit, stash, revert, or remove these files before running $CommandLabel."
        Write-Host ""
        exit 1
    }
    if ($cycleResumePlan.Allowed) {
        Write-Host "${CommandLabel}: resuming the Reviewer's BLOCKED correction on the exact approved Changed Files scope."
        Write-Host "Safety: unrelated dirty files would still block this turn."
    }
    if (-not (Test-ModelTurnPreflight)) { exit 1 }

    Write-Host ""
    Write-Host "Preparing assisted Implementer turn..."
    Write-Host ""
    Write-Host "State:        $State"
    Write-Host "Actor:        $implementerTool (Implementer)"
    Write-Host "Permission:   acceptEdits  (Bash explicitly disallowed)"
    Write-Host "Budget limit: `$$BudgetUsd"
    Write-Host "Model profile: $($script:ModelSelection.EffectiveProfile)"
    Write-Host "Claude model:  $($script:ModelSelection.ClaudeModel)  ($($script:ModelSelection.Source))"
    Write-Host "Adapter:      callable via ADAPTERS.md contract"
    Write-Host ""
    if ($State -eq "NEEDS_INVESTIGATION") {
        Write-Host "Mode:         read-only investigation (source edits are prohibited and checked after the turn)"
    } else {
        Write-Host "Note: Checks cannot run during this turn (Bash is blocked). Run them after it: handoff.ps1 verify"
    }
    Write-Host ""

    # Refresh NEXT_TURN.md (silent - suppress manual paste/copy guidance)
    Write-Host "Refreshing NEXT_TURN.md..."
    try {
        Invoke-Next -Silent $true
    } catch {
        Write-Host "Failed to refresh NEXT_TURN.md: $_"
        Write-Host "Aborting."
        exit 4
    }
    $ntPath = Join-Path (Get-Location) "NEXT_TURN.md"
    if (-not (Test-Path $ntPath)) {
        Write-Host "NEXT_TURN.md was not created. Aborting."
        exit 4
    }

    # Preflight: confirm the tool that will actually take this turn is available.
    if (Test-SameToolIdentity -First $implementerTool -Second "Claude Code") {
        Write-Host "Checking Claude Code availability..."
        if (-not (Test-ClaudeAvailable)) {
            Write-Host "Claude Code is not available. Check network or install globally: npm install -g @anthropic-ai/claude-code"
            Write-Host "Stop category: Environment/Preflight (tool unavailable) - not a user decision."
            exit 3
        }
    }

    Write-Host ""
    Write-Host "Command: bounded PowerShell runner -> $(Get-SanitizedClaudeInvocation)"
    Write-Host ""
    Write-Host "Timeout:     ${TimeoutSeconds}s (process tree is killed on timeout)"
    if ($State -eq "NEEDS_INVESTIGATION") {
        Write-Host "WARNING: This is a read-only investigation. Source edits are forbidden and fail closed."
    } else {
        Write-Host "WARNING: This state allows source file edits. Claude Code may modify approved source files."
    }
    Write-Host "         This tool does not commit, push, or deploy automatically."
    if (-not (Test-DatabaseAuthorizationGate -CommandLabel $CommandLabel)) { exit 2 }

    Write-Host ""
    # Fail closed: only an explicit yes proceeds. -Yes is treated as explicit operator authorization for automation/tests.
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; proceeding without an interactive prompt."
    } else {
        $confirm = Read-Host 'Type "yes" to proceed, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            exit 2
        }
    }

    Write-Host ""
    Write-Host "Running $implementerTool assisted turn..."
    Write-Host ""

    $preTurnState = $State
    # v3.20.2 (review fix): the level as it was before the agent ran.
    $preTurnCarried = @(Get-CarriedStatusLines)
    $preTurnWaitingFor = $WaitingFor
    $preTurnPreset = Get-TaskPresetState
    $preTurnEffective = if ($preTurnPreset.Ok) { $preTurnPreset.Effective } else { "invalid" }
    # v3.20.2 (review fix): the files the Verifier runs that git does not see, on a quick task.
    $preTurnInputs = $null
    if ($preTurnEffective -eq "quick") { $preTurnInputs = Get-VerificationInputFingerprint }
    $roleFileBefore = Get-RoleFileHash
    $preTurnStatusLines = @(Get-SectionLines -Lines $Lines -Heading "Status")
    $protocolBefore = Save-ProtocolSnapshot
    $roleFileAfter = $roleFileBefore
    # v3.20.2 (review fix): the boundary runs in finally, so a turn that throws is still undone.
    try {
        $claudeExit = Invoke-ImplementerTurn
    } finally {
        try { $roleFileAfter = Get-RoleFileHash } catch { $roleFileAfter = "" }
        Complete-ImplementerTurnBoundary -CommandLabel $CommandLabel -Snapshot $protocolBefore -PreState $preTurnState -PreWaitingFor $preTurnWaitingFor -PreCarried $preTurnCarried -PreEffective $preTurnEffective -PreStatus $preTurnStatusLines -PreInputs $preTurnInputs
    }
    Assert-RoleFileUnchanged -Before $roleFileBefore -After $roleFileAfter -CommandLabel $CommandLabel
    Invoke-CredentialLeakGate -CommandLabel $CommandLabel
    $investigationBoundary = Get-InvestigationSourceBoundary -PreState $preTurnState
    if (-not $investigationBoundary.Ok) {
        Write-InvestigationSourceBoundaryFailure -CommandLabel $CommandLabel -Boundary $investigationBoundary
        exit 6
    }

    Write-Host ""
    if ($claudeExit -eq 0) {
        Write-Host "$implementerTool turn complete (exit 0)."
        Write-Host "Checks were not run in this turn. Run: handoff.ps1 verify"
        Write-Host ""

        # Re-read AI_HANDOFF.md to get post-turn state (pre-run values are stale)
        $script:Lines       = Get-Content -Encoding UTF8 -Path $HandoffFile
        $freshStatus        = Read-HandoffState -Lines $script:Lines
        $script:State       = $freshStatus.State
        $script:WaitingFor  = $freshStatus.WaitingFor
        $script:CurrentTask = $freshStatus.CurrentTask

        # No-op / no-progress guard (v2.6.0): a turn that exits 0 but neither transitions
        # the handoff nor changes non-exempt source files must fail closed, not look like
        # progress. Legitimate transitions (READY_FOR_REVIEW, QUESTION_FOR_MASTER, BLOCKED,
        # etc.) change the state and pass through as "progressed".
        $progress = Get-TurnProgress -PreState $preTurnState -PostState $script:State
        if ($progress.Kind -eq "noop") {
            Write-Host "${CommandLabel}: no-op - the Implementer turn exited 0 but made no progress."
            Write-Host "State:       $($script:State) (unchanged)"
            Write-Host "Changed:     none (no non-exempt source files were created or modified)"
            Write-Host "Reason:      Claude Code exited 0 without transitioning the handoff or editing source files."
            Write-Host "Stop category: No-Op / No-Progress - fail closed; this turn did not advance the task."
            Write-Host "Next step:   Inspect AI_HANDOFF.md and the turn output; re-run only after the task or prompt is corrected."
            Write-Host "$CommandLabel stops here."
            Write-Host ""
            exit 7
        } elseif ($progress.Kind -eq "incomplete") {
            Write-Host "${CommandLabel}: incomplete - source changed but the handoff did not transition."
            Write-Host "State:       $($script:State) (unchanged)"
            if ($progress.TreeOk) {
                Write-Host "Changed:     non-exempt source files were modified, but AI_HANDOFF.md was not moved to READY_FOR_REVIEW."
            } else {
                Write-Host "Changed:     could not read the git working tree to confirm progress."
            }
            Write-Host "Stop category: Protocol Repair - the turn did not complete a valid handoff transition; do not treat as success."
            Write-Host "Next step:   Inspect the changes and AI_HANDOFF.md; complete the transition or revert before continuing."
            Write-Host "$CommandLabel stops here."
            Write-Host ""
            exit 6
        }

        # v3.20.2: a quick task goes to the Verifier and the user, not to a Reviewer.
        if (Invoke-QuickAfterImplementerTurn -CommandLabel $CommandLabel -PreState $preTurnState -PreEffective $preTurnEffective) {
            try { Invoke-Next -Silent $true } catch { Write-Host "Failed to refresh NEXT_TURN.md: $_" }
            Write-Host "$CommandLabel stops here - one Implementer turn per invocation."
            Write-Host ""
            exit 0
        }

        # Refresh NEXT_TURN.md with the updated state. Fail closed: do not print
        # Reviewer handoff instructions for a NEXT_TURN.md that was never written.
        try {
            Invoke-Next -Silent $true
        } catch {
            Write-Host "Failed to refresh NEXT_TURN.md: $_"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-Host "The Implementer turn completed, but the next-turn handoff could not be generated."
            Write-Host "Inspect AI_HANDOFF.md manually before continuing."
            exit 4
        }

        $reviewerTool = Resolve-Actor -Role "Reviewer" -Binding $Binding
        $reviewerReady = ($script:State -eq "READY_FOR_REVIEW") -and
            ($script:WaitingFor -eq "Reviewer" -or $script:WaitingFor -eq $reviewerTool)

        if ($reviewerReady) {
            $pasteInstruction = "Read NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state."
            try { Set-Clipboard -Value $pasteInstruction } catch { Write-Host "Could not copy to clipboard: $_" }
            Write-Host "NEXT_TURN.md updated for Reviewer review."
            Write-Host ""
            Write-Host "Open $reviewerTool and press Ctrl+V."
            Write-Host "Do not commit before review."
            Write-Host "Stop category: Non-callable Actor ($reviewerTool has no callable adapter) - next step is an Operator Manual Action: paste into $reviewerTool."
            Write-Host "$CommandLabel stops here - one Implementer turn per invocation."
        } elseif ($script:State -eq "READY_FOR_REVIEW") {
            Write-Host "Post-turn handoff mismatch detected."
            Write-Host "State:       $($script:State)"
            Write-Host "Waiting For: $($script:WaitingFor)"
            Write-Host "Expected:    Reviewer ($reviewerTool)"
            Write-Host "NEXT_TURN.md updated for User mismatch resolution."
            Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
            Write-Host "Do not continue to a review turn or commit until AI_HANDOFF.md is corrected."
            Write-Host "$CommandLabel stops here - one Implementer turn per invocation."
            Write-Host ""
            exit 6
        } elseif ($ActionMap.ContainsKey($script:State)) {
            $nextRole = $ActionMap[$script:State].Role
            $nextTool = Resolve-Actor -Role $nextRole -Binding $Binding
            $postMismatch = ($script:WaitingFor -ne "(unknown)") -and
                ($script:WaitingFor -ne $nextRole) -and ($script:WaitingFor -ne $nextTool)
            Write-Host "State is now: $($script:State) (Waiting For: $($script:WaitingFor))"
            if ($postMismatch) {
                Write-Host "WARNING: State $($script:State) expects Waiting For: $nextRole ($nextTool), but found: $($script:WaitingFor)."
                Write-Host "NEXT_TURN.md routed to User for mismatch resolution."
                Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
                Write-Host "$CommandLabel stops here - one Implementer turn per invocation."
                Write-Host ""
                exit 6
            }
            Write-Host "Next actor: $nextTool ($nextRole)"
            Write-Host (Get-StopCategoryLine -ForState $script:State -ActorTool $nextTool -Automation $true)
            Write-Host "NEXT_TURN.md refreshed. $CommandLabel stops here - one Implementer turn per invocation."
        } else {
            Write-Host "WARNING: Unrecognized post-turn state: $($script:State)."
            Write-Host "NEXT_TURN.md was not refreshed for this state. Inspect AI_HANDOFF.md manually before continuing."
            Write-Host "Stop category: Protocol Repair (unrecognized state) - a correction, not a product decision."
            Write-Host "$CommandLabel stops here - one Implementer turn per invocation."
            Write-Host ""
            exit 6
        }
    } else {
        if ($claudeExit -eq 3) {
            Write-Host "$implementerTool runner failed before the turn could start (exit 3)."
            if (-not (Write-ProviderQuotaStop -CommandLabel $CommandLabel -Tool $implementerTool -Output (Get-TurnOutputText))) {
                Write-Host "AI_HANDOFF.md was not intentionally transitioned by handoff.ps1."
            }
            exit 3
        } elseif ($claudeExit -eq 4) {
            Write-Host "$implementerTool turn timed out (exit 4)."
            $script:Lines       = Get-Content -Encoding UTF8 -Path $HandoffFile
            $freshStatus        = Read-HandoffState -Lines $script:Lines
            $script:State       = $freshStatus.State
            $script:WaitingFor  = $freshStatus.WaitingFor
            $script:CurrentTask = $freshStatus.CurrentTask
            $progress = Get-TurnProgress -PreState $preTurnState -PostState $script:State
            Write-PartialProgressRepairGuidance -CommandLabel $CommandLabel -Progress $progress -StateText "$($script:State) / Waiting For: $($script:WaitingFor)" -Reason "timeout"
            Write-Host "AI_HANDOFF.md may be incomplete. Verify manually."
            exit 4
        } else {
            Write-Host "$implementerTool exited with error (code: $claudeExit)."
            if (-not (Write-ProviderQuotaStop -CommandLabel $CommandLabel -Tool $implementerTool -Output (Get-TurnOutputText))) {
                Write-Host "AI_HANDOFF.md may be incomplete. Verify manually."
            }
            exit 5
        }
    }
    Write-Host ""
}

# Bounded loop manager. Runs automated turns until a hard stop.
# Default auto-loop turns: READY_FOR_IMPLEMENTATION and source-read-only
# NEEDS_INVESTIGATION / Implementer bound to Claude Code.
# Explicit per-session opt-ins may add Codex Master/Reviewer turns; User/release
# actions are never automated.
function Invoke-Loop {
    # --- Validate arguments ---
    if ($MaxTurns -lt 1) {
        Write-Host ""
        Write-Host "loop: blocked."
        Write-Host "Reason:      -MaxTurns must be at least 1 (got: $MaxTurns)."
        Write-Host ""
        exit 1
    }
    if ($BudgetUsd -le 0) {
        Write-Host ""
        Write-Host "loop: blocked."
        Write-Host "Reason:      -BudgetUsd must be greater than 0 (got: $BudgetUsd)."
        Write-Host ""
        exit 1
    }
    if ($SessionBudgetUsd -lt $BudgetUsd) {
        Write-Host ""
        Write-Host "loop: blocked."
        Write-Host "Reason:      -SessionBudgetUsd ($SessionBudgetUsd) must be at least -BudgetUsd ($BudgetUsd)."
        Write-Host ""
        exit 1
    }

    # --- Session preflight: role invariant ---
    # v3.17.0: relaxed only under a declared fresh-context (see Test-FreshContextReview).
    if ((Test-SameToolIdentity -First $Binding.Reviewer -Second $Binding.Implementer) -and -not (Test-FreshContextReview)) {
        Write-Host ""
        Write-Host "loop: blocked."
        Write-Host "Reviewer:    $($Binding.Reviewer)"
        Write-Host "Implementer: $($Binding.Implementer)"
        Write-Host "Reason:      Role invariant violation. The Reviewer must not be the same tool as the Implementer."
        Write-Host "Stop category: Protocol Repair (the role binding contradicts the invariant) - a correction, not a product decision."
        Write-Host "Next step:   Fix the binding in .ai/roles/ROLE_ASSIGNMENT.md so Reviewer and Implementer are different tools."
        Write-Host ""
        exit 1
    }

    # --- Session preflight: clean working tree ---
    # v1.4.0: when the session begins directly at the Codex Reviewer's READY_FOR_REVIEW turn,
    # the working tree is EXPECTED to carry the changes under review, so the clean-tree session
    # gate does not apply to that first turn - in BOTH modes:
    #   - default (no -IncludeReviewer): the loop simply STOPS cleanly at this non-auto-loop
    #     Reviewer turn (exit 0, Operator Manual Action). There is no automated turn for the
    #     gate to protect, so blocking here on the very changes under review would be wrong -
    #     it would turn a clean stop into a spurious Environment/Preflight failure.
    #   - -IncludeReviewer: the opt-in Reviewer handler runs review-run/review-apply, which
    #     enforce the stricter scope guard (Changed Files must equal git status) on those exact
    #     changes. That opt-in path checks $IncludeReviewer itself, so this gate does not.
    # The clean-tree requirement is unchanged for every normal (Implementer-first) session and
    # for the per-iteration recheck before each automated Implementer turn.
    # v3.4.1: canonical identity here too. A binding written with a legacy alias must
    # take the same session-start path as the canonical display name.
    $startsAtReviewerTurn = ($State -eq "READY_FOR_REVIEW") -and
        (($WaitingFor -eq "Reviewer") -or ($WaitingFor -eq (Resolve-Actor -Role "Reviewer" -Binding $Binding))) -and
        (Test-SameToolIdentity -First (Resolve-Actor -Role "Reviewer" -Binding $Binding) -Second "Codex")

    $tree = Get-WorkingTreeState
    if (-not $tree.Ok) {
        Write-Host ""
        Write-Host "loop: blocked."
        Write-Host "Could not determine Git working tree state."
        Write-Host "Ensure you are in a Git repository and git is available, then try again."
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        Write-Host ""
        exit 1
    }
    $initialBlockedResume = Get-ReviewerBlockedResumePlan -Tree $tree
    if ($tree.Files.Count -gt 0 -and -not $startsAtReviewerTurn -and -not $initialBlockedResume.Allowed) {
        Write-Host ""
        Write-Host "loop: blocked."
        Write-Host "Working tree is not clean."
        Write-Host ""
        Write-Host "Changed files (tracked and untracked; local handoff files excluded):"
        foreach ($f in $tree.Files) { Write-Host "  $f" }
        Write-Host ""
        Write-Host "Stop category: Environment/Preflight - not a user decision."
        $blockRisks = @(Get-CredentialRiskPaths -Paths $tree.Files)
        if ($blockRisks.Count -gt 0) {
            Write-Host ""
            Write-Host "WARNING: some files above look like they carry credentials:"
            foreach ($risk in $blockRisks) { Write-Host "  $($risk.Path)  ($($risk.Reason))" }
            Write-Host "Do not clear this stop with a bulk 'git add -A'. Commit only what you intend"
            Write-Host "and add credential files to .gitignore; a committed token stays in history."
            Write-Host ""
        }
        Write-Host "Commit, stash, revert, or remove these files before running loop."
        Write-Host ""
        exit 1
    }
    if ($initialBlockedResume.Allowed) {
        Write-Host "loop: resuming the Reviewer's BLOCKED correction on the exact approved Changed Files scope."
        Write-Host "Safety: unrelated dirty files would still block the Implementer turn."
    }

    # --- Budget info + single session confirmation ---
    $worstCase = [Math]::Min($MaxTurns * $BudgetUsd, $SessionBudgetUsd)
    Write-Host ""
    Write-Host "Preparing bounded loop session..."
    Write-Host ""
    Write-Host "Max turns:          $MaxTurns"
    Write-Host "Per-turn budget:    `$$BudgetUsd (passed to --max-budget-usd)"
    Write-Host "Session budget cap: `$$SessionBudgetUsd (worst-case authorized spend this session: `$$worstCase)"
    Write-Host "Default turns:      Resolved through ADAPTERS.md; READY_FOR_IMPLEMENTATION and read-only NEEDS_INVESTIGATION when Implementer is Claude Code."
    if ($IncludeMaster) {
        Write-Host "Master mode:        -IncludeMaster ON - the Codex Master's NEEDS_ANALYSIS turn will be auto-run in-session (read-only master-run capture + master-apply). READY_FOR_IMPLEMENTATION continues to the Implementer; BLOCKED stops at User."
    } else {
        Write-Host "Master mode:        -IncludeMaster OFF (default) - loop stops at the Master turn and every other non-enabled explicit-command turn."
    }
    if ($IncludeReviewer) {
        Write-Host "Reviewer mode:      -IncludeReviewer ON - the Codex Reviewer's READY_FOR_REVIEW turn will be auto-run in-session (read-only review-run capture + review-apply). APPROVED stops at REVIEW_DONE / Waiting For: User; BLOCKED returns to READY_FOR_IMPLEMENTATION and the loop continues under MaxTurns/budget."
        Write-Host "Never automated:    User turns, push/tag/deploy/db/secrets. Commit requires explicit commit-approved authorization."
    } else {
        Write-Host "Reviewer mode:      -IncludeReviewer OFF (default) - loop stops at the Reviewer turn and every other non-Implementer turn."
        Write-Host "Never automated:    User turns, push/tag/deploy/db/secrets. Commit requires explicit commit-approved authorization."
    }
    Write-Host ""
    Write-Host "WARNING: Implementation turns allow approved source edits; NEEDS_INVESTIGATION remains source-read-only. Bash is disallowed during both."
    Write-Host ""
    if ($Yes) {
        Write-Host "Confirmation: -Yes supplied; starting the loop session without an interactive prompt."
    } else {
        # Fail closed: only an explicit, non-null "yes" starts the session.
        $confirm = Read-Host 'Type "yes" to start the loop session, or press Enter to cancel'
        if ($null -eq $confirm -or $confirm.Trim() -ne "yes") {
            Write-Host "Cancelled."
            exit 2
        }
    }

    Write-LoopLog "=== session start MaxTurns=$MaxTurns BudgetUsd=$BudgetUsd SessionBudgetUsd=$SessionBudgetUsd"

    $authorized = [decimal]0
    $turnsRun   = 0
    $ntPath     = Join-Path (Get-Location) "NEXT_TURN.md"

    while ($true) {
        # Re-read handoff state and role binding every iteration
        $script:Lines       = Get-Content -Encoding UTF8 -Path $HandoffFile
        $freshStatus        = Read-HandoffState -Lines $script:Lines
        $script:State       = $freshStatus.State
        $script:WaitingFor  = $freshStatus.WaitingFor
        $script:CurrentTask = $freshStatus.CurrentTask
        $script:HandoffModelProfile = $freshStatus.ModelProfile
        $script:ModelSelection = Resolve-ModelSelection -ForState $script:State -HandoffProfile $script:HandoffModelProfile -CommandProfile $ModelProfile -CommandModel $Model -CodexCommandModel $CodexModel -CodexCommandEffort $CodexEffort
        $script:Binding     = Get-RoleBinding
        # v3.17.0 (review fix): the review rule is part of the binding and is re-read with it.
        $script:ReviewIndependenceState = Get-ReviewIndependence
        if (-not $script:ReviewIndependenceState.Ok) {
            Write-Host ""
            Write-Host "loop: blocked."
            Write-Host "Reason:      Invalid review independence detected mid-session. $($script:ReviewIndependenceState.Error)"
            Write-LoopLog "turn=$turnsRun stop reason=review-independence-invalid exit=1"
            Write-Host ""
            exit 1
        }

        $entry = $ActionMap[$script:State]
        if (-not $entry) {
            Write-Host ""
            Write-Host "loop: stop - unrecognized state: $($script:State)."
            Write-Host "NEXT_TURN.md was not refreshed for this state. Inspect AI_HANDOFF.md manually before continuing."
            Write-Host "Stop category: Protocol Repair (unrecognized state) - a correction, not a product decision."
            Write-LoopLog "turn=$turnsRun stop reason=unrecognized-state state=$($script:State) exit=6"
            Write-Host ""
            exit 6
        }
        $role = $entry.Role
        $tool = Resolve-Actor -Role $role -Binding $Binding

        # Turn-ownership mismatch routes to User (same rule as next/cycle)
        if (($script:WaitingFor -ne "(unknown)") -and ($script:WaitingFor -ne $role) -and ($script:WaitingFor -ne $tool)) {
            try {
                Invoke-Next -Silent $true
            } catch {
                Write-Host "Failed to refresh NEXT_TURN.md: $_"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
                Write-LoopLog "turn=$turnsRun stop reason=next-turn-refresh-failed exit=4"
                exit 4
            }
            Write-Host ""
            Write-Host "loop: stop - handoff mismatch."
            Write-Host "State $($script:State) expects Waiting For: $role ($tool), but found: $($script:WaitingFor)."
            Write-Host "NEXT_TURN.md routed to User for mismatch resolution."
            Write-Host "Stop category: Protocol Repair - a correction, not a product decision."
            Write-LoopLog "turn=$turnsRun stop reason=mismatch state=$($script:State) waitingFor=$($script:WaitingFor) expected=$role/$tool exit=6"
            Write-Host ""
            exit 6
        }

        $turnAdapter = Resolve-TurnAdapter -ForState $script:State -Role $role -Tool $tool
        # Gate on AutoLoopEligible, NOT Callable. A turn that is callable only via an
        # explicit command (e.g. Reviewer/Codex via review-run + review-apply) must make the
        # loop STOP, never auto-run. This keeps loop from ever invoking a Reviewer turn unless
        # the operator explicitly opted in with -IncludeReviewer (handled just below).
        $loopEligible = $turnAdapter.AutoLoopEligible

        # --- v2.1.0: opt-in in-session Master automation ---
        # Master/Codex stays AutoLoopEligible:$false, so by default the loop still stops at
        # NEEDS_ANALYSIS. ONLY when the operator passed -IncludeMaster AND the next turn is
        # the Codex Master's NEEDS_ANALYSIS turn do we run the already-proven master-run +
        # master-apply sequence in-session. master-run is read-only capture; master-apply
        # edits only AI_HANDOFF.md and runs no git. Both fail closed through their existing
        # guards, including stale TASK, role-binding mismatch, invalid actors, and bad state.
        # v3.5.0: gate on the ADAPTER being callable, not on the tool being Codex.
        # master-run/master-apply now complete this turn for either tool, and both run it
        # read-only, so restricting the opt-in to one vendor would withhold the automation
        # from a turn that is equally bounded.
        if (-not $loopEligible -and $IncludeMaster -and
            ($script:State -eq "NEEDS_ANALYSIS") -and ($role -eq "Master") -and
            (Get-AdapterProfile -Role "Master" -Tool $tool).Callable) {

            # A Master turn counts against MaxTurns like any other automated protocol turn.
            if ($turnsRun -ge $MaxTurns) {
                Write-Host ""
                Write-Host "loop: stop - MaxTurns ($MaxTurns) reached before the Master turn."
                Write-Host "Stop category: Operator Manual Action - re-run loop to continue if desired; no user decision required."
                Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
                Write-LoopLog "turn=$turnsRun stop reason=max-turns-before-master exit=0"
                Write-Host ""
                exit 0
            }

            $turnNo = $turnsRun + 1
            Write-Host ""
            Write-Host "loop: turn $turnNo of $MaxTurns - opt-in automated Codex Master turn (read-only master-run capture + master-apply)..."
            Write-LoopLog "turn=$turnNo action=automated-master-turn preState=$($script:State) preWaitingFor=$($script:WaitingFor) actor=Codex(Master)"
            $turnsRun = $turnNo

            # master-run / master-apply gate their own confirmation on the script-level -Yes.
            # The operator already authorized this loop session, so force their non-interactive
            # path. Any guard/capture/recommendation failure exits the process fail-closed.
            $script:Yes = $true
            Invoke-MasterRun
            Invoke-MasterApply

            Write-LoopLog "turn=$turnNo master-applied"
            # Loop continues: the next iteration re-reads AI_HANDOFF.md. READY_FOR_IMPLEMENTATION
            # proceeds to the Implementer; BLOCKED stops at User; planning/investigation states
            # stop as non-loop-eligible Implementer turns unless a future opt-in handles them.
            continue
        }

        # --- v1.4.0: opt-in in-session Reviewer automation ---
        # Reviewer/Codex stays AutoLoopEligible:$false, so by default the next block stops the
        # loop here exactly as in v1.3.0. ONLY when the operator passed -IncludeReviewer AND the
        # next turn is the Codex Reviewer's READY_FOR_REVIEW turn do we run the already-proven
        # review-run + review-apply sequence in-session instead of stopping. This opt-in path is
        # the single exception, and only for Codex: review-run/review-apply re-validate every
        # protocol guard (bound + actual Reviewer is Codex and != actual Implementer; Changed
        # Files == git status; strict captured-verdict schema) and fail closed (they exit the
        # process), so a malformed/stale/missing verdict or any guard violation stops the loop
        # with no handoff transition. They edit only AI_HANDOFF.md and run no git.
        # v3.5.0: same change as the Master gate above - the opt-in follows the adapter,
        # not the vendor. Every guard review-run and review-apply enforce is unchanged.
        if (-not $loopEligible -and $IncludeReviewer -and
            ($script:State -eq "READY_FOR_REVIEW") -and ($role -eq "Reviewer") -and
            (Get-AdapterProfile -Role "Reviewer" -Tool $tool).Callable) {

            # A Reviewer turn counts against MaxTurns like any other automated turn.
            if ($turnsRun -ge $MaxTurns) {
                Write-Host ""
                Write-Host "loop: stop - MaxTurns ($MaxTurns) reached before the Reviewer turn."
                Write-Host "Stop category: Operator Manual Action - re-run loop to continue if desired; no user decision required."
                Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
                Write-LoopLog "turn=$turnsRun stop reason=max-turns-before-reviewer exit=0"
                Write-Host ""
                exit 0
            }

            $turnNo = $turnsRun + 1
            Write-Host ""
            Write-Host "loop: turn $turnNo of $MaxTurns - opt-in automated Codex Reviewer turn (read-only review-run capture + review-apply)..."
            Write-LoopLog "turn=$turnNo action=automated-reviewer-turn preState=$($script:State) preWaitingFor=$($script:WaitingFor) actor=Codex(Reviewer)"
            $turnsRun = $turnNo

            # review-run / review-apply gate their own confirmation on the script-level -Yes.
            # The operator already authorized this loop session, so force their non-interactive
            # path regardless of whether -Yes was passed to loop. Each fails closed by exiting
            # the whole process on any guard/capture/verdict error (no handoff transition).
            $script:Yes = $true
            Invoke-ReviewRun
            Invoke-ReviewApply

            Write-LoopLog "turn=$turnNo reviewer-applied"
            # Loop continues: the next iteration re-reads AI_HANDOFF.md. APPROVED ->
            # REVIEW_DONE / Waiting For: User stops as a non-loop-eligible User turn; BLOCKED ->
            # READY_FOR_IMPLEMENTATION / Waiting For: Implementer continues under MaxTurns/budget.
            # Neither path involves the user in this loop step.
            continue
        }

        if (-not $loopEligible) {
            try {
                Invoke-Next -Silent $true
            } catch {
                Write-Host "Failed to refresh NEXT_TURN.md: $_"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
                Write-LoopLog "turn=$turnsRun stop reason=next-turn-refresh-failed exit=4"
                exit 4
            }
            Write-Host ""
            if ($turnAdapter.Callable) {
                Write-Host "loop: stop - next actor is callable only via an explicit command, not inside loop."
            } else {
                Write-Host "loop: stop - next actor is not callable."
            }
            Write-Host "State:      $($script:State)"
            Write-Host "Next actor: $tool ($role)"
            if ($tool -eq "User") {
                Write-Host (Get-StopCategoryLine -ForState $script:State -ActorTool $tool -Automation $true)
            } elseif ($turnAdapter.Callable) {
                Write-Host "Reason:     $($turnAdapter.Reason)"
                Write-Host "Stop category: Operator Manual Action - this actor is callable only via its explicit command(s); loop never auto-runs it. Run it manually."
            } else {
                Write-Host "Reason:     $($turnAdapter.Reason)"
                Write-Host "Stop category: $($turnAdapter.StopCategory) (automation limitation) - next step is an Operator Manual Action."
            }
            if ($tool -ne "User") {
                Write-Host "Paste:      Read NEXT_TURN.md, then read AI_HANDOFF.md, and continue according to the handoff state."
            }
            Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
            Write-LoopLog "turn=$turnsRun stop reason=not-loop-eligible state=$($script:State) nextActor=$tool($role) callable=$($turnAdapter.Callable) exit=0"
            Write-Host ""
            exit 0
        }

        # Hard caps before another automated turn
        if ($turnsRun -ge $MaxTurns) {
            Write-Host ""
            Write-Host "loop: stop - MaxTurns ($MaxTurns) reached."
            Write-Host "Stop category: Operator Manual Action - re-run loop to continue if desired; no user decision required."
            Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
            Write-LoopLog "turn=$turnsRun stop reason=max-turns exit=0"
            Write-Host ""
            exit 0
        }
        if (($authorized + $BudgetUsd) -gt $SessionBudgetUsd) {
            Write-Host ""
            Write-Host "loop: stop - session budget cap reached."
            Write-Host "Stop category: Operator Manual Action - re-run loop (optionally with a higher -SessionBudgetUsd) to continue; no user decision required."
            Write-Host "Authorized so far: `$$authorized. Next turn would authorize `$$BudgetUsd more, exceeding `$$SessionBudgetUsd."
            Write-LoopLog "turn=$turnsRun stop reason=session-budget authorized=$authorized exit=0"
            Write-Host ""
            exit 0
        }

        # Per-turn re-checks: the binding or the tree may have changed since the session started
        if ((Test-SameToolIdentity -First $script:Binding.Reviewer -Second $script:Binding.Implementer) -and -not (Test-FreshContextReview)) {
            Write-Host ""
            Write-Host "loop: blocked."
            Write-Host "Reason:      Role invariant violation detected mid-session (Reviewer == Implementer)."
            Write-Host "Next step:   Fix the binding in .ai/roles/ROLE_ASSIGNMENT.md so Reviewer and Implementer are different tools."
            Write-LoopLog "turn=$turnsRun stop reason=role-invariant exit=1"
            Write-Host ""
            exit 1
        }
        $tree = Get-WorkingTreeState
        $blockedResumePlan = Get-ReviewerBlockedResumePlan -Tree $tree -StateValue $script:State -WaitingForValue $script:WaitingFor -HandoffLines $script:Lines
        if (-not $tree.Ok -or ($tree.Files.Count -gt 0 -and -not $blockedResumePlan.Allowed)) {
            Write-Host ""
            Write-Host "loop: blocked."
            Write-Host "Working tree is not clean (or git is unavailable)."
            foreach ($f in $tree.Files) { Write-Host "  $f" }
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            $blockRisks = @(Get-CredentialRiskPaths -Paths $tree.Files)
            if ($blockRisks.Count -gt 0) {
                Write-Host ""
                Write-Host "WARNING: some files above look like they carry credentials:"
                foreach ($risk in $blockRisks) { Write-Host "  $($risk.Path)  ($($risk.Reason))" }
                Write-Host "Do not clear this stop with a bulk 'git add -A'. Commit only what you intend"
                Write-Host "and add credential files to .gitignore; a committed token stays in history."
                Write-Host ""
            }
            Write-Host "Commit, stash, revert, or remove these files before continuing the loop."
            Write-LoopLog "turn=$turnsRun stop reason=dirty-tree exit=1"
            Write-Host ""
            exit 1
        }
        if ($blockedResumePlan.Allowed) {
            Write-Host "loop: continuing the Reviewer's BLOCKED correction on the exact approved Changed Files scope."
            Write-Host "Safety: the pre-turn file fingerprint will be compared before any interrupted-turn recovery."
        }
        $preCorrectionFingerprint = if ($blockedResumePlan.Allowed) {
            Get-FileSetFingerprint -Files $blockedResumePlan.ExpectedFiles
        } else { "" }

        # Refresh NEXT_TURN.md for the automated turn
        try {
            Invoke-Next -Silent $true
        } catch {
            Write-Host "Failed to refresh NEXT_TURN.md: $_"
            Write-Host "Stop category: Environment/Preflight - not a user decision."
            Write-LoopLog "turn=$turnsRun stop reason=next-turn-refresh-failed exit=4"
            exit 4
        }
        if (-not (Test-Path $ntPath)) {
            Write-Host "NEXT_TURN.md was not created. Aborting."
            Write-LoopLog "turn=$turnsRun stop reason=next-turn-missing exit=4"
            exit 4
        }

        if (-not (Test-ModelTurnPreflight)) {
            Write-LoopLog "turn=$turnsRun stop reason=model-routing-preflight exit=1"
            exit 1
        }

        # Preflight: the tool that holds the Implementer role must be runnable.
        # v3.5.0: probe the BOUND tool, not Claude Code by reflex. Probing the wrong one
        # would stop a loop whose Implementer is perfectly available.
        $loopImplementerTool = Resolve-Actor -Role "Implementer" -Binding $script:Binding
        if (Test-SameToolIdentity -First $loopImplementerTool -Second "Codex") {
            $loopCli = Resolve-CodexCli
            if (-not $loopCli.Ok) {
                Write-Host "Codex is not available: $($loopCli.Error)"
                Write-Host "Stop category: Environment/Preflight (tool unavailable) - not a user decision."
                Write-LoopLog "turn=$turnsRun stop reason=codex-unavailable exit=3"
                exit 3
            }
        } elseif (-not (Test-ClaudeAvailable)) {
            Write-Host "Claude Code is not available. Check network or install globally: npm install -g @anthropic-ai/claude-code"
            Write-Host "Stop category: Environment/Preflight (tool unavailable) - not a user decision."
            Write-LoopLog "turn=$turnsRun stop reason=claude-unavailable exit=3"
            exit 3
        }

        # Run one automated Implementer turn
        $turnNo = $turnsRun + 1
        Write-Host ""
        Write-Host "loop: turn $turnNo of $MaxTurns - automated $loopImplementerTool Implementer turn (per-turn budget `$$BudgetUsd)..."
        if (-not (Test-DatabaseAuthorizationGate -CommandLabel "loop")) {
            Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
            Write-LoopLog "turn=$turnNo stop reason=database-not-authorized state=$($script:State) exit=2"
            exit 2
        }
        Write-LoopLog "turn=$turnNo action=automated-implementer-turn preState=$($script:State) preWaitingFor=$($script:WaitingFor) actor=$loopImplementerTool(Implementer) budget=$BudgetUsd"
        $authorized += $BudgetUsd
        $turnsRun    = $turnNo

        $preImplementerState = $script:State
        # v3.20.2 (review fix): the level as it was before the agent ran.
        $loopPreCarried = @(Get-CarriedStatusLines -FromLines $script:Lines)
        $loopPreWaitingFor = $script:WaitingFor
        $loopPrePreset = Get-TaskPresetState -FromLines $script:Lines
        $loopPreEffective = if ($loopPrePreset.Ok) { $loopPrePreset.Effective } else { "invalid" }
        # v3.20.2 (review fix): the files the Verifier runs that git does not see, on a quick task.
        $loopPreInputs = $null
        if ($loopPreEffective -eq "quick") { $loopPreInputs = Get-VerificationInputFingerprint }
        $roleFileBefore = Get-RoleFileHash
        $loopPreStatusLines = @(Get-SectionLines -Lines $script:Lines -Heading "Status")
        $protocolBefore = Save-ProtocolSnapshot
        $roleFileAfter = $roleFileBefore
        # v3.20.2 (review fix): the boundary runs in finally, so a turn that throws is still undone.
        try {
            $claudeExit = Invoke-ImplementerTurn
        } finally {
            try { $roleFileAfter = Get-RoleFileHash } catch { $roleFileAfter = "" }
            Complete-ImplementerTurnBoundary -CommandLabel "loop" -Snapshot $protocolBefore -PreState $preImplementerState -PreWaitingFor $loopPreWaitingFor -PreCarried $loopPreCarried -PreEffective $loopPreEffective -PreStatus $loopPreStatusLines -PreInputs $loopPreInputs
        }
        Write-LoopLog "turn=$turnNo claudeExit=$claudeExit authorizedSoFar=$authorized"
        Assert-RoleFileUnchanged -Before $roleFileBefore -After $roleFileAfter -CommandLabel "loop"
        Invoke-CredentialLeakGate -CommandLabel "loop"

        $investigationBoundary = Get-InvestigationSourceBoundary -PreState $preImplementerState
        if (-not $investigationBoundary.Ok) {
            Write-InvestigationSourceBoundaryFailure -CommandLabel "loop" -Boundary $investigationBoundary
            Write-LoopLog "turn=$turnNo stop reason=investigation-source-edit exit=6"
            exit 6
        }

        if ($claudeExit -ne 0) {
            $postLines = Get-Content -Encoding UTF8 -Path $HandoffFile
            $postStatus = Read-HandoffState -Lines $postLines
            $script:Lines = $postLines
            $script:State = $postStatus.State
            $script:WaitingFor = $postStatus.WaitingFor
            $script:CurrentTask = $postStatus.CurrentTask
            $interruptedReason = if ($claudeExit -eq 4) { "timeout" } else { "Claude Code exit $claudeExit" }
            $recoveredToReview = $false

            # If Claude completed a protocol-valid READY_FOR_REVIEW handoff before
            # the process was interrupted, allow the independent Reviewer to decide.
            # Exact Changed Files == git status is mandatory; extra helper files fail closed.
            if ($script:State -eq "READY_FOR_REVIEW") {
                $interruptedReviewPlan = Get-ReviewPlan -RequireCli:$false
                if ($interruptedReviewPlan.Ok) {
                    Write-Host "loop: Claude was interrupted after producing a valid exact-scope review handoff."
                    Write-Host "Recovery: continuing to the independent Reviewer; this is not an implementation approval."
                    Write-LoopLog "turn=$turnNo recovery=valid-review-handoff reason=$interruptedReason"
                    $recoveredToReview = $true
                }
            }

            # A Reviewer BLOCKED correction may update the exact approved files but
            # stop at a budget/timeout before rewriting AI_HANDOFF.md. Prove both
            # exact scope and an actual content change, then create a review-only
            # recovery transition. The Reviewer still owns technical approval.
            if (-not $recoveredToReview -and $blockedResumePlan.Allowed -and
                ($script:State -eq "READY_FOR_IMPLEMENTATION")) {
                $postTree = Get-WorkingTreeState
                $postExpected = @(Get-ReleaseChangedFiles -FromLines $script:Lines)
                $postExact = $postTree.Ok -and ($postExpected.Count -gt 0) -and
                    (Test-SameFileSet -Expected $postExpected -Actual $postTree.Files)
                $postFingerprint = if ($postExact) { Get-FileSetFingerprint -Files $postExpected } else { "" }
                if ($postExact -and $postFingerprint -ne $preCorrectionFingerprint) {
                    if (Invoke-InterruptedCorrectionRecovery -Reason $interruptedReason -ExitCode $claudeExit) {
                        $script:Lines = Get-Content -Encoding UTF8 -Path $HandoffFile
                        $freshRecoveryStatus = Read-HandoffState -Lines $script:Lines
                        $script:State = $freshRecoveryStatus.State
                        $script:WaitingFor = $freshRecoveryStatus.WaitingFor
                        $script:CurrentTask = $freshRecoveryStatus.CurrentTask
                        Write-LoopLog "turn=$turnNo recovery=interrupted-blocked-correction reason=$interruptedReason"
                        $recoveredToReview = $true
                    }
                }
            }

            if ($recoveredToReview) { continue }

            if ($claudeExit -eq 3) {
                Write-Host "$loopImplementerTool runner failed before the turn could start (exit 3)."
                [void](Write-ProviderQuotaStop -CommandLabel "loop" -Tool $loopImplementerTool -Output (Get-TurnOutputText))
                Write-LoopLog "turn=$turnNo stop reason=runner-start-failed exit=3"
                exit 3
            } elseif ($claudeExit -eq 4) {
                Write-Host "$loopImplementerTool turn timed out (exit 4)."
                $loopProgress = Get-TurnProgress -PreState $preImplementerState -PostState $postStatus.State
                Write-PartialProgressRepairGuidance -CommandLabel "loop" -Progress $loopProgress -StateText "$($postStatus.State) / Waiting For: $($postStatus.WaitingFor)" -Reason "timeout"
                Write-Host "AI_HANDOFF.md may be incomplete. Verify manually."
                Write-LoopLog "turn=$turnNo stop reason=claude-timeout exit=4"
                exit 4
            } else {
                Write-Host "$loopImplementerTool exited with error (code: $claudeExit)."
                if (-not (Write-ProviderQuotaStop -CommandLabel "loop" -Tool $loopImplementerTool -Output (Get-TurnOutputText))) {
                    Write-Host "AI_HANDOFF.md may be incomplete. Verify manually."
                }
                Write-LoopLog "turn=$turnNo stop reason=turn-error exit=5"
                exit 5
            }
        }

        # Log the post-turn state; the next iteration re-reads and routes it
        $postStatus = Read-HandoffState -Lines (Get-Content -Encoding UTF8 -Path $HandoffFile)
        Write-LoopLog "turn=$turnNo post state=$($postStatus.State) waitingFor=$($postStatus.WaitingFor)"

        # No-op / no-progress guard (v2.6.0): if the turn exited 0 but the handoff did not
        # transition, stop the loop instead of re-running the identical turn and burning budget.
        # $script:State here is still the pre-turn state read at the top of this iteration.
        $loopProgress = Get-TurnProgress -PreState $script:State -PostState $postStatus.State
        if ($loopProgress.Kind -eq "noop") {
            Write-Host ""
            Write-Host "loop: stop - no-op turn (exit 0 but no progress)."
            Write-Host "State:      $($postStatus.State) (unchanged from before the turn)"
            Write-Host "Reason:     Claude Code exited 0 without transitioning the handoff or editing non-exempt source files."
            Write-Host "Stop category: No-Op / No-Progress - fail closed; re-running would repeat the same no-op."
            Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
            Write-LoopLog "turn=$turnNo stop reason=no-op state=$($postStatus.State) exit=7"
            Write-Host ""
            exit 7
        } elseif ($loopProgress.Kind -eq "incomplete") {
            Write-Host ""
            Write-Host "loop: stop - incomplete turn (source changed but no handoff transition)."
            Write-Host "State:      $($postStatus.State) (unchanged from before the turn)"
            Write-Host "Stop category: Protocol Repair - the turn did not complete a valid handoff transition; do not treat as success."
            Write-Host "Turns run:  $turnsRun  (authorized spend cap used: `$$authorized of `$$SessionBudgetUsd)"
            Write-LoopLog "turn=$turnNo stop reason=incomplete state=$($postStatus.State) exit=6"
            Write-Host ""
            exit 6
        }

        # v3.20.2: a quick task goes to the Verifier and the user, not to a Reviewer. The next
        # iteration reads IMPLEMENTED / Waiting For: User and stops there.
        if (Invoke-QuickAfterImplementerTurn -CommandLabel "loop" -PreState $preImplementerState -PreEffective $loopPreEffective) {
            Write-LoopLog "turn=$turnNo quick=verified-after-implementer state=IMPLEMENTED"
        }
    }
}

# --- Dispatch ---

if ($BackgroundCommands -contains $Command) {
    $runningInBackground = Get-BackgroundRunState
    # The background process runs this same dispatch; its own marker is not a conflict.
    $isTheBackgroundRun = $runningInBackground.Alive -and ($runningInBackground.ProcessId -eq $PID)
    if ($runningInBackground.Alive -and -not $isTheBackgroundRun) {
        Write-Host ""
        Write-Host "$($Command): not started - a background run is already in progress."
        Write-Host "  Running:   $($runningInBackground.Command), process $($runningInBackground.ProcessId), started $($runningInBackground.StartedUtc) UTC"
        Write-Host "  Output:    $BackgroundLogName"
        Write-Host "  Stop it:   .\scripts\handoff.ps1 stop"
        Write-Host ""
        if ((Get-AgentShell).IsAgent) { Write-BackgroundAgentInstruction; Write-Host "" }
        exit 1
    }
    # v3.20.0: a verify running in another terminal rewrites VERIFY_LAST.json and holds the
    # run marker; a long command started beside it would read both as its own turn's doing.
    # Only the standalone Verifier's marker refuses here, so with no verify running these
    # commands start exactly as before.
    $verifierRun = Get-RunMarkerState
    if ($verifierRun.Alive -and ($verifierRun.ProcessId -ne $PID) -and ($verifierRun.Kind -ceq $VerifyRunMarkerKind)) {
        Write-Host ""
        Write-Host "$($Command): not started - the Verifier (handoff.ps1 verify) is running in this project."
        Write-Host "  Running:   $($verifierRun.Kind), process $($verifierRun.ProcessId), started $($verifierRun.StartedUtc) UTC"
        Write-Host "  Wait for it to finish, or stop it: .\scripts\handoff.ps1 stop"
        Write-Host ""
        exit 1
    }
    if (-not $isTheBackgroundRun) {
        $agentShell = Get-AgentShell
        if ($agentShell.IsAgent) { Start-BackgroundRun -Agent $agentShell }
    }
}

switch ($Command) {
    "work"         { Invoke-Work }
    "doctor"      { Invoke-Doctor }
    "models"      { Invoke-Models }
    "status"       { Invoke-Status }
    "stop"         { Invoke-Stop }
    "wait"         { Invoke-Wait }
    "sequence-add" { Invoke-SequenceAdd }
    "task-next"    { Invoke-TaskNext }
    "user-next"    { Invoke-UserNext }
    "adapters"     { Invoke-Adapters }
    "roles"        { Invoke-Roles }
    "setup"        { Invoke-Setup }
    "next"         { Invoke-Next }
    "start"        { Invoke-Start -Request $Request }
    "commit-check" { Invoke-CommitCheck }
    "commit-approved" { Invoke-CommitApproved }
    "release-check" { Invoke-ReleaseCheck }
    "release"      { Invoke-Release }
    "sequence-check"   { Invoke-SequenceCheck }
    "sequence-advance" { Invoke-SequenceAdvance }
    "review-check" { Invoke-ReviewCheck }
    "review-run"   { Invoke-ReviewRun }
    "review-apply" { Invoke-ReviewApply }
    "master-check" { Invoke-MasterCheck }
    "master-run"   { Invoke-MasterRun }
    "master-apply" { Invoke-MasterApply }
    "verify"       { Invoke-Verify }
    "preset"       { Invoke-Preset }
    "integrity-clear" { Invoke-IntegrityClear }
    "cycle"        { Invoke-Cycle }
    "run-next"     { Invoke-Cycle -CommandLabel "run-next" }
    "loop"         { Invoke-Loop }
    default {
        if ([string]::IsNullOrWhiteSpace($Command)) {
            Invoke-Menu
        } else {
            # v3.19.0: the card first, then every other command on one line each. COMMANDS.md
            # has the same list, grouped; the test suite keeps the two and the dispatch in step.
            Write-Host ""
            Write-Host "Usage: handoff.ps1 <command> [options]"
            Write-Host ""
            Write-Host "The five commands you need:"
            foreach ($cardEntry in $CommandCard) { Write-Host ("  {0,-26}{1}" -f $cardEntry.Command, $cardEntry.Summary) }
            Write-Host "  No command opens a menu with these five. HANDOFF.cmd, where installed, opens the roles window on a double-click."
            Write-Host ""
            Write-Host "More commands (each one line; COMMANDS.md groups them):"
            Write-Host "  doctor -CheckUpdates      Also compare the installed version with the latest on GitHub."
            Write-Host '  start "<request>" -Clip   Also copy the Master entry prompt to the clipboard.'
            Write-Host "  roles [-WindowOff] [-SetRole <role> -SetTool <tool>] [-ReviewIndependence <separate-tool|fresh-context>] [-Yes]  Show who holds each role, turn the window off, or change one."
            Write-Host "  status                    Show current handoff state, role binding, and commit status."
            Write-Host "  user-next                 Show the single next user action."
            Write-Host "  next [-Clip]              Generate NEXT_TURN.md and print the paste instruction."
            Write-Host "  wait [-TimeoutSeconds N]  Wait for the background run to finish, then print its result."
            Write-Host "  models [-ModelProfile P] [-Model M] [-CodexModel M] [-CodexEffort E]  Show which Claude and Codex models would run. Read-only."
            Write-Host "  adapters                  Show which roles the tool can run itself and which are manual."
            Write-Host "  setup [-Players `"<tool[,tool]>`"] [-Master `"<tool>`"] [-Window] [-Yes]  Choose the players and the Master; a fresh install needs this once."
            Write-Host "  cycle [-BudgetUsd N] [-TimeoutSeconds N] [-ModelProfile P] [-Model M] [-AllowModelEscalation] [-Yes]  Run one bounded turn, then prepare the next handoff."
            Write-Host "  run-next [-BudgetUsd N] [-TimeoutSeconds N] [-Yes]  Alias of cycle."
            Write-Host "  loop [-MaxTurns N] [-BudgetUsd N] [-SessionBudgetUsd N] [-TimeoutSeconds N] [-ModelProfile P] [-Model M] [-AllowModelEscalation] [-IncludeMaster] [-IncludeReviewer] [-Yes]  Run a bounded series of turns; never commits."
            Write-Host "  review-check              Dry-run the Reviewer capture plan. Mutates nothing."
            Write-Host "  review-run [-TimeoutSeconds N] [-CodexModel M] [-CodexEffort E] [-AllowModelEscalation] [-Yes]  Run a read-only review and capture its verdict."
            Write-Host "  review-apply [-Yes]       Apply the captured verdict to AI_HANDOFF.md."
            Write-Host "  master-check              Dry-run the Master capture plan. Mutates nothing."
            Write-Host "  master-run [-TimeoutSeconds N] [-CodexModel M] [-CodexEffort E] [-AllowModelEscalation] [-Yes]  Run a read-only Master analysis and capture its route."
            Write-Host "  master-apply [-Yes]       Apply the captured Master route to AI_HANDOFF.md."
            Write-Host "  verify [-TimeoutSeconds N]  Run the project's checks and record the result in VERIFY_LAST.json. Reports; does not block."
            Write-Host "  preset [-Set <standard|critical|quick>] [-Yes]  Show or set the task's depth level; critical needs two reviews, quick none (you review)."
            Write-Host "  integrity-clear           Lift the integrity hold after you checked the protocol files yourself. Checks they can be written and the Status; restores nothing. Typed by you; no -Yes."
            Write-Host "  commit-check [-Message `"<msg>`"]  Dry-run the guarded commit plan. Never mutates git."
            Write-Host "  commit-approved -Message `"<msg>`" -Authorize `"I_AUTHORIZE_COMMIT`"  Create the approved local commit. No push, tag or release."
            Write-Host "  release-check -Version vX.Y.Z  Dry-run the guarded release plan. Never mutates git."
            Write-Host "  release -Version vX.Y.Z -Message `"<msg>`" -Authorize `"I_AUTHORIZE_RELEASE_vX.Y.Z`"  Run the authorized release."
            Write-Host "  task-next [-NextTask `"<task>`"] [-Yes]  Close the finished task and open the next one. No git action."
            Write-Host "  sequence-add -NextTask `"<task>`"  Append a pending task to AI_SEQUENCE.md. No git action."
            Write-Host "  sequence-check -ReleasedVersion vX.Y.Z -Commit <sha> -Tag vX.Y.Z [-NextTask `"<task>`"]  Dry-run the sequence advance."
            Write-Host "  sequence-advance -ReleasedVersion vX.Y.Z -Commit <sha> -Tag vX.Y.Z -NextTask `"<task>`" [-SupersededVersions `"vA.B.C`"]  Advance the plan after a release. Never runs git."
            Write-Host ""
        }
    }
}

