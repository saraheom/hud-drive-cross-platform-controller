param([string]$OutputDirectory = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $PSScriptRoot 'build-output'
}
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$Repo = Join-Path $OutputDirectory 'hud-controller-v24-37-source'
if (Test-Path $Repo) { throw "Output checkout already exists. Choose an empty OutputDirectory: $Repo" }
& git clone --branch main --single-branch https://github.com/saraheom/hud-drive-cross-platform-controller.git $Repo
if ($LASTEXITCODE -ne 0) { throw 'Git clone failed.' }
$Py = 'python'
$PyArgs = @()
if (Get-Command py -ErrorAction SilentlyContinue) { $Py = 'py'; $PyArgs = @('-3') }
& $Py @PyArgs (Join-Path $PSScriptRoot 'apply_update.py') --repo $Repo
if ($LASTEXITCODE -ne 0) { throw 'Patch validation failed, no full-source ZIP generated.' }
$FullZip = Join-Path $OutputDirectory 'HUD_Controller_v90_35_3_24_37_FULL_SOURCE.zip'
# zipfile includes .github and all source assets, but excludes .git history.
$ZipScript = @'
import pathlib, sys, zipfile
root, target = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
with zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED, compresslevel=7) as archive:
    for path in sorted(root.rglob('*')):
        if not path.is_file() or '.git' in path.relative_to(root).parts:
            continue
        archive.write(path, path.relative_to(root).as_posix())
print(f'Wrote {target} ({target.stat().st_size} bytes)')
'@
& $Py @PyArgs -c $ZipScript $Repo $FullZip
if ($LASTEXITCODE -ne 0) { throw 'Packaging full-source ZIP failed.' }
Write-Host "Full-source ZIP created: $FullZip"
Write-Host 'To update the real GitHub repo, use apply_and_push.ps1 on your cloned main repository.'
