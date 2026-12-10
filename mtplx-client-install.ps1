#Requires -Version 5.1
<#
.SYNOPSIS
    One-shot installer for the MTPLX *client* side of the shared-models setup.
.DESCRIPTION
    Run this on each remote person's Windows machine. It does everything a
    remote user needs to use the six MTPLX models through their own local
    OpenCode, over Tailscale:

      1. Installs Tailscale            (winget install --id Tailscale.Tailscale)
      2. Installs OpenCode             (standalone Windows zip to ~/.opencode/bin)
      3. Installs both plugins: mtplx-session-headers (routing fixes) and
         mtplx-image-generation (`generate_image`, `cancel_image`,
         `upscale_image`, `review_image`, `generate_video` and
         `generate_3d` tools
         that call the host's media job services — nothing model-related is
         installed here)
      4. Writes ~/.config/opencode/opencode.jsonc so the MTPLX providers your
         key can use point at the host's Tailscale URL with your personal API
         key, and adds the host's ComfyUI MCP server (mcp.servers.comfyui —
         Sean's agent-kit tools, served by the host over streamable HTTP)
      5. Logs Tailscale in (prints a URL you click exactly once)

    It also installs the mtplx-memory plugin, off until you run /memory on in
    OpenCode: it remembers what you ask it to, in ~/.mtplx/memory on this PC.
    /memory home <address> uses your home base instead (set up separately, on a Mac).

    Only prompts and streamed completion tokens cross the wire — the session,
    files and tool output stay on this machine. That is what keeps it usable on a
    slow uplink.
