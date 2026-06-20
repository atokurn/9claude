# 9claude — run Claude Code against 9router's API with auto-discovered models (Windows).
#
# 9router is a local OpenAI-compatible router. Its /v1/models endpoint lists the
# currently available models. This wrapper starts a tiny local proxy
# (9claude-proxy.py) that translates Anthropic <-> OpenAI protocols AND
# periodically re-fetches the model list, so newly added 9router models become
# available without restarting.
#
# Auth is OPTIONAL — 9router runs on localhost and does not enforce keys.
#
# Subcommands:
#   9claude                          - start claude with auto-discovered models
#   9claude models                   - print the current model list from 9router
#   9claude config [KEY]             - set/replace the (optional) API key
#   9claude pick [TIER] [MODEL]      - pin a model (tier defaults to "main")
#                                      TIER in main|opus|sonnet|haiku|subagent
#   9claude pick --show              - print all current pins
#   9claude pick --clear             - remove all pinned models
#   9claude reset                    - delete the entire stored config
#   9claude update                   - re-run the installer

$ErrorActionPreference = 'Stop'

$ConfigDir   = Join-Path $env:APPDATA '9claude'
$ConfigFile  = Join-Path $ConfigDir 'config'
$RepoRaw     = 'https://raw.githubusercontent.com/atokurn/9claude/main'
$DefaultUpstream = 'http://localhost:20128'

# tier -> (config key suffix, Claude Code env var name)
$Tiers = @{
  'main'     = @{ CfgSuffix = 'MAIN';     EnvVar = 'ANTHROPIC_MODEL' }
  'opus'     = @{ CfgSuffix = 'OPUS';     EnvVar = 'ANTHROPIC_DEFAULT_OPUS_MODEL' }
  'sonnet'   = @{ CfgSuffix = 'SONNET';   EnvVar = 'ANTHROPIC_DEFAULT_SONNET_MODEL' }
  'haiku'    = @{ CfgSuffix = 'HAIKU';    EnvVar = 'ANTHROPIC_DEFAULT_HAIKU_MODEL' }
  'subagent' = @{ CfgSuffix = 'SUBAGENT'; EnvVar = 'CLAUDE_CODE_SUBAGENT_MODEL' }
}

function Apply-Acl($Path) {
  try {
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
      "$env:USERDOMAIN\$env:USERNAME", 'FullControl', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -Path $Path -AclObject $acl
  } catch { }
}

function Get-CfgValue([string]$Key) {
  if (-not (Test-Path $ConfigFile)) { return $null }
  foreach ($line in Get-Content $ConfigFile) {
    if ($line -like "$Key=*") { return $line.Substring($Key.Length + 1) }
  }
  return $null
}

function Set-CfgValue([string]$Key, [string]$Value) {
  if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null }
  $lines = @()
  $replaced = $false
  if (Test-Path $ConfigFile) {
    foreach ($line in Get-Content $ConfigFile) {
      if ($line -like "$Key=*") {
        $lines += "$Key=$Value"; $replaced = $true
      } else {
        $lines += $line
      }
    }
  }
  if (-not $replaced) { $lines += "$Key=$Value" }
  Set-Content -Path $ConfigFile -Value $lines -Encoding ASCII
  Apply-Acl $ConfigFile
}

function Remove-CfgValue([string]$Key) {
  if (-not (Test-Path $ConfigFile)) { return }
  $kept = Get-Content $ConfigFile | Where-Object { $_ -notlike "$Key=*" }
  Set-Content -Path $ConfigFile -Value $kept -Encoding ASCII
  Apply-Acl $ConfigFile
}

function Save-Key([string]$Key) {
  if ([string]::IsNullOrEmpty($Key)) {
    Remove-CfgValue 'NINEROUTER_API_KEY'
    Write-Host 'Stored key cleared.'
    return
  }
  Set-CfgValue 'NINEROUTER_API_KEY' $Key.Trim()
  Write-Host "Key saved to $ConfigFile"
}

