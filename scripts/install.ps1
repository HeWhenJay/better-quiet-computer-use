param(
    [string]$RootDir = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($RootDir)) {
    $RootDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
}

$BuildScript = Join-Path $RootDir "scripts\build.ps1"
if (-not (Test-Path -LiteralPath $BuildScript -PathType Leaf)) {
    throw "[install] FATAL: build script not found: $BuildScript"
}

Write-Host "[install] Building quietwin.exe, quiet-win.exe, and quiet-cursor.exe..."
& $BuildScript -Target all
if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    throw "[install] FATAL: build.ps1 exited with code $LASTEXITCODE"
}

function Resolve-NodeExe {
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:QUIET_MCP_NODE) { $candidates.Add($env:QUIET_MCP_NODE) }
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if ($nodeCmd -and $nodeCmd.Source) { $candidates.Add($nodeCmd.Source) }
    $candidates.Add("C:\Program Files\nodejs\node.exe")
    if ($env:NVM_SYMLINK) { $candidates.Add((Join-Path $env:NVM_SYMLINK "node.exe")) }

    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }

        $version = $null
        try {
            $version = & $candidate --version 2>$null
        } catch {
            continue
        }
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($version)) { continue }
        if (("$version").Trim() -match '^v(\d+)\.') {
            if ([int]$Matches[1] -ge 18) {
                return (Resolve-Path -LiteralPath $candidate).Path
            }
        }
    }

    throw "[install] FATAL: Node.js >= 18 not found. Set QUIET_MCP_NODE to node.exe or install Node.js from https://nodejs.org/."
}

$NodeExe = Resolve-NodeExe

$QuietWin = Join-Path $RootDir "bin\quiet-win.exe"
$QuietWinSandbox = Join-Path $RootDir "bin\quietwin.exe"
$QuietCursor = Join-Path $RootDir "bin\quiet-cursor.exe"
foreach ($binary in @($QuietWin, $QuietWinSandbox, $QuietCursor)) {
    if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
        throw "[install] FATAL: missing build output: $binary"
    }
}

$config = [ordered]@{
    mcpServers = [ordered]@{
        "quiet-win" = [ordered]@{
            command = $QuietWin
        }
        "quiet-display" = [ordered]@{
            command = $NodeExe
            args = @((Join-Path $RootDir "mcp\quiet-display-mcp.mjs"))
        }
        "quiet-browser" = [ordered]@{
            command = $NodeExe
            args = @((Join-Path $RootDir "mcp\quiet-browser-mcp.mjs"))
            env = [ordered]@{
                PI_BROWSER_MODE = "host-first"
                PI_BROWSER_HEADLESS = "0"
                PI_BROWSER_QUIET = "1"
            }
        }
        "quiet-vm" = [ordered]@{
            command = $NodeExe
            args = @((Join-Path $RootDir "mcp\quiet-vm-mcp.mjs"))
        }
        "gemini-web" = [ordered]@{
            command = $NodeExe
            args = @((Join-Path $RootDir "mcp\gemini-web-mcp.mjs"))
            env = [ordered]@{
                GEMINI_WEB_BROWSER_MODE = "host-first"
                GEMINI_WEB_QUIET = "1"
                GEMINI_WEB_DESKTOP_FALLBACK = "0"
            }
        }
    }
}

$json = ($config | ConvertTo-Json -Depth 8) + [Environment]::NewLine
$configPath = Join-Path $RootDir "mcp_config.json"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($configPath, $json, $utf8NoBom)

Write-Host "[install] Generated $configPath"
Write-Host "[install] Node: $NodeExe"
Write-Host "[install] Tip: Run .\cli\quiet-cli.cmd export-config --target mcp (or codex) to connect any MCP-compatible agent."
