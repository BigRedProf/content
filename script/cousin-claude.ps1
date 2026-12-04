<#
===============================================================================
COUSIN CLAUDE DISPATCHER (pilot, BigRedProf/content#11, BigRedProf/data#94,
BigRedProf/plai#16/#24)
===============================================================================

A deliberately dumb scheduled poller. Every tick it asks GitHub for open issues
labeled BOTH `ready` and `owner:cousin-claude` (and not `needs-russell`) in each
repository configured with `enabled = $true` in $Repos below. A repository can
stay listed with `enabled = $false`: its clone, state and logs keep working (an
in-flight claim still recovers, a parked issue still shows in Status) but no
NEW issue in it is claimed, so pausing one repository is a one-line config
change here, not a second installation or a loss of history. Nothing eligible
anywhere -> it logs "idle" and exits: no model starts, so an idle tick spends
zero Claude tokens. Something matches -> it claims ONE issue in ONE repository,
posts an acknowledgement, and starts one fresh, bounded, headless `claude -p`
session in that repository's own dedicated clone. The worker does the work,
opens a PR, posts a checkpoint and hands the labels back. The next ready issue
is picked up by the next tick.

ONE WORKER, SEVERAL REPOSITORIES. There is a single scheduled task, a single
lock and a single claim on this machine, so adding a repository cannot produce
two racing MIKE workers. Enabled repositories are polled round-robin: a tick
starts looking at the enabled repository AFTER the one served last, so a
steady queue in one repository cannot starve another. Each repository gets its
own clone under work\, and a worker is refused if its clone's `origin` is not
that repository.

Actions:

	Tick       one poll (what Task Scheduler runs every 5 minutes)
	Install    copy this script out of the repository, ensure the pilot labels
	           exist in every repository in $Repos (enabled or not), and
	           register the task
	Enable     resume polling
	Disable    stop polling (the stop command; a running worker finishes)
	Uninstall  remove the scheduled task (state and logs are kept)
	Status     scheduled task, every known repository with its enabled state,
	           current claim, recent log

Everything lives under %USERPROFILE%\.bigredprof\dispatcher (not AppData; see
$DispatcherRoot below):

	cousin-claude.ps1   installed copy the scheduled task runs
	config.json         machine paths captured at install time
	state.json          claim, per-issue attempts, daily session counts
	tick.lock           held for a whole tick; the OS frees it if the tick dies
	logs\dispatcher.log one line per decision
	logs\runs.jsonl     one record per worker run (exit, tokens, cost)
	logs\run-*.json     the worker's own output
	work\<repo>         one worker clone per repository (never your checkout)

Concurrency: one MIKE worker across all enabled repositories. Task Scheduler
ignores a new instance while one runs, and the tick holds an exclusive lock for
its whole life, so overlapping ticks exit as "busy". A claim is written to
state.json BEFORE anything is posted or started. If a tick finds a claim it did
not finish, the earlier tick is dead (it would still hold the lock); the claim
is recovered only after confirming the recorded claude process has stopped,
killing it first if it outlived its expiry.

This script is self-contained on purpose: the installed copy runs outside the
repository, so it cannot dot-source script/common.ps1.
===============================================================================
#>
param(
	[ValidateSet('Tick', 'Install', 'Enable', 'Disable', 'Uninstall', 'Status')]
	[string] $Action = 'Status'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

<#
The repositories this dispatcher knows about. Adding or pausing one is a
configuration change here, not a second installation: there is still one
scheduled task, one lock and one claim.

	name           owner/repo on GitHub
	clone          leaf directory under work\ for this repository's clone
	defaultBranch  branch a worker starts from and opens pull requests against
	notes          repository-specific cautions handed to the worker, on top of
	               that repository's own AGENTS.md
	enabled        $false pauses NEW claims in this repository only: its entry,
	               clone, state and logs are untouched, so re-enabling it later
	               is flipping this one value back, not reinstalling. A claim
	               already open when this flips keeps recovering either way,
	               because recovery (Resolve-StaleClaim/Complete-Run) is keyed
	               by the claim's own recorded repo, not by $Repos.
	cjHandoff      $true if a completed worker must also hand its pull request
	               to CJ with a PR comment (BigRedProf/content#22). CJ's
	               receiver is proven only for Data (BigRedProf/data#98/#99);
	               omit this key, do not set it $true, elsewhere until that is
	               proven separately.

Plai pilot (BigRedProf/plai#16, BigRedProf/content#24): content and data are
disabled for new claims so the isolated Plai operating-loop pilot is the only
source of new work while it is being proven. This does not touch their clones,
state.json history or logs, and a worker already running in either when this
version installs is left to finish. Roll back by setting content/data back to
`enabled = $true` and plai back to `enabled = $false`, then re-run
`task dispatch:install` on MIKE.
#>
$Repos = @(
	@{
		name = 'BigRedProf/content'
		clone = 'content'
		defaultBranch = 'main'
		notes = 'Do not change story schemas.'
		enabled = $false
	}
	@{
		name = 'BigRedProf/data'
		clone = 'data'
		defaultBranch = 'main'
		notes = 'This repository is the base of the BigRedProf stack: content, stories and digihouse all consume its published packages, so a change to a public contract ripples outward. Do not change a published wire format, a serialized representation, or a public signature unless the issue explicitly asks for it. The build target is src/Data.sln, not the repository root.'
		cjHandoff = $true
		enabled = $false
	}
	@{
		name = 'BigRedProf/plai'
		clone = 'plai'
		defaultBranch = 'main'
		notes = 'This is the isolated operating-loop pilot (BigRedProf/plai#16). Read WORKFLOW.md: the issue owns the handoff, CJ wakes on owner:cj labels and issue comments, and Russell alone merges. Avoid Tape-specific tasks while the Libraries backup direction is unsettled.'
		enabled = $true
	}
)

$ReadyLabel = 'ready'
$OwnerLabel = 'owner:cousin-claude'
$ParkLabel = 'needs-russell'
# Plai's issue workflow uses a different founder label; content/data retain theirs.
function Get-ParkLabel([string] $Repo)
{
	if ($Repo -eq 'BigRedProf/plai') { return 'owner:russell' }
	return $ParkLabel
}
$TaskPath = '\BigRedProf\'
$TaskName = 'Cousin Claude dispatcher'
$IntervalMinutes = 5
$SessionTimeoutMinutes = 40
$ClaimTtlMinutes = 50
# A cost guard, not a concurrency guard: concurrency is the single lock. The cap
# is shared across every enabled repository, because there is only one worker.
$DailySessionCap = 12
$MaxAttempts = 2

# Not under AppData: processes started from the MSIX-packaged Claude desktop
# app have AppData writes redirected into the package's private storage, so an
# install run from there was invisible to Task Scheduler.
$DispatcherRoot = Join-Path $env:USERPROFILE '.bigredprof\dispatcher'
$LogDir = Join-Path $DispatcherRoot 'logs'
$StatePath = Join-Path $DispatcherRoot 'state.json'
$ConfigPath = Join-Path $DispatcherRoot 'config.json'
$LockPath = Join-Path $DispatcherRoot 'tick.lock'
$WorkRoot = Join-Path $DispatcherRoot 'work'
$InstalledScript = Join-Path $DispatcherRoot 'cousin-claude.ps1'

# -----------------------------------------------------------------------------
# Plumbing
# -----------------------------------------------------------------------------

function Write-Log
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Message
	)

	$line = '{0:yyyy-MM-ddTHH:mm:ssK} {1}' -f (Get-Date), $Message
	Add-Content -LiteralPath (Join-Path $LogDir 'dispatcher.log') -Value $line -Encoding utf8
	Write-Host $line
}

function Read-JsonFile
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Path,

		[Parameter(Mandatory = $true)]
		[hashtable] $Default
	)

	if (-not (Test-Path -LiteralPath $Path -PathType Leaf))
	{
		return $Default
	}

	return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable)
}