function Save-Pinned-Tier([string]$Tier, [string]$Model) {
  $Model = $Model.Trim()
  if ([string]::IsNullOrEmpty($Model)) {
    Write-Host "Refusing to pin an empty model id for tier '$Tier'."
    return
  }
  if (-not $Tiers.ContainsKey($Tier)) {
    Write-Host "Unknown tier: $Tier"
    return
  }
  $cfgKey = "NINEROUTER_MODEL_$($Tiers[$Tier].CfgSuffix)"
  Set-CfgValue $cfgKey $Model
  Write-Host "Pinned ${Tier}: ${Model}"
}

function Clear-All-Pins {
  foreach ($tier in $Tiers.Keys) {
    Remove-CfgValue "NINEROUTER_MODEL_$($Tiers[$tier].CfgSuffix)"
  }
  Write-Host 'All pinned models cleared.'
}

function Show-Pins {
  Write-Host 'Current pins:'
  $any = $false
  foreach ($tier in @('main','opus','sonnet','haiku','subagent')) {
    $cfgKey = "NINEROUTER_MODEL_$($Tiers[$tier].CfgSuffix)"
    $stored = Get-CfgValue $cfgKey
    if ($stored) {
      Write-Host "  ${tier} ($($Tiers[$tier].EnvVar)) = ${stored}"
      $any = $true
    }
  }
  if (-not $any) {
    Write-Host '  (none - all tiers will use the auto-discovered first model)'
  }
}

function Get-UpstreamModels {
  param([string]$Url)
  try {
    $resp = Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 5 -ErrorAction Stop
    $json = $resp.Content | ConvertFrom-Json
    foreach ($m in $json.data) {
      if ($m.id) { Write-Output $m.id }
    }
  } catch {
    Write-Host "Could not reach 9router at $Url"
    Write-Host $_.Exception.Message
    return $null
  }
}

# --- subcommands -------------------------------------------------------------
if ($args.Count -ge 1) {
  switch -Regex ($args[0]) {
    '^(models|--models|list-models|--list-models)$' {
      $upstream = if ($env:M9CLAUDE_UPSTREAM) { $env:M9CLAUDE_UPSTREAM } else { $DefaultUpstream }
      Write-Host "Querying 9router at $upstream ..."
      $rows = Get-UpstreamModels -Url "$upstream/v1/models"
      if ($null -ne $rows) { exit 0 } else { exit 1 }
    }
    '^(config|--config|set-key|--set-key|change|--change|change-key|--change-key)$' {
      if ($args.Count -ge 2) { Save-Key $args[1] } else { Save-Key '' }
      Write-Host "Done. Run '9claude' to start."
      exit 0
    }
    '^(reset|--reset)$' {
      if (Test-Path $ConfigFile) { Remove-Item $ConfigFile -Force }
      Write-Host 'Stored config removed.'
      exit 0
    }
    '^(pick|--pick)$' {
      if ($args.Count -ge 2) {
        switch ($args[1]) {
          '--show'  { Show-Pins; exit 0 }
          '-s'      { Show-Pins; exit 0 }
          'show'    { Show-Pins; exit 0 }
          '--clear' { Clear-All-Pins; exit 0 }
          '-c'      { Clear-All-Pins; exit 0 }
          'clear'   { Clear-All-Pins; exit 0 }
          '--help'  {
            Write-Host 'Usage:'
            Write-Host '  9claude pick <MODEL_ID>             Pin MODEL_ID to tier ''main'''
            Write-Host '  9claude pick <TIER> <MODEL_ID>      Pin MODEL_ID to TIER'
            Write-Host '  9claude pick --show                 Show current pins'
            Write-Host '  9claude pick --clear                Remove all pins'
            Write-Host 'Tiers: main, opus, sonnet, haiku, subagent'
            exit 0
          }
        }
      }
      if ($args.Count -lt 2) {
        Write-Host "Usage: 9claude pick <MODEL_ID>  OR  9claude pick <TIER> <MODEL_ID>"
        Write-Host "       (try '9claude pick --help' for the full list)"
        exit 2
      }
      # Two forms: pick <model> -> main, or pick <tier> <model>
      if ($args.Count -ge 3) {
        if (-not $Tiers.ContainsKey($args[1])) {
          Write-Host "Unknown tier: $($args[1])"
          Write-Host 'Valid tiers: main, opus, sonnet, haiku, subagent'
          exit 2
        }
        Save-Pinned-Tier $args[1] $args[2]
      } else {
        Save-Pinned-Tier 'main' $args[1]
      }
      Write-Host "Done. Run '9claude' to start (it will use the pinned model)."
      exit 0
    }
    '^(update|--update|upgrade|--upgrade)$' {
      Write-Host 'Updating 9claude to the latest version...'
      irm "$RepoRaw/install.ps1" | iex
      exit 0
    }
  }
}