.PARAMETER Base
    The host's Tailscale origin, no trailing path.
    (e.g. https://<host-tailnet-name>.ts.net)
.PARAMETER Key
    Your personal MTPLX API key, generated on the host with
    `./mtplx-router.sh key add <name>`. Shown once there.
.PARAMETER Hostname
    Optional friendly Tailscale name for this machine (defaults to computer name).
.PARAMETER Fresh
    Write a clean MTPLX-only config instead of merging into any existing
    opencode.jsonc. (An existing file is always backed up first.)
.PARAMETER SkipTailscale
    Skip the Tailscale install step (useful for re-running after manual login).
.PARAMETER SkipOpencode
    Skip the OpenCode install step.
.PARAMETER SkipImage
    Do not install the media-generation plugin at all (by default it is
    installed and calls the host's image and video job services over
    Tailscale).
.PARAMETER NoVerify
    Skip the network verification at the end.
.PARAMETER Update
    Re-apply plugins and config using the credentials already stored in
    ~/.config/opencode/opencode.jsonc — no need to pass -Base or -Key again.
    If the config file doesn't exist yet, falls through to normal setup.
.PARAMETER Help
    Show help text and exit.
.EXAMPLE
    .\mtplx-client-install.ps1 -Base https://<host-tailnet-name>.ts.net -Key mtr_XXXX
.EXAMPLE
    .\mtplx-client-install.ps1 -Base https://<host-tailnet-name>.ts.net -Key mtr_XXXX -Hostname alice-pc -Fresh
.EXAMPLE
    .\mtplx-client-install.ps1 -Update
#>
[CmdletBinding()]
param(
    [Parameter(HelpMessage="Host's Tailscale URL, e.g. https://<host-tailnet-name>.ts.net (not needed with -Update)")]
    [string]$Base,

    [Parameter(HelpMessage="Your personal MTPLX API key (not needed with -Update)")]
    [string]$Key,

    [Parameter(HelpMessage="Friendly Tailscale hostname (default: computer name)")]
    [string]$Hostname = "",

    [Parameter(HelpMessage="Write a clean MTPLX-only config instead of merging")]
    [switch]$Fresh,

    [Parameter(HelpMessage="Skip Tailscale install step")]
    [switch]$SkipTailscale,

    [Parameter(HelpMessage="Skip OpenCode install step")]
    [switch]$SkipOpencode,

    [Parameter(HelpMessage="Do not install the media-generation plugin at all")]
    [switch]$SkipImage,

    [Parameter(HelpMessage="Skip network verification at the end")]
    [switch]$NoVerify,

    [Parameter(HelpMessage="Re-read base + key from existing config and re-apply plugins + config merge")]
    [switch]$Update
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Pretty output helpers
# ---------------------------------------------------------------------------
function Say($text)  { Write-Output $text }
function Ok($text)   { Write-Output "  [OK] $text" }
function Info($text) { Write-Output "  [.] $text" }
function Warn($text) { Write-Output "  [!] $text" }
function Err($text)  { Write-Output "  [x] $text" -ErrorAction Continue }
function Step($text) { Write-Output "`n== $text ==" }

function Get-HelpText {
    Get-Help $PSCommandPath -Examples | Out-String | Write-Output
    Write-Output ""
    Write-Output "Usage: .\mtplx-client-install.ps1 -Base <url> -Key <key> [-Hostname <name>] [-Fresh]"
    Write-Output ""
    Write-Output "  -Base        Required. Host's Tailscale URL (no trailing slash)."
    Write-Output "  -Key         Required. Your personal MTPLX API key."
    Write-Output "  -Hostname    Optional. Tailscale name for this machine."
    Write-Output "  -Fresh       Write a clean config instead of merging."
    Write-Output "  -SkipTailscale  Skip Tailscale install."
    Write-Output "  -SkipOpencode   Skip OpenCode install."
    Write-Output "  -SkipImage      Do not install the media-generation plugin at all."
    Write-Output "  -NoVerify      Skip network verification."
    Write-Output "  -Update        Re-read base + key from existing config; re-apply plugins + config merge; bring OpenCode up to 2.x."
    Write-Output ""
    Write-Output "After the first setup, just re-download the installer and run:"
    Write-Output "  .\mtplx-client-install.ps1 -Update"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Test-Command($name) {
    return $null -ne (Get-Command $name -ErrorAction SilentlyContinue)
}

function Test-PathWritable($path) {
    try {
        $testFile = Join-Path $path "$([System.IO.Path]::GetRandomFileName())"
        [System.IO.File]::Create($testFile).Dispose()
        Remove-Item $testFile -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

# ---------------------------------------------------------------------------
# Arguments (legacy --Base / --Key support)
# ---------------------------------------------------------------------------
if ($PSCmdlet.ParameterSetName -eq "") {
    $args = $args -replace '^--', '-'
    $Base = ""; $Key = ""
    for ($i = 0; $i -lt $args.Count; $i++) {
        switch ($args[$i]) {
            "-Base"         { $Base = $args[++$i]; break }
            "-Key"          { $Key = $args[++$i]; break }
            "-Hostname"     { $Hostname = $args[++$i]; break }
            "-Fresh"        { $Fresh = $true; break }
            "-SkipTailscale"{ $SkipTailscale = $true; break }
            "-SkipOpencode" { $SkipOpencode = $true; break }
            "-SkipImage"    { $SkipImage = $true; break }
            "-NoVerify"     { $NoVerify = $true; break }
            "-Update"       { $Update = $true; break }
            "-h"            { Get-HelpText; exit 0 }
            "-Help"         { Get-HelpText; exit 0 }
            default         { Err "unknown argument: $($args[$i])"; Get-HelpText; exit 2 }
        }
    }
}

# Tailscale hostname defaults to the computer's name.
if (-not $Hostname) {
    try {
        $Hostname = (Get-CimInstance Win32_ComputerSystem).Name
    } catch {
        $Hostname = $env:COMPUTERNAME
    }
}
$Hostname = $Hostname -replace '[^a-z0-9-]', '-' -replace '-+$', '' -replace '^-', ''
if ($Hostname.Length -gt 63) { $Hostname = $Hostname.Substring(0, 63) }
if ($Hostname.Length -lt 1) { $Hostname = "mtplx-client" }

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$HOME_DIR = $env:USERPROFILE
$OC_DIR = Join-Path $HOME_DIR ".config"
$OC_CONFIG_DIR = Join-Path $OC_DIR "opencode"
$OC_CONFIG_FILE = Join-Path $OC_CONFIG_DIR "opencode.jsonc"
$OC_BIN_DIR = Join-Path $HOME_DIR ".opencode"
$OC_BIN = Join-Path $OC_BIN_DIR "opencode.exe"
$PLUGIN_DIR = Join-Path (Join-Path $OC_CONFIG_DIR "plugins") "mtplx-session-headers"
$PLUGIN_INDEX = Join-Path $PLUGIN_DIR "index.js"
$PLUGIN_SERVER = Join-Path $PLUGIN_DIR "server.js"
$PLUGIN_RESUMABLE = Join-Path $PLUGIN_DIR "resumable.js"
$PLUGIN_PKG = Join-Path $PLUGIN_DIR "package.json"
$IMAGE_PLUGIN_DIR = Join-Path (Join-Path $OC_CONFIG_DIR "plugins") "mtplx-image-generation"
$IMAGE_PLUGIN_INDEX = Join-Path $IMAGE_PLUGIN_DIR "index.js"
$IMAGE_PLUGIN_PKG = Join-Path $IMAGE_PLUGIN_DIR "package.json"
$MEMORY_PLUGIN_DIR = Join-Path (Join-Path $OC_CONFIG_DIR "plugins") "mtplx-memory"
$MEMORY_PLUGIN_INDEX = Join-Path $MEMORY_PLUGIN_DIR "index.js"
$MEMORY_PLUGIN_PKG = Join-Path $MEMORY_PLUGIN_DIR "package.json"

# ---------------------------------------------------------------------------
# -Update mode: read base + key from existing config if not provided
# ---------------------------------------------------------------------------
if ($Update -and ((-not $Base) -or (-not $Key))) {
    if (Test-Path $OC_CONFIG_FILE) {
        Info "reading base + key from existing config ($OC_CONFIG_FILE)..."
        $jsonc = Get-Content -Raw -Path $OC_CONFIG_FILE
        # the models that exist, then removed ones: an old config may hold only those
        foreach ($pid0 in @('mtplx-inkling', 'mtplx-qwen4', 'mtplx-qwen4ou', 'mtplx-qwen4ou8', 'mtplx', 'mtplx-27b', 'mtplx-35b', 'mtplx-flashnext', 'mtplx-sushi', 'mtplx-qwen4u', 'mtplx-qwen35u')) {
            # Find this provider, then take the first baseURL/apiKey after it:
            # "settings" comes before the (deeply nested) "models", and the
            # baseURL must end in /<provider>/v1 so we never read a neighbour's.
            $at = $jsonc.IndexOf('"' + $pid0 + '"')
            if ($at -ge 0) {
                $chunk = $jsonc.Substring($at)
                $b = ''; $k = ''
                if ($chunk -match '"baseURL"\s*:\s*"([^"]+)"') { $b = $Matches[1] }
                if ($chunk -match '"apiKey"\s*:\s*"([^"]+)"')  { $k = $Matches[1] }
                if ($b -and $k -and $b -match ('/' + [regex]::Escape($pid0) + '(/v1)?/?$')) {
                    # baseURL looks like https://host.ts.net/mtplx-qwen4ou/v1 -
                    # strip the provider suffix to recover the base origin.
                    $Base = $b -replace ('/' + [regex]::Escape($pid0) + '(/v1)?/?$'), ''
                    $Key = $k
                    Ok "found base=$Base key=$($Key.Substring(0, [Math]::Min(8, $Key.Length)))... in existing config"
                    break
                }
            }
        }
        if ((-not $Base) -or (-not $Key)) {
            Warn "existing config found but could not read base + key - falling through to normal setup"
        }
    } else {
        Warn "no existing config found ($OC_CONFIG_FILE) - falling through to normal setup"
    }
}

if ((-not $Base) -or (-not $Key)) {
    Err "both -Base and -Key are required (or use -Update after a previous setup)."
    Get-HelpText
    exit 2
}

# Normalise the host URL (a saved config can carry a trailing slash).
$Base = $Base.Trim().TrimEnd('/')
if ($Base -notmatch '^https?://') { $Base = "https://$Base" }

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
# An earlier version of this script replaced the PATH of the window it ran in
# (dropping System32, Tailscale, ...). Re-add the saved machine and user PATH so
# a re-run in that same window works; duplicates are harmless.
$env:PATH = $env:PATH + ";" + [Environment]::GetEnvironmentVariable("PATH", "Machine") + ";" + [Environment]::GetEnvironmentVariable("PATH", "User")

Step "Preflight"

# Windows check
$os = (Get-CimInstance Win32_OperatingSystem).Caption
if ($os -notmatch "Windows") {
    Err "This installer is for Windows only. Current OS: $os"
    exit 1
}
Ok "Windows detected"

# Web requests use PowerShell's own Invoke-WebRequest, so nothing extra (curl.exe,
# which not every machine has on PATH) is needed. Throws on any non-2xx answer.
function Get-Url($url, $headers) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $p = @{ Uri = $url; UseBasicParsing = $true; TimeoutSec = 20 }
    if ($headers) { $p.Headers = $headers }
    return [string](Invoke-WebRequest @p).Content
}

# Python 3 merges the OpenCode config. On Windows "python3" is often only
# Microsoft's Store shortcut: it is on PATH but prints "Python was not found"
# when run, so finding the command is not enough. Run each candidate and check
# that it really is Python 3; if none works, install Python for this user.
$script:PyExe = $null
$script:PyArgs = @()

function Find-Python {
    $cands = New-Object System.Collections.Generic.List[object]
    foreach ($spec in @("python3", "python", "py -3")) {
        $parts = @($spec -split ' ')
        $c = Get-Command $parts[0] -ErrorAction SilentlyContinue
        if ($c -and $c.Source) { $cands.Add(@{ Exe = $c.Source; PyArgs = @($parts | Select-Object -Skip 1) }) }
    }
    # Where the winget / python.org installers put it (a fresh install is not on this session's PATH yet).
    foreach ($root in @("$env:LOCALAPPDATA\Programs\Python", $env:ProgramFiles)) {
        if ($root -and (Test-Path $root)) {
            foreach ($f in @(Get-ChildItem $root -Directory -Filter "Python3*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
                $exe = Join-Path $f.FullName "python.exe"
                if (Test-Path $exe) { $cands.Add(@{ Exe = $exe; PyArgs = @() }) }
            }
        }
    }
    foreach ($c in $cands) {
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $pa = @($c.PyArgs)
            $out = (& $c.Exe @pa --version 2>&1 | ForEach-Object { "$_" }) -join " "
            if ($LASTEXITCODE -eq 0 -and $out -match '^\s*Python 3\.') {
                $script:PyExe = $c.Exe
                $script:PyArgs = @($c.PyArgs)
                return $true
            }
        } catch {
        } finally {
            $ErrorActionPreference = $oldEap
        }
    }
    return $false
}

function Install-Python {
    Info "Python 3 was not found (or only the Microsoft Store shortcut exists). Installing Python for this user..."
    if (Test-Command "winget") {
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"   # winget may write to stderr; that must not abort the install
        try {
            Info "winget install Python.Python.3.12"
            & winget install -e --id Python.Python.3.12 --scope user --silent --accept-package-agreements --accept-source-agreements 2>&1 | ForEach-Object { "    $_" } | Out-Host
        } catch {
            Warn "winget could not install Python: $_"
        } finally {
            $ErrorActionPreference = $oldEap
        }
        $env:PATH = $env:PATH + ";" + [Environment]::GetEnvironmentVariable("PATH", "Machine") + ";" + [Environment]::GetEnvironmentVariable("PATH", "User")
        if (Find-Python) { return }
    }
    try {
        $archName = "amd64"
        try { if ((Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture -eq 12) { $archName = "arm64" } } catch {}
        $url = "https://www.python.org/ftp/python/3.12.10/python-3.12.10-$archName.exe"
        $tmp = Join-Path $env:TEMP "python-3.12.10-$archName.exe"
        Info "Downloading $url"
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
        Info "Running the Python installer (silent, current user only)..."
        Start-Process -FilePath $tmp -ArgumentList @("/quiet", "InstallAllUsers=0", "PrependPath=1", "Include_launcher=0", "Include_test=0", "Include_doc=0") -Wait | Out-Null
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    } catch {
        Warn "Could not install Python automatically: $_"
    }
    $env:PATH = $env:PATH + ";" + [Environment]::GetEnvironmentVariable("PATH", "Machine") + ";" + [Environment]::GetEnvironmentVariable("PATH", "User")
}

if (-not (Find-Python)) {
    Install-Python
    if (-not (Find-Python)) {
        Err "Python 3 is required to write the OpenCode config, and it could not be installed automatically."
        Err "Install it from https://www.python.org/downloads/ (tick 'Add python.exe to PATH'),"
        Err "or run: winget install Python.Python.3.12   -- then open a NEW PowerShell window and run this script again."
        Err "(If 'python3' opens the Microsoft Store, turn it off in Settings > Apps > Advanced app settings > App execution aliases.)"
        exit 1
    }
}
Ok "Python 3 available ($script:PyExe)"

# Check admin for winget / system-level installs
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if ($isAdmin) {
    Ok "Running as Administrator"
} else {
    Warn "Not running as Administrator — some steps may require elevation"
}

# ---------------------------------------------------------------------------
# Find the real tailscale.exe. Calling it directly avoids PATH and .cmd-shim
# problems (an old shim written with a BOM fails in cmd.exe with "The filename,
# directory name, or volume label syntax is incorrect").
function Resolve-Tailscale {
    foreach ($d in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($d) {
            $c = Join-Path (Join-Path $d "Tailscale") "tailscale.exe"
            if (Test-Path $c) { return $c }
        }
    }
    $cmd = Get-Command tailscale -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -like "*.exe" } | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

# Remove the helper shim from earlier runs; it is not needed and may be broken.
$oldShim = Join-Path (Join-Path (Join-Path $HOME_DIR ".opencode") "bin") "tailscale.cmd"
if (Test-Path $oldShim) { Remove-Item $oldShim -Force -ErrorAction SilentlyContinue }

# Step 1/5: Install Tailscale
# ---------------------------------------------------------------------------
if ($SkipTailscale) {
    Step "1/5  Install Tailscale (skipped)"
    Info "-SkipTailscale set."
} else {
    Step "1/5  Install Tailscale"

    if (Resolve-Tailscale) {
        Ok "Tailscale CLI already installed"
    } else {
        Info "Installing Tailscale via winget..."
        $wingetResult = winget install --id Tailscale.Tailscale --accept-source-agreements --accept-package-agreements 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0 -or $wingetResult -match "Successfully installed") {
            Ok "Tailscale installed"
        } else {
            # Try alternate ID
            Info "Trying alternate winget ID..."
            $wingetResult = winget install --id Tailscale.Winget --accept-source-agreements --accept-package-agreements 2>&1 | Out-String
            if ($LASTEXITCODE -eq 0 -or $wingetResult -match "Successfully installed") {
                Ok "Tailscale installed (alternate ID)"
            } else {
                Err "winget install failed. Install Tailscale manually from https://tailscale.com/download/windows"
                Err $wingetResult
                exit 1
            }
        }

        # winget may not refresh PATH; we call tailscale.exe by its full path anyway.
        if (-not (Resolve-Tailscale)) {
            Err "Tailscale installed but CLI not found. Try restarting your terminal."
            exit 1
        }
        Ok "Tailscale CLI available"
    }
}

# ---------------------------------------------------------------------------
# Step 2/5: Install OpenCode
# ---------------------------------------------------------------------------
# OpenCode publishes its CLI builds through its own update service, which lists
# the newest version with a download URL and SHA-256 per file (this is what the
# official docs' Windows download links use). GitHub's "latest" flag on the
# repo is pinned to an old 1.x release (1.19.6), so do not use that.
function Get-OpenCodeArch {
    if ([Environment]::Is64BitOperatingSystem) {
        $procArch = (Get-CimInstance Win32_Processor).Architecture | Select-Object -First 1
        if ($procArch -eq 12) { return "arm64" }   # 12 = ARM64, 9 = x64
    }
    return "x64"
}

function Get-OpenCodeRelease {
    param([string]$Arch)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $m = Invoke-RestMethod -Uri "https://opencode.ai/update/api/latest/cli/opencode" -Headers @{ "User-Agent" = "mtplx-installer" }
        $f = $m.metadata.files."opencode-windows-$Arch.zip"
        if ($m.version -and $f -and $f.url) {
            return [pscustomobject]@{ Version = [string]$m.version; Url = [string]$f.url; Sha256 = [string]$f.sha256 }
        }
    } catch { }
    return $null
}

function Get-SemVer {
    param([string]$Text)
    if ($Text -match '(\d+)\.(\d+)\.(\d+)') { return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
    return $null
}

# Download the release zip, verify its checksum and put opencode.exe at $Dest
# (default: the copy this installer manages). Sets $script:OcZipOk (not a return
# value: Info/Ok write to the output stream and would mix into one).
function Install-OpenCodeZip {
    param($Release, [string]$Dest = $OC_BIN)
    $script:OcZipOk = $false
    if (-not $Release) {
        Err "Could not look up the newest OpenCode from opencode.ai. Install it from https://opencode.ai/v2/docs and re-run this script."
        return
    }
    $ProgressPreference = "SilentlyContinue"   # PS 5.1's progress bar slows Invoke-WebRequest to a crawl
    Info "Downloading OpenCode $($Release.Version) for Windows..."
    Info "URL: $($Release.Url)"
    $tempZip = Join-Path $env:TEMP "opencode-windows.zip"

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Release.Url -OutFile $tempZip -UseBasicParsing
        Ok "Downloaded ($([math]::Round((Get-Item $tempZip).Length / 1MB, 1)) MB)"

        if ($Release.Sha256) {
            $hash = (Get-FileHash $tempZip -Algorithm SHA256).Hash
            if ($hash -ne $Release.Sha256) {
                Err "Checksum mismatch (got $hash, expected $($Release.Sha256)); not installing."
                Remove-Item $tempZip -Force -ErrorAction SilentlyContinue
                return
            }
            Ok "Checksum verified"
        }

        $destDir = Split-Path $Dest -Parent
        if (-not (Test-Path $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }

        $extractDir = Join-Path $env:TEMP "opencode-extract"
        if (Test-Path $extractDir) { Remove-Item $extractDir -Recurse -Force }
        New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
        Expand-Archive -Path $tempZip -DestinationPath $extractDir -Force

        # @() keeps a single match an array: under StrictMode a lone FileInfo has no .Count
        $exeFiles = @(Get-ChildItem $extractDir -Filter "opencode.exe" -Recurse)
        if ($exeFiles.Count -eq 0) {
            Err "No opencode.exe found in downloaded zip"
            return
        }
        Copy-Item $exeFiles[0].FullName $Dest -Force
        Ok "Installed to $Dest"

        Remove-Item $tempZip -Force -ErrorAction SilentlyContinue
        Remove-Item $extractDir -Recurse -Force -ErrorAction SilentlyContinue

        # Add to user PATH if not already there (only for the copy we manage)
        if ($Dest -eq $OC_BIN) {
            $userPath = [System.Environment]::GetEnvironmentVariable("PATH", "User")
            if ($userPath -notmatch [regex]::Escape($OC_BIN_DIR)) {
                [System.Environment]::SetEnvironmentVariable("PATH", "$userPath;$OC_BIN_DIR", "User")
                $env:PATH = "$env:PATH;$OC_BIN_DIR"   # append: never replace the session PATH
                Ok "Added to PATH"
            }
        }
        $script:OcZipOk = $true
    } catch {
        Err "Failed to download/install OpenCode: $_"
        Err "If OpenCode is open in another window, close it and re-run this script."
    }
}

# npm also installs an extensionless Unix shell launcher. PowerShell may discover
# it as an Application, but cannot execute it. Only return Windows launchers.
function Resolve-OpenCodeCommands {
    Get-Command opencode -CommandType Application, ExternalScript -All -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -and [IO.Path]::GetExtension($_.Source) -in @('.exe', '.cmd', '.bat', '.ps1') }
}

# Bring every OpenCode on this machine up to the newest release. A plain .exe is
# replaced in place from the official zip (`opencode upgrade` cannot update it:
# "installation method not found"); anything else (npm shim, ...) gets
# `opencode upgrade --major <version>`. Only current OpenCode versions are
# supported (older ones read a different config format).
function Update-OpenCode {
    param($Release)
    $Tag = if ($Release) { $Release.Version } else { "" }
    $want = Get-SemVer $Tag
    $exes = @()
    foreach ($c in @(Resolve-OpenCodeCommands)) {
        if ($c.Source) { $exes += [string]$c.Source }
    }
    if ((Test-Path $OC_BIN) -and ($exes -notcontains $OC_BIN)) { $exes += $OC_BIN }
    $exes = @($exes | Select-Object -Unique)
    if ($exes.Count -eq 0) { return }
    if (-not $want) { Warn "Could not look up the newest OpenCode from opencode.ai; trying a plain 'opencode upgrade'." }

    foreach ($exe in $exes) {
        $have = Get-SemVer ((& $exe --version 2>&1 | Out-String))
        if ($want -and $have -and $have -ge $want) { Ok "OpenCode at $exe is $have (current)"; continue }

        if ($Release -and $exe -like "*.exe") {
            Info "Replacing OpenCode at $exe (version $have) with $Tag..."
            Install-OpenCodeZip -Release $Release -Dest $exe
            if ($script:OcZipOk) {
                $after = Get-SemVer ((& $exe --version 2>&1 | Out-String))
                if ($after) { Ok "OpenCode at $exe is now $after" }
            } else {
                Warn "Could not replace $exe. Download OpenCode from https://opencode.ai/v2/docs and re-run this script."
            }
            continue
        }

        Info "Upgrading OpenCode at $exe (version $have)..."
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"   # upgrade writes progress to stderr
        try {
            $wantMajor = if ($want) { $want.Major } else { 2 }
            $uargs = @("upgrade")
            if ($have -and $have.Major -lt $wantMajor) { $uargs += "--major" }   # without it 1.x never reaches 2.x
            if ($Tag) { $uargs += $Tag }
            Info "  running: opencode $($uargs -join ' ')"
            $upOut = (& $exe @uargs 2>&1 | ForEach-Object { Write-Host "    $_"; "$_" }) -join "`n"
        } finally {
            $ErrorActionPreference = $oldEap
        }
        $after = Get-SemVer ((& $exe --version 2>&1 | Out-String))
        $moved = $after -and (($want -and $after -ge $want) -or (-not $want -and $have -and $after -gt $have))
        if ($moved) { Ok "OpenCode at $exe is now $after"; continue }
        Warn "'opencode upgrade' left $exe at $after. It said: $upOut"
    }

    # Which one does a new terminal run? Say so if it is still old.
    $first = Resolve-OpenCodeCommands | Select-Object -First 1
    if ($first) {
        $fv = Get-SemVer ((& $first.Source --version 2>&1 | Out-String))
        Info "'opencode' in a new terminal runs $($first.Source) (version $fv)"
        if ($want -and $fv -and $fv -lt $want) {
            Warn "That copy is still older than $want. Install OpenCode from https://opencode.ai/v2/docs"
            Warn "or delete it so the newer copy in $OC_BIN_DIR is used."
        }
    }
}

if ($SkipOpencode) {
    Step "2/5  Install OpenCode (skipped)"
    Info "-SkipOpencode set."
} else {
    Step "2/5  Install OpenCode"

    $ocOnPath = Resolve-OpenCodeCommands | Select-Object -First 1
    $ocRel = Get-OpenCodeRelease (Get-OpenCodeArch)
    if ($ocRel) { Info "Newest OpenCode release: $($ocRel.Version)" }
    if ((Test-Path $OC_BIN) -or $ocOnPath) {
        Ok "OpenCode already installed: $(if (Test-Path $OC_BIN) { $OC_BIN } else { $ocOnPath.Source })"
        Update-OpenCode -Release $ocRel
    } else {
        Install-OpenCodeZip -Release $ocRel
        if (-not $script:OcZipOk) { exit 1 }
    }
}

# ---------------------------------------------------------------------------
# Step 3/5: Install MTPLX plugins
#
#   • mtplx-session-headers  (routing fixes)
#   • mtplx-image-generation (generate_image + cancel_image + generate_video
#     via the host's
#     job services)
#
# Both talk to the host over Tailscale, so a cheap Windows box works fine:
# nothing model-related is installed on this machine.
# ---------------------------------------------------------------------------
Step "3/5  Install MTPLX plugins"

# Always rewritten (as the macOS installer does) so --update refreshes the plugin.
if ($true) {
    Info "Installing mtplx-session-headers..."

    if (-not (Test-Path $PLUGIN_DIR)) {
        New-Item -ItemType Directory -Path $PLUGIN_DIR -Force | Out-Null
    }

    # package.json — byte-identical to macOS version
    @"
{
  "name": "mtplx-session-headers",
  "private": true,
  "type": "module",
  "main": "./index.js",
  "exports": {
    ".": "./index.js",
    "./server": "./server.js"
  }
}
"@ | Set-Content $PLUGIN_PKG -Encoding UTF8

    # index.js — OpenCode plugin entry point (byte-identical to macOS)
    @"
const mtplxProviderID = (input) =>
  input?.model?.providerID || input?.provider?.id;
const mtplxProviderIDs = new Set(["mtplx-inkling", "mtplx-qwen4", "mtplx-qwen4ou", "mtplx-qwen4ou8"]);

const mtplxInjectedOutputCap = 32000;
const mtplxRequestedOutputHeader = "x-mtplx-max-response-tokens";
const mtplxInjectedQwenTemperature = 0.55;
const mtplxInjectedQwenTopP = 1;

export const MTPLXSessionHeaders = async () => ({
  "chat.headers": async (input, output) => {
    output.headers ||= {};
    const providerID = mtplxProviderID(input);
    if (providerID && !mtplxProviderIDs.has(providerID)) return;
    output.headers["x-mtplx-client"] = "opencode";
    if (input?.sessionID) {
      output.headers["x-mtplx-session-id"] = String(input.sessionID);
    }
    if (input?.message?.id) {
      output.headers["x-mtplx-client-turn-id"] = String(input.message.id);
    }
  },
  "chat.params": async (input, output) => {
    const providerID = mtplxProviderID(input);
    if (providerID && !mtplxProviderIDs.has(providerID)) return;
    // OpenCode sends maxOutputTokens = min(limit.output, 32000) with every
    // request and hands this hook the model with its limit and headers.
    // MTPLX writes limit.output as OpenCode's reply reserve, half the window
    // and at most 32,000 (#480), so by default that value is OpenCode's own
    // and is stripped: the server's own limits apply. An answer cap the user
    // asked MTPLX for (--max-response-tokens) is the model's
    // x-mtplx-max-response-tokens header and is sent whole, past OpenCode's
    // 32,000 ceiling; a limit.output that is not MTPLX's reserve is sent the
    // same way. Any other value is a cap set in OpenCode itself and passes
    // through untouched.
    const positive = (value) => (Number.isInteger(value) && value > 0 ? value : null);
    const limit = input?.model?.limit;
    const configuredOutput = positive(limit?.output);
    const opencodeDefault = configuredOutput === null
      ? mtplxInjectedOutputCap
      : Math.min(configuredOutput, mtplxInjectedOutputCap);
    if (output.maxOutputTokens === opencodeDefault) {
      const context = positive(limit?.context);
      const mtplxReserve = context === null
        ? null
        : Math.min(mtplxInjectedOutputCap, Math.max(1, Math.floor(context / 2)));
      const requested = positive(Number(input?.model?.headers?.[mtplxRequestedOutputHeader]));
      output.maxOutputTokens = requested
        ?? (configuredOutput !== null && configuredOutput !== mtplxReserve
          ? configuredOutput
          : undefined);
    }
    // OpenCode <= 1.18.20 (Desktop 1.18.18 included) injects a qwen-keyed
    // sampler (temperature 0.55, topP 1) for any model id containing
    // "qwen"; 1.18.21 removed the rule. Strip exactly that injected pair so
    // the MTPLX server's family-native sampler applies; any other value is
    // a deliberate client choice and passes through untouched.
    const modelID = String(input?.model?.id ?? input?.model?.modelID ?? "").toLowerCase();
    if (modelID.includes("qwen")) {
      if (output.temperature === mtplxInjectedQwenTemperature) {
        output.temperature = undefined;
      }
      if (output.topP === mtplxInjectedQwenTopP) {
        output.topP = undefined;
      }
    }
  }
});
export default MTPLXSessionHeaders;
"@ | Set-Content $PLUGIN_INDEX -Encoding UTF8

    # server.js — server-side hooks (byte-identical to macOS)
    @"
// Older V1 imports index.js; modern V1 and V2 resolve this entrypoint.
// No prompt, tool-schema or generation-option rewriting belongs here.
import { MTPLXSessionHeaders } from "./index.js";
import { setupResumable } from "./resumable.js";
const providerIDs = ["mtplx-inkling", "mtplx-qwen4", "mtplx-qwen4ou", "mtplx-qwen4ou8"];
export default {
  id: "mtplx.session-headers",
  server: MTPLXSessionHeaders,
  async setup(ctx) {
    const handler = (event) => {
      event.headers["x-mtplx-client"] = "opencode";
      event.headers["x-mtplx-session-id"] = String(event.sessionID);
      if (event.kind) event.headers["x-mtplx-request-kind"] = String(event.kind);
    };
    for (const providerID of providerIDs) {
      await ctx.session.hook("model.request", handler, { providerID });
    }
    // Opt-in resumable chat (/resumable, /background, Esc); see resumable.js.
    // A failure here must never take the routing headers down with it.
    try {
      await setupResumable(ctx, providerIDs);
    } catch {}
  }
};
"@ | Set-Content $PLUGIN_SERVER -Encoding UTF8

    # resumable.js: opt-in resumable chat (/resumable, /background, Esc-to-cancel).
    # Non-expanding here-string, then the host URL and this user's key go in.
    $resumable = @'
// MTPLX resumable chat (opt-in), part of the mtplx-session-headers plugin.
//
// Off by default. `/resumable on` makes the host run each chat reply as a
// "resumable job": if your connection drops (laptop asleep, network blip) the
// reply keeps being written on the host and OpenCode reattaches to it when it
// retries, instead of starting the reply over. Nothing about OpenCode's config
// changes: the switch is a small state file, ~/.mtplx/client-state.json.
//
//   /resumable on | off | status   turn it on or off (off = exactly as before)
//   /background                    "I am stepping away": the reply being
//                                  written finishes on the host even if you do
//                                  not come back within 2 minutes
//   Esc                            stops the reply on the host at once
//
// Intent is never guessed from a closed connection: Esc is seen as OpenCode's
// own `session.execution.interrupted` event (reason "user") and sent to the host
// as an explicit cancel. A drop with neither signal gets the host's 2-minute
// reconnect window, then the job is cancelled and its memory freed.
//
// While on, each primary model request carries `x-mtplx-resume: auto`; the host
// derives the retry key from the session id header and the request body, so a
// retry of the same request reattaches and the next step of the turn does not.
// A host that does not know the header ignores it.
//
// OpenCode 2.4 gives server plugins no quiet way to talk to the user, but the
// message of an error thrown by a command is shown in the conversation, so the
// commands confirm that way (it looks like an error banner; nothing is wrong).
//
// The MTPLX installer replaces __MTPLX_BASE__ and __MTPLX_KEY__ when it writes
// this file. Left in place, the commands say so and the header is not sent.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

const BASE = "__MTPLX_BASE__"; // e.g. https://host.tailnet.ts.net
const KEY = "__MTPLX_KEY__";   // your mtr_... API key
const STATE_FILE = path.join(os.homedir(), ".mtplx", "client-state.json");

const configured = () => !BASE.includes("__MTPLX_") && !KEY.includes("__MTPLX_");

function readState() {
  try {
    return JSON.parse(readFileSync(STATE_FILE, "utf8")) || {};
  } catch {
    return {};
  }
}

function writeResumable(on) {
  const state = readState();
  state.resumable = on;
  mkdirSync(path.dirname(STATE_FILE), { recursive: true });
  writeFileSync(STATE_FILE, JSON.stringify(state, null, 2) + "\n");
}

const isOn = () => readState().resumable === true;

// POST /v1/chat/jobs/<action> {session} -> the job ids it touched.
async function control(action, session) {
  const res = await fetch(`${BASE}/v1/chat/jobs/${action}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({ session }),
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) throw new Error(`the host answered HTTP ${res.status}`);
  const body = await res.json();
  return Array.isArray(body.jobs) ? body.jobs : [];
}

const say = (text) => {
  throw new Error("[mtplx] " + text);
};

export async function setupResumable(ctx, providerIDs) {
  // 1. Ask the host for a resumable job on every primary chat request.
  const header = (event) => {
    if (event.kind === "primary" && configured() && isOn()) {
      event.headers["x-mtplx-resume"] = "auto";
    }
  };
  for (const providerID of providerIDs) {
    await ctx.session.hook("model.request", header, { providerID });
  }

  // 2. Esc: OpenCode reports the interrupt with reason "user"; tell the host
  //    explicitly so it does not have to guess from the closed connection.
  (async () => {
    try {
      for await (const event of ctx.event.subscribe()) {
        if (
          event.type === "session.execution.interrupted" &&
          event.data?.reason === "user" &&
          event.data?.sessionID &&
          configured() &&
          isOn()
        ) {
          control("cancel", event.data.sessionID).catch(() => {});
        }
      }
    } catch {
      // the event stream ended; the commands and the header still work
    }
  })();

  // 3. Commands (they run in the plugin; no model request is made).
  await ctx.command.transform((editor) => {
    editor.add({
      name: "resumable",
      description: "on | off | status: keep replies alive on the host if your connection drops",
      execute: async ({ prompt }) => {
        const arg = String(prompt?.text ?? "").trim().toLowerCase();
        if (!configured()) {
          say("resumable chat is not set up: run the MTPLX client installer again (it fills in this host's address and your key).");
        }
        if (arg === "on") {
          writeResumable(true);
          say(
            "resumable chat is ON. If your connection drops, the reply keeps being written on the host and OpenCode picks it up when it reconnects. " +
              "Esc stops it at once. /background keeps it going while you are away. The host keeps the (locked) reply for up to 2 hours. /resumable off turns this off.",
          );
        }
        if (arg === "off") {
          writeResumable(false);
          say("resumable chat is OFF: replies behave exactly as before.");
        }
        if (arg === "" || arg === "status") {
          say(`resumable chat is ${isOn() ? "ON" : "OFF"}. Use /resumable on or /resumable off.`);
        }
        say(`unknown option "${arg}". Use /resumable on, /resumable off or /resumable status.`);
      },
    });
    editor.add({
      name: "background",
      description: "let the reply being written finish on the host while you are away",
      execute: async ({ sessionID }) => {
        if (!configured()) say("not set up: run the MTPLX client installer again.");
        if (!isOn()) say("turn resumable chat on first with /resumable on.");
        let jobs;
        try {
          jobs = await control("background", sessionID);
        } catch (e) {
          say(`could not reach the host (${String(e.message || e).slice(0, 120)}).`);
        }
        if (jobs.length === 0) {
          say("nothing to keep: no reply is being written for this session right now.");
        }
        say(
          "OK. This reply will finish on the host even if you are away for more than 2 minutes. " +
            "OpenCode picks it up when it reconnects (the host keeps the locked reply for up to 2 hours).",
        );
      },
    });
  });
}

'@
    $resumable = $resumable.Replace("__MTPLX_BASE__", $Base).Replace("__MTPLX_KEY__", $Key)
    if ($resumable -match '__MTPLX_(BASE|KEY)__') {
        Warn "could not fill in the resumable-chat plugin placeholders; /resumable will say it is not set up."
    }
    Set-Content -Path $PLUGIN_RESUMABLE -Value $resumable -Encoding UTF8

    Ok "Plugin installed to $PLUGIN_DIR"
}

if ($SkipImage) {
    Info "-SkipImage set: media-generation plugin not installed."
} else {
    if (-not (Test-Path $IMAGE_PLUGIN_DIR)) {
        New-Item -ItemType Directory -Path $IMAGE_PLUGIN_DIR -Force | Out-Null
    }

    # index.js — an HTTP client for the host's image + video job services.
    # Written from a non-expanding here-string, then __MTPLX_BASE__ and
    # __MTPLX_KEY__ are replaced with this host's URL and this user's key.
    $imgIndex = @'
// MTPLX media generation via MiniMax H3-Image / Qwen Image 2.1 / H3-Video,
// run on the host.
//
// Registers three agent-callable tools, `generate_image`, `generate_video`
// and `generate_3d` (Microsoft TRELLIS.2-4B, photo -> textured GLB), that call
// the host's job services over the tailnet:
//
//   POST <base>/image|video|3d/v1/jobs       -> submit, job id + queue pos
//   GET  <base>/image|video|3d/v1/jobs/<id>  -> poll status (position too)
//   GET  <base>/image/v1/jobs/<id>/image     -> finished PNG
//   GET  <base>/video/v1/jobs/<id>/video     -> finished MP4
//   GET  <base>/3d/v1/jobs/<id>/model        -> finished GLB
//
// The host serialises jobs behind one MLX lock, so any number of clients can
// fire at once; each one sees its queue position here through
// context.progress; files land where the user asks (defaults
// ~/.mtplx/h3-image-mlx/out and ~/.mtplx/h3-video-mlx/out on this machine).
// No local model, no Apple Silicon needed — this works the same on Windows.
//
// H3-Video jobs are long: one 5-second clip takes roughly 2.2-2.5 hours on
// the host and only 5-second clips are offered, so longer requests would
// exceed the host's 6-hour per-job timeout. Do not fire video jobs
// casually; confirm with the user before submitting one.
//
// The MTPLX installer replaces __MTPLX_BASE__ (host URL, e.g.
// https://<host>.<tailnet>.ts.net) and __MTPLX_KEY__ (your mtr_ key) when
// it writes this file. With placeholders left in place the tools still
// register, but return a clear "not installed" message.
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { Plugin } from "@opencode/plugin";

const BASE = "__MTPLX_BASE__"; // e.g. https://host.tailnet.ts.net
const KEY = "__MTPLX_KEY__";   // your mtr_... API key
const IMG_API = `${BASE}/image`;
const VID_API = `${BASE}/video`;
const T3D_API = `${BASE}/3d`;

const IMG_OUT_DIR = path.join(os.homedir(), ".mtplx", "h3-image-mlx", "out");
const VID_OUT_DIR = path.join(os.homedir(), ".mtplx", "h3-video-mlx", "out");

const T3D_OUT_DIR = path.join(os.homedir(), ".mtplx", "trellis-silicon", "out");

const T3D_POLL_MS = 10000;
const T3D_TIMEOUT_MS = 2 * 60 * 60 * 1000; // queue + generation combined
const IMG_POLL_MS = 5000;
const IMG_TIMEOUT_MS = 60 * 60 * 1000; // queue + generation combined
const VID_POLL_MS = 60000;              // video jobs run for hours
const VID_TIMEOUT_MS = 7 * 60 * 60 * 1000; // outlasts the host's 6h job cap

const installed = !BASE.startsWith("__") && !KEY.startsWith("__");

const round32 = (value, fallback) => {
  const raw = Number.isInteger(value) ? value : fallback;
  const clamped = Math.min(4096, Math.max(256, raw));
  return Math.round(clamped / 32) * 32;
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// fetch with a JSON response; throws with the server's error message.
const request = async (url, init) => {
  const res = await fetch(url, init);
  if (!res.ok) {
    let detail = "";
    try {
      detail = (await res.json())?.error?.message || "";
    } catch {
      /* non-JSON error body */
    }
    throw new Error(`HTTP ${res.status}${detail ? `: ${detail}` : ""}`);
  }
  return res;
};

const jobStatus = async (api, jobId, signal) =>
  (
    await request(`${api}/v1/jobs/${jobId}`, {
      headers: { Authorization: `Bearer ${KEY}` },
      signal,
    })
  ).json();

// Ask the host to stop a queued or running job; returns the updated job.
const cancelJob = async (api, jobId, signal) =>
  request(`${api}/v1/jobs/${jobId}/cancel`, {
    method: "POST",
    headers: { Authorization: `Bearer ${KEY}` },
    signal,
  }).then((r) => r.json());

// Opt-in prompt enhancer (Phase "optional" of the host plan): a short
// rewrite through the ROUTER with the user's own key (so memory scheduling
// and usage logging keep working), tagged with x-mtplx-purpose so the stats
// page keeps it out of human request counts. It prefers the model the
// conversation itself is on — already loaded, so no eviction and the fastest
// answer — and falls back to Qwen4 35B-A3B (unrestricted: every key may use it;
// the 9B it used before is retired). Any failure, refusal, runaway thinking
// or slowness (cold model) falls back silently to the original prompt.
const ENHANCE_TIMEOUT_MS = 25000;
const ENHANCE_SYSTEM =
  "You prepare prompts for a text-to-image model. Rewrite the request " +
  "below as ONE richly detailed English prompt (2-3 sentences): subject, " +
  "art style, lighting, composition, mood. Keep every part of the user's " +
  "intent, keep any text to render verbatim in quotes, invent nothing " +
  "new. Reply with the rewritten prompt only.";
const ENHANCE_SYSTEM_EDIT =
  "You prepare instructions for an image-editing model that receives the " +
  "request together with one or more reference images. Rewrite the request " +
  "below as ONE precise English instruction (1-2 sentences) saying exactly " +
  "what to change and what must stay untouched. Keep any text to render " +
  "verbatim in quotes. Reply with the rewritten instruction only.";

// The router's model table (ids get renamed between releases) is fetched
// once and cached; entries carry the provider prefix the request needs.
let routerModels = null;
const routerModelTable = async (signal) => {
  if (routerModels) return routerModels;
  try {
    const res = await fetch(`${BASE}/router/models`, { signal });
    routerModels = (await res.json()).providers || [];
  } catch {
    /* stays null: retried next call; fallthrough paths below still work */
  }
  return routerModels;
};

// If a whole enhance attempt fails (cold host, runaway thinking, offline),
// back off for ten minutes instead of burning ENHANCE_TIMEOUT_MS per call.
// (No timers available in this runtime; the check runs at call time.)
let enhanceDisabledUntil = 0;

const enhancePrompt = async (prompt, signal, edit = false, sessionModel = "") => {
  if (Date.now() < enhanceDisabledUntil) return "";
  try {
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), ENHANCE_TIMEOUT_MS);
    const both = AbortSignal.any
      ? AbortSignal.any([signal, ctl.signal].filter(Boolean))
      : signal || ctl.signal;
    try {
      const table = (await routerModelTable(both)) || [];
      // Prefer the conversation's own model when it lives on this router
      // (resident, no memory shuffle), then Qwen4 35B-A3B (unrestricted, so it
      // works for every key). Anything else on this machine is not asked.
      const wanted = table.find((p) => p.id === sessionModel) ||
        table.find((p) => p.prefix === "mtplx-qwen4") ||
        { prefix: "mtplx-qwen4", id: "mtplx-qwen4-35b-a3b" };
      const res = await fetch(`${BASE}/${wanted.prefix}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${KEY}`,
          "Content-Type": "application/json",
          "x-mtplx-purpose": "enhance_prompt",
        },
        body: JSON.stringify({
          model: wanted.id,
          messages: [
            {
              role: "user",
              content: `${edit ? ENHANCE_SYSTEM_EDIT : ENHANCE_SYSTEM}\n\n${prompt}`,
            },
          ],
          // Generous: some router models emit thinking first and the answer
          // after it. Well-behaved models stop early at no extra cost; a
          // runaway thinker just hits the cap and we fall back.
          max_tokens: 1500,
          temperature: 0.3,
          stream: false,
        }),
        signal: both,
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const text = String(
        (await res.json())?.choices?.[0]?.message?.content || "",
      ).trim();
      // A refusal or an echoed instruction is worse than the original.
      if (text.length > 8 && text.length < 2000) return text;
      // Empty content (e.g. all budget spent thinking) will repeat: back off.
      throw new Error("empty rewrite");
    } catch (err) {
      // The user cancelling the tool call is not the host's fault.
      if (!signal?.aborted) enhanceDisabledUntil = Date.now() + 10 * 60 * 1000;
      return "";
    } finally {
      clearTimeout(timer);
    }
  } catch {
    return "";
  }
};

// Read a local image and inline it as base64 for the host service;
// returns { name, data_base64 }.
const inlineImage = async (filePath) => {
  const buf = await readFile(filePath);
  if (buf.length > 16 * 1024 * 1024) {
    throw new Error(`${filePath} is over the 16 MB per-image limit.`);
  }
  return { name: path.basename(filePath), data_base64: buf.toString("base64") };
};

// Where the finished file should be stored: `wantPath` is the user's
// output_path option ("" = default dir). Paths without a matching
// extension are treated as directories and get a generated file name.
const resolveOutput = (wantPath, defaultDir, prefix, ext) => {
  const want = wantPath
    ? path.resolve(os.homedir(), wantPath.replace(/^~/, os.homedir()))
    : "";
  const stamp = new Date().toISOString().replace(/[-:T]/g, "").slice(0, 14);
  const generated = `${prefix}-${stamp}-${Math.random().toString(36).slice(2, 6)}.${ext}`;
  if (!want) return path.join(defaultDir, generated);
  const asDir =
    want.endsWith("/") ||
    want.endsWith(path.sep) ||
    !want.toLowerCase().endsWith(`.${ext}`);
  return asDir ? path.join(want, generated) : want;
};

// ComfyUI kit results live on the host, sealed to your key. These two tools
// move files between this machine and the host's /comfy routes.
const COMFY_API = `${BASE}/comfy`;
const COMFY_OUT_DIR = path.join(os.homedir(), ".mtplx", "comfy-out");
const COMFY_HANDLE = /^(job|upload):([A-Za-z0-9-]{4,40})\/([^/\\]{1,200})$/;
const safeName = (name) =>
  path.basename(String(name)).replace(/[^A-Za-z0-9._-]+/g, "_").slice(0, 120) || "file";
const comfyFetch = async (url, init = {}) =>
  request(url, {
    ...init,
    headers: { Authorization: `Bearer ${KEY}`, ...(init.headers || {}) },
  });

export default Plugin.define({
  id: "mtplx.image-generation",
  async setup(ctx) {
    await ctx.tool.transform((editor) => {
      editor.add({
        name: "generate_image",
        description:
          "Generate or edit an image on the MTPLX host over the tailnet: " +
          "MiniMax H3-Image (default, best quality and text rendering) or " +
          "Qwen Image 2.1 turbo (model: \"qwen\" — quick drafts, variations " +
          "and edits, but low seed-to-seed variety). Text-to-image, or image " +
          "editing when reference images are given. Takes roughly 30-120s " +
          "per 1024x1024 image (longer if the queue is busy) and returns the " +
          "path of the saved PNG with its seed and size. To refine an image: " +
          "generate, look at the file if your model accepts image input, " +
          "then call again with references=[that file] and a prompt " +
          "describing only the change. Every call writes a new file — keep " +
          "each version, never overwrite the source image. Pass a result's " +
          "seed back in to reproduce that image exactly, or change one " +
          "parameter at a time to compare versions.",
        input: {
          type: "object",
          properties: {
            prompt: {
              type: "string",
              description:
                "Describe the image to generate, or the edit to apply when references are given. " +
                "Be concrete: subject, style, lighting, composition.",
            },
            model: {
              type: "string",
              enum: ["h3", "qwen"],
              description:
                "Generation model. Omit for h3 (MiniMax H3-Image): best " +
                "quality, best at rendering text. Use qwen (Qwen Image 2.1 " +
                "turbo) for fast drafts, many variations, or quick edits; " +
                "renders in seconds but keeps compositions similar across " +
                "seeds.",
            },
            width: {
              type: "integer",
              description: "Output width in pixels, multiple of 32, 256-4096. Default 1024.",
            },
            height: {
              type: "integer",
              description: "Output height in pixels, multiple of 32, 256-4096. Default 1024.",
            },
            seed: {
              type: "integer",
              description:
                "Optional seed for reproducible output. The host picks a " +
                "random one when omitted and reports it in the result, so " +
                "any image can be reproduced later.",
            },
            references: {
              type: "array",
              items: { type: "string" },
              description:
                "Absolute paths to up to 16 reference images to edit. Provide when the task is to " +
                "edit or remix existing pictures rather than a fresh generation.",
            },
            style: {
              type: "string",
              description:
                "Curated host style (implies model qwen). Read the live list " +
                "with its use-when notes from GET /v1/capabilities -> styles " +
                "and pick from the user's wording; omit to keep the model's " +
                "own look. Current catalog: consistency — pixel-stable edits " +
                "with reference_mode edit (keeps the picture aligned).",
            },
            style_strength: {
              type: "number",
              description: "Style strength 0-2; default is the style's own.",
            },
            negative_prompt: {
              type: "string",
              description: "qwen only: what to avoid, e.g. 'blurry, extra fingers'.",
            },
            steps: {
              type: "integer",
              description: "qwen only: sampler steps 1-64 (turbo default 8).",
            },
            memory_mode: {
              type: "string",
              enum: ["resident", "prefetch", "micro-fast", "micro"],
              description:
                "qwen only: host memory policy; default prefetch — leave it unless asked.",
            },
            reference_mode: {
              type: "string",
              enum: ["edit", "variation"],
              description:
                "qwen only, with references: edit = change what the prompt " +
                "says (default); variation = re-imagine the image, amount " +
                "set by strength.",
            },
            strength: {
              type: "number",
              description:
                "qwen only, reference_mode variation: 0-1 how much to change.",
            },
            transparent: {
              type: "boolean",
              description: "qwen only: ask for an RGBA (transparent) PNG.",
            },
            enhance_prompt: {
              type: "boolean",
              description:
                "Off by default. Let a host chat model rewrite the prompt into " +
                "a richer one before rendering — good for short or vague " +
                "requests; quoted text is kept verbatim. Uses the model your " +
                "conversation is on (instant when warm); falls back silently " +
                "to the original prompt when it is cold, busy or refused.",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the PNG. Absolute, or relative to the home " +
                "directory; ~ is expanded. If it names a directory (or has no .png " +
                "extension), the file gets a generated name inside it; if it ends in " +
                ".png it is used as the file name. Default: ~/.mtplx/h3-image-mlx/out/.",
            },
          },
          required: ["prompt"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer, or edit ~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }
          const refs = Array.isArray(input.references)
            ? input.references.filter((r) => typeof r === "string").slice(0, 16)
            : [];
          const missing = refs.filter((r) => !existsSync(r));
          if (missing.length) {
            return { content: `Reference image(s) not found: ${missing.join(", ")}` };
          }

          // Read reference images and inline them as base64 for the host.
          let references = [];
          try {
            for (const refPath of refs) {
              references.push(await inlineImage(refPath));
            }
          } catch (e) {
            return { content: String(e.message || e) };
          }

          const deadline = Date.now() + IMG_TIMEOUT_MS;
          const body = {
            prompt: String(input.prompt),
            width: round32(input.width, 1024),
            height: round32(input.height, 1024),
          };
          if (input.model === "qwen" || input.model === "h3") {
            body.model = input.model;
          }
          const modelLabel =
            body.model === "qwen" ? "Qwen Image 2.1 turbo" : "H3-Image";
          if (Number.isInteger(input.seed)) body.seed = input.seed;
          const style = typeof input.style === "string" ? input.style.trim() : "";
          if (style) body.style = style;
          if (style && Number.isFinite(input.style_strength)) {
            body.style_strength = Number(input.style_strength);
          }
          // Qwen-only generation options; the host 400s them on h3 jobs.
          const qwenOnly = {
            negative_prompt: (v) => typeof v === "string" && v.trim(),
            steps: (v) => Number.isInteger(v) && v >= 1 && v <= 64,
            memory_mode: (v) =>
              ["resident", "prefetch", "micro-fast", "micro"].includes(v),
            reference_mode: (v) => ["edit", "variation"].includes(v),
            strength: (v) => typeof v === "number" && v >= 0 && v <= 1,
            transparent: (v) => v === true,
          };
          const dropped = [];
          // A style implies the qwen model server-side, so qwen-only
          // fields belong with it even if model was left at h3.
          const qwenJob = body.model === "qwen" || !!style;
          for (const [field, ok] of Object.entries(qwenOnly)) {
            const v = input[field];
            if (v === undefined || v === null || v === "") continue;
            if (qwenJob && ok(v)) body[field] = v;
            else dropped.push(field);
          }
          if (references.length) body.references = references;

          // Opt-in prompt enhancement (session model or Qwen4 via the router, user's key). Any
          // failure or slowness falls back silently to the original prompt.
          let enhanceNote = "";
          if (input.enhance_prompt === true) {
            await context.progress({ status: "Enhancing the prompt…" });
            const sessionModel =
              context.extra?.model?.api?.id ||
              context.extra?.model?.id ||
              context.model?.id ||
              context.model?.modelID ||
              "";
            const enhanced = await enhancePrompt(
              String(input.prompt),
              context.signal,
              references.length > 0,
              sessionModel,
            );
            if (enhanced) {
              body.prompt = enhanced;
              const short = enhanced.length > 160 ? enhanced.slice(0, 157) + "…" : enhanced;
              enhanceNote = `prompt enhanced before rendering: "${short}"`;
            } else {
              enhanceNote = "prompt enhancer unavailable or slow; used the original prompt";
            }
          }

          const noteText = (extra) =>
            [
              extra,
              enhanceNote,
              ...dropped.map((f) => `${f} ignored (qwen-only, this ran on h3)`),
            ]
              .filter(Boolean)
              .map((n) => ` Note: ${n}.`)
              .join("");

          // 1. Submit the job.
          let job;
          try {
            const res = await request(`${IMG_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the image job to the MTPLX host (${IMG_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the host's ` +
                "image service is running (`tailscale serve status` on the host).",
            };
          }

          // 2. Poll until done/failed, surfacing queue position.
          let status = job;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Job ${job.job_id} is still ${status.status} after ` +
                  `${IMG_TIMEOUT_MS / 60000} minutes; check back with ` +
                  `GET ${IMG_API}/v1/jobs/${job.job_id}, or stop it with the ` +
                  `cancel_image tool using job id ${job.job_id}.`,
              };
            }
            const pos =
              typeof status.position === "number" ? status.position : null;
            await context.progress({
              status:
                status.status === "running"
                  ? `${modelLabel} is generating your image…`
                  : `Waiting for ${modelLabel} (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await sleep(IMG_POLL_MS);
            status = await jobStatus(IMG_API, job.job_id, context.signal);
          }

          if (status.status === "cancelled") {
            return {
              content:
                `Image job ${job.job_id} was cancelled — it no longer holds a ` +
                "slot in the queue. Resubmit if you still need the image.",
            };
          }
          if (status.status !== "done") {
            return {
              content: `Image job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }

          // 3. Download the PNG to the requested path (default out dir).
          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            IMG_OUT_DIR,
            "h3",
            "png",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const imgRes = await request(`${IMG_API}/v1/jobs/${job.job_id}/image`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await imgRes.arrayBuffer()));

          return {
            content:
              `Image saved to ${outPath} (${status.width}x${status.height}` +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}).` +
              (Array.isArray(status.notes) && status.notes.length
                ? ` Note: ${status.notes.join("; ")}.`
                : "") +
              noteText(
                style
                  ? `style "${status.style || style}" applied on ` +
                    (status.model === "qwen"
                      ? "Qwen Image 2.1 turbo"
                      : "this job's model")
                  : "",
              ) +
              " Tell the user where it is. Do NOT open or read the image file unless " +
              "you know the current model accepts image input (many text-only " +
              "models reject it); to turn it into 3D, pass this path straight to " +
              "generate_3d, which needs no vision. " +
              "To refine this image, call generate_image again with " +
              "references=[this file] and a prompt describing only the change; " +
              "save to a new path so every version survives. " +
              `Generated by ${status.model === "qwen" ? "Qwen Image 2.1 turbo" : "MiniMax H3-Image"} on the MTPLX host.` +
              noteText(""),
          };
        },
      });

      editor.add({
        name: "cancel_image",
        description:
          "Cancel a queued or running MTPLX image job by its id (the id in " +
          "generate_image's progress messages and timeout output). A queued " +
          "job is dropped from the queue; a running job is stopped as soon as " +
          "its current step ends, freeing the GPU for whoever is next. Only " +
          "jobs started with the same key can be cancelled; if the id belongs " +
          "to another key, ask the user for the key that created it.",
        input: {
          type: "object",
          properties: {
            job_id: {
              type: "string",
              description:
                "Id of the image job to cancel, e.g. from a generate_image " +
                "timeout message like 'Job <id> is still queued...'.",
            },
          },
          required: ["job_id"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer first.",
            };
          }
          const jobId = String(input.job_id || "").trim();
          if (!jobId) {
            return { content: "Provide the image job id to cancel." };
          }
          try {
            const job = await cancelJob(IMG_API, jobId, context.signal);
            if (job.status === "cancelled") {
              return {
                content:
                  `Image job ${jobId} is cancelled and no longer holds a ` +
                  "queue slot.",
              };
            }
            return {
              content:
                `Image job ${jobId} was not cancellable (status: ` +
                `${job.status}).` +
                (job.status === "done"
                  ? " It already finished; its image is still downloadable."
                  : " It may already have finished or stopped."),
            };
          } catch (e) {
            return {
              content:
                `Could not cancel image job ${jobId}: ` +
                `${String(e.message || e).slice(0, 300)}. The id may be wrong, ` +
                "the job may predate the host's cancel support, or the job " +
                "belongs to another key.",
            };
          }
        },
      });

      editor.add({
        name: "upscale_image",
        description:
          "Upscale an image on the MTPLX host with Real-ESRGAN (MLX): 2x or " +
          "4x, tiled so memory stays flat, alpha preserved. Takes a local " +
          "file path, submits an upscale job, waits, and saves the result to " +
          "a NEW file (the original is never modified). Typically tens of " +
          "seconds to a few minutes plus any queue wait. Best on generated " +
          "art and photos; it is not a substitute for re-generating at a " +
          "higher resolution when detail matters.",
        input: {
          type: "object",
          properties: {
            image: {
              type: "string",
              description: "Absolute path of the PNG/JPEG image to upscale.",
            },
            scale: {
              type: "integer",
              enum: [2, 4],
              description: "Upscale factor. Default 2.",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the PNG. Absolute, or relative to the " +
                "home directory; ~ is expanded. A directory (or a path " +
                "without .png) gets a generated file name inside it. " +
                "Default: ~/.mtplx/h3-image-mlx/out.",
            },
          },
          required: ["image"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer first.",
            };
          }
          const srcPath = input.image
            ? path.resolve(os.homedir(), String(input.image).replace(/^~/, os.homedir()))
            : "";
          if (!srcPath || !existsSync(srcPath)) {
            return { content: `Image not found: ${srcPath || "(no path given)"}` };
          }
          const scale = input.scale === 4 ? 4 : 2;
          let inlined;
          try {
            inlined = await inlineImage(srcPath);
          } catch (e) {
            return { content: String(e.message || e) };
          }
          const deadline = Date.now() + IMG_TIMEOUT_MS;
          let job;
          try {
            const res = await request(`${IMG_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify({
                operation: "upscale",
                scale,
                image_base64: inlined.data_base64,
              }),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the upscale job to the MTPLX host ` +
                `(${IMG_API}): ${String(e).slice(0, 300)}.`,
            };
          }
          if (job.error) {
            return { content: `Upscale job refused: ${job.error.message || JSON.stringify(job.error)}` };
          }
          let status = job;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Upscale job ${job.job_id} is still ${status.status} after ` +
                  `${IMG_TIMEOUT_MS / 3600000} h. Poll GET /image/v1/jobs/` +
                  `${job.job_id} or cancel it with the cancel_image tool.`,
              };
            }
            const pos = Number(status.position) || 0;
            await context.progress({
              status:
                status.status === "running"
                  ? `Upscaling ${scale}x…`
                  : `Waiting for the upscaler (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await new Promise((r) => setTimeout(r, status.status === "running" ? 5000 : 10000));
            status = await request(`${IMG_API}/v1/jobs/${job.job_id}`).then((r) => r.json());
          }
          if (status.status !== "done") {
            return {
              content: `Upscale job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }
          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            IMG_OUT_DIR,
            "upscaled",
            "png",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const imgRes = await request(`${IMG_API}/v1/jobs/${job.job_id}/image`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await imgRes.arrayBuffer()));
          return {
            content:
              `Upscaled ${scale}x saved to ${outPath} from ${srcPath}. ` +
              "The original is untouched. Tell the user where it is; do not " +
              "open the image unless the current model accepts image input. " +
              "Upscaled by Real-ESRGAN (MLX) on the MTPLX host.",
          };
        },
      });

      editor.add({
        name: "generate_video",
        description:
          "Generate a short video clip (5 seconds, video + audio) with " +
          "MiniMax H3-Video, generated on the MTPLX host over the tailnet. " +
          "Expensive: a full render takes roughly 1.5-2.5 h (plus queue " +
          "time). The render itself is hands-free: once submitted it runs on " +
          "the host, survives session restarts via the job id, and the user " +
          "never needs to babysit it. Recommended gates BEFORE the full " +
          "render: make a keyframe with generate_image, check it with " +
          "review_image (artifacts, likeness), then optionally `preview: " +
          "true` (~15-30 min draft) to approve motion and identity-in-motion. " +
          "If the user has pre-approved, or says 'just run it', run those " +
          "gates yourself (decide from review_image's verdict) and report " +
          "back at the end — do not wait at each one. Only ask the user " +
          "mid-flow when the review verdict is bad and you need a new " +
          "direction. Returns the path of the saved MP4.",
        input: {
          type: "object",
          properties: {
            prompt: {
              type: "string",
              description:
                "Describe the clip to generate, or the edit to apply when a keyframe is given. " +
                "Be concrete: subject, motion, camera, style, sound.",
            },
            canvas: {
              type: "string",
              enum: ["16x9", "9x16", "1x1", "4x3", "3x4"],
              description:
                "Aspect ratio. H3 is trained for a 768-pixel short edge, so " +
                "16x9 renders 1344x768 etc. Default 16x9.",
            },
            keyframe: {
              type: "string",
              description:
                "Optional absolute path to an image to animate. Provide when " +
                "the task is to animate an existing picture rather than a " +
                "fresh generation.",
            },
            keyframe_anchor: {
              type: "string",
              enum: ["first", "last"],
              description:
                "Whether the keyframe is the first or last frame of the clip. Default first.",
            },
            seed: {
              type: "integer",
              description: "Optional seed for reproducible output.",
            },
            preview: {
              type: "boolean",
              description:
                "Draft render on a half-size canvas (~15-30 min, still " +
                "queues behind running jobs) to approve motion, gait and " +
                "identity-in-motion before committing to the full render. " +
                "Draft-grade sharpness is expected — approve the clip, not " +
                "the pixels. Default false.",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the MP4. Absolute, or relative to the " +
                "home directory; ~ is expanded. If it names a directory (or " +
                "has no .mp4 extension), the file gets a generated name inside " +
                "it; if it ends in .mp4 it is used as the file name. " +
                "Default: ~/.mtplx/h3-video-mlx/out/.",
            },
          },
          required: ["prompt"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Video generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer, or edit ~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }

          const body = {
            prompt: String(input.prompt),
            canvas: ["16x9", "9x16", "1x1", "4x3", "3x4"].includes(input.canvas)
              ? input.canvas
              : "16x9",
          };
          if (Number.isInteger(input.seed)) body.seed = input.seed;
          if (input.preview === true) body.preview = true;

          // Keyframe editing: inline the image as base64 for the host.
          if (typeof input.keyframe === "string" && input.keyframe.trim()) {
            const kfPath = path.resolve(
              os.homedir(),
              input.keyframe.trim().replace(/^~/, os.homedir()),
            );
            if (!existsSync(kfPath)) {
              return { content: `Keyframe image not found: ${kfPath}` };
            }
            try {
              body.keyframe = await inlineImage(kfPath);
            } catch (e) {
              return { content: String(e.message || e) };
            }
            body.keyframe_anchor =
              input.keyframe_anchor === "last" ? "last" : "first";
          }

          // 1. Submit the job.
          let job;
          try {
            const res = await request(`${VID_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the video job to the MTPLX host (${VID_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the host's ` +
                "video service is running (`tailscale serve status` on the host).",
            };
          }

          // 2. Poll until done/failed; video jobs run for hours, so poll
          // coarsely and give up only after the host's own job timeout.
          let status = job;
          const deadline = Date.now() + VID_TIMEOUT_MS;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Job ${job.job_id} is still ${status.status} after ` +
                  `${VID_TIMEOUT_MS / 60000} minutes; check back with ` +
                  `GET ${VID_API}/v1/jobs/${job.job_id}.`,
              };
            }
            const pos =
              typeof status.position === "number" ? status.position : null;
            await context.progress({
              status:
                status.status === "running"
                  ? "H3-Video is generating your clip (expect ~2.5 h)…"
                  : `Waiting for H3-Video (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await sleep(VID_POLL_MS);
            status = await jobStatus(VID_API, job.job_id, context.signal);
          }

          if (status.status !== "done") {
            return {
              content: `Video job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }

          // 3. Download the MP4 to the requested path (default out dir).
          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            VID_OUT_DIR,
            "h3-video",
            "mp4",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const vidRes = await request(`${VID_API}/v1/jobs/${job.job_id}/video`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await vidRes.arrayBuffer()));

          // Companion first-frame PNG (host-extracted): a still a vision
          // model can check the clip with, instead of the whole MP4.
          let framePath = "";
          if (status.frame) {
            const cand = outPath.replace(/\.mp4$/i, "") + "-frame.png";
            try {
              const fRes = await fetch(
                `${VID_API}/v1/jobs/${job.job_id}/frame`,
                { headers: { Authorization: `Bearer ${KEY}` }, signal: context.signal },
              );
              if (fRes.ok) {
                await writeFile(cand, Buffer.from(await fRes.arrayBuffer()));
                framePath = cand;
              }
            } catch {
              /* frame is a convenience copy; the MP4 is the result */
            }
          }

          return {
            content:
              `Video saved to ${outPath} (${status.duration || 5}s, ` +
              `${status.canvas || "16x9"}` +
              (status.preview ? ", DRAFT preview: draft-grade sharpness " +
               "is expected — this approves motion, not final quality" : "") +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}). ` +
              (framePath
                ? `First frame also saved to ${framePath} — read or attach ` +
                  "that PNG (not the MP4) if you need to look at the clip. "
                : "") +
              "Tell the user where the video is; do not try to read the MP4 " +
              "as text. Powered by MiniMax-H3-Video.",
          };
        },
      });

      editor.add({
        name: "review_image",
        description:
          "Have one of the MTPLX host's vision models look at an image and write a review. " +
          "Use it when your current model cannot see images, or for the standard keyframe " +
          "check before expensive work: review a keyframe (artifacts, likeness, usability) " +
          "BEFORE firing an hours-long generate_video, or check the first frame a finished " +
          "video left behind. (If your current model can see images, you can also just look " +
          "at the file yourself.) Pass a local file path, or a ComfyUI result/upload handle " +
          "(job:<id>/<file>, upload:<id>/<file>) as-is: no download needed. Optionally a " +
          "second image as `reference` to also score likeness 0-10. The default rubric ends " +
          "the reply with `VERDICT: ok|problem <detail>`; with a reference, " +
          "`ARTIFACTS: ok|problem <detail>; LIKENESS: <0-10>`. The host uses a vision model " +
          "that is already loaded when it can, so it is usually quick; a cold load takes up to " +
          "a minute or two. Asking the same review twice within 10 minutes returns the first " +
          "answer, so do not send duplicates. It does not wait in the image queue.",
        input: {
          type: "object",
          properties: {
            image: {
              type: "string",
              description:
                "The image to review: an absolute path (relative paths resolve from the " +
                "home directory; ~ is expanded), or a ComfyUI handle job:<id>/<file> / " +
                "upload:<id>/<file> exactly as the comfyui tools returned it.",
            },
            reference: {
              type: "string",
              description:
                "Optional reference image (e.g. a portrait the user provided), as a path or " +
                "a handle; the review then also scores likeness 0-10.",
            },
            question: {
              type: "string",
              description:
                "Optional review prompt replacing the default rubric " +
                "(keep it short, e.g. 'does the sign text read HOTEL?').",
            },
          },
          required: ["image"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image review is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX " +
                "client installer, or edit " +
                "~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }
          const resolveIn = (p) =>
            path.resolve(
              os.homedir(),
              String(p).trim().replace(/^~/, os.homedir()),
            );
          // A ComfyUI result or upload stays on the host: send the handle, not the bytes.
          const isHandle = (v) => COMFY_HANDLE.test(String(v || "").trim());
          const body = {};
          try {
            if (isHandle(input.image)) {
              body.image_handle = String(input.image).trim();
            } else {
              const imgPath = resolveIn(input.image);
              if (!existsSync(imgPath)) {
                return { content: `Image not found: ${imgPath}` };
              }
              body.image_base64 = (await inlineImage(imgPath)).data_base64;
            }
            if (typeof input.reference === "string" && input.reference.trim()) {
              if (isHandle(input.reference)) {
                body.reference_handle = input.reference.trim();
              } else {
                const refPath = resolveIn(input.reference);
                if (!existsSync(refPath)) {
                  return { content: `Reference image not found: ${refPath}` };
                }
                body.reference_base64 = (await inlineImage(refPath)).data_base64;
              }
            }
          } catch (e) {
            return { content: String(e.message || e) };
          }
          if (typeof input.question === "string" && input.question.trim()) {
            body.question = input.question.trim();
          }
          await context.progress({
            status:
              "Asking the MTPLX host's vision model to review the image " +
              "(quick if a vision model is loaded, up to a minute or two if not)…",
          });
          let out;
          try {
            const res = await request(`${IMG_API}/v1/review`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            out = await res.json();
          } catch (e) {
            return {
              content:
                `Could not review the image on the MTPLX host (${IMG_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the ` +
                "host's image service is running.",
            };
          }
          return {
            content:
              `Vision review (${out.model}${out.cached ? ", same answer as a moment ago" : ""}):\n${out.review}` +
              (out.truncated
                ? "\n(reply hit the token budget — retry with a shorter question)"
                : ""),
          };
        },
      });

      editor.add({
        name: "generate_3d",
        description:
          "Turn a photo or picture of an object into a textured 3D model " +
          "(GLB) with Microsoft TRELLIS.2-4B, generated on the MTPLX host " +
          "over the tailnet. Takes roughly 3-10 minutes (more at higher " +
          "resolution or if the queue is busy) and returns the path of the " +
          "saved .glb. Works best on a single object on a plain background. " +
          "Takes the image by file path (e.g. the path generate_image returned); " +
          "you do not need to look at or read the image, so it works even when " +
          "the current model has no vision.",
        input: {
          type: "object",
          properties: {
            image: {
              type: "string",
              description:
                "Absolute path to the input image file (PNG, JPEG or WebP); just pass " +
                "the path, never read or attach the image first. " +
                "Relative paths resolve from the home directory; ~ is expanded.",
            },
            pipeline_type: {
              type: "string",
              enum: ["512", "1024", "1024_cascade"],
              description:
                "Resolution. 512 (default) is fastest; 1024 and 1024_cascade " +
                "give denser geometry and take roughly 8+ minutes.",
            },
            texture_size: {
              type: "integer",
              enum: [512, 1024, 2048],
              description: "PBR texture resolution. Default 1024.",
            },
            texture: {
              type: "boolean",
              description: "Bake textures (default true). False exports geometry only.",
            },
            steps: {
              type: "integer",
              description: "Optional sampler steps, 4-50 (default ~12; 8 is faster).",
            },
            seed: {
              type: "integer",
              description: "Optional seed for reproducible output (default 42).",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the GLB. Absolute, or relative to the " +
                "home directory; ~ is expanded. A directory (or a path without " +
                ".glb) gets a generated file name inside it. " +
                "Default: ~/.mtplx/trellis-silicon/out/.",
            },
          },
          required: ["image"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "3D generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer, or edit ~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }

          const imgPath = path.resolve(
            os.homedir(),
            String(input.image || "").trim().replace(/^~/, os.homedir()),
          );
          if (!input.image || !existsSync(imgPath)) {
            return { content: `Input image not found: ${imgPath}` };
          }
          const body = {};
          try {
            body.image_base64 = (await inlineImage(imgPath)).data_base64;
          } catch (e) {
            return { content: String(e.message || e) };
          }
          if (["512", "1024", "1024_cascade"].includes(input.pipeline_type))
            body.pipeline_type = input.pipeline_type;
          if ([512, 1024, 2048].includes(input.texture_size))
            body.texture_size = input.texture_size;
          if (typeof input.texture === "boolean") body.texture = input.texture;
          if (Number.isInteger(input.steps)) body.steps = input.steps;
          if (Number.isInteger(input.seed)) body.seed = input.seed;

          let job;
          try {
            const res = await request(`${T3D_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the 3D job to the MTPLX host (${T3D_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the host's ` +
                "3D service is running and set up.",
            };
          }

          let status = job;
          const deadline = Date.now() + T3D_TIMEOUT_MS;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Job ${job.job_id} is still ${status.status} after ` +
                  `${T3D_TIMEOUT_MS / 60000} minutes; check back with ` +
                  `GET ${T3D_API}/v1/jobs/${job.job_id}.`,
              };
            }
            const pos =
              typeof status.position === "number" ? status.position : null;
            await context.progress({
              status:
                status.status === "running"
                  ? "TRELLIS.2 is building your 3D model…"
                  : `Waiting for TRELLIS.2 (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await sleep(T3D_POLL_MS);
            status = await jobStatus(T3D_API, job.job_id, context.signal);
          }

          if (status.status !== "done") {
            return {
              content: `3D job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }

          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            T3D_OUT_DIR,
            "trellis",
            "glb",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const res = await request(`${T3D_API}/v1/jobs/${job.job_id}/model`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await res.arrayBuffer()));

          return {
            content:
              `3D model saved to ${outPath} (${status.pipeline_type || "512"} ` +
              `pipeline, ${status.texture_size || 1024}px textures` +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}). ` +
              "Tell the user where the file is; open it in any GLB viewer " +
              "(Blender, macOS Quick Look, https://gltf-viewer.donmccurdy.com). " +
              "Powered by Microsoft TRELLIS.2-4B.",
          };
        },
      });

      editor.add({
        name: "comfy_download",
        description:
          "Save the result files of a ComfyUI kit job (the `comfyui` tools) onto " +
          "THIS machine. Those tools only return handles like job:<id>/<file> " +
          "because the images are generated and kept sealed on the host; call " +
          "this with the job_id (all files of the job) or one handle to download " +
          "them with your key and get the local paths. Do this as soon as a " +
          "job is done: the host deletes results about an hour after you " +
          "download them (48 hours at the latest).",
        input: {
          type: "object",
          properties: {
            job_id: {
              type: "string",
              description: "Job id from run_workflow / get_job_status; downloads every output file.",
            },
            handle: {
              type: "string",
              description: "One file, as job:<id>/<file> (instead of job_id).",
            },
            output_dir: {
              type: "string",
              description:
                "Folder to save into (absolute, or relative to the home directory; ~ is " +
                "expanded). Default ~/.mtplx/comfy-out/.",
            },
          },
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return { content: "The MTPLX client is not installed: re-run the installer." };
          }
          const want = typeof input.output_dir === "string" ? input.output_dir.trim() : "";
          const dir = want
            ? path.resolve(os.homedir(), want.replace(/^~/, os.homedir()))
            : COMFY_OUT_DIR;
          let files = [];
          try {
            if (typeof input.handle === "string" && input.handle) {
              const m = COMFY_HANDLE.exec(input.handle.trim());
              if (!m || m[1] !== "job") throw new Error("handle must look like job:<id>/<file>");
              files = [{ job: m[2], name: m[3] }];
            } else if (typeof input.job_id === "string" && input.job_id) {
              const id = input.job_id.trim().replace(/[^A-Za-z0-9-]/g, "");
              const res = await comfyFetch(`${COMFY_API}/v1/jobs/${id}`, { signal: context.signal });
              const info = await res.json();
              if (info.status !== "done" && !(info.files || []).length) {
                return {
                  content: `Job ${id} is ${info.status || "not finished"}; it has no files yet. Wait for it with wait_for_job, then call this again.`,
                };
              }
              files = (info.files || []).map((f) => ({ job: id, name: f.name }));
            } else {
              return { content: "Give a job_id or a handle." };
            }
            if (!files.length) return { content: "That job produced no files." };
            await mkdir(dir, { recursive: true });
            const saved = [];
            for (const f of files) {
              const res = await comfyFetch(
                `${COMFY_API}/v1/jobs/${f.job}/files/${encodeURIComponent(f.name)}`,
                { signal: context.signal },
              );
              let dest = path.join(dir, safeName(f.name));
              if (existsSync(dest)) {
                const ext = path.extname(dest);
                dest = path.join(dir, `${path.basename(dest, ext)}-${f.job}${ext}`);
              }
              await writeFile(dest, Buffer.from(await res.arrayBuffer()));
              saved.push(dest);
            }
            return {
              content:
                `Saved ${saved.length} file${saved.length === 1 ? "" : "s"}:\n` +
                saved.join("\n") +
                "\nTell the user where they are. They are decrypted copies on this machine; " +
                "the host keeps the sealed originals for about an hour.",
            };
          } catch (e) {
            return { content: `Download failed: ${String(e.message || e).slice(0, 300)}` };
          }
        },
      });

      editor.add({
        name: "comfy_upload",
        description:
          "Send a local image to the host so the ComfyUI kit tools can use it as an " +
          "input (editing, inspiration, masks, upscaling). The kit cannot read files on " +
          "this machine; this uploads the image sealed to your key and returns a handle " +
          "like upload:<id>/<file>. Pass that handle as image_path (or in a list of " +
          "images) to run_workflow / run_preset / postprocess_saved_output. Result " +
          "handles from earlier jobs (job:<id>/<file>) work the same way, no upload needed.",
        input: {
          type: "object",
          properties: {
            path: {
              type: "string",
              description: "Local image file (PNG, JPEG, WebP, AVIF; up to 50 MB). ~ is expanded.",
            },
          },
          required: ["path"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return { content: "The MTPLX client is not installed: re-run the installer." };
          }
          try {
            const file = path.resolve(
              os.homedir(),
              String(input.path || "").trim().replace(/^~/, os.homedir()),
            );
            const data = await readFile(file);
            if (data.length > 50 * 1024 * 1024) throw new Error("larger than 50 MB");
            const res = await comfyFetch(
              `${COMFY_API}/v1/uploads?name=${encodeURIComponent(safeName(file))}`,
              {
                method: "POST",
                headers: { "Content-Type": "application/octet-stream" },
                body: data,
                signal: context.signal,
              },
            );
            const out = await res.json();
            return {
              content:
                `Uploaded ${path.basename(file)} (${out.bytes} bytes), sealed to your key. ` +
                `Handle: ${out.handle}\nUse it as image_path in the comfyui tools. ` +
                "The host deletes uploads after 24 hours.",
            };
          } catch (e) {
            return { content: `Upload failed: ${String(e.message || e).slice(0, 300)}` };
          }
        },
      });
    });
  },
});
'@

    $imgPkg = @'
{
  "name": "mtplx-image-generation",
  "private": true,
  "type": "module",
  "main": "./index.js",
  "exports": {
    ".": "./index.js"
  }
}
'@

    $imgIndex = $imgIndex.Replace("__MTPLX_BASE__", $Base).Replace("__MTPLX_KEY__", $Key)
    if ($imgIndex -match '__MTPLX_') {
        Err "placeholder substitution failed in the media plugin."
        exit 1
    }
    Set-Content -Path $IMAGE_PLUGIN_INDEX -Value $imgIndex -Encoding UTF8
    Set-Content -Path $IMAGE_PLUGIN_PKG -Value $imgPkg -Encoding UTF8
    Ok "plugin written to $IMAGE_PLUGIN_DIR (host: $Base/image + $Base/video)"
}

# >>> memory plugin (a copy of plugins/mtplx-memory/: run embed.py after editing it)
# Memory is opt-in: the plugin registers no tools until the person runs /memory on in
# OpenCode. /memory home <address> uses a home base (set up separately, on a Mac).
if (-not (Test-Path $MEMORY_PLUGIN_DIR)) {
    New-Item -ItemType Directory -Path $MEMORY_PLUGIN_DIR -Force | Out-Null
}
$memIndex = @'
// MTPLX memory (opt-in): things you ask the agent to remember, kept on YOUR machine.
//
// Off by default. `/memory on` (then restart OpenCode) gives the agent four tools:
//
//   memory_recall   once, before its first reply in a conversation: your short profile
//                   and the names of your project notes
//   memory_search   the project notes that match a task, only when it is related
//   memory_save     add a fact: when you ask it to remember something, and on its own when
//                   you tell it something lasting about you or a project, never what it only
//                   looked up with tools (it tells you in one line each time: "forget that")
//   memory_forget   remove a fact or a whole note
//
// Where memory lives: plain files you can edit by hand, ~/.mtplx/memory/profile.md and
// ~/.mtplx/memory/notes/<name>.md on this computer, or on your home base after
// `/memory home https://<machine>.<tailnet>.ts.net` (saved in ~/.mtplx/client-state.json).
// A home base is set up separately, with mtplx-homebase-install.sh on an always-on Mac;
// this plugin only talks to it. The shared host never stores memory: a note reaches it
// only inside a chat, like anything you type, and it is gone when the request ends.
//
// Speed rule: memory_recall's answer becomes part of the conversation, so the profile a
// conversation started with stays the same until it ends and the host keeps reusing its
// prompt cache. memory_save changes therefore apply from the next conversation.
//
// The home base is asked with a code made from your key (SHA-256 of "mtplx-home:" + key),
// never the key itself, so your key still goes only to the shared host. It is not the plain
// hash of the key, because the host stores that, and a home base may be on the internet. The MTPLX installer fills in KEY below
// (it is only needed for a home base; memory on this computer works without it).
import { createHash } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

import { Plugin } from "@opencode/plugin";

const KEY = "__MTPLX_KEY__"; // your mtr_... key (only its hash leaves this computer)
const STATE_FILE = path.join(os.homedir(), ".mtplx", "client-state.json");
const MEM_DIR = path.join(os.homedir(), ".mtplx", "memory");
const NOTES_DIR = path.join(MEM_DIR, "notes");
const PROFILE_FILE = path.join(MEM_DIR, "profile.md");
const PROFILE_MAX = 1600; // characters, about 400 tokens: under 1% of a typical request
const NOTE_MAX = 4000;
const SECRET = /mtr_[A-Za-z0-9_-]{8,}|sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|\b(password|passwd|passcode|pin)\s*[:=]/i;

function readState() {
  try {
    return JSON.parse(readFileSync(STATE_FILE, "utf8")) || {};
  } catch {
    return {};
  }
}
function writeState(change) {
  const state = Object.assign(readState(), change);
  mkdirSync(path.dirname(STATE_FILE), { recursive: true });
  writeFileSync(STATE_FILE, JSON.stringify(state, null, 2) + "\n", { mode: 0o600 });
}
const memoryOn = () => readState().memory === true;
const homeBase = () => {
  const u = String(readState().homeBase || "").trim().replace(/\/+$/, "");
  return /^https?:\/\/[^\s/]+$/i.test(u) ? u : "";
};
const homeToken = () => createHash("sha256").update("mtplx-home:" + KEY).digest("hex");
const keySet = () => !KEY.includes("__MTPLX_");

// ------------------------------------------------------------------ note format
// A note file: "# Title" on the first line, a blank line, then short facts ("- ...").
// The same format is used by the home base (mtplx-assist.py) and the chat page.

function slugify(title) {
  const s = String(title || "")
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 60)
    .replace(/-+$/, "");
  return s || "note";
}
function parseNote(slug, text) {
  const lines = String(text || "").replace(/\r\n/g, "\n").split("\n");
  let title = slug;
  if (lines[0] && lines[0].startsWith("# ")) {
    title = lines.shift().slice(2).trim() || slug;
    while (lines.length && !lines[0].trim()) lines.shift();
  }
  return { slug, title, text: lines.join("\n").trim() };
}
const noteFile = (n) => `# ${n.title}\n\n${n.text.trim()}\n`;
// A save skips a fact that is already a line ("- fact", ignoring case and spacing).
const hasFact = (text, fact) =>
  String(text || "").split("\n").some((l) => l.replace(/\s+/g, " ").trim().toLowerCase() === `- ${fact}`.toLowerCase());

// Words for matching: Latin words of 3+ letters (a few common ones dropped) and
// pairs of neighbouring CJK characters. Title words count three times.
const STOP = new Set("the and for with that this from have what your about into when where which will would could should there their them they then than been were are was our you its not but can how why who all any some just also more most very much".split(" "));
function tokens(text) {
  const out = new Set();
  const s = String(text || "").normalize("NFKC").toLowerCase();
  for (const w of s.match(/[\p{L}\p{N}]+/gu) || []) {
    if (/\p{Script=Han}|\p{Script=Hiragana}|\p{Script=Katakana}|\p{Script=Hangul}/u.test(w)) {
      const chars = [...w];
      if (chars.length === 1) out.add(chars[0]);
      for (let i = 0; i + 1 < chars.length; i++) out.add(chars[i] + chars[i + 1]);
    } else if (w.length >= 3 && !STOP.has(w)) out.add(w);
  }
  return out;
}
function score(query, note) {
  const q = tokens(query);
  const t = tokens(note.title), b = tokens(note.text);
  let n = 0;
  for (const w of q) n += (t.has(w) ? 3 : 0) + (b.has(w) ? 1 : 0);
  return n;
}

// ------------------------------------------------------------------ local store

function readProfile() {
  try {
    return readFileSync(PROFILE_FILE, "utf8").trim();
  } catch {
    return "";
  }
}
function atomicWrite(file, text) {
  mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp-${process.pid}`;
  writeFileSync(tmp, text, { mode: 0o600 });
  renameSync(tmp, file);
}
function listNotes() {
  let names = [];
  try {
    names = readdirSync(NOTES_DIR).filter((f) => f.endsWith(".md") && !f.startsWith("."));
  } catch {
    return [];
  }
  return names
    .map((f) => {
      const slug = f.slice(0, -3);
      try {
        const file = path.join(NOTES_DIR, f);
        return { ...parseNote(slug, readFileSync(file, "utf8")), updated: statSync(file).mtimeMs };
      } catch {
        return null;
      }
    })
    .filter(Boolean)
    .sort((a, b) => a.title.localeCompare(b.title));
}
function findNote(notes, name) {
  const slug = slugify(name);
  const low = String(name || "").trim().toLowerCase();
  return notes.find((n) => n.slug === slug) || notes.find((n) => n.title.toLowerCase() === low) || null;
}

const local = {
  async all() {
    return { profile: readProfile(), notes: listNotes() };
  },
  async save(fact, note) {
    if (!note) {
      const cur = readProfile();
      if (hasFact(cur, fact)) return { ok: true, where: "your profile", already: true };
      const next = (cur ? cur + "\n" : "") + `- ${fact}`;
      if (next.length > PROFILE_MAX) return { ok: false, full: "profile" };
      atomicWrite(PROFILE_FILE, next + "\n");
      return { ok: true, where: "your profile" };
    }
    const n = findNote(listNotes(), note) || { slug: slugify(note), title: String(note).trim(), text: "" };
    if (hasFact(n.text, fact)) return { ok: true, where: `the note "${n.title}"`, already: true };
    const text = (n.text ? n.text + "\n" : "") + `- ${fact}`;
    if (text.length > NOTE_MAX) return { ok: false, full: n.title };
    atomicWrite(path.join(NOTES_DIR, `${n.slug}.md`), noteFile({ ...n, text }));
    return { ok: true, where: `the note "${n.title}"` };
  },
  async forget(match, note) {
    const m = String(match || "").trim().toLowerCase();
    if (note) {
      const n = findNote(listNotes(), note);
      if (!n) return { removed: 0, missing: note };
      const file = path.join(NOTES_DIR, `${n.slug}.md`);
      if (!m) {
        rmSync(file, { force: true });
        return { removed: 1, deleted: n.title };
      }
      const keep = n.text.split("\n").filter((l) => !l.toLowerCase().includes(m));
      const removed = n.text.split("\n").length - keep.length;
      if (removed) atomicWrite(file, noteFile({ ...n, text: keep.join("\n") }));
      return { removed };
    }
    if (!m) return { removed: 0 };
    const lines = readProfile().split("\n");
    const keep = lines.filter((l) => !l.toLowerCase().includes(m));
    if (keep.length !== lines.length) atomicWrite(PROFILE_FILE, keep.join("\n").trim() + "\n");
    return { removed: lines.length - keep.length };
  },
};

// ------------------------------------------------------------------ home base store

async function hb(method, route, body) {
  if (!keySet()) throw new Error("the MTPLX installer has not filled in your key: run it again");
  const res = await fetch(homeBase() + route, {
    method,
    headers: { Authorization: `Bearer ${homeToken()}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(8000),
  });
  if (res.status === 429) throw new Error("the home base locked out this computer for 15 minutes after wrong keys");
  if (res.status === 401 || res.status === 403) {
    const why = await res.json().catch(() => ({}));
    throw new Error(why?.update ? "the MTPLX plugin is out of date: run the client installer with --update"
                                : "the home base did not accept this key");
  }
  if (!res.ok) throw new Error(`the home base answered HTTP ${res.status}`);
  return res.json();
}
const remote = {
  all: () => hb("GET", "/api/memory"),
  save: (fact, note) => hb("POST", "/api/memory/save", { fact, note: note || "" }),
  forget: (match, note) => hb("POST", "/api/memory/forget", { match: match || "", note: note || "" }),
};
const store = () => (homeBase() ? remote : local);
const where = () => (homeBase() ? `your home base (${homeBase()})` : "~/.mtplx/memory on this computer");

async function guarded(fn) {
  try {
    return await fn();
  } catch (e) {
    const why = String(e?.message || e).slice(0, 160);
    return {
      content: homeBase()
        ? `Memory is unavailable: ${why}. Carry on without it; do not retry in this conversation.`
        : `Memory is unavailable (${why}). Carry on without it.`,
    };
  }
}

const say = (text) => {
  // OpenCode 2.4 shows a command's thrown message in the conversation (error-styled)
  throw new Error("[mtplx] " + text);
};

// /memory home <address> | off: use a home base from this computer (any OS), or stop.
async function homeCommand(arg) {
  const url = String(arg || "").trim().replace(/\/+$/, "");
  if (!url) {
    say(
      homeBase()
        ? `this computer uses your home base at ${homeBase()}. /memory home off goes back to ~/.mtplx/memory on this computer.`
        : "memory is in ~/.mtplx/memory on this computer. To use your home base instead: /memory home https://<computer>.<tailnet>.ts.net"
    );
  }
  if (/^(off|none)$/i.test(url)) {
    writeState({ homeBase: "" });
    say("this computer no longer uses a home base: memory is in ~/.mtplx/memory again (what is on the home base stays there). Restart OpenCode to apply it.");
  }
  if (!/^https:\/\/[^\s/]+$/i.test(url)) say("give the address like https://<computer>.<tailnet>.ts.net");
  if (!keySet()) say("the MTPLX installer has not filled in your key: run it again");
  let res, info;
  try {
    res = await fetch(url + "/api/info", {
      headers: { Authorization: `Bearer ${homeToken()}` },
      signal: AbortSignal.timeout(10000),
    });
    info = await res.json().catch(() => ({}));
  } catch (e) {
    say(`could not reach ${url} (${String(e?.message || e).slice(0, 100)}). Is this computer on the same tailnet as your home base, and is it on?`);
  }
  if (res.status === 429) say("that home base locked out this computer for 15 minutes after wrong keys");
  if (res.status === 401 || res.status === 403) {
    say(info?.update ? "that home base needs this plugin's latest version: run the client installer with --update"
                     : "that home base did not accept your key: it belongs to someone else, or it needs updating (run mtplx-homebase-install.sh on it again)");
  }
  if (!res.ok || info?.app !== "mtplx-home") say(`${url} is not an MTPLX home base (it answered HTTP ${res.status})`);
  writeState({ homeBase: url });
  say(`this computer now uses your home base at ${url}. Restart OpenCode to apply it.${memoryOn() ? "" : " Memory itself is still off: /memory on."}`);
}

export default Plugin.define({
  id: "mtplx.memory",
  async setup(ctx) {
    await ctx.command.transform((editor) => {
      editor.add({
        name: "memory",
        description: "on | off | status | home <address>: let the agent remember things about you, kept on your machines",
        execute: async ({ prompt }) => {
          const words = String(prompt?.text ?? "").trim().split(/\s+/);
          const arg = (words[0] || "").toLowerCase();
          if (arg === "home") await homeCommand(words.slice(1).join(" "));
          if (arg === "on") {
            writeState({ memory: true });
            say(`memory is ON. Restart OpenCode to load the memory tools. It lives in ${where()}; the shared host never stores it.`);
          }
          if (arg === "off") {
            writeState({ memory: false });
            say("memory is OFF. Restart OpenCode and new conversations start without it. Nothing was deleted.");
          }
          if (arg === "" || arg === "status") {
            let detail = "";
            try {
              const m = await store().all();
              detail = ` Profile: ${m.profile.length} of ${PROFILE_MAX} characters; ${m.notes.length} project note(s).`;
            } catch (e) {
              detail = ` (${String(e?.message || e).slice(0, 120)})`;
            }
            say(`memory is ${memoryOn() ? "ON" : "OFF"}, in ${where()}.${detail} Use /memory on, /memory off or /memory home <address>.`);
          }
          say(`unknown option "${arg}". Use /memory on, /memory off, /memory status or /memory home <address>.`);
        },
      });
    });

    if (!memoryOn()) return; // off: no tools, so a conversation starts completely fresh

    await ctx.tool.transform((editor) => {
      editor.add({
        name: "memory_recall",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Load what the user asked you to remember about them: their short profile (who they are, how " +
          "they like answers) and the names of their saved project notes. Call it once, before your first " +
          "reply in a conversation, and not again in the same conversation. Use what it returns when it " +
          "helps; do not mention memory unless the user asks about it.",
        input: { type: "object", properties: {} },
        execute: async () =>
          guarded(async () => {
            const m = await store().all();
            const notes = m.notes.length
              ? m.notes.map((n) => `- ${n.title}`).join("\n")
              : "(none)";
            return {
              content:
                `The user's saved profile:\n${m.profile || "(nothing saved yet)"}\n\n` +
                `Project notes (look one up with memory_search when a task is about it):\n${notes}\n\n` +
                "When the user tells you something lasting about themselves or one of their projects, save it " +
                "with memory_save and tell them in one short line (never what you only looked up with tools). Facts saved during this conversation apply " +
                "from the next one.",
            };
          }),
      });
      editor.add({
        name: "memory_search",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Look up the user's saved project notes that match a topic, when the task is about an ongoing " +
          "project or something they asked you to remember. Returns at most 3 matching notes.",
        input: {
          type: "object",
          properties: { query: { type: "string", description: "Words that describe the project or topic." } },
          required: ["query"],
        },
        execute: async (input) =>
          guarded(async () => {
            const q = String(input?.query || "").trim();
            if (!q) return { content: "Give a few words to search for." };
            const m = await store().all();
            const hits = m.notes
              .map((n) => ({ n, s: score(q, n) }))
              .filter((x) => x.s >= 2)
              .sort((a, b) => b.s - a.s)
              .slice(0, 3);
            if (!hits.length) return { content: `No saved note matches "${q}".` };
            return { content: hits.map(({ n }) => `## ${n.title}\n${n.text || "(empty)"}`).join("\n\n") };
          }),
      });
      editor.add({
        name: "memory_save",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Save one short fact to the user's memory, for future conversations. Save when they ask you to " +
          "remember something, and also on your own when they tell you something lasting: who they are " +
          "(work, where they live, languages), how they want you to work, or an ongoing project and its key " +
          "decisions (use `note`). Only save what the user told you or decided with you, never details you " +
          "looked up with tools, in files or on the web. Do not save one-off requests, guesses, things already " +
          "saved, or private matters such as health, money, investments or relationships unless they ask; " +
          "never passwords, keys or other secrets. At most 2 saves per reply. Each time you save, tell the user in one short line what you " +
          "saved, so they can ask you to forget it. Without `note` it goes in their profile (who they are, how " +
          "they like answers); with `note` it goes in that project's note, created if needed. Saved facts " +
          "apply from the next conversation.",
        input: {
          type: "object",
          properties: {
            fact: { type: "string", description: "One short fact, in plain words." },
            note: { type: "string", description: "Project name, for a fact about a project. Omit for the profile." },
          },
          required: ["fact"],
        },
        execute: async (input) =>
          guarded(async () => {
            const fact = String(input?.fact || "").replace(/\s+/g, " ").trim();
            const note = String(input?.note || "").trim();
            if (!fact) return { content: "Nothing to save." };
            if (fact.length > 500) return { content: "That is too long for one fact: save a shorter one." };
            if (SECRET.test(fact)) return { content: "Not saved: memory never keeps passwords, keys or other secrets." };
            const r = await store().save(fact, note);
            if (!r.ok) {
              return {
                content:
                  r.full === "profile"
                    ? `Not saved: the profile is full (${PROFILE_MAX} characters). Ask the user which old fact to drop, or save it in a project note.`
                    : `Not saved: the note "${r.full}" is full. Ask the user what to drop.`,
              };
            }
            if (r.already) return { content: `That is already saved in ${r.where}; nothing changed.` };
            return {
              content:
                `Saved to ${r.where}. Tell the user in one short line what you saved (they can ask you to ` +
                "forget it). It applies from the next conversation.",
            };
          }),
      });
      editor.add({
        name: "memory_forget",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Remove facts from the user's memory when they ask you to forget something: every line containing " +
          "`match`, from their profile or from `note`. With `note` and no `match`, delete that whole note.",
        input: {
          type: "object",
          properties: {
            match: { type: "string", description: "Words that appear in the fact(s) to remove." },
            note: { type: "string", description: "Project note to change or delete. Omit for the profile." },
          },
        },
        execute: async (input) =>
          guarded(async () => {
            const r = await store().forget(String(input?.match || ""), String(input?.note || ""));
            if (r.missing) return { content: `There is no note called "${r.missing}".` };
            if (r.deleted) return { content: `Deleted the note "${r.deleted}".` };
            return { content: r.removed ? `Removed ${r.removed} line(s).` : "Nothing matched, so nothing was removed." };
          }),
      });
    });
  },
});
'@
$memIndex = $memIndex.Replace("__MTPLX_KEY__", $Key)
if ($memIndex -match '"__MTPLX_KEY__"') {
    Err "placeholder substitution failed in the memory plugin."
    exit 1
}
$memPkg = @'
{
  "name": "mtplx-memory",
  "private": true,
  "type": "module",
  "main": "./index.js",
  "exports": {
    ".": "./index.js"
  }
}
'@
Set-Content -Path $MEMORY_PLUGIN_INDEX -Value $memIndex -Encoding UTF8
Set-Content -Path $MEMORY_PLUGIN_PKG -Value $memPkg -Encoding UTF8
Ok "memory plugin written to $MEMORY_PLUGIN_DIR (off until /memory on)"
# <<< memory plugin

# ---------------------------------------------------------------------------
# Step 4/5: Write OpenCode config
# ---------------------------------------------------------------------------
Step "4/5  Write OpenCode config"

# Ensure directories exist
if (-not (Test-Path $OC_CONFIG_DIR)) {
    New-Item -ItemType Directory -Path $OC_CONFIG_DIR -Force | Out-Null
}

# Backup existing config if present
$backupFile = $null
if (Test-Path $OC_CONFIG_FILE) {
    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $backupFile = "$OC_CONFIG_FILE.bak-$timestamp"
    $n = 1
    while (Test-Path $backupFile) {
        $backupFile = "$OC_CONFIG_FILE.bak-$timestamp-$n"
        $n++
    }
    Copy-Item $OC_CONFIG_FILE $backupFile -Force
    Info "Backed up existing config → $(Split-Path $backupFile -Leaf)"
}

# Generate/merge the config in Python3 (handles JSONC comments + trailing commas,
# same logic as the macOS script).  We pass arguments via env vars to avoid
# quoting issues with PowerShell here-strings.
Info "Generating opencode.jsonc..."

$env:MTPLX_BASE = $Base
$env:MTPLX_KEY = $Key
$env:MTPLX_PLUGIN_DIR = $PLUGIN_DIR
$env:MTPLX_CFG_FILE = $OC_CONFIG_FILE
$env:MTPLX_FRESH = if ($Fresh) { "1" } else { "0" }
$env:MTPLX_IMAGE_PLUGIN_DIR = $IMAGE_PLUGIN_DIR
$env:MTPLX_SKIP_IMG = if ($SkipImage) { "1" } else { "0" }
$env:MTPLX_MEMORY_PLUGIN_DIR = $MEMORY_PLUGIN_DIR

$pythonScript = @'
import json, os, sys, urllib.request, urllib.error

base = os.environ["MTPLX_BASE"].rstrip("/")
key = os.environ["MTPLX_KEY"]
plugin_path = os.environ["MTPLX_PLUGIN_DIR"]
cfg_path = os.environ["MTPLX_CFG_FILE"]
fresh = os.environ.get("MTPLX_FRESH", "0") == "1"
image_plugin_path = os.environ["MTPLX_IMAGE_PLUGIN_DIR"]
skip_img = os.environ.get("MTPLX_SKIP_IMG", "1")
memory_plugin_path = os.environ.get("MTPLX_MEMORY_PLUGIN_DIR", "")


# ---------------------------------------------------------------------------
# Discover model IDs from the host (public endpoint, no auth required).
# ---------------------------------------------------------------------------
def fetch_models():
    url = f"{base}/router/models"
    try:
        req = urllib.request.Request(url)
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read())
    except Exception as exc:
        print(f"ERROR: cannot reach {url}: {exc}", file=sys.stderr)
        print("The host is not reachable — model IDs cannot be discovered.", file=sys.stderr)
        print("Make sure the host is online and the Tailscale URL is correct.", file=sys.stderr)
        sys.exit(1)


models_resp = fetch_models()
model_map = {p["prefix"]: p for p in models_resp["providers"]}


def strip_jsonc(text):
    """Strip // and /* */ comments and trailing commas, string-aware."""
    out, i, n = [], 0, len(text)
    in_str = esc = False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if esc:
                esc = False
            elif c == "\\":
                esc = True
            elif c == '"':
                in_str = False
            i += 1
            continue
        if c == '"':
            in_str = True
            out.append(c)
            i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        if c == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        out.append(c)
        i += 1
    return "".join(out)


def load():
    if os.path.exists(cfg_path):
        try:
            with open(cfg_path) as f:
                return json.loads(strip_jsonc(f.read()))
        except Exception:
            return None
    return None


# Build provs from discovered model IDs.
provs = {}
for prefix, name, display_key in [
    ("mtplx-inkling",   "MTPLX (Inkling 2 Mini)",            "Inkling-2-Mini-MTPLX-Optimized-Quality"),
    ("mtplx-qwen4",     "MTPLX (Qwen4 35B-A3B)","Qwen4-35B-A3B-oQ6e"),
    ("mtplx-qwen4ou",   "MTPLX (Qwen4 35B-A3B OpenUncensored)","Qwen4-35B-A3B-Uncensored-oQ6e-mtp"),
    ("mtplx-qwen4ou8",  "MTPLX (Qwen4 35B-A3B OpenUncensored 8-bit)","Qwen4-35B-A3B-Uncensored-oQ8e-mtp"),
]:
    p = model_map.get(prefix)
    if p is None:
        continue  # host hasn't published this model yet
    provs[prefix] = (name, p["id"], display_key)


# Only offer the models this key may actually use. The router's /v1/models answers
# with exactly those (admin sees all; deprecated and restricted models are hidden
# from keys without the class). If the question fails (older host, network), keep
# every published model rather than writing an empty config.
def allowed_ids():
    try:
        req = urllib.request.Request(f"{base}/v1/models", headers={"Authorization": f"Bearer {key}"})
        with urllib.request.urlopen(req, timeout=15) as resp:
            data = json.loads(resp.read()).get("data") or []
        return {m.get("id") for m in data if m.get("id")} or None
    except Exception:
        return None

_allowed = allowed_ids()
if _allowed is not None:
    _only = {pid: v for pid, v in provs.items() if v[1] in _allowed}
    if _only:
        provs = _only

if not provs:
    print("ERROR: the host's /router/models lists none of the known MTPLX providers.", file=sys.stderr)
    sys.exit(1)

# Context window per provider, matching the host's CONTEXT_WINDOW in
# model-config/*.conf (sized from the 2026-12-02 memory/quality benchmark).
CONTEXT = {
    "mtplx-inkling": 196608,
    "mtplx-qwen4": 458752,
    "mtplx-qwen4ou": 458752,
    "mtplx-qwen4ou8": 458752,
}

# Providers of models removed from the host. Not offered any more; listed so that
# --update deletes them from an old config (see the clean-up loop below).
RETIRED_PROVIDERS = set(["mtplx", "mtplx-27b", "mtplx-35b", "mtplx-flashnext", "mtplx-sushi", "mtplx-qwen4u", "mtplx-qwen35u"])

# Models that read text only (no vision tower): OpenCode must not send them images.
TEXT_ONLY = set()

def provider(pid, name, mid, display):
    return {
        "name": name,
        "package": "@opencode/ai/providers/openai-compatible",
        "settings": {
            "baseURL": f"{base}/{pid}/v1",
            "apiKey": key,
            "timeout": False,
            "chunkTimeout": 900000,
        },
        "headers": {"x-mtplx-client": "opencode"},
        "models": {
            mid: {
                "name": display,
                "compatibility": {"reasoningField": "reasoning_content"},
                "capabilities": {
                    "tools": True,
                    "input": ["text"] if pid in TEXT_ONLY else ["text", "image"],
                    "output": ["text"],
                    "reasoning": {"supported": True},
                },
                "limit": {"context": CONTEXT.get(pid, 65536), "output": 16384},
            }
        },
    }


cfg = {} if fresh else (load() or {})
providers = cfg.get("providers", {})
for pid, (name, mid, display) in provs.items():
    providers[pid] = provider(pid, name, mid, display)
# Drop MTPLX providers this key can no longer use, or whose model was removed (an
# earlier install may have written them); anything that is not one of ours is left alone.
for pid in [p for p in providers if (p in CONTEXT or p in RETIRED_PROVIDERS) and p not in provs]:
    del providers[pid]
cfg["providers"] = providers

cfg.setdefault("$schema", "https://opencode.ai/config.json")
# Default model: Qwen4 OpenUncensored when the key may use it (restricted class), else
# Qwen4 35B-A3B (unrestricted: every key), else the first model the key may use.
# Subagents use the same model as the main agent, so they share the loaded weights
# instead of loading a second model.
PREFERRED = ["mtplx-qwen4ou", "mtplx-qwen4", "mtplx-qwen4ou8", "mtplx-inkling"]
_default = next((p for p in PREFERRED if p in provs), None) or next(iter(provs), None)
if _default:
    cfg["model"] = f"{_default}/{provs[_default][1]}"
_sub = _default
cfg["compaction"] = {"auto": True, "buffer": "25%"}
if _sub:
    _sub_model = f"{_sub}/{provs[_sub][1]}"
    cfg["agents"] = {
        "general": {"mode": "subagent", "model": _sub_model},
        "explore": {"mode": "subagent", "model": _sub_model},
    }
plugins = cfg.get("plugins", [])
if plugin_path not in plugins:
    plugins.append(plugin_path)
# Only list the image plugin when it was actually installed (or kept from
# an earlier run with it present on disk).
if skip_img == "0" or os.path.isdir(image_plugin_path):
    if image_plugin_path not in plugins:
        plugins.append(image_plugin_path)
else:
    plugins = [p for p in plugins if p != image_plugin_path]
# The memory plugin is listed once installed; it stays idle until /memory on.
if memory_plugin_path and os.path.isdir(memory_plugin_path) and memory_plugin_path not in plugins:
    plugins.append(memory_plugin_path)
cfg["plugins"] = plugins

# ComfyUI MCP: Sean's agent kit, served by the HOST over streamable HTTP (the
# kit server itself is stdio-only and pins ComfyUI to loopback, so it cannot
# run on this machine). Write/refresh ONLY our own server entry — the user's
# other MCP servers survive the merge.
mcp_cfg = cfg.get("mcp") if isinstance(cfg.get("mcp"), dict) else {}
servers = mcp_cfg.get("servers") if isinstance(mcp_cfg.get("servers"), dict) else {}
servers["comfyui"] = {
    "type": "remote",
    "url": f"{base}/comfy/mcp",
    "oauth": False,
    # The host requires your key: results and prompts are per-user and sealed.
    "headers": {"Authorization": f"Bearer {key}"},
    "protocol": "legacy",
    "timeout": {"startup": 60000, "catalog": 60000, "execution": 600000},
}
mcp_cfg["servers"] = servers
cfg["mcp"] = mcp_cfg

with open(cfg_path, "w") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")

print("wrote " + cfg_path)
for _pid, (_n, _mid, _d) in provs.items():
    print(f"  model: {_pid}/{_mid}")
'@

$pythonScriptFile = Join-Path $env:TEMP "mtplx-config-gen.py"
$pythonScript | Set-Content $pythonScriptFile -Encoding UTF8

try {
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"   # python's stderr must not abort the script before we read its exit code
    try {
        $pa = @($script:PyArgs)
        $pyResult = (& $script:PyExe @pa $pythonScriptFile 2>&1 | ForEach-Object { "$_" }) -join "`n"
    } finally {
        $ErrorActionPreference = $oldEap
    }
    if ($LASTEXITCODE -eq 0) {
        Ok "Config written to $OC_CONFIG_FILE"
        if ($Fresh) {
            Info "mode: -Fresh (MTPLX-only config; other providers, if any, are in the backup)."
        } else {
            Info "mode: merge (your other providers, if any, were preserved)."
        }
    } else {
        Err "Python config generation failed: $pyResult"
        Err "Falling back to fresh config..."
        # Fallback: write a minimal config
        $fallback = @"
{
  "providers": {
    "mtplx-qwen4": {
      "name": "MTPLX (Qwen4 35B-A3B)",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "$Base/mtplx-qwen4/v1",
        "apiKey": "$Key"
      },
      "models": {
        "mtplx-qwen4-35b-a3b": {
          "name": "Qwen4 35B-A3B",
          "limit": {"context": 458752, "output": 16384}
        }
      }
    }
  },
  "compaction": {"auto": true, "buffer": "25%"},
  "plugins": ["$PLUGIN_DIR"]
}
"@
        $fallback | Set-Content $OC_CONFIG_FILE -Encoding ASCII
        Ok "Wrote fallback config"
    }
} finally {
    Remove-Item $pythonScriptFile -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# Step 5/5: Log in to Tailscale
# ---------------------------------------------------------------------------
Step "5/5  Log in to Tailscale"

$script:TsExe = Resolve-Tailscale
if (-not $script:TsExe) {
    Warn "tailscale CLI not found."
    Info "Open the Tailscale app, then re-run this script — it is idempotent."
    exit 0
}

# Run tailscale.exe and return its combined output. Windows PowerShell 5.1
# turns anything a native command writes to stderr into a terminating error
# when $ErrorActionPreference is Stop, so relax it for the call.
function Invoke-Tailscale {
    param([string[]]$TsArgs)
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        return ((& $script:TsExe @TsArgs 2>&1 | ForEach-Object { "$_" }) -join "`n")
    } finally {
        $ErrorActionPreference = $old
    }
}

# 0 = logged in, 1 = logged out, 2 = daemon unreachable
function Get-TailscaleState {
    $out = Invoke-Tailscale @("status")
    if ($out -match "could not connect|no such file|connection refused|not running") { return 2 }
    if ($out -match "logged out") { return 1 }
    return 0
}

switch (Get-TailscaleState) {
    1 {
        # logged out → run `tailscale up`, print the one-time URL, wait
        Info "Starting 'tailscale up' — this prints a one-time login URL."
        $tsUpLog = Join-Path $env:TEMP "mtplx-ts-up.log"
        $proc = Start-Process -FilePath $script:TsExe -ArgumentList "up", "--hostname=$Hostname" -NoNewWindow -PassThru -RedirectStandardOutput $tsUpLog
        $url = ""
        for ($i = 0; $i -lt 30; $i++) {
            if (Test-Path $tsUpLog) {
                $content = Get-Content $tsUpLog -Raw -ErrorAction SilentlyContinue
                if ($content -match '(https://login\.tailscale\.com/[A-Za-z0-9/_-]+)') {
                    $url = $Matches[1]
                    break
                }
            }
            Start-Sleep -Seconds 1
            if (-not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) { break }
        }
        if ($url) {
            Write-Output ""
            Write-Output "  Open this URL in your browser and log in (one time):"
            Write-Output "      $url"
            Write-Output "  (If it looks expired, re-run this script — it is idempotent.)"
            Write-Output ""
            Start-Process $url 2>$null
        } else {
            Warn "No login URL appeared yet; check the Tailscale app in the system tray."
        }
        Info "Waiting for you to complete the login (up to ~10 minutes)…"
        $logged = 0
        for ($i = 0; $i -lt 300; $i++) {
            $check = Invoke-Tailscale @("status")
            if ($check -notmatch "logged out" -and $check -notmatch "NeedsLogin") {
                $logged = 1
                break
            }
            Start-Sleep -Seconds 2
        }
        Wait-Process -Id $proc.Id -ErrorAction SilentlyContinue
        Remove-Item $tsUpLog -ErrorAction SilentlyContinue
        if ($logged) {
            Ok "Tailscale is logged in. This machine is on the tailnet."
            (Invoke-Tailscale @("status")) -split "`n" | ForEach-Object { "    $_" }
        } else {
            Warn "Not logged in yet. Complete the login, then re-run this script"
            Warn "(everything else is already installed, so it will just verify)."
            exit 0
        }
    }
    2 {
        Warn "The Tailscale daemon is not reachable yet."
        Warn "Open the Tailscale app (system-tray icon), give it a moment, then re-run."
        exit 0
    }
    default {
        Ok "Tailscale is already logged in."
    }
}

# ---------------------------------------------------------------------------
# Verify the connection
# ---------------------------------------------------------------------------
if ($NoVerify) {
    Step "Verify (skipped)"
    Info "-NoVerify set."
} else {
    Step "Verify the connection"

    # Check Tailscale connectivity
    Info "Checking Tailscale connectivity..."
    try {
        $health = Get-Url "${Base}/health"
        if ($health) {
            Ok "Tailscale connectivity OK (health endpoint reachable)"
        } else {
            Warn "Health endpoint returned empty response"
        }
    } catch {
        Err "Cannot reach $Base/health — check Tailscale connection"
        Err "  ($($_.Exception.Message))"
    }

    # Check model endpoint with key (Authorization: Bearer, matching macOS script)
    Info "Checking model endpoint with API key..."
    try {
        $models = Get-Url "${Base}/v1/models" @{ Authorization = "Bearer ${Key}" }
        if ($models -match "mtplx-qwen4" -or $models -match "data") {
            Ok "key accepted — model list:"
            try {
                (($models -join "`n") | ConvertFrom-Json).data | ForEach-Object { "    - $($_.id)" }
            } catch {
                "    $($models -join ' ')"
            }
        } else {
            Warn "Model endpoint returned unexpected response: $models"
        }
    } catch {
        Err "the router rejected the key (or the host is down)."
        Err "  → check the key; the host revokes with './mtplx-router.sh key rm <name>'."
    }

    Info "Checking the host-side image job service..."
    try {
        $imgHealth = Get-Url "${Base}/image/health"
        if ($imgHealth) {
            Ok "image service reachable: $imgHealth"
        } else {
            Warn "Image service returned empty response at ${Base}/image/health."
        }
    } catch {
        Warn "Could not reach the image service at ${Base}/image/health."
        Warn "  → the host's mtplx-image service may not be running; generate_image"
        Warn "    will report that until the host restarts it."
    }

    Info "Checking the host-side video job service..."
    try {
        $vidHealth = Get-Url "${Base}/video/health"
        if ($vidHealth) {
            Ok "video service reachable: $vidHealth"
        } else {
            Warn "Video service returned empty response at ${Base}/video/health."
        }
    } catch {
        Warn "Could not reach the video service at ${Base}/video/health."
        Warn "  → the host's mtplx-video service may not be running; generate_video"
        Warn "    will report that until the host restarts it."
    }

    # Verify OpenCode binary works, and that it actually reads the MTPLX models
    # from the config (the checks above only prove the host is reachable).
    $ocExe = $null
    if (Test-Path $OC_BIN) { $ocExe = $OC_BIN }
    else {
        $ocCmd = Resolve-OpenCodeCommands | Select-Object -First 1
        if ($ocCmd) { $ocExe = $ocCmd.Source }
    }
    if ($ocExe) {
        $ocVer = ""
        try {
            $ocVer = (& $ocExe --version 2>&1 | Out-String).Trim()
            Ok "OpenCode works: $ocVer"
        } catch {
            Warn "OpenCode binary exists but may not run: $_"
        }
        try {
            $ocModels = (& $ocExe models 2>&1 | Out-String)
            $mtplxModels = @($ocModels -split "`r?`n" | Where-Object { $_ -match '^mtplx' })
            if ($mtplxModels.Count -gt 0) {
                Ok "OpenCode sees $($mtplxModels.Count) MTPLX model(s):"
                $mtplxModels | ForEach-Object { "    - $_" }
            } else {
                # An old OpenCode does not read this config format. Only current
                # versions are supported, so bring it up to date and look again.
                Warn "OpenCode does not list any MTPLX models (OpenCode $ocVer)."
                $newRel = Get-OpenCodeRelease (Get-OpenCodeArch)
                $haveV = Get-SemVer $ocVer
                $wantV = if ($newRel) { Get-SemVer $newRel.Version } else { $null }
                if (-not $newRel -or ($haveV -and $wantV -and $haveV -lt $wantV)) {
                    Update-OpenCode -Release $newRel
                    $ocVer2 = (& $ocExe --version 2>&1 | Out-String).Trim()
                    $ocModels2 = (& $ocExe models 2>&1 | Out-String)
                    $mtplxModels2 = @($ocModels2 -split "`r?`n" | Where-Object { $_ -match '^mtplx' })
                    if ($mtplxModels2.Count -gt 0) {
                        Ok "OpenCode $ocVer2 sees $($mtplxModels2.Count) MTPLX model(s):"
                        $mtplxModels2 | ForEach-Object { "    - $_" }
                    } else {
                        Warn "Still no MTPLX models (OpenCode $ocVer2). Output of 'opencode models':"
                        Warn "  $ocModels2"
                        Warn "  -> Check $OC_CONFIG_FILE for a config error."
                    }
                } else {
                    Warn "  Output of 'opencode models':"
                    Warn "  $ocModels"
                    Warn "  -> OpenCode is up to date, so check $OC_CONFIG_FILE for a config error."
                }
            }
        } catch {
            Warn "Could not run 'opencode models': $_"
        }
    }

    Step "Done"
    Write-Output ""
    Write-Output "All done. Next:"
    Write-Output "  1. Open a new terminal (so OpenCode is on PATH), then in any project:"
    Write-Output "         opencode"
    Write-Output "  2. It starts on Qwen4 OpenUncensored (Qwen4 35B-A3B if your key does not"
    Write-Output "     have the restricted class); switch with /models."
    Write-Output "  3. Ask it to generate an image (generate_image, ~1 min) or a"
    Write-Output "     5-second clip (generate_video, ~2.5 h on the host — confirm"
    Write-Output "     before firing one; the tool waits and saves the MP4 locally)."
    Write-Output ""
    Info "Your API key and the host URL live in $OC_CONFIG_FILE"
    Info "Re-run this script any time to re-verify or repair the setup."
    Write-Output ""
    Info "If you see a 503 on the first request after a model was idle, that's normal"
    Info "(it is loading, about 54 GB for Qwen4 OpenUncensored). Later requests are fast."
    Write-Output ""
}
