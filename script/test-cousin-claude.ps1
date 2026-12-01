<#
Pure-function regression check for Get-RepoSearchOrder / Get-EnabledRepos,
covering the bug from BigRedProf/content#26: Get-RepoSearchOrder wrapped
Get-EnabledRepos's call in an extra @(), nesting the array that function
already returns via the `return , @(...)` idiom. The nested shape made
`$_['name']` fail for every repository, so no new Plai claim could ever be
picked up (BigRedProf/content#25 discussion).

Exercises zero, one, and multiple enabled repositories. Does not touch
GitHub, state.json or the scheduled task: dot-sourcing cousin-claude.ps1
loads its functions only, because of the dot-source guard at the bottom of
that file.

Usage: pwsh -NoProfile -ExecutionPolicy Bypass -File script/test-cousin-claude.ps1
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'cousin-claude.ps1')

function Assert-RepoOrder
{
	param(
		[Parameter(Mandatory = $true)]
		[string] $Case,

		[AllowNull()]
		[string] $LastRepo,

		[Parameter(Mandatory = $true)]
		[AllowEmptyCollection()]
		[string[]] $Expected
	)

	# Mirrors the one real call site (Invoke-Tick's `foreach`): no extra @()
	# around the call, so a regressed double-wrap would surface here too.
	$actual = @()

	foreach ($repoConfig in (Get-RepoSearchOrder @{ lastRepo = $LastRepo }))
	{
		$actual += $repoConfig['name']
	}

	if ($actual.Count -ne $Expected.Count)
	{
		throw "${Case}: expected [$($Expected -join ', ')] but got [$($actual -join ', ')] (count mismatch)"
	}

	for ($i = 0; $i -lt $Expected.Count; $i++)
	{
		if ($actual[$i] -ne $Expected[$i])
		{
			throw "${Case}: expected [$($Expected -join ', ')] but got [$($actual -join ', ')]"
		}
	}

	Write-Host "ok - $Case"
}

# Zero enabled repositories: must not throw, and the tick must see nothing to
# search (the real symptom report was "preventing all new Plai claims").
$Repos = @(
	@{ name = 'a'; enabled = $false }
	@{ name = 'b'; enabled = $false }
)
Assert-RepoOrder 'zero enabled repositories' $null @()

# One enabled repository: the exact shape that broke -- Get-EnabledRepos
# returns a single-element array, which is the case the extra @() nested.
$Repos = @(
	@{ name = 'a'; enabled = $false }
	@{ name = 'b'; enabled = $true }
)
Assert-RepoOrder 'one enabled repository' $null @('b')

# Multiple enabled repositories: round-robin resumes just after lastRepo.
$Repos = @(
	@{ name = 'a'; enabled = $true }
	@{ name = 'b'; enabled = $true }
	@{ name = 'c'; enabled = $true }
)
Assert-RepoOrder 'multiple enabled repositories, rotate after lastRepo' 'b' @('c', 'a', 'b')

# lastRepo no longer in the enabled set (e.g. it was just disabled): falls
# back to natural order instead of throwing.
Assert-RepoOrder 'multiple enabled repositories, unknown lastRepo' 'disabled-repo' @('a', 'b', 'c')

Write-Host 'PASS: script/test-cousin-claude.ps1'