function Save-State
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State
	)

	# Write-then-rename, so a crash mid-write cannot leave half a state file.
	$temporary = "$StatePath.tmp"
	$State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporary -Encoding utf8
	Move-Item -LiteralPath $temporary -Destination $StatePath -Force
}

function Invoke-Native
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Command,

		[Parameter(Mandatory = $true)]
		[string[]] $Arguments
	)

	$output = & $Command @Arguments 2>&1

	if ($LASTEXITCODE -ne 0)
	{
		throw "Command failed with exit code ${LASTEXITCODE}: $Command $($Arguments -join ' ')`n$($output -join "`n")"
	}

	return $output
}

# -----------------------------------------------------------------------------
# Repositories
# -----------------------------------------------------------------------------

function Get-WorkDir
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $RepoConfig
	)

	return Join-Path $WorkRoot $RepoConfig['clone']
}

# The repositories eligible for a NEW claim. Recovery of a claim already open
# in a disabled repository does not go through this: it is keyed by the
# claim's own recorded repo, not by this list.
function Get-EnabledRepos
{
	return , @($Repos | Where-Object { $_['enabled'] })
}

<#
The order this tick looks at enabled repositories: the one AFTER whichever was
served last comes first. Without this, walking the list in a fixed order would
let a steady queue in the first repository starve every other one.
#>
function Get-RepoSearchOrder
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State
	)

	# Not @(Get-EnabledRepos): that function already returns its array via the
	# unary-comma idiom (`return , @(...)`) so the pipeline emits it as a single
	# object. Wrapping that single object in another @() nests it one level
	# deeper, leaving $repos a 1-element array whose only element is the real
	# list, so $repos[0]['name'] works but $repos | ForEach-Object { $_['name'] }
	# does not.
	$repos = Get-EnabledRepos

	if ($repos.Count -eq 0)
	{
		return , @()
	}

	$names = @($repos | ForEach-Object { $_['name'] })
	$index = $names.IndexOf([string]$State['lastRepo'])

	if ($index -lt 0)
	{
		return , @($repos)
	}

	return , @(0 .. ($repos.Count - 1) | ForEach-Object { $repos[($index + 1 + $_) % $repos.Count] })
}

function Add-IssueComment
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Repo,

		[Parameter(Mandatory = $true)]
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $Body
	)

	# --body-file, not --body: the body is multi-line and must not be re-parsed
	# by a shell.
	$bodyPath = Join-Path $DispatcherRoot 'comment.md'
	Set-Content -LiteralPath $bodyPath -Value $Body -Encoding utf8
	Invoke-Native 'gh' @('issue', 'comment', "$Number", '-R', $Repo, '--body-file', $bodyPath) | Out-Null
}

function Get-IssueLabels
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Repo,

		[Parameter(Mandatory = $true)]
		[int] $Number
	)

	$json = Invoke-Native 'gh' @('issue', 'view', "$Number", '-R', $Repo, '--json', 'labels,state')
	$issue = ($json -join "`n") | ConvertFrom-Json -AsHashtable
	return @($issue['labels'] | ForEach-Object { $_['name'] })
}

