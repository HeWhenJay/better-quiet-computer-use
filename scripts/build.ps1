param(
    [ValidateSet("all", "quietwin", "quiet-win", "quiet-cursor")]
    [string]$Target = "all",
    [string]$OutDir = ""
)

$ErrorActionPreference = "Stop"

$RootDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $RootDir "bin"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$RuntimeDir = [System.Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()
$CandidateDirs = @(
    $RuntimeDir,
    "C:\Windows\Microsoft.NET\Framework64\v4.0.30319",
    "C:\Windows\Microsoft.NET\Framework\v4.0.30319"
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique

$FwDir = $null
foreach ($d in $CandidateDirs) {
    if (Test-Path (Join-Path $d "csc.exe")) {
        $FwDir = $d
        break
    }
}
if (-not $FwDir) {
    throw "[build.ps1] FATAL: Windows built-in csc.exe (.NET Framework 4.x) not found."
}

$Csc = Join-Path $FwDir "csc.exe"
$Manifest = Join-Path $RootDir "src\win\Common\app.manifest"
if (-not (Test-Path $Manifest)) {
    throw "[build.ps1] FATAL: Missing DPI manifest at $Manifest"
}

$CommonFiles = @(Get-ChildItem -Path (Join-Path $RootDir "src\win\Common\*.cs") | Select-Object -ExpandProperty FullName)
if ($CommonFiles.Count -eq 0) {
    throw "[build.ps1] FATAL: No common C# files found in src\win\Common"
}

function Assert-PathsExist([string[]]$Paths, [string]$Label) {
    foreach ($p in $Paths) {
        if (-not (Test-Path $p)) {
            throw "[build.ps1] FATAL: Missing required $Label reference: $p"
        }
    }
}

if ($Target -eq "all" -or $Target -eq "quietwin") {
    $SandboxDir = Join-Path $RootDir "src\win\WindowSandbox"
    $SandboxFiles = @(Get-ChildItem -Path (Join-Path $SandboxDir "*.cs") -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
    if ($SandboxFiles.Count -eq 0) {
        throw "[build.ps1] FATAL: No source files found in $SandboxDir"
    }

    $WebExt = Join-Path $FwDir "System.Web.Extensions.dll"
    Assert-PathsExist @($WebExt) ".NET assembly"

    $OutQuietWin = Join-Path $OutDir "quietwin.exe"
    Write-Host "[build] Compiling quietwin.exe (C# -> $OutQuietWin)..."
    $ArgsQuietWin = @(
        "/nologo",
        "/optimize+",
        "/target:exe",
        "/platform:anycpu",
        "/win32manifest:$Manifest",
        "/out:$OutQuietWin",
        "/r:$WebExt"
    ) + $CommonFiles + $SandboxFiles

    & $Csc @ArgsQuietWin
    if ($LASTEXITCODE -ne 0) {
        throw "[build.ps1] Compilation of quietwin.exe failed with exit code $LASTEXITCODE"
    }
}

if ($Target -eq "all" -or $Target -eq "quiet-win") {
    $McpDir = Join-Path $RootDir "src\win\DesktopMcp"
    $McpFiles = @(Get-ChildItem -Path (Join-Path $McpDir "*.cs") -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
    if ($McpFiles.Count -eq 0) {
        throw "[build.ps1] FATAL: No source files found in $McpDir"
    }

    $WpfDir = Join-Path $FwDir "WPF"
    $WinMdDir = Join-Path $env:SystemRoot "System32\WinMetadata"

    $McpRefs = @(
        (Join-Path $FwDir "System.Web.Extensions.dll"),
        (Join-Path $FwDir "System.Drawing.dll"),
        (Join-Path $FwDir "System.Windows.Forms.dll"),
        (Join-Path $FwDir "System.Runtime.dll"),
        (Join-Path $FwDir "System.Runtime.WindowsRuntime.dll"),
        (Join-Path $FwDir "System.Runtime.InteropServices.WindowsRuntime.dll"),
        (Join-Path $WpfDir "UIAutomationClient.dll"),
        (Join-Path $WpfDir "UIAutomationTypes.dll"),
        (Join-Path $WpfDir "WindowsBase.dll"),
        (Join-Path $WinMdDir "Windows.Foundation.winmd"),
        (Join-Path $WinMdDir "Windows.Globalization.winmd"),
        (Join-Path $WinMdDir "Windows.Graphics.winmd"),
        (Join-Path $WinMdDir "Windows.Media.winmd"),
        (Join-Path $WinMdDir "Windows.Security.winmd"),
        (Join-Path $WinMdDir "Windows.Storage.winmd")
    )
    Assert-PathsExist $McpRefs ".NET/WinRT assembly"

    $OutMcp = Join-Path $OutDir "quiet-win.exe"
    Write-Host "[build] Compiling quiet-win.exe (C# -> $OutMcp)..."
    $RefArgs = $McpRefs | ForEach-Object { "/r:$_" }
    $ArgsMcp = @(
        "/nologo",
        "/optimize+",
        "/target:exe",
        "/platform:anycpu",
        "/win32manifest:$Manifest",
        "/out:$OutMcp"
    ) + $RefArgs + $CommonFiles + $McpFiles

    & $Csc @ArgsMcp
    if ($LASTEXITCODE -ne 0) {
        throw "[build.ps1] Compilation of quiet-win.exe failed with exit code $LASTEXITCODE"
    }
}

if ($Target -eq "all" -or $Target -eq "quiet-cursor") {
    $OverlayDir = Join-Path $RootDir "src\win\Overlay"
    $OverlayFiles = @(Get-ChildItem -Path (Join-Path $OverlayDir "*.cs") -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
    if ($OverlayFiles.Count -eq 0) {
        throw "[build.ps1] FATAL: No source files found in $OverlayDir"
    }

    $OverlayRefs = @(
        (Join-Path $FwDir "System.Web.Extensions.dll"),
        (Join-Path $FwDir "System.Drawing.dll"),
        (Join-Path $FwDir "System.Windows.Forms.dll")
    )
    Assert-PathsExist $OverlayRefs ".NET WinForms assembly"

    $OutCursor = Join-Path $OutDir "quiet-cursor.exe"
    Write-Host "[build] Compiling quiet-cursor.exe (C# -> $OutCursor)..."
    $OverlayRefArgs = $OverlayRefs | ForEach-Object { "/r:$_" }
    $ArgsCursor = @(
        "/nologo",
        "/optimize+",
        "/target:winexe",
        "/platform:anycpu",
        "/win32manifest:$Manifest",
        "/out:$OutCursor"
    ) + $OverlayRefArgs + $CommonFiles + $OverlayFiles

    & $Csc @ArgsCursor
    if ($LASTEXITCODE -ne 0) {
        throw "[build.ps1] Compilation of quiet-cursor.exe failed with exit code $LASTEXITCODE"
    }
}

Write-Host "[build] Done."
