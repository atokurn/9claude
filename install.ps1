# 9claude installer for Windows (PowerShell).
# Usage:
#   irm https://raw.githubusercontent.com/atokurn/9claude/main/install.ps1 | iex

$ErrorActionPreference = 'Stop'

$Repo = 'https://raw.githubusercontent.com/atokurn/9claude/main'
$Dest = Join-Path $env:LOCALAPPDATA 'Programs\9claude'

New-Item -ItemType Directory -Force -Path $Dest | Out-Null

Write-Host "Installing 9claude to $Dest ..."
Invoke-WebRequest -UseBasicParsing "$Repo/9claude.ps1"     -OutFile (Join-Path $Dest '9claude.ps1')
Invoke-WebRequest -UseBasicParsing "$Repo/9claude-proxy.py" -OutFile (Join-Path $Dest '9claude-proxy.py')

# A .cmd shim so `9claude` works from cmd.exe and PowerShell alike.
$shim = @'
@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp09claude.ps1" %*
'@
Set-Content -Path (Join-Path $Dest '9claude.cmd') -Value $shim -Encoding ASCII

# Put the install dir on the user PATH if it isn't already.
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not $userPath) { $userPath = '' }
if ($userPath -notlike "*$Dest*") {
  $newPath = if ($userPath) { "$userPath;$Dest" } else { $Dest }
  [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
  $env:Path = "$env:Path;$Dest"
  Write-Host "Added $Dest to your user PATH."
  Write-Host 'Open a NEW terminal for it to take effect.'
}

Write-Host 'Installed. Run: 9claude'
Write-Host "Tip: '9claude models' will list what 9router currently exposes."
