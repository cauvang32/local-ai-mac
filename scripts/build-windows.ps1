[CmdletBinding()]
param(
    [ValidateSet("x64", "arm64")]
    [string]$Arch = "x64",
    [string]$Version = "",
    [string]$PythonVersion = "3.12.10",
    [string]$CertPfx = "",
    [string]$CertPassword = "",
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = (Get-Content (Join-Path $RootDir "VERSION") -Raw).Trim()
}
$Version4 = if ($Version -match '^\d+\.\d+\.\d+$') { "$Version.0" } else { $Version }

$BuildDir = Join-Path $RootDir "build\win-$Arch"
$StageDir = Join-Path $BuildDir "stage"
$DepsDir = Join-Path $BuildDir "deps"
$DistDir = Join-Path $RootDir "dist"
$ResourcesDir = Join-Path $StageDir "resources"
$EmbedPythonDir = Join-Path $ResourcesDir "python"
$Csproj = Join-Path $RootDir "windows\LocalAI\LocalAI.csproj"
$IconPath = Join-Path $RootDir "windows\LocalAI\Assets\LocalAI.ico"

Write-Host "=== Building Native Windows $Arch App ($Version) ===" -ForegroundColor Cyan

if (Test-Path $BuildDir) { Remove-Item $BuildDir -Recurse -Force }
New-Item -ItemType Directory -Path $StageDir, $DepsDir, $DistDir, $ResourcesDir -Force | Out-Null