function Get-LocalDay
{
	return (Get-Date).ToString('yyyy-MM-dd')
}

# -----------------------------------------------------------------------------
# Tick
# -----------------------------------------------------------------------------

function Get-EligibleIssues
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $RepoConfig
	)

	$repo = $RepoConfig['name']
	$parkLabelForRepo = Get-ParkLabel $repo

	# No "updated since" filter: an eligible issue stays discoverable until a
	# worker hands its labels back or it is parked.
	$json = Invoke-Native 'gh' @(
		'issue', 'list', '-R', $repo, '--state', 'open',
		'--label', $ReadyLabel, '--label', $OwnerLabel,
		'--json', 'number,title,labels', '--limit', '50'
	)

	$issues = @(($json -join "`n") | ConvertFrom-Json -AsHashtable)
	$eligible = @(
		$issues | Where-Object {
			$names = @($_['labels'] | ForEach-Object { $_['name'] })
			-not ($names -contains $parkLabelForRepo)
		} | Sort-Object { $_['number'] }
	)

	return , $eligible
}

function Get-IssueKey
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Repo,

		[Parameter(Mandatory = $true)]
		[int] $Number
	)

	return "$Repo#$Number"
}

function Get-IssueRecord
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State,

		[Parameter(Mandatory = $true)]
		[string] $Repo,

		[Parameter(Mandatory = $true)]
		[int] $Number
	)

	$key = Get-IssueKey $Repo $Number

	if (-not $State['issues'].ContainsKey($key))
	{
		$State['issues'][$key] = @{ attempts = 0; notified = @() }
	}

	return $State['issues'][$key]
}

<#
Bring a state file written by the single-repository dispatcher up to date. It
keyed issues by bare number, which is ambiguous once there is more than one
repository, and it recorded no repository on its claim. Both meant content.
#>
function Update-StateSchema
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State
	)

	$legacyRepo = 'BigRedProf/content'
	$legacyKeys = @($State['issues'].Keys | Where-Object { $_ -notmatch '#' })

	foreach ($key in $legacyKeys)
	{
		$State['issues']["$legacyRepo#$key"] = $State['issues'][$key]
		$State['issues'].Remove($key)
	}

	if ($null -ne $State['claim'] -and -not $State['claim']['repo'])
	{
		$State['claim']['repo'] = $legacyRepo
	}

	if ($legacyKeys.Count -gt 0)
	{
		Write-Log "migrated $($legacyKeys.Count) issue record(s) to repository-qualified keys"
		Save-State $State
	}
}

function Test-ClaudeLoggedIn
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $ClaudePath
	)

	# Zero tokens: this only reads local credentials.
	$raw = & $ClaudePath auth status 2>&1

	if ($LASTEXITCODE -ne 0)
	{
		return $false
	}

	try
	{
		return [bool](($raw -join "`n") | ConvertFrom-Json -AsHashtable)['loggedIn']
	}
	catch
	{
		return $false
	}
}

function Register-FailedAttempt
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State,

		[Parameter(Mandatory = $true)]
		[string] $Repo,

		[Parameter(Mandatory = $true)]
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId,

		[Parameter(Mandatory = $true)]
		[string] $Outcome,

		[Parameter(Mandatory = $true)]
		[string] $Detail
	)

	$record = Get-IssueRecord $State $Repo $Number
	$record['attempts'] = [int]$record['attempts'] + 1
	$parked = $record['attempts'] -ge $MaxAttempts
	$parkLabelForRepo = Get-ParkLabel $Repo

	if ($parked)
	{
		$nextAction = "Stopped after $($record['attempts']) failed attempts. Read the run log on MIKE, fix the cause, then remove ``$parkLabelForRepo`` to retry."
		$nextOwner = $parkLabelForRepo
	}
	else
	{
		$nextAction = 'The dispatcher will retry on a later tick.'
		$nextOwner = $OwnerLabel
	}

	$signatureAndOwner = if ($Repo -eq 'BigRedProf/plai') { "—MIKE dispatcher`nNext owner: $nextOwner" } else { "Next owner: $nextOwner`n`n—MIKE dispatcher" }
	$body = @"
Status: $(if ($parked) { 'needs-russell' } else { 'blocked' })
What I did: Dispatcher run ``$RunId`` ended as **$Outcome** (attempt $($record['attempts']) of $MaxAttempts). $Detail
Evidence: MIKE log ``%USERPROFILE%\.bigredprof\dispatcher\logs\run-$RunId.json``
Next action: $nextAction
$signatureAndOwner
"@
	if ($parked)
	{
		$editArgs = @('issue', 'edit', "$Number", '-R', $Repo, '--add-label', $parkLabelForRepo)
		if ($Repo -eq 'BigRedProf/plai') { $editArgs += @('--remove-label', $OwnerLabel, '--remove-label', $ReadyLabel, '--add-assignee', 'BigRedProf') }
		Invoke-Native 'gh' $editArgs | Out-Null
	}
	Add-IssueComment $Repo $Number $body

	Write-Log "$Repo#$Number run $RunId $Outcome; attempts=$($record['attempts']) parked=$parked"
}

