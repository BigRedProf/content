# Script Directory

This directory contains only the genuinely complex, multi-step scripts for this
repository. The simple verbs (`restore`, `build`, `test`, `verify`, `clean`,
`pack`) are defined directly in `Taskfile.yml` — Task is the orchestration
layer, and the repository does not maintain a general-purpose PowerShell build
framework.

## Scripts

| Script       | Invoked by    | Purpose                                                                    |
| ------------ | ------------- | -------------------------------------------------------------------------- |
| `common.ps1` | (dot-sourced) | Shared helpers: `Write-Step`, `Invoke-Checked`, `Test-CommandExists`, `Get-RepoRoot`, `Test-DotEnvEncoding` |
| `cousin-claude.ps1` | `task dispatch:*` | Pilot scheduled dispatcher that starts headless Claude Code for issues labeled `ready` + `owner:cousin-claude`, in this repository and the other repositories it knows about (#11, BigRedProf/data#94, BigRedProf/plai#16/#24). Self-contained; see its header |
| `test-cousin-claude.ps1` | `task dispatch:test` | Pure-function regression check for `Get-RepoSearchOrder`/`Get-EnabledRepos` (zero/one/multiple enabled repositories). Dot-sources `cousin-claude.ps1` for its functions only — no GitHub call, no scheduled task, no state.json write (#26) |
| `doctor.ps1` | `task doctor` | Toolchain diagnostics; checks Task, .NET, `.env` encoding                   |
| `pack-local.ps1` | `task pack:local` | Packs the real NuGet packages into a shared local feed, so sibling repositories can restore a change without publishing a prerelease |
| `use-packages.ps1` | `task use:local` | Points this repository's BigRedProf.* references at a version in the local feed, or `released` to restore them |
| `release.ps1` | `task release` | Tags (and pushes the tag for) a version, which is the step that triggers CI to publish to nuget.org |

The dispatcher is the one script here that is not only about this repository.
One MIKE worker serves every repository listed in its `$Repos` table — today
`content`, `data` and `plai` — through a single scheduled task, a single lock
and a single claim, so adding another repository cannot produce two racing
workers. This file is the source of truth for all of them; `task
dispatch:install` copies it to `%USERPROFILE%\.bigredprof\dispatcher` and the
scheduled task runs that copy, so re-run install after changing it. Each
repository gets its own worker clone under `work\`, and a worker is refused if
its clone's `origin` is not the repository it was started for.

Each `$Repos` entry has its own `enabled` flag. Only enabled repositories are
searched for a new issue to claim; a disabled repository keeps its clone,
state.json history and logs, and a claim already open in it still recovers
normally, so pausing it is a one-line config change, not a second installation
or a loss of history. Since BigRedProf/content#24 (the Plai pilot,
BigRedProf/plai#16), `content` and `data` are `enabled = $false` and `plai` is
`enabled = $true`, so the pilot is the only source of new dispatcher work while
it is being proven.

- **To enable Plai on MIKE**: merge the pull request for #24 into `main`, then
  on MIKE run `git pull` in this repository's checkout followed by `task
  dispatch:install` (install re-copies the script and re-registers the
  scheduled task; a worker already running finishes undisturbed).
- **To roll back to the prior config** (resume new claims in `content`/`data`,
  pause `plai`): edit the `enabled` value on each `$Repos` entry back to its
  prior setting, commit, merge, `git pull` and `task dispatch:install` again —
  or `git revert` the commit that introduced this change and do the same.

A repository can set `cjHandoff = $true` in its `$Repos` entry so a completed
worker also posts a PR comment handing the pull request to CJ, instead of
leaving CJ to be paged in by a human. Proven only for Data so far
(BigRedProf/content#22, BigRedProf/data#98/#99); do not set it for another
repository — including `plai` — before proving CJ's receiver there too.

That is the whole list, and deliberately so. This repository ships a **library**,
not a service: there is no Dockerfile, no container image, and therefore no
`image` or `publish` script. Sibling repositories (`stories`, `digihouse`) have
those because they deploy services.

## Publishing

`BigRedProf.Content.Core` is pushed to nuget.org by
`.github/workflows/dotnet.yml` when a `v*` tag is pushed, not on every push to
`main`. `task release -- <version>` is what pushes that tag. `task pack`
builds the package locally into `artifacts/packages` and deliberately cannot
push, so nothing local can release a package by accident.

## Conventions

- These scripts are invoked by Task in their own `pwsh -File` process, so a
  thrown error propagates as a non-zero exit code. Do not chain them in-process.
- Paths are resolved from `Get-RepoRoot`, never hard-coded.
- Environment comes from the `.env` files, which Task loads before invoking a
  script. Scripts do not load `.env` themselves.

## The .env files MUST be UTF-8

Task's dotenv parser reads UTF-8 only, and on a malformed file its error message
**echoes the file's contents** — so a UTF-16 `.env.local` would leak anything it
holds into the console and any captured log.

This is easy to hit by accident: **Windows PowerShell 5.1's `>` and `>>`
redirection writes UTF-16**. Use pwsh 7, or write the file explicitly:

```powershell
[IO.File]::WriteAllText('.env.local', "KEY=value`n", (New-Object Text.UTF8Encoding $false))
```

Because Task parses these files at startup, it fails *before* it can run any
task — so `task doctor` cannot diagnose this. Run doctor directly instead:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File script/doctor.ps1
```

That is the escape hatch for a repository whose `.env` files stop Task running
at all. `Test-DotEnvEncoding` in `common.ps1` implements the check.

## Common Utilities

`common.ps1` is intentionally versioned per-repository. The canonical source
lives at:

```text
foundation/templates/dotnet/script/common.ps1
```