# Helper: find signtool.exe from Windows 10/11 SDK
function Find-SignTool {
    $cmd = Get-Command signtool.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $kitsRoot = "${env:ProgramFiles(x86)}\Windows Kits\10\bin"
    if (Test-Path $kitsRoot) {
        $found = Get-ChildItem -Path $kitsRoot -Recurse -Filter "signtool.exe" -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\' } |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Invoke-CodeSign([string]$TargetFile) {
    if ([string]::IsNullOrWhiteSpace($CertPfx) -or -not (Test-Path $CertPfx)) { return }
    $signTool = Find-SignTool
    if (-not $signTool) {
        throw "signtool.exe not found in PATH or Windows SDK."
    }
    Write-Host "Signing $TargetFile..." -ForegroundColor Yellow
    $args = @("sign", "/fd", "SHA256", "/f", $CertPfx)
    if (-not [string]::IsNullOrWhiteSpace($CertPassword)) {
        $args += @("/p", $CertPassword)
    }
    $args += @("/tr", "http://timestamp.digicert.com", "/td", "SHA256", $TargetFile)
    & $signTool @args
    if ($LASTEXITCODE -ne 0) {
        # Retry without timestamp server in case runner network blocks timestamping
        Write-Warning "Timestamped signing failed; retrying without RFC3161 timestamp..."
        $argsNoTs = @("sign", "/fd", "SHA256", "/f", $CertPfx)
        if (-not [string]::IsNullOrWhiteSpace($CertPassword)) {
            $argsNoTs += @("/p", $CertPassword)
        }
        $argsNoTs += $TargetFile
        & $signTool @argsNoTs
        if ($LASTEXITCODE -ne 0) { throw "signtool failed for $TargetFile" }
    }
}

Write-Host "[1/6] Generating multi-resolution LocalAI.ico from icon geometry..."
& python (Join-Path $RootDir "scripts\make-ico.py") $IconPath
if ($LASTEXITCODE -ne 0) { throw "Failed to generate LocalAI.ico" }

Write-Host "[2/6] Publishing .NET 8 WPF/WinRT/WebView2 native binary (win-$Arch)..."
& dotnet publish $Csproj `
    -c Release `
    -r "win-$Arch" `
    --self-contained true `
    -p:Version=$Version `
    -p:FileVersion=$Version4 `
    -p:AssemblyVersion=$Version4 `
    -p:DebugType=None `
    -p:DebugSymbols=false `
    -o $StageDir
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed" }

Write-Host "[3/6] Bundling official Python $PythonVersion Embeddable ($Arch) + pypdf..."
$PyArch = if ($Arch -eq "arm64") { "arm64" } else { "amd64" }
$PyZipName = "python-$PythonVersion-embed-$PyArch.zip"
$PyUrl = "https://www.python.org/ftp/python/$PythonVersion/$PyZipName"
$PyZipPath = Join-Path $DepsDir $PyZipName

Invoke-WebRequest -Uri $PyUrl -OutFile $PyZipPath -UseBasicParsing
New-Item -ItemType Directory -Path $EmbedPythonDir -Force | Out-Null
Expand-Archive -Path $PyZipPath -DestinationPath $EmbedPythonDir -Force

# Enable site-packages in python312._pth
$PthFile = Get-ChildItem -Path $EmbedPythonDir -Filter "python*._pth" | Select-Object -First 1
if ($PthFile) {
    $pthLines = Get-Content $PthFile.FullName
    $updated = @()
    foreach ($line in $pthLines) {
        if ($line -match '^\s*#\s*import site\s*$') {
            $updated += "Lib\site-packages"
            $updated += "import site"
        } else {
            $updated += $line
        }
    }
    Set-Content -Path $PthFile.FullName -Value $updated -Encoding ASCII
}

# Install pure-Python pypdf wheel into embedded Lib\site-packages (works cleanly for both x64 and arm64)
$SitePackages = Join-Path $EmbedPythonDir "Lib\site-packages"
New-Item -ItemType Directory -Path $SitePackages -Force | Out-Null
& python -m pip install --no-deps --no-compile --target $SitePackages pypdf
if ($LASTEXITCODE -ne 0) { throw "Failed to install pypdf into embedded Python" }

Write-Host "[4/6] Copying shared backend, cloud client, UI, HUD, and license..."
foreach ($f in @("backend.py", "cloud_client.py", "mac_tools.py", "ui.html", "hud.html", "VERSION", "LICENSE")) {
    Copy-Item (Join-Path $RootDir $f) (Join-Path $ResourcesDir $f) -Force
}

# Sign LocalAI.exe before zipping/packaging
$MainExe = Join-Path $StageDir "LocalAI.exe"
Invoke-CodeSign $MainExe

Write-Host "[5/6] Creating Portable ZIP..."
$PortableZip = Join-Path $DistDir "LocalAI-Windows-$Arch-Portable.zip"
if (Test-Path $PortableZip) { Remove-Item $PortableZip -Force }
Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $PortableZip -CompressionLevel Optimal

$Artifacts = @($PortableZip)

if (-not $SkipInstaller) {
    Write-Host "[6/6] Compiling Inno Setup installer (LocalAI-Windows-$Arch-Setup.exe)..."
    $Wv2Exe = Join-Path $DepsDir "MicrosoftEdgeWebview2Setup.exe"
    Invoke-WebRequest -Uri "https://go.microsoft.com/fwlink/p/?LinkId=2124703" -OutFile $Wv2Exe -UseBasicParsing

    $Iscc = Get-Command iscc.exe -ErrorAction SilentlyContinue
    $IsccPath = if ($Iscc) { $Iscc.Source } else { "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" }
    if (-not (Test-Path $IsccPath)) {
        throw "Inno Setup 6 (ISCC.exe) not found. Install Inno Setup 6 or pass -SkipInstaller."
    }

    $IssFile = Join-Path $RootDir "windows\installer\LocalAI.iss"
    & $IsccPath `
        "/DAppVersion=$Version" `
        "/DAppArch=$Arch" `
        "/DStageDir=$StageDir" `
        "/DWebView2Bootstrapper=$Wv2Exe" `
        "/DOutputDirPath=$DistDir" `
        $IssFile
    if ($LASTEXITCODE -ne 0) { throw "ISCC installer build failed" }

    $SetupExe = Join-Path $DistDir "LocalAI-Windows-$Arch-Setup.exe"
    Invoke-CodeSign $SetupExe
    $Artifacts += $SetupExe
} else {
    Write-Host "[6/6] Skipping Inno Setup installer (-SkipInstaller)."
}

# Generate SHA256SUMS
$SumFile = Join-Path $DistDir "SHA256SUMS-windows-$Arch.txt"
$SumLines = @()
foreach ($art in $Artifacts) {
    $hash = (Get-FileHash -Path $art -Algorithm SHA256).Hash.ToLowerInvariant()
    $name = Split-Path -Path $art -Leaf
    $SumLines += "$hash  $name"
}
Set-Content -Path $SumFile -Value $SumLines -Encoding ASCII

Write-Host ""
Write-Host "Build complete:" -ForegroundColor Green
foreach ($art in $Artifacts) {
    $sizeMb = [Math]::Round((Get-Item $art).Length / 1MB, 1)
    Write-Host "  $art ($sizeMb MB)"
}
Get-Content $SumFile