function Resolve-StaleClaim
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State
	)

	$claim = $State['claim']

	if ($null -eq $claim)
	{
		return $true
	}

	$repo = [string]$claim['repo']

	# This tick holds the lock, so the tick that wrote the claim is gone. Its
	# claude process may not be.
	$process = $null

	if ($claim['pid'])
	{
		$process = Get-Process -Id $claim['pid'] -ErrorAction SilentlyContinue

		if ($process -and $process.StartTime.ToUniversalTime().Ticks -ne [long]$claim['pidStartTicks'])
		{
			# The PID was reused by an unrelated process.
			$process = $null
		}
	}

	$killed = $false

	if ($process)
	{
		if ((Get-Date).ToUniversalTime().Ticks -lt [long]$claim['expiresTicks'])
		{
			Write-Log "claim $($claim['runId']) on $repo#$($claim['issue']): worker pid $($claim['pid']) still running; waiting"
			return $false
		}

		Write-Log "claim $($claim['runId']) expired with pid $($claim['pid']) alive; killing it"
		$process.Kill($true)
		$process.WaitForExit(30000) | Out-Null
		$killed = $true
	}

	# The worker is confirmed stopped. It may have finished and handed off after
	# its tick died, so judge it by what it left behind, not by the dead tick.
	$runId = [string]$claim['runId']
	$result = Read-WorkerResult $runId
	$runOutcome = if ($killed) { 'timeout' } elseif ($null -eq $result) { 'abandoned' } elseif ($result['is_error']) { 'error' } else { 'finished' }
	Write-Log "recovering claim $runId on $repo#$($claim['issue']): worker stopped, run outcome $runOutcome"

	$started = if ($claim['startedUtc'] -is [datetime]) { $claim['startedUtc'].ToString('o') } else { [string]$claim['startedUtc'] }
	Complete-Run $State $repo ([int]$claim['issue']) $runId @{ outcome = $runOutcome; exitCode = $null; result = $result } `
		$started (Get-Date).ToString('o') -Recovered $true
	return $true
}

function Initialize-WorkClone
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $RepoConfig
	)

	$repo = $RepoConfig['name']
	$branch = $RepoConfig['defaultBranch']
	$workDir = Get-WorkDir $RepoConfig

	if (-not (Test-Path -LiteralPath (Join-Path $workDir '.git')))
	{
		New-Item -ItemType Directory -Force -Path (Split-Path $workDir) | Out-Null
		Invoke-Native 'git' @('clone', "https://github.com/$repo.git", $workDir) | Out-Null
	}

	# A worker must never run in another repository's clone: one misdirected
	# worker would push a branch and open a pull request against the wrong
	# project. Verified every tick, not only when the clone is created.
	$origin = ([string](Invoke-Native 'git' @('-C', $workDir, 'remote', 'get-url', 'origin') | Select-Object -First 1)).Trim()

	if ($origin -notmatch "[:/]$([regex]::Escape($repo))(\.git)?/?$")
	{
		throw "Work clone '$workDir' has origin '$origin', which is not $repo. Refusing to start a $repo worker there."
	}

	Invoke-Native 'git' @('-C', $workDir, 'fetch', 'origin', '--prune') | Out-Null
	Invoke-Native 'git' @('-C', $workDir, 'checkout', '--force', '-B', $branch, "origin/$branch") | Out-Null
	Invoke-Native 'git' @('-C', $workDir, 'clean', '-fdx') | Out-Null
	return $workDir
}

function Get-WorkerPrompt
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $RepoConfig,

		[Parameter(Mandatory = $true)]
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId
	)

	$repo = $RepoConfig['name']
	$branch = $RepoConfig['defaultBranch']
	$cjHandoffStep = ''

	if ($RepoConfig['cjHandoff'])
	{
		$cjHandoffStep = @"

3a. This repository's CJ receiver wakes on a pull request comment, not an issue comment or a label, and nobody is going to forward this PR for you. Once the branch is pushed and the pull request from step 3 is open at its current head commit:
    - Check the PR's existing comments first. If one already contains ``Next owner: owner:cj`` for this exact head SHA, a handoff already happened for this commit; do not post a second one. This matters most on a replayed or recovered run.
    - Otherwise post exactly one new comment on the pull request itself (``gh pr comment``, not ``gh issue comment``) in this format:

      Handoff to CJ: <one-line summary>
      Source issue: #$Number
      Head: <full commit SHA of this push>
      What I did: <summary>
      Test evidence: <task verify result, or why it was not run>
      Outstanding: CI <pending/status>; Codex review <pending/status>; QA <pending/status>
      Next owner: owner:cj

      —Cousin Claude

      Report CI, Codex review, and QA as pending or not yet reported unless you have direct evidence one of them already finished; CJ, not you, decides whether to wait, acknowledge, request developer fixes, or route for founder review. You may also add the existing ``owner:cj`` label to the pull request, but the comment above, not the label, is the signal CJ's receiver actually watches.
    - If ``gh pr comment`` fails, do not report ``Status: done`` in step 5. Keep ``$ReadyLabel`` and ``$OwnerLabel`` on the issue, say exactly what failed, and let the next tick retry the PR comment; ownership must not silently drop.
    - If you are back on this issue because CJ or a reviewer left a request for developer corrections on the pull request, make the fix and push it (which moves the head SHA), then post a fresh handoff comment for the new head using the same check above.
"@
	}

	if ($repo -eq 'BigRedProf/plai')
	{
		return @"
Do the next step on $repo#$Number. You are Cousin Claude, started unattended by the MIKE dispatcher (run $RunId). Follow AGENTS.md and WORKFLOW.md in this fresh clone. The GitHub ISSUE holds ownership and durable state; the PR holds code and line comments. Work only on this issue and never merge, approve, publish, release, tag, deploy, or change market-lab/.

1. Read the complete issue and comments with gh issue view $Number -R $repo --comments. Check its current owner label and existing PR/branch. If this is a correction return, read CJ's latest issue comment and each linked PR review thread before changing code.
2. Work on cousin-claude/issue-$Number, continuing an existing branch if present. Change only what the issue asks; run relevant verification and record actual results. If automated review or CI is pending, record it as pending, not clean.
3. Push and open or update one PR to $branch. Its body MUST include Closes #$Number. Never merge it. If a PR for this issue already exists, reuse it; capture its current full head SHA.
4. For a completed PR, first inspect the issue's signed handoff comments for this PR and exact head SHA. If an identical CJ handoff is already present, do not repeat it. Otherwise, remove $ReadyLabel and $OwnerLabel and add owner:cj on the ISSUE in one gh issue edit, then post exactly one signed ISSUE comment (not a PR comment) linking the PR and full head SHA, with what changed, actual test/CI/review status, specific next action, and a final line Next owner: owner:cj. Put —Cousin Claude immediately before that final line. The label and comment can each wake CJ; she deduplicates against issue state. If the comment fails, leave owner:cj on the issue and retry only the missing comment; never report a successful handoff without it.
5. If a founder decision is required instead, remove $ReadyLabel and $OwnerLabel, add owner:russell, assign BigRedProf on the issue, and comment with the question, recommendation, consequences, and final line Next owner: owner:russell. If work is blocked for another reason, remove $ReadyLabel but keep $OwnerLabel, and comment with the exact blocker and Next owner: owner:cousin-claude. Sign each comment.
6. Read back final issue labels and comment. There must be exactly one owner label. Stop after this one issue.

Repository notes: $($RepoConfig['notes'])
"@
	}
	return @"
Do the next step on $repo#$Number.

You are Cousin Claude, started unattended by the MIKE dispatcher (run $RunId). Nobody is watching this session and nobody will answer a question here: all memory lives on the GitHub issue. Your working directory is a fresh clone of $repo on $branch. Every command you run belongs to $repo; the dispatcher serves several repositories and this session is for that one alone. Follow its AGENTS.md and CODING_GUIDELINES.md.

Repository notes: $($RepoConfig['notes'])

1. Read the issue body and every comment: gh issue view $Number -R $repo --comments
   The latest checkpoint comment, if any, says where the work stands. Check for earlier work: gh pr list -R $repo --head cousin-claude/issue-$Number --state all
2. Do the work on branch cousin-claude/issue-$Number (continue it if it exists). Change only what the issue asks. Run ``task verify`` before pushing if you changed anything it builds or tests.
3. Push the branch and open (or update) a pull request against $branch whose body references #$Number. Never merge, publish, release, tag, deploy, or push to $branch or an integration branch.
$cjHandoffStep
4. If AGENTS.md says an automated reviewer comments on pull requests, follow what it says about reading that review before calling the pull request ready. Ask whether it has reviewed at all before asking what it found, because an empty findings list reads the same whether the review was clean or has not arrived yet. Address each finding or say why not. If it has not posted yet, say exactly that in your checkpoint rather than implying the review was clean.
5. Post exactly one checkpoint comment on the issue in this format:

Status: done | blocked | needs-russell
What I did:
Evidence: PR, CI, review, or other links
Next action:
Next owner: needs-russell | owner:cousin-claude | (none: PR awaiting review)

—Cousin Claude

6. Hand off with labels, then stop:
   - Done, PR open for review: gh issue edit $Number -R $repo --remove-label $ReadyLabel --remove-label $OwnerLabel
   - Needs a founder decision: put the question, your recommendation, and the consequence of each option in the checkpoint, then: gh issue edit $Number -R $repo --remove-label $ReadyLabel --add-label $ParkLabel
   - Blocked by anything else: say exactly what in the checkpoint, then remove the $ReadyLabel label.

Do not start any other issue, in this repository or any other; the dispatcher does that.
"@
}

function Get-WorkerSettings
{
	# dontAsk: anything not allowed here is denied, since nobody can approve a
	# prompt. Deny rules win over allow rules.
	$allow = @('Read', 'Edit', 'Write', 'Glob', 'Grep')

	foreach ($tool in @('Bash', 'PowerShell'))
	{
		foreach ($command in @('git', 'gh', 'task', 'dotnet', 'ls', 'cat', 'head', 'tail', 'grep', 'find', 'wc', 'pwd', 'Get-ChildItem', 'Get-Content'))
		{
			$allow += "$tool($command *)"
			$allow += "$tool($command)"
		}
	}

	$deny = @()

	foreach ($tool in @('Bash', 'PowerShell'))
	{
		# The tag rules matter most in data, where CI publishes to nuget.org on a
		# `v*` tag and a published version is permanent and immutable.
		foreach ($command in @('gh pr merge', 'gh release', 'gh api', 'gh repo', 'gh workflow', 'gh secret', 'git tag', 'git push origin main', 'git push origin HEAD:main', 'git push origin integration', 'git push --tags', 'git push --follow-tags', 'git push origin --tags', 'git push origin refs/tags', 'git push --force', 'git push -f', 'task release', 'task pack', 'task pack:local', 'task use:local', 'dotnet nuget'))
		{
			$deny += "$tool($command *)"
			$deny += "$tool($command)"
		}
	}

	return @{
		permissions = @{
			defaultMode = 'dontAsk'
			allow = $allow
			deny = $deny
		}
	}
}

function Invoke-Worker
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State,

		[Parameter(Mandatory = $true)]
		[hashtable] $Config,

		[Parameter(Mandatory = $true)]
		[hashtable] $RepoConfig,

		[Parameter(Mandatory = $true)]
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId
	)

	$repo = $RepoConfig['name']
	$workDir = Get-WorkDir $RepoConfig
	$promptPath = Join-Path $LogDir "run-$RunId.prompt.md"
	$settingsPath = Join-Path $LogDir "run-$RunId.settings.json"
	$outPath = Join-Path $LogDir "run-$RunId.json"
	$errPath = Join-Path $LogDir "run-$RunId.err.log"

	Set-Content -LiteralPath $promptPath -Value (Get-WorkerPrompt $RepoConfig $Number $RunId) -Encoding utf8
	Get-WorkerSettings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $settingsPath -Encoding utf8

	# The prompt goes in on stdin, so no argument needs shell quoting.
	$process = Start-Process -FilePath $Config['claudePath'] `
		-ArgumentList @('-p', '--output-format', 'json', '--settings', $settingsPath, '--no-session-persistence') `
		-WorkingDirectory $workDir `
		-RedirectStandardInput $promptPath `
		-RedirectStandardOutput $outPath `
		-RedirectStandardError $errPath `
		-NoNewWindow -PassThru

	$State['claim']['pid'] = $process.Id
	# Ticks, not ISO strings: ConvertFrom-Json would turn an ISO string back into
	# a DateTime and break the comparison that detects PID reuse.
	$State['claim']['pidStartTicks'] = $process.StartTime.ToUniversalTime().Ticks
	$State['claim']['status'] = 'running'
	Save-State $State
	Write-Log "$repo#$Number run $RunId started claude pid $($process.Id) in $workDir"

	if (-not $process.WaitForExit($SessionTimeoutMinutes * 60 * 1000))
	{
		Write-Log "$repo#$Number run $RunId hit the $SessionTimeoutMinutes-minute timeout; killing pid $($process.Id)"
		$process.Kill($true)
		$process.WaitForExit(30000) | Out-Null
		return @{ outcome = 'timeout'; exitCode = $null; result = $null }
	}

	$result = Read-WorkerResult $RunId

	if ($null -eq $result -or $result['is_error'])
	{
		return @{ outcome = 'error'; exitCode = $process.ExitCode; result = $result }
	}

	return @{ outcome = 'finished'; exitCode = $process.ExitCode; result = $result }
}

function Read-WorkerResult
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $RunId
	)

	# claude -p writes its JSON result to stdout only when the session ends, so
	# a missing or unparseable file means the worker never finished.
	try
	{
		return (Get-Content -LiteralPath (Join-Path $LogDir "run-$RunId.json") -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable)
	}
	catch
	{
		return $null
	}
}

<#
Decide what a finished, failed, or recovered run amounts to, record it, and
release the claim. The issue's labels decide first, because handing them back
is the worker's contract: a worker that handed off counts as handed off even if
the tick that started it died before seeing it finish.
#>
function Complete-Run
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State,

		[Parameter(Mandatory = $true)]
		[string] $Repo,

		[Parameter(Mandatory = $true)]
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId,

		[Parameter(Mandatory = $true)]
		[hashtable] $Run,

		[Parameter(Mandatory = $true)]
		[string] $Start,

		[Parameter(Mandatory = $true)]
		[string] $End,

		[bool] $Recovered = $false
	)

	$labels = Get-IssueLabels $Repo $Number
	$outcome = $Run['outcome']

	if ($labels -contains (Get-ParkLabel $Repo))
	{
		$outcome = 'parked'
	}
	elseif (-not ($labels -contains $ReadyLabel))
	{
		$outcome = 'handed-off'
	}
	elseif ($outcome -eq 'finished')
	{
		$outcome = 'incomplete'
	}

	$result = $Run['result']
	$usage = if ($result) { $result['usage'] } else { $null }
	$runRecord = [ordered]@{
		runId = $RunId
		repo = $Repo
		issue = $Number
		start = $Start
		end = $End
		outcome = $outcome
		recovered = $Recovered
		exitCode = $Run['exitCode']
		numTurns = if ($result) { $result['num_turns'] } else { $null }
		costUsd = if ($result) { $result['total_cost_usd'] } else { $null }
		inputTokens = if ($usage) { $usage['input_tokens'] } else { $null }
		outputTokens = if ($usage) { $usage['output_tokens'] } else { $null }
		cacheReadTokens = if ($usage) { $usage['cache_read_input_tokens'] } else { $null }
		cacheCreationTokens = if ($usage) { $usage['cache_creation_input_tokens'] } else { $null }
	}
	Add-Content -LiteralPath (Join-Path $LogDir 'runs.jsonl') -Value ($runRecord | ConvertTo-Json -Compress) -Encoding utf8

	if ($outcome -in @('handed-off', 'parked'))
	{
		(Get-IssueRecord $State $Repo $Number)['attempts'] = 0
		Write-Log "$Repo#$Number run $RunId $outcome$(if ($Recovered) { ' (recovered)' })"
	}
	else
	{
		$detail = switch ($outcome)
		{
			'timeout' { "The session passed the $SessionTimeoutMinutes-minute limit and was stopped." }
			'error' { "Claude reported an error: $(if ($result) { $result['result'] } else { 'no parseable output' })" }
			'abandoned' { 'The dispatcher tick that started it stopped (crash, reboot, or scheduler timeout), and the worker stopped without finishing or handing the labels back.' }
			default { "The session ended without handing the labels back (``$ReadyLabel`` is still set)." }
		}
		Register-FailedAttempt $State $Repo $Number $RunId $outcome $detail
	}

	$State['claim'] = $null
	Save-State $State
}

<#
Find the one issue this tick should work on: the first eligible issue in the
first repository that has one, searched round-robin. A repository that cannot be
reached is logged and skipped rather than failing the tick, so a problem with
one repository cannot stop another being served.
#>
function Select-NextIssue
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State
	)

	$counts = @()

	foreach ($repoConfig in (Get-RepoSearchOrder $State))
	{
		try
		{
			$eligible = Get-EligibleIssues $repoConfig
		}
		catch
		{
			Write-Log "$($repoConfig['name']): discovery failed, skipped this tick: $($_.Exception.Message -replace "`r?`n", ' | ')"
			continue
		}

		$counts += "$($repoConfig['name'])=$($eligible.Count)"

		if ($eligible.Count -gt 0)
		{
			return @{ repoConfig = $repoConfig; issue = $eligible[0]; counts = $counts }
		}
	}

	return @{ repoConfig = $null; issue = $null; counts = $counts }
}

function Invoke-Tick
{
	New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

	try
	{
		$lock = [System.IO.File]::Open($LockPath, 'OpenOrCreate', 'ReadWrite', 'None')
	}
	catch [System.IO.IOException]
	{
		Write-Log 'busy: another tick holds the lock'
		return
	}

	try
	{
		$config = Read-JsonFile $ConfigPath @{}

		if ($config['ghConfigDir'])
		{
			$env:GH_CONFIG_DIR = $config['ghConfigDir']
		}

		$state = Read-JsonFile $StatePath @{ claim = $null; issues = @{}; sessionsByDay = @{}; lastRepo = $null }
		Update-StateSchema $state

		if (-not (Resolve-StaleClaim $state))
		{
			return
		}

		$selection = Select-NextIssue $state

		if ($null -eq $selection['issue'])
		{
			Write-Log "idle: no open issue labeled $ReadyLabel + $OwnerLabel ($($selection['counts'] -join ', '))"
			return
		}

		$repoConfig = $selection['repoConfig']
		$repo = $repoConfig['name']
		$number = [int]$selection['issue']['number']
		$record = Get-IssueRecord $state $repo $number
		$today = Get-LocalDay
		$sessionsToday = [int]($state['sessionsByDay'][$today] ?? 0)

		if ($sessionsToday -ge $DailySessionCap)
		{
			Write-Log "capped: $sessionsToday sessions today (cap $DailySessionCap); $repo#$number waits"
			return
		}

		if (-not (Test-ClaudeLoggedIn $config['claudePath']))
		{
			Write-Log "blocked: $repo#$number is ready but '$($config['claudePath']) auth status' reports not logged in"

			if (-not (@($record['notified']) -contains 'auth'))
			{
				Add-IssueComment $repo $number @"
MIKE dispatcher found this issue ready but cannot start Cousin Claude: ``claude auth status`` on MIKE reports **not logged in**, so a headless ``claude -p`` would fail. Nothing was claimed. The dispatcher keeps polling every $IntervalMinutes minutes and will start work on its own once the CLI is logged in; it will not post this again.

—MIKE dispatcher
"@
				$record['notified'] = @(@($record['notified']) + 'auth')
				Save-State $state
			}

			return
		}

		# Claim BEFORE any GitHub write or launch.
		$runId = '{0:yyyyMMdd-HHmmss}-{1}-{2}' -f (Get-Date), $repoConfig['clone'], $number
		$now = (Get-Date).ToUniversalTime()
		$state['claim'] = @{
			runId = $runId
			repo = $repo
			issue = $number
			startedUtc = $now.ToString('o')
			expiresUtc = $now.AddMinutes($ClaimTtlMinutes).ToString('o')
			expiresTicks = $now.AddMinutes($ClaimTtlMinutes).Ticks
			status = 'starting'
			pid = $null
			pidStartTicks = $null
			outcome = $null
		}
		$state['sessionsByDay'][$today] = $sessionsToday + 1
		# Recorded at claim time, not at completion, so a run that crashes still
		# rotates the round-robin instead of taking its repository's turn twice.
		$state['lastRepo'] = $repo
		Save-State $state
		Write-Log "claimed $repo#$number as run $runId (eligible: $($selection['counts'] -join ', '))"

		Add-IssueComment $repo $number @"
Picked up by the MIKE dispatcher, run ``$runId``. Starting a fresh headless Cousin Claude session now, in this repository's own worker clone (timeout $SessionTimeoutMinutes minutes). A checkpoint will follow on this issue.

—MIKE dispatcher
"@

		Initialize-WorkClone $repoConfig | Out-Null
		$started = Get-Date
		$run = Invoke-Worker $state $config $repoConfig $number $runId
		$ended = Get-Date

		Complete-Run $state $repo $number $runId $run $started.ToString('o') $ended.ToString('o')
	}
	catch
	{
		Write-Log "error: $($_.Exception.Message -replace "`r?`n", ' | ')"
		throw
	}
	finally
	{
		$lock.Dispose()
	}
}

# -----------------------------------------------------------------------------
# Install / control
# -----------------------------------------------------------------------------

<#
The dispatcher cannot see an issue in a repository that has no pilot labels, and
a missing label is silent: `gh issue list --label ready` simply returns nothing.
Creating them at install time is idempotent and keeps adding a repository down
to a one-line change in $Repos.
#>
function Initialize-Labels
{
	$wanted = @(
		@{ name = $ReadyLabel; color = '0e8a16'; description = 'Explicitly ready for a worker to start' }
		@{ name = $OwnerLabel; color = '1d76db'; description = 'Assigned to Cousin Claude on MIKE' }
		@{ name = $ParkLabel; color = 'b60205'; description = 'Parked for a founder decision; no worker will start' }
	)

	foreach ($repoConfig in $Repos)
	{
		$repo = $repoConfig['name']

		$repoWanted = if ($repo -eq 'BigRedProf/plai') {
			@($wanted[0], $wanted[1], @{ name = 'owner:russell'; color = 'b60205'; description = 'Russell merge or critical decision' })
		} else { $wanted }
		foreach ($label in $repoWanted)
		{
			# --force updates an existing label instead of failing on it.
			Invoke-Native 'gh' @(
				'label', 'create', $label['name'], '-R', $repo,
				'--color', $label['color'], '--description', $label['description'], '--force'
			) | Out-Null
		}

		Write-Log "labels ready in $repo"
	}
}

function Install-Dispatcher
{
	New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
	Copy-Item -LiteralPath $PSCommandPath -Destination $InstalledScript -Force

	$claude = Get-Command claude -ErrorAction SilentlyContinue

	if (-not $claude)
	{
		throw 'claude is not on PATH; install Claude Code first.'
	}

	$names = @($Repos | ForEach-Object { $_['name'] })

	@{
		claudePath = $claude.Source
		ghConfigDir = $env:GH_CONFIG_DIR
		installedFrom = $PSCommandPath
		installedUtc = (Get-Date).ToUniversalTime().ToString('o')
		repos = $names
	} | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding utf8

	Initialize-Labels

	$pwsh = (Get-Command pwsh).Source
	# -WindowStyle Hidden still lets a console flash briefly each tick. On MIKE,
	# `conhost --headless` (which would avoid that) exited without starting pwsh.
	$action = New-ScheduledTaskAction -Execute $pwsh `
		-Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstalledScript`" -Action Tick"
	$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
	$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1) `
		-StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
	# Interactive: runs only while the user is logged on, with their gh keyring
	# and Claude credentials. No password is stored.
	$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

	Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Action $action -Trigger $trigger `
		-Settings $settings -Principal $principal -Force | Out-Null

	Write-Log "installed: task $TaskPath$TaskName every $IntervalMinutes min; claude=$($claude.Source); repos=$($names -join ', ')"
}

function Show-Status
{
	$task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue

	if ($task)
	{
		$info = $task | Get-ScheduledTaskInfo
		Write-Host "Task      : $TaskPath$TaskName ($($task.State))"
		Write-Host "Last run  : $($info.LastRunTime) result $($info.LastTaskResult)"
		Write-Host "Next run  : $($info.NextRunTime)"
	}
	else
	{
		Write-Host 'Task      : not installed'
	}

	$state = Read-JsonFile $StatePath @{ claim = $null; lastRepo = $null }

	foreach ($repoConfig in $Repos)
	{
		$workDir = Get-WorkDir $repoConfig
		$clone = if (Test-Path -LiteralPath (Join-Path $workDir '.git')) { $workDir } else { 'not cloned yet' }
		$enabledState = if ($repoConfig['enabled']) { 'enabled' } else { 'disabled, no new claims' }
		Write-Host "Repository: $($repoConfig['name']) -> $clone ($enabledState)"
	}

	Write-Host "Served last: $(if ($state['lastRepo']) { $state['lastRepo'] } else { 'none' })"
	Write-Host "Claim     : $(if ($state['claim']) { $state['claim'] | ConvertTo-Json -Compress } else { 'none' })"

	$log = Join-Path $LogDir 'dispatcher.log'

	if (Test-Path -LiteralPath $log)
	{
		Write-Host ''
		Get-Content -LiteralPath $log -Tail 15
	}
}

# Dot-sourced (e.g. by script/test-cousin-claude.ps1) to reach the functions
# above without running a real action against GitHub or the scheduled task.
if ($MyInvocation.InvocationName -eq '.')
{
	return
}

switch ($Action)
{
	'Tick' { Invoke-Tick }
	'Install' { Install-Dispatcher }
	'Enable' { Enable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName | Out-Null; Write-Log 'enabled' }
	'Disable' { Disable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName | Out-Null; Write-Log 'disabled: no new ticks will run' }
	'Uninstall' { Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false; Write-Log 'uninstalled' }
	'Status' { Show-Status }
}