# --- resolve the (optional) key ----------------------------------------------
$key = Get-CfgValue 'NINEROUTER_API_KEY'
if ($env:NINEROUTER_API_KEY) {
  $envKey = $env:NINEROUTER_API_KEY.Trim()
  if ($envKey) { $key = $envKey }
}
if ($env:NINEROUTER_API_KEY -and -not (Get-CfgValue 'NINEROUTER_API_KEY')) {
  Save-Key $env:NINEROUTER_API_KEY.Trim()
}

# --- launch ------------------------------------------------------------------
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
  Write-Host 'claude CLI not found on PATH.'
  Write-Host 'Install Claude Code first: https://docs.claude.com/en/docs/claude-code'
  exit 127
}

$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$ProxyScript = Join-Path $ScriptDir '9claude-proxy.py'

$pythonCmd = $null
foreach ($c in 'python3', 'python', 'py') {
  if (Get-Command $c -ErrorAction SilentlyContinue) { $pythonCmd = $c; break }
}
if (-not $pythonCmd) {
  Write-Host 'python3 not found on PATH.'
  Write-Host '9claude needs Python 3 to run the translation proxy.'
  Write-Host 'Install Python 3 from https://python.org and ensure python3 is on PATH.'
  exit 127
}

if (-not (Test-Path $ProxyScript)) {
  Write-Host "9claude-proxy.py not found at $ProxyScript"
  Write-Host 'Re-run the installer:'
  Write-Host "  irm $RepoRaw/install.ps1 | iex"
  exit 1
}

$ProxyPortFile = [System.IO.Path]::GetTempFileName()
$ProxyLog      = [System.IO.Path]::GetTempFileName()

# Build env hashtable: inherit parent env, then overlay the proxy vars.
$envForProxy = @{}
[System.Environment]::GetEnvironmentVariables().GetEnumerator() | ForEach-Object {
  try { $envForProxy[$_.Key] = $_.Value.ToString() } catch { }
}
$envForProxy['M9CLAUDE_PORT']               = '0'
$envForProxy['M9CLAUDE_HOST']               = '127.0.0.1'
$envForProxy['M9CLAUDE_PORT_FILE']          = $ProxyPortFile
$envForProxy['M9CLAUDE_UPSTREAM']           = if ($env:M9CLAUDE_UPSTREAM) { $env:M9CLAUDE_UPSTREAM } else { $DefaultUpstream }
$envForProxy['M9CLAUDE_DISCOVERY_INTERVAL'] = if ($env:M9CLAUDE_DISCOVERY_INTERVAL) { $env:M9CLAUDE_DISCOVERY_INTERVAL } else { '300' }
$envForProxy['M9CLAUDE_LOG_LEVEL']          = if ($env:M9CLAUDE_LOG_LEVEL) { $env:M9CLAUDE_LOG_LEVEL } else { '1' }
$envForProxy['NINEROUTER_API_KEY']          = if ($key) { $key } else { '' }
$envForProxy['NINEROUTER_DEFAULT_MODEL']    = ''

