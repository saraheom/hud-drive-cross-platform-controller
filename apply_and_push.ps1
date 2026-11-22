param(
    [Parameter(Mandatory=$true)][string]$RepoPath,
    [switch]$Push
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Repo = (Resolve-Path -LiteralPath $RepoPath).Path
$ExpectedOrigin = 'saraheom/hud-drive-cross-platform-controller'
$Changed = @(
    'ios/HUDController/Models/HudMapModeSettings.swift',
    'ios/HUDController/UI/NavigationHUDPreviewCard.swift',
    'ios/HUDController/MapMode/HudMapModeCanvas.swift',
    'ios/HUDController/MapMode/U2WMainVideoClient.swift',
    'ios/HUDControllerTests/V90352436RouteSpotlightAndRecoveryTests.swift',
    'ios/HUDController/MapMode/HudRouteSpotlightProcessor.swift'
)
function RunGit {
    param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Arguments)
    & git -C $Repo @Arguments
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') returned $LASTEXITCODE" }
}
$Origin = (& git -C $Repo remote get-url origin).Trim()
if ($LASTEXITCODE -ne 0 -or $Origin -notmatch 'saraheom/hud-drive-cross-platform-controller(\.git)?$') {
    throw "Unexpected repo origin: $Origin"
}
$Branch = (& git -C $Repo branch --show-current).Trim()
if ($Branch -ne 'main') { throw "Please switch to main in GitHub Desktop first; current branch=$Branch" }
$Dirty = @(& git -C $Repo status --porcelain)
if ($Dirty.Count -gt 0) { throw "Repo has uncommitted changes. Commit/stash them before applying the update." }
Write-Host 'Fetching origin/main and verifying fast-forward...'
RunGit fetch origin main
RunGit merge --ff-only origin/main
$PythonExe = 'python'
$PythonArgs = @()
if (Get-Command py -ErrorAction SilentlyContinue) {
    $PythonExe = 'py'
    $PythonArgs = @('-3')
} elseif (-not (Get-Command python -ErrorAction SilentlyContinue)) {
    throw 'Python 3 is required to apply and verify this source patch.'
}
Write-Host 'Editing actual Swift source files and removing retired Route Spotlight processor...'
& $PythonExe @PythonArgs (Join-Path $PSScriptRoot 'apply_update.py') --repo $Repo
if ($LASTEXITCODE -ne 0) { throw 'Update failed. No git commit was made.' }
RunGit diff --check
$Actual = @(& git -C $Repo diff --name-only)
foreach ($Path in $Changed) {
    if ($Actual -notcontains $Path) { throw "Expected changed source file not present: $Path" }
}
if ($Actual.Count -ne $Changed.Count) { throw "Unexpected modified paths: $($Actual -join ', ')" }
Write-Host "Verified actual Swift file changes:`n$($Actual -join "`n")"
if ($Push) {
    RunGit add -- $Changed
    RunGit diff --cached --check
    RunGit commit -m 'v90.35.3.24.37: supervised MainVideo recovery and Custom map filter'
    RunGit push origin main
    Write-Host 'Push completed. The existing ios-ci.yml push trigger should start CI automatically.'
    Write-Host 'https://github.com/saraheom/hud-drive-cross-platform-controller/actions/workflows/ios-ci.yml'
} else {
    Write-Host 'Source files updated. Open GitHub Desktop -> Changes, review six paths, Commit to main, Push origin.'
}
