<#
===============================================================================
COUSIN CLAUDE DISPATCHER (pilot, BigRedProf/content#11)
===============================================================================

A deliberately dumb scheduled poller. Every tick it asks GitHub for open issues
in BigRedProf/content labeled BOTH `ready` and `owner:cousin-claude` (and not
`needs-russell`). Nothing matches -> it logs "idle" and exits: no model starts,
so an idle tick spends zero Claude tokens. Something matches -> it claims ONE
issue, posts an acknowledgement, and starts one fresh, bounded, headless
`claude -p` session in a dedicated clone. The worker does the work, opens a PR,
posts a checkpoint and hands the labels back. The next ready issue is picked up
by the next tick.

Actions:

	Tick       one poll (what Task Scheduler runs every 5 minutes)
	Install    copy this script out of the repository and register the task
	Enable     resume polling
	Disable    stop polling (the stop command; a running worker finishes)
	Uninstall  remove the scheduled task (state and logs are kept)
	Status     scheduled task, current claim, recent log lines

Everything lives under %USERPROFILE%\.bigredprof\dispatcher (not AppData; see
$DispatcherRoot below):

	cousin-claude.ps1   installed copy the scheduled task runs
	config.json         machine paths captured at install time
	state.json          claim, per-issue attempts, daily session counts
	tick.lock           held for a whole tick; the OS frees it if the tick dies
	logs\dispatcher.log one line per decision
	logs\runs.jsonl     one record per worker run (exit, tokens, cost)
	logs\run-*.json     the worker's own output
	work\content        the worker's clone (never your checkout)

Concurrency: one MIKE worker. Task Scheduler ignores a new instance while one
runs, and the tick holds an exclusive lock for its whole life, so overlapping
ticks exit as "busy". A claim is written to state.json BEFORE anything is posted
or started. If a tick finds a claim it did not finish, the earlier tick is dead
(it would still hold the lock); the claim is recovered only after confirming the
recorded claude process has stopped, killing it first if it outlived its expiry.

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

$Repo = 'BigRedProf/content'
$ReadyLabel = 'ready'
$OwnerLabel = 'owner:cousin-claude'
$ParkLabel = 'needs-russell'
$TaskPath = '\BigRedProf\'
$TaskName = 'Cousin Claude dispatcher'
$IntervalMinutes = 5
$SessionTimeoutMinutes = 40
$ClaimTtlMinutes = 50
$DailySessionCap = 8
$MaxAttempts = 2

# Not under AppData: processes started from the MSIX-packaged Claude desktop
# app have AppData writes redirected into the package's private storage, so an
# install run from there was invisible to Task Scheduler.
$DispatcherRoot = Join-Path $env:USERPROFILE '.bigredprof\dispatcher'
$LogDir = Join-Path $DispatcherRoot 'logs'
$StatePath = Join-Path $DispatcherRoot 'state.json'
$ConfigPath = Join-Path $DispatcherRoot 'config.json'
$LockPath = Join-Path $DispatcherRoot 'tick.lock'
$WorkDir = Join-Path $DispatcherRoot 'work\content'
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

function Add-IssueComment
{
	param(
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
	# No "updated since" filter: an eligible issue stays discoverable until a
	# worker hands its labels back or it is parked.
	$json = Invoke-Native 'gh' @(
		'issue', 'list', '-R', $Repo, '--state', 'open',
		'--label', $ReadyLabel, '--label', $OwnerLabel,
		'--json', 'number,title,labels', '--limit', '50'
	)

	$issues = @(($json -join "`n") | ConvertFrom-Json -AsHashtable)
	$eligible = @(
		$issues | Where-Object {
			$names = @($_['labels'] | ForEach-Object { $_['name'] })
			-not ($names -contains $ParkLabel)
		} | Sort-Object { $_['number'] }
	)

	return , $eligible
}

function Get-IssueRecord
{
	param(
		[Parameter(Mandatory = $true)]
		[hashtable] $State,

		[Parameter(Mandatory = $true)]
		[int] $Number
	)

	$key = "$Number"

	if (-not $State['issues'].ContainsKey($key))
	{
		$State['issues'][$key] = @{ attempts = 0; notified = @() }
	}

	return $State['issues'][$key]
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
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId,

		[Parameter(Mandatory = $true)]
		[string] $Outcome,

		[Parameter(Mandatory = $true)]
		[string] $Detail
	)

	$record = Get-IssueRecord $State $Number
	$record['attempts'] = [int]$record['attempts'] + 1
	$parked = $record['attempts'] -ge $MaxAttempts

	if ($parked)
	{
		$nextAction = "Stopped after $($record['attempts']) failed attempts. Read the run log on MIKE, fix the cause, then remove ``$ParkLabel`` to retry."
		$nextOwner = $ParkLabel
	}
	else
	{
		$nextAction = 'The dispatcher will retry on a later tick.'
		$nextOwner = $OwnerLabel
	}

	$body = @"
Status: $(if ($parked) { 'needs-russell' } else { 'blocked' })
What I did: Dispatcher run ``$RunId`` ended as **$Outcome** (attempt $($record['attempts']) of $MaxAttempts). $Detail
Evidence: MIKE log ``%USERPROFILE%\.bigredprof\dispatcher\logs\run-$RunId.json``
Next action: $nextAction
Next owner: $nextOwner

—MIKE dispatcher
"@
	Add-IssueComment $Number $body

	if ($parked)
	{
		Invoke-Native 'gh' @('issue', 'edit', "$Number", '-R', $Repo, '--add-label', $ParkLabel) | Out-Null
	}

	Write-Log "issue #$Number run $RunId $Outcome; attempts=$($record['attempts']) parked=$parked"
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
			Write-Log "claim $($claim['runId']) on #$($claim['issue']): worker pid $($claim['pid']) still running; waiting"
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
	Write-Log "recovering claim $runId on #$($claim['issue']): worker stopped, run outcome $runOutcome"

	$started = if ($claim['startedUtc'] -is [datetime]) { $claim['startedUtc'].ToString('o') } else { [string]$claim['startedUtc'] }
	Complete-Run $State ([int]$claim['issue']) $runId @{ outcome = $runOutcome; exitCode = $null; result = $result } `
		$started (Get-Date).ToString('o') -Recovered $true
	return $true
}

function Initialize-WorkClone
{
	if (-not (Test-Path -LiteralPath (Join-Path $WorkDir '.git')))
	{
		New-Item -ItemType Directory -Force -Path (Split-Path $WorkDir) | Out-Null
		Invoke-Native 'git' @('clone', "https://github.com/$Repo.git", $WorkDir) | Out-Null
	}

	Invoke-Native 'git' @('-C', $WorkDir, 'fetch', 'origin', '--prune') | Out-Null
	Invoke-Native 'git' @('-C', $WorkDir, 'checkout', '--force', '-B', 'main', 'origin/main') | Out-Null
	Invoke-Native 'git' @('-C', $WorkDir, 'clean', '-fdx') | Out-Null
}

function Get-WorkerPrompt
{
	param(
		[Parameter(Mandatory = $true)]
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId
	)

	return @"
Do the next step on $Repo#$Number.

You are Cousin Claude, started unattended by the MIKE dispatcher (run $RunId). Nobody is watching this session and nobody will answer a question here: all memory lives on the GitHub issue. Your working directory is a fresh clone of $Repo on main. Follow AGENTS.md and CODING_GUIDELINES.md.

1. Read the issue body and every comment: gh issue view $Number -R $Repo --comments
   The latest checkpoint comment, if any, says where the work stands. Check for earlier work: gh pr list -R $Repo --head cousin-claude/issue-$Number --state all
2. Do the work on branch cousin-claude/issue-$Number (continue it if it exists). Change only what the issue asks. Run ``task verify`` before pushing if you changed anything it builds or tests.
3. Push the branch and open (or update) a pull request against main whose body references #$Number. Never merge, publish, release, tag, deploy, or push to main. Do not change story schemas.
4. Post exactly one checkpoint comment on the issue in this format:

Status: done | blocked | needs-russell
What I did:
Evidence: PR, CI, or other links
Next action:
Next owner: needs-russell | owner:cousin-claude | (none: PR awaiting review)

—Cousin Claude

5. Hand off with labels, then stop:
   - Done, PR open for review: gh issue edit $Number -R $Repo --remove-label $ReadyLabel --remove-label $OwnerLabel
   - Needs a founder decision: put the question, your recommendation, and the consequence of each option in the checkpoint, then: gh issue edit $Number -R $Repo --remove-label $ReadyLabel --add-label $ParkLabel
   - Blocked by anything else: say exactly what in the checkpoint, then remove the $ReadyLabel label.

Do not start any other issue; the dispatcher does that.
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
		foreach ($command in @('gh pr merge', 'gh release', 'gh api', 'gh repo', 'gh workflow', 'gh secret', 'git tag', 'git push origin main', 'git push origin HEAD:main', 'git push --force', 'git push -f', 'task release', 'task pack', 'task pack:local', 'task use:local', 'dotnet nuget'))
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
		[int] $Number,

		[Parameter(Mandatory = $true)]
		[string] $RunId
	)

	$promptPath = Join-Path $LogDir "run-$RunId.prompt.md"
	$settingsPath = Join-Path $LogDir "run-$RunId.settings.json"
	$outPath = Join-Path $LogDir "run-$RunId.json"
	$errPath = Join-Path $LogDir "run-$RunId.err.log"

	Set-Content -LiteralPath $promptPath -Value (Get-WorkerPrompt $Number $RunId) -Encoding utf8
	Get-WorkerSettings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $settingsPath -Encoding utf8

	# The prompt goes in on stdin, so no argument needs shell quoting.
	$process = Start-Process -FilePath $Config['claudePath'] `
		-ArgumentList @('-p', '--output-format', 'json', '--settings', $settingsPath, '--no-session-persistence') `
		-WorkingDirectory $WorkDir `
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
	Write-Log "issue #$Number run $RunId started claude pid $($process.Id)"

	if (-not $process.WaitForExit($SessionTimeoutMinutes * 60 * 1000))
	{
		Write-Log "issue #$Number run $RunId hit the $SessionTimeoutMinutes-minute timeout; killing pid $($process.Id)"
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

	$labels = Get-IssueLabels $Number
	$outcome = $Run['outcome']

	if ($labels -contains $ParkLabel)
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
		(Get-IssueRecord $State $Number)['attempts'] = 0
		Write-Log "issue #$Number run $RunId $outcome$(if ($Recovered) { ' (recovered)' })"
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
		Register-FailedAttempt $State $Number $RunId $outcome $detail
	}

	$State['claim'] = $null
	Save-State $State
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

		$state = Read-JsonFile $StatePath @{ claim = $null; issues = @{}; sessionsByDay = @{} }

		if (-not (Resolve-StaleClaim $state))
		{
			return
		}

		$eligible = Get-EligibleIssues

		if ($eligible.Count -eq 0)
		{
			Write-Log 'idle: no open issue labeled ready + owner:cousin-claude'
			return
		}

		$issue = $eligible[0]
		$number = [int]$issue['number']
		$record = Get-IssueRecord $state $number
		$today = Get-LocalDay
		$sessionsToday = [int]($state['sessionsByDay'][$today] ?? 0)

		if ($sessionsToday -ge $DailySessionCap)
		{
			Write-Log "capped: $sessionsToday sessions today (cap $DailySessionCap); #$number waits"
			return
		}

		if (-not (Test-ClaudeLoggedIn $config['claudePath']))
		{
			Write-Log "blocked: #$number is ready but '$($config['claudePath']) auth status' reports not logged in"

			if (-not (@($record['notified']) -contains 'auth'))
			{
				Add-IssueComment $number @"
MIKE dispatcher found this issue ready but cannot start Cousin Claude: ``claude auth status`` on MIKE reports **not logged in**, so a headless ``claude -p`` would fail. Nothing was claimed. The dispatcher keeps polling every $IntervalMinutes minutes and will start work on its own once the CLI is logged in; it will not post this again.

—MIKE dispatcher
"@
				$record['notified'] = @(@($record['notified']) + 'auth')
				Save-State $state
			}

			return
		}

		# Claim BEFORE any GitHub write or launch.
		$runId = '{0:yyyyMMdd-HHmmss}-{1}' -f (Get-Date), $number
		$now = (Get-Date).ToUniversalTime()
		$state['claim'] = @{
			runId = $runId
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
		Save-State $state
		Write-Log "claimed #$number as run $runId ($($eligible.Count) eligible)"

		Add-IssueComment $number @"
Picked up by the MIKE dispatcher, run ``$runId``. Starting a fresh headless Cousin Claude session now (timeout $SessionTimeoutMinutes minutes). A checkpoint will follow on this issue.

—MIKE dispatcher
"@

		Initialize-WorkClone
		$started = Get-Date
		$run = Invoke-Worker $state $config $number $runId
		$ended = Get-Date

		Complete-Run $state $number $runId $run $started.ToString('o') $ended.ToString('o')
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

function Install-Dispatcher
{
	New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
	Copy-Item -LiteralPath $PSCommandPath -Destination $InstalledScript -Force

	$claude = Get-Command claude -ErrorAction SilentlyContinue

	if (-not $claude)
	{
		throw 'claude is not on PATH; install Claude Code first.'
	}

	@{
		claudePath = $claude.Source
		ghConfigDir = $env:GH_CONFIG_DIR
		installedFrom = $PSCommandPath
		installedUtc = (Get-Date).ToUniversalTime().ToString('o')
	} | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding utf8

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

	Write-Log "installed: task $TaskPath$TaskName every $IntervalMinutes min; claude=$($claude.Source)"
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

	$state = Read-JsonFile $StatePath @{ claim = $null }
	Write-Host "Claim     : $(if ($state['claim']) { $state['claim'] | ConvertTo-Json -Compress } else { 'none' })"

	$log = Join-Path $LogDir 'dispatcher.log'

	if (Test-Path -LiteralPath $log)
	{
		Write-Host ''
		Get-Content -LiteralPath $log -Tail 15
	}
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