$proxyProc = Start-Process -FilePath $pythonCmd `
  -ArgumentList @($ProxyScript) `
  -Environment $envForProxy `
  -RedirectStandardOutput $ProxyLog `
  -RedirectStandardError  $ProxyLog `
  -PassThru -NoNewWindow -WindowStyle Hidden

# Wait up to ~10s for the proxy to write its port file (initial model fetch
# adds a bit of startup latency).
$proxyPort = $null
for ($i = 0; $i -lt 50; $i++) {
  Start-Sleep -Milliseconds 200
  if ($proxyProc.HasExited) { break }
  if (Test-Path $ProxyPortFile) {
    $raw = Get-Content $ProxyPortFile -ErrorAction SilentlyContinue
    if ($raw) {
      $trimmed = ($raw | Select-Object -First 1).Trim()
      if ($trimmed) { $proxyPort = $trimmed; break }
    }
  }
}

if (-not $proxyPort -or $proxyProc.HasExited) {
  Write-Host 'Translation proxy failed to start. Log:'
  if (Test-Path $ProxyLog) {
    Get-Content $ProxyLog | ForEach-Object { Write-Host "  $_" }
  }
  if (-not $proxyProc.HasExited) { Stop-Process -Id $proxyProc.Id -Force -ErrorAction SilentlyContinue }
  Remove-Item $ProxyPortFile, $ProxyLog -ErrorAction SilentlyContinue
  exit 1
}

# Pull the freshly-discovered first model from the proxy's cache.
$defaultModel = ''
try {
  $refreshResp = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$proxyPort/v1/models?refresh=1" -TimeoutSec 3 -ErrorAction Stop
  $refreshJson = $refreshResp.Content | ConvertFrom-Json
  if ($refreshJson.data -and $refreshJson.data.Count -gt 0 -and $refreshJson.data[0].id) {
    $defaultModel = $refreshJson.data[0].id
  }
} catch { }

if (-not $defaultModel) {
  Write-Host "No models discovered from 9router. Falling back to 'default'."
  Write-Host "Run '9claude models' to verify 9router is reachable."
  $defaultModel = 'default'
} else {
  Write-Host "Auto-discovered first model: $defaultModel"
}

# Resolve each tier through its precedence chain.
function Resolve-Tier([string]$Tier) {
  $cfgKey = "NINEROUTER_MODEL_$($Tiers[$Tier].CfgSuffix)"
  $envVar = "NINEROUTER_MODEL_$($Tiers[$Tier].CfgSuffix)"

  # 1. Env override (legacy NINEROUTER_DEFAULT_MODEL counts for main).
  if ($Tier -eq 'main' -and $env:NINEROUTER_DEFAULT_MODEL) {
    return $env:NINEROUTER_DEFAULT_MODEL.Trim()
  }
  $envVal = (Get-Item "Env:$envVar" -ErrorAction SilentlyContinue).Value
  if ($envVal) { return $envVal.Trim() }

  # 2. Stored pin in config.
  $stored = Get-CfgValue $cfgKey
  if ($stored) { return $stored }

  # 3. Auto-discovered first model.
  return $defaultModel
}

$modelMain     = Resolve-Tier 'main'
$modelOpus     = Resolve-Tier 'opus'
$modelSonnet   = Resolve-Tier 'sonnet'
$modelHaiku    = Resolve-Tier 'haiku'
$modelSubagent = Resolve-Tier 'subagent'

Write-Host 'Model map:'
Write-Host "  main     -> $modelMain     ($($Tiers['main'].EnvVar))"
Write-Host "  opus     -> $modelOpus     ($($Tiers['opus'].EnvVar))"
Write-Host "  sonnet   -> $modelSonnet   ($($Tiers['sonnet'].EnvVar))"
Write-Host "  haiku    -> $modelHaiku    ($($Tiers['haiku'].EnvVar))"
Write-Host "  subagent -> $modelSubagent ($($Tiers['subagent'].EnvVar))"

# Clean up the proxy on any exit path.
try {
  $env:ANTHROPIC_BASE_URL             = "http://127.0.0.1:$proxyPort"
  $env:ANTHROPIC_AUTH_TOKEN           = if ($key) { $key } else { '' }
  $env:ANTHROPIC_MODEL                = $modelMain
  $env:ANTHROPIC_DEFAULT_OPUS_MODEL   = $modelOpus
  $env:ANTHROPIC_DEFAULT_SONNET_MODEL = $modelSonnet
  $env:ANTHROPIC_DEFAULT_HAIKU_MODEL  = $modelHaiku
  $env:CLAUDE_CODE_SUBAGENT_MODEL     = $modelSubagent
  $env:CLAUDE_CODE_EFFORT_LEVEL       = 'max'

  & claude --dangerously-skip-permissions @args
  exit $LASTEXITCODE
} finally {
  if ($proxyProc -and -not $proxyProc.HasExited) {
    try { Stop-Process -Id $proxyProc.Id -Force } catch { }
  }
  Remove-Item $ProxyPortFile, $ProxyLog -ErrorAction SilentlyContinue
}
