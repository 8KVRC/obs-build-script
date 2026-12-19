param(
    # OBS Studio tag to build, e.g. "32.0.2". Empty = latest stable release tag.
    [string]$ObsVersion = "",
    # Skip building FFmpeg with Apple AAC (aac_at) support.
    [switch]$SkipAacAt
)

$ErrorActionPreference = "Stop"

# Do not leave idle MSBuild worker processes behind after the build
# (they keep files locked and block Visual Studio Installer).
$env:MSBUILDDISABLENODEREUSE = "1"

# A user-wide vcpkg integration ("vcpkg integrate install") adds vcpkg's include folder and libraries
# to every Visual Studio C++ project, so a dependency could pick up vcpkg's copy of a library
# instead of its own. Turn it off for this build (MSBuild reads the property from the environment).
$env:VcpkgEnabled = "false"

$TargetBitrate = 576

$WorkDir = $PSScriptRoot
$FdkInstallDir = "$WorkDir\fdk-aac-install"
$ObsDir = "$WorkDir\obs-studio"
$ReleaseRoot = "$ObsDir\build_x64\rundir\Release"
$ReleaseBin = "$ReleaseRoot\bin\64bit"
$ObsPluginsDllDir = "$ReleaseRoot\obs-plugins\64bit"
$ObsPluginsDataDir = "$ReleaseRoot\data\obs-plugins"

function Exec-Checked {
    param(
        [Parameter(Mandatory=$true)][scriptblock]$ScriptBlock,
        [Parameter(Mandatory=$true)][string]$ErrorMessage
    )
    & $ScriptBlock
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        throw "$ErrorMessage (Exit Code: $LASTEXITCODE)"
    }
}

# CMake refuses a build folder whose cache was created somewhere else (e.g. after the work
# folder was moved). Then delete the cache so that the configure starts over.
function Remove-MovedCMakeCache ([string]$BuildDir) {
    $Cache = Join-Path $BuildDir 'CMakeCache.txt'
    if (-not (Test-Path $Cache)) { return }
    $Line = Select-String -Path $Cache -Pattern '^CMAKE_CACHEFILE_DIR:INTERNAL=(.*)$' | Select-Object -First 1
    if (-not $Line) { return }
    $Cached = $Line.Matches[0].Groups[1].Value -replace '/', '\'
    $Current = (Resolve-Path $BuildDir).ProviderPath
    if ($Cached.TrimEnd('\') -ne $Current.TrimEnd('\')) {
        Write-Host "The build folder was moved ($Cached). Starting its CMake configure over."
        Remove-Item -Force $Cache
        Remove-Item -Recurse -Force (Join-Path $BuildDir 'CMakeFiles') -ErrorAction SilentlyContinue
    }
}

# Prefer the CMake bundled with the newest Visual Studio: OBS presets use the
# "Visual Studio 18 2026" generator, which an older standalone CMake does not know.
$VsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $VsWhere) {
    $VsPath = & $VsWhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    $VsCmakeBin = "$VsPath\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
    if ($VsPath -and (Test-Path "$VsCmakeBin\cmake.exe")) {
        $env:PATH = "$VsCmakeBin;$env:PATH"
    }
}
Write-Host "CMake: $((Get-Command cmake).Source)"

foreach ($dir in @($WorkDir, $ObsPluginsDllDir, $ObsPluginsDataDir)) {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
}

Set-Location $WorkDir

if (-not (Test-Path "$WorkDir\fdk-aac")) {
    Exec-Checked { git clone https://github.com/mstorsjo/fdk-aac.git } "Failed to clone fdk-aac"
} else {
    Set-Location "$WorkDir\fdk-aac"
    Exec-Checked { git pull } "Failed to pull fdk-aac"
}
Set-Location "$WorkDir\fdk-aac"
Remove-MovedCMakeCache "$WorkDir\fdk-aac\build"
Exec-Checked { cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -A x64 -DCMAKE_INSTALL_PREFIX="$FdkInstallDir" } "Failed to configure fdk-aac"
Exec-Checked { cmake --build build --config Release } "Failed to build fdk-aac"
Exec-Checked { cmake --build build --config Release --target install } "Failed to install fdk-aac"

Set-Location $WorkDir
if (-not (Test-Path "$ObsDir\.git")) {
    if (Test-Path $ObsDir) { Remove-Item -Recurse -Force $ObsDir }
    Exec-Checked { git clone --recursive https://github.com/obsproject/obs-studio.git } "Failed to clone OBS Studio"
}
Set-Location $ObsDir
Exec-Checked { git fetch --tags --prune } "Failed to fetch OBS tags"

if ($ObsVersion) {
    $LatestTag = $ObsVersion
    if (-not (git tag -l $LatestTag)) {
        $Recent = (git tag -l --sort=-v:refname | Where-Object { $_ -match '^\d+\.\d+\.\d+$' } | Select-Object -First 10) -join ", "
        throw "OBS Studio tag '$LatestTag' was not found. Recent release tags: $Recent"
    }
} else {
    # Stable releases only (skip -beta / -rc tags)
    $LatestTag = (git tag -l --sort=-v:refname | Where-Object { $_ -match '^\d+\.\d+\.\d+$' } | Select-Object -First 1)
    if (-not $LatestTag) { $LatestTag = (git describe --tags (git rev-list --tags --max-count=1)) }
}
Write-Host "OBS Studio version: $LatestTag"

Exec-Checked { git checkout -f $LatestTag } "Failed to checkout tag $LatestTag"
Exec-Checked { git reset --hard $LatestTag } "Failed to reset working tree"
Exec-Checked { git clean -fd } "Failed to clean untracked files"
Exec-Checked { git submodule update --init --recursive } "Failed to update submodules"

# Newer OBS: frontend\settings\OBSBasicSettings.cpp / older OBS: UI\window-basic-settings.cpp
$SettingsFile = @(
    "$ObsDir\frontend\settings\OBSBasicSettings.cpp",
    "$ObsDir\UI\window-basic-settings.cpp"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $SettingsFile) { throw "OBS settings source file was not found." }
$SettingsContent = Get-Content $SettingsFile -Raw

if ($SettingsContent -match '\b320\b') {
    $PatchedSettings = $SettingsContent -replace '\b320\b', "$TargetBitrate"
    Set-Content -Path $SettingsFile -Value $PatchedSettings -NoNewline
} else {
    throw "Could not find '320' in $(Split-Path $SettingsFile -Leaf)."
}

$FdkFile = "$ObsDir\plugins\obs-libfdk\obs-libfdk.c"
$FdkContent = Get-Content $FdkFile -Raw
$Pattern1 = '(?s)(CHECK_LIBFDK\s*\(\s*aacEncoder_SetParam\s*\(\s*([^,]+?)\s*,\s*AACENC_AFTERBURNER\s*,\s*[^)]+?\s*\)\s*\)\s*;)'
$Pattern2 = '(?s)(CHECK_LIBFDK\s*\(\s*aacEncoder_SetParam\s*\(\s*([^,]+?)\s*,\s*AACENC_BITRATE\s*,\s*[^)]+?\s*\)\s*\)\s*;)'

if ($FdkContent -match $Pattern1) {
    $FdkContent = [regex]::Replace($FdkContent, $Pattern1, "`$1`r`n`tCHECK_LIBFDK(aacEncoder_SetParam(`$2, AACENC_BANDWIDTH, 20000));")
    Set-Content -Path $FdkFile -Value $FdkContent -NoNewline
} elseif ($FdkContent -match $Pattern2) {
    $FdkContent = [regex]::Replace($FdkContent, $Pattern2, "`$1`r`n`tCHECK_LIBFDK(aacEncoder_SetParam(`$2, AACENC_BANDWIDTH, 20000));")
    Set-Content -Path $FdkFile -Value $FdkContent -NoNewline
} else {
    throw "Target insertion string not found in obs-libfdk.c."
}

$CmakeToolsetArgs = @()
# OBS presets may pin an MSVC toolset version (e.g. "v143,version=14.44" with the VS 2026 generator).
# Check it is installed before the long FFmpeg build, so a missing component is reported early.
$VsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$WinPreset = (Get-Content "$ObsDir\CMakePresets.json" -Raw | ConvertFrom-Json).configurePresets | Where-Object { $_.name -eq 'windows-x64' } | Select-Object -First 1
$VsForGen = $null
if ($WinPreset -and (Test-Path $VsWhere) -and $WinPreset.generator -match 'Visual Studio (\d+)') {
    # The preset's generator (e.g. "Visual Studio 17 2022" for OBS 32, "Visual Studio 18 2026" for OBS 33)
    $GenMajor = [int]$Matches[1]
    $VsForGen = & $VsWhere -products * -version "[$GenMajor.0,$($GenMajor + 1).0)" -property installationPath | Select-Object -First 1
    if (-not $VsForGen) {
        throw "OBS $LatestTag is built with '$($WinPreset.generator)', which is not installed. Install that Visual Studio with 'Desktop development with C++'."
    }
    Write-Host "Visual Studio for OBS: $VsForGen"
}
if ($WinPreset -and $WinPreset.toolset -and $VsForGen) {
    $ToolsetSpec = if ($WinPreset.toolset -is [string]) { $WinPreset.toolset } else { $WinPreset.toolset.value }
    if ($ToolsetSpec -match 'version=(\d+\.\d+)' ) {
        $ToolVer = $Matches[1]
        # VS 2026 installs an older toolset under its full version (e.g. "14.44.17.14"), but CMake
        # looks for "14.44". Then pass the full version with -T, which overrides the preset.
        $FullToolDir = Get-ChildItem -Path "$VsForGen\VC\Auxiliary\Build" -Directory -Filter "$ToolVer.*" -ErrorAction SilentlyContinue |
            Where-Object { Test-Path "$($_.FullName)\Microsoft.VCToolsVersion.$($_.Name).props" } | Select-Object -First 1
        if (-not (Test-Path "$VsForGen\VC\Auxiliary\Build\$ToolVer\Microsoft.VCToolsVersion.$ToolVer.props") -and $FullToolDir) {
            $CmakeToolsetArgs = @("-T", (($ToolsetSpec -split ',')[0] + ",version=" + $FullToolDir.Name))
            Write-Host "MSVC toolset: $($CmakeToolsetArgs[1])"
        } elseif (-not (Test-Path "$VsForGen\VC\Auxiliary\Build\$ToolVer\Microsoft.VCToolsVersion.$ToolVer.props")) {
            throw "OBS $LatestTag needs the MSVC $ToolVer toolset ($ToolsetSpec) in $VsForGen. In Visual Studio Installer > Individual components, add 'MSVC ... C++ x64/x86 build tools (v$ToolVer)' and its 'C++ ATL', or run setup_env.bat."
        }
    }
}

# ===== FFmpeg with Apple AAC (aac_at) for the custom FFmpeg output =====
# The prebuilt FFmpeg that OBS downloads has no aac_at. Rebuild FFmpeg with the
# same obs-deps version that this OBS tag uses, adding AudioToolboxWrapper, which
# loads CoreAudioToolbox.dll from iTunes at run time. The Apple DLLs are NOT bundled.
$ObsDepsDir = "$WorkDir\obs-deps"
$AacAtFFmpegBin = $null

function Get-ObsDepsVersion {
    $PresetsFile = "$ObsDir\CMakePresets.json"
    if (Test-Path $PresetsFile) {
        $Presets = Get-Content $PresetsFile -Raw | ConvertFrom-Json
        foreach ($p in $Presets.configurePresets) {
            if ($p.vendor -and $p.vendor.'obsproject.com/obs-studio') {
                $v = $p.vendor.'obsproject.com/obs-studio'.dependencies.prebuilt.version
                if ($v) { return $v }
            }
        }
    }
    $SpecFile = "$ObsDir\buildspec.json"
    if (Test-Path $SpecFile) {
        $v = (Get-Content $SpecFile -Raw | ConvertFrom-Json).dependencies.prebuilt.version
        if ($v) { return $v }
    }
    throw "Could not find the obs-deps version used by OBS $LatestTag."
}

# Adds code to the end of the Patch step of an obs-deps dependency script (the Patch step runs
# after the source is checked out, before Configure). Adds a Patch step when there is none, with
# $LocationLine moving into the source folder (older obs-deps has no Patch step for some
# dependencies, and applies their patches in Fixup, after the build).
function Add-ObsDepsPatchCode ([string]$ScriptText, [string]$Code, [string]$LocationLine) {
    $Text = $ScriptText -replace "`r`n", "`n"
    $Code = $Code -replace "`r`n", "`n"
    $M = [regex]::Match($Text, '(?ms)^function Patch \{\n.*?^\}\n')
    if ($M.Success) {
        $End = $M.Index + $M.Length - 2  # the closing "}" of the Patch step
        return $Text.Substring(0, $End) + $Code + $Text.Substring($End)
    }
    return $Text.TrimEnd() + "`n`nfunction Patch {`n    Log-Information `"Patch (`${Target})`"`n    $LocationLine`n" + $Code + "}`n"
}

function Write-TextLF ($Path, $Text) {
    $Text = $Text -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Build-FFmpegWithAacAt {
    $DepsVersion = Get-ObsDepsVersion
    Write-Host "Building FFmpeg with aac_at (obs-deps $DepsVersion). This takes a while..."

    $Pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $Pwsh) {
        throw "PowerShell 7 (pwsh) is required to build FFmpeg with aac_at. Run setup_env.bat (or 'winget install Microsoft.PowerShell'), or run with -SkipAacAt."
    }

    # obs-deps finds Visual Studio with the VSSetup module and would otherwise ask
    # an interactive question while installing it.
    Exec-Checked { & $Pwsh.Source -NoProfile -Command "if (-not (Get-Module -ListAvailable VSSetup)) { Install-Module VSSetup -Scope CurrentUser -Force }" } "Failed to install the VSSetup PowerShell module"

    # obs-deps' Windows patch files use CRLF, so dependency sources must be checked out
    # with CRLF (Git for Windows default). Force core.autocrlf=true for every git call
    # below without touching the user's git config. (MSYS2 bash runs CRLF scripts fine.)
    $env:GIT_CONFIG_COUNT = "1"
    $env:GIT_CONFIG_KEY_0 = "core.autocrlf"
    $env:GIT_CONFIG_VALUE_0 = "true"

    Set-Location $WorkDir
    if (-not (Test-Path "$ObsDepsDir\.git")) {
        if (Test-Path $ObsDepsDir) { Remove-Item -Recurse -Force $ObsDepsDir }
        Exec-Checked { git clone https://github.com/obsproject/obs-deps.git $ObsDepsDir } "Failed to clone obs-deps"
    }
    Set-Location $ObsDepsDir
    Exec-Checked { git fetch --tags --prune --force } "Failed to fetch obs-deps tags"
    Exec-Checked { git checkout -f $DepsVersion } "Failed to checkout obs-deps $DepsVersion"
    Exec-Checked { git clean -fd -- deps.ffmpeg } "Failed to clean obs-deps scripts"

    # obs-deps turns Windows paths into MSYS2 paths ("C:" -> "/C") with the pattern '([A-Fa-f]):',
    # which only matches drives A to F. On drive G or later the path stays "Z:/...", and MSYS2 splits
    # PKG_CONFIG_LIBDIR at the ":" (e.g. FFmpeg: "aom >= 2.0.0 not found using pkg-config").
    # Accept every drive letter.
    foreach ($DepScript in Get-ChildItem "$ObsDepsDir\deps.ffmpeg\*.ps1") {
        $DepText = [System.IO.File]::ReadAllText($DepScript.FullName)
        if ($DepText.Contains("'([A-Fa-f]):'")) {
            Write-TextLF $DepScript.FullName $DepText.Replace("'([A-Fa-f]):'", "'([A-Za-z]):'")
        }
    }

    # Use the same Visual Studio that obs-deps picks: its Setup-Target.ps1 has the version range
    # (e.g. [16.0,18.0) = VS 2022 for obs-deps 2025-08-23, [17.0,19.0) = VS 2026 for 2026-10-23).
    $VsRange = $null
    $SetupTarget = Get-Content -Raw "$ObsDepsDir\utils.pwsh\Setup-Target.ps1" -ErrorAction SilentlyContinue
    if ($SetupTarget -match "Select-VSSetupInstance -Version '(\[[\d.]+,[\d.]+\))'") { $VsRange = $Matches[1] }
    $VsArgs = @('-latest', '-products', '*')
    if ($VsRange) { $VsArgs += @('-version', $VsRange) }
    $DepsVs = & $VsWhere @VsArgs -property installationPath
    $DepsVsVersion = & $VsWhere @VsArgs -property installationVersion
    if (-not $DepsVs) { throw "obs-deps $DepsVersion needs Visual Studio $VsRange, which is not installed." }
    $VsYear = @{ "16" = "2019"; "17" = "2022"; "18" = "2026" }[($DepsVsVersion -split '\.')[0]]
    Write-Host "Visual Studio for obs-deps: $DepsVs ($DepsVsVersion)"

    # obs-deps builds aom with the clang-cl toolset of that Visual Studio.
    $DepsVsClang = & $VsWhere @VsArgs -requires Microsoft.VisualStudio.Component.VC.Llvm.Clang Microsoft.VisualStudio.Component.VC.Llvm.ClangToolset -property installationPath
    if ($DepsVsClang -ne $DepsVs) {
        throw "Visual Studio ($DepsVs) needs 'C++ Clang Compiler for Windows' and 'MSBuild support for LLVM (clang-cl) toolset' to build FFmpeg with aac_at (obs-deps $DepsVersion uses this Visual Studio). Add them in Visual Studio Installer, or run with -SkipAacAt."
    }

    # obs-deps builds librist with Meson's Visual Studio backend for that Visual Studio (e.g. vs2026).
    # An older Meson does not know a newer backend.
    $Meson = Get-Command meson -ErrorAction SilentlyContinue
    if (-not $Meson) { $Meson = Get-Command "$env:ProgramFiles\Meson\meson.exe" -ErrorAction SilentlyContinue }
    if ($Meson -and $VsYear) {
        $MesonHelp = (& $Meson.Source setup --help 2>&1) -join " "
        if ($MesonHelp -notmatch "vs$VsYear") {
            throw "Meson $((& $Meson.Source --version) -join '') does not support Visual Studio $VsYear (vs$VsYear backend). Update it ('winget upgrade --id mesonbuild.meson', or run setup_env.bat), or run with -SkipAacAt."
        }
    }

    # 0) obs-deps puts C:\msys64\usr\bin first in PATH. If MSYS2 has its own git, obs-deps
    #    then looks for patch.exe in "<git>\..\usr\bin" = C:\msys64\usr\usr\bin and fails.
    #    Make it use the git whose "..\usr\bin\patch.exe" exists (Git for Windows).
    $UtilsPatchPath = "$ObsDepsDir\utils.pwsh\Utils-Patch.ps1"
    if (Test-Path $UtilsPatchPath) {
        $UtilsPatch = [System.IO.File]::ReadAllText($UtilsPatchPath)
        $OldGitLookup = '$((Get-Command git).Source | Split-Path)'
        $NewGitLookup = '$((Get-Command git -All -CommandType Application | Where-Object { Test-Path "$(Split-Path $_.Source)\..\usr\bin\patch.exe" } | Select-Object -First 1).Source | Split-Path)'
        if ($UtilsPatch.Contains($OldGitLookup)) {
            Write-TextLF $UtilsPatchPath $UtilsPatch.Replace($OldGitLookup, $NewGitLookup)
        }
    }

    #    libvpx builds its x86 assembly from a Visual Studio project that runs the assembler by
    #    name through cmd.exe. Two problems on real PCs:
    #    - configure picks yasm over nasm when it finds one (e.g. MSYS2's yasm) -> force nasm.
    #    - MSBuild puts PATH into the build step's PATH twice; when the result exceeds 8191
    #      characters cmd.exe ignores PATH entirely and "nasm" is not found.
    #      -> pass the assembler as an absolute path (obs-deps installs MSYS2's nasm there).
    $VpxScriptPath = "$ObsDepsDir\deps.ffmpeg\30-libvpx.ps1"
    if (Test-Path $VpxScriptPath) {
        $VpxScript = [System.IO.File]::ReadAllText($VpxScriptPath)
        $CpuDetect = "'--enable-runtime-cpu-detect'"
        if ($VpxScript.Contains($CpuDetect) -and -not $VpxScript.Contains("--as=nasm")) {
            $VpxScript = $VpxScript.Replace($CpuDetect, "$CpuDetect`n        `$(if ( `$Target -ne 'arm64' ) { '--as=nasm' })")
        }
        #    Extra fixes for libvpx, added to its Patch step (or a new Patch step if it has none,
        #    as in older obs-deps such as 2025-08-23):
        #    - nasm 3.x writes empty objects for x86_abi_support.asm's ".rodata" with -gcv8 (Debug);
        #      upstream libvpx fix (backported by obs-deps 2026-10-22): use ".rdata" on win32/win64.
        #    - libvpx generates VS 2022 projects (toolset v143). The other libraries are built by the
        #      Visual Studio that obs-deps uses, and they use link-time code generation (/GL), which
        #      needs one compiler version for all objects (else FFmpeg fails to link: C1047).
        $VpxPatchCode = ""
        if (-not $VpxScript.Contains('x86_abi_support')) {
            $VpxPatchCode += @'

    $AbiFile = Join-Path (Get-Location).ProviderPath 'vpx_ports/x86_abi_support.asm'
    $AbiText = [System.IO.File]::ReadAllText($AbiFile)
    if ( ! $AbiText.Contains('section .rdata') ) {
        $Nl = if ( $AbiText.Contains("`r`n") ) { "`r`n" } else { "`n" }
        $Old = '%define SECTION_RODATA section .data' + $Nl + '%else'
        if ( ! $AbiText.Contains($Old) ) { throw 'x86_abi_support.asm: unexpected content' }
        $New = '%define SECTION_RODATA section .data' + $Nl + '%elifidn __OUTPUT_FORMAT__,win32' + $Nl + '%define SECTION_RODATA section .rdata' + $Nl + '%elif LIBVPX_YASM_WIN64' + $Nl + '%define SECTION_RODATA section .rdata' + $Nl + '%else'
        [System.IO.File]::WriteAllText($AbiFile, $AbiText.Replace($Old, $New), (New-Object System.Text.UTF8Encoding($false)))
        Log-Information 'Using .rdata in x86_abi_support.asm (nasm 3.x)'
    }

'@
        }
        $VsToolset = @{ "2022" = "v143"; "2026" = "v145" }[$VsYear]
        if ($VsToolset -and $VsToolset -ne "v143" -and -not $VpxScript.Contains("PlatformToolset $VsToolset")) {
            $VpxPatchCode += (@'

    $GenFile = Join-Path (Get-Location).ProviderPath 'build/make/gen_msvs_vcxproj.sh'
    $GenText = [System.IO.File]::ReadAllText($GenFile)
    if ( $GenText.Contains('tag_content PlatformToolset v143') ) {
        [System.IO.File]::WriteAllText($GenFile, $GenText.Replace('tag_content PlatformToolset v143', 'tag_content PlatformToolset __TOOLSET__'), (New-Object System.Text.UTF8Encoding($false)))
        Log-Information 'Using PlatformToolset __TOOLSET__ for libvpx'
    }

'@).Replace('__TOOLSET__', $VsToolset)
        }
        if ($VpxPatchCode) {
            $VpxScript = Add-ObsDepsPatchCode $VpxScript $VpxPatchCode 'Set-Location "${Name}-${Version}"'
        }
        $NasmAs = "`$(if ( `$Target -ne 'arm64' ) { ' AS=C:/msys64/usr/bin/nasm.exe' })"
        foreach ($MakeCmd in @('"make -j${env:NUMBER_OF_PROCESSORS}"', '"make install"')) {
            if ($VpxScript.Contains("BuildCommand = $MakeCmd")) {
                $VpxScript = $VpxScript.Replace("BuildCommand = $MakeCmd", "BuildCommand = $($MakeCmd.TrimEnd('"'))$NasmAs`"")
            }
        }
        Write-TextLF $VpxScriptPath $VpxScript
    }

    #    aom (older obs-deps such as 2025-08-23, aom 3.12.0) checks for nasm's "-Ox" option in
    #    "nasm -hf", but nasm 3.x lists it under "nasm -hO": "Unsupported nasm: multipass optimization
    #    not supported". Apply the upstream aom fix (backported by obs-deps 2025-10-20) when missing.
    $AomScriptPath = "$ObsDepsDir\deps.ffmpeg\40-aom.ps1"
    if (Test-Path $AomScriptPath) {
        $AomScript = [System.IO.File]::ReadAllText($AomScriptPath) -replace "`r`n", "`n"
        if (-not $AomScript.Contains('fix-cmake-nasm-detection') -and -not $AomScript.Contains('aom_optimization.cmake')) {
            $AomPatch = @'

    $AomFile = Join-Path (Get-Location).ProviderPath 'build/cmake/aom_optimization.cmake'
    $AomText = [System.IO.File]::ReadAllText($AomFile)
    $Pattern = 'COMMAND \$\{CMAKE_ASM_NASM_COMPILER\} -hf(\r?\n)\s*OUTPUT_VARIABLE nasm_helptext\)\r?\n\r?\n  if\(NOT "\$\{nasm_helptext\}" MATCHES "-Ox"\)\r?\n[^\n]*\n[^\n]*\n  endif\(\)\r?\n'
    $M = [regex]::Match($AomText, $Pattern)
    if ( $M.Success ) {
        $Nl = $M.Groups[1].Value
        $Fixed = $M.Value.Replace('-hf' + $Nl, '-hO' + $Nl) + '  execute_process(COMMAND ${CMAKE_ASM_NASM_COMPILER} -hf' + $Nl + '                  OUTPUT_VARIABLE nasm_helptext)' + $Nl
        $AomText = $AomText.Substring(0, $M.Index) + $Fixed + $AomText.Substring($M.Index + $M.Length)
        [System.IO.File]::WriteAllText($AomFile, $AomText, (New-Object System.Text.UTF8Encoding($false)))
        Log-Information 'Fixed nasm detection in aom_optimization.cmake (nasm 3.x)'
    } elseif ( ! $AomText.Contains('${CMAKE_ASM_NASM_COMPILER} -hO') ) {
        throw 'aom_optimization.cmake: the nasm check was not found'
    }

'@
            Write-TextLF $AomScriptPath (Add-ObsDepsPatchCode $AomScript $AomPatch 'Set-Location $Path')
        }
    }

    # 1) Build step for AudioToolboxWrapper (static lib + AudioToolbox headers)
    $WrapperScript = @'
param(
    [string] $Name = 'AudioToolboxWrapper',
    [string] $Version = 'd230323',
    [string] $Uri = 'https://github.com/maz-1/AudioToolboxWrapper.git',
    [string] $Hash = 'd23032360c0c6e99d2160fb833751bb36151156b',
    [array] $Targets = @('x64')
)

function Setup {
    Setup-Dependency -Uri $Uri -Hash $Hash -DestinationPath $Path
}

function Clean {
    Set-Location $Path
    if ( Test-Path "build_${Target}" ) {
        Log-Information "Clean build directory (${Target})"
        Remove-Item -Path "build_${Target}" -Recurse -Force
    }
}

function Patch {
    Log-Information "Patch (${Target})"
    Set-Location $Path
    # Fix the lazy DLL load: a second thread that arrives while the first is still loading
    # CoreAudioToolbox.dll must wait ("while (preparing)"), not return at once with a load error.
    # (Two outputs using aac_at that start at the same time would otherwise fail.)
    $LoaderFile = Join-Path (Get-Location).ProviderPath 'src/AudioToolboxLoader.c'
    $LoaderText = [System.IO.File]::ReadAllText($LoaderFile)
    $Changed = $false
    if ( $LoaderText.Contains('while(!preparing) SwitchToThread();') ) {
        $LoaderText = $LoaderText.Replace('while(!preparing) SwitchToThread();', 'while(preparing) SwitchToThread();')
        Log-Information 'Fixed concurrent lazy load in AudioToolboxLoader.c'
        $Changed = $true
    }
    # Replace LoadTargetLibrary with the secure version (patches/AudioToolboxWrapper/secure-load.c):
    # registry and Program Files only, QTfiles64 only if every DLL is signed by Apple/Microsoft,
    # dependencies only from the DLL's folder and System32. Never the normal DLL search order.
    if ( ! $LoaderText.Contains('AtwLoadFromRegistry') ) {
        $Start = $LoaderText.IndexOf('static HMODULE LoadTargetLibrary() {')
        $End = $LoaderText.IndexOf('static void PrepareLazyLoad() {')
        if ( $Start -lt 0 -or $End -lt $Start ) { throw 'LoadTargetLibrary was not found in AudioToolboxLoader.c' }
        $Secure = [System.IO.File]::ReadAllText("${PSScriptRoot}/patches/AudioToolboxWrapper/secure-load.c")
        $LoaderText = $LoaderText.Substring(0, $Start) + $Secure.TrimEnd() + "`n`n" + $LoaderText.Substring($End)
        Log-Information 'Using secure DLL loading in AudioToolboxLoader.c'
        $Changed = $true
    }
    if ( $Changed ) {
        [System.IO.File]::WriteAllText($LoaderFile, $LoaderText, (New-Object System.Text.UTF8Encoding($false)))
    }
}

function Configure {
    Log-Information "Configure (${Target})"
    Set-Location $Path
    $Options = @(
        $CmakeOptions
        '-DCMAKE_POLICY_VERSION_MINIMUM=3.5'
    )
    Invoke-External cmake -S . -B "build_${Target}" @Options
}

function Build {
    Log-Information "Build (${Target})"
    Set-Location $Path
    Invoke-External cmake --build "build_${Target}" --config $Configuration
}

function Install {
    Log-Information "Install (${Target})"
    Set-Location $Path
    Invoke-External cmake --install "build_${Target}" --config $Configuration
}
'@
    # Secure DLL loading for the wrapper (used by its Patch step above).
    $SecureLoad = @'
/* ---- Secure loading of CoreAudioToolbox.dll (replaces the original LoadTargetLibrary) ----
 * Looks only in places that cannot be used to plant a DLL:
 *   1. Registry (HKLM, admin-only): Apple Application Support / iTunes InstallDir
 *   2. Fixed folders under Program Files (admin-only): iTunes, Common Files\Apple\Apple Application Support
 *   3. "QTfiles64" (or "QTfiles") next to the executable, but only if EVERY .dll in it has a valid
 *      Authenticode signature from Apple Inc. or Microsoft Corporation.
 * The normal DLL search order (exe folder, current folder, PATH) is NOT used.
 * Dependencies of CoreAudioToolbox.dll are loaded only from its own folder and System32. */
#include <wintrust.h>
#include <softpub.h>
#include <wincrypt.h>
#pragma comment(lib, "wintrust.lib")
#pragma comment(lib, "crypt32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "shell32.lib")

#define ATW_LOAD_FLAGS (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32)
#define ATW_PATH_MAX 1024

static BOOL AtwJoin(WCHAR *out, const WCHAR *dir, const WCHAR *name) {
  int dl = lstrlenW(dir), nl = lstrlenW(name);
  if (dl == 0 || dl + nl + 2 > ATW_PATH_MAX) return FALSE;
  lstrcpyW(out, dir);
  if (out[dl - 1] != L'\\') { out[dl] = L'\\'; out[dl + 1] = 0; }
  lstrcatW(out, name);
  return TRUE;
}

static HMODULE AtwLoadFromDir(const WCHAR *dir) {
  WCHAR path[ATW_PATH_MAX];
  if (!AtwJoin(path, dir, LIBNAMEW)) return NULL;
  if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES) return NULL;
  return LoadLibraryExW(path, NULL, ATW_LOAD_FLAGS);
}

static HMODULE AtwLoadFromRegistry(const WCHAR *subkey) {
  WCHAR dir[ATW_PATH_MAX];
  DWORD size = sizeof(dir);
  /* Native registry view: 64-bit keys for a 64-bit process, 32-bit keys for a 32-bit one. */
  if (RegGetValueW(HKEY_LOCAL_MACHINE, subkey, L"InstallDir", RRF_RT_REG_SZ, NULL, dir, &size) != ERROR_SUCCESS)
    return NULL;
  return AtwLoadFromDir(dir);
}

static HMODULE AtwLoadFromKnownFolder(int csidl, const WCHAR *sub) {
  WCHAR base[MAX_PATH], dir[ATW_PATH_MAX];
  if (FAILED(SHGetFolderPathW(NULL, csidl, NULL, SHGFP_TYPE_CURRENT, base))) return NULL;
  if (!AtwJoin(dir, base, sub)) return NULL;
  return AtwLoadFromDir(dir);
}

/* Valid Authenticode signature whose signer organization (O=) is Apple Inc. or Microsoft Corporation. */
static BOOL AtwIsTrustedSignedFile(const WCHAR *file) {
  GUID action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
  WINTRUST_FILE_INFO fi;
  WINTRUST_DATA wd;
  BOOL ok = FALSE;
  ZeroMemory(&fi, sizeof(fi));
  fi.cbStruct = sizeof(fi);
  fi.pcwszFilePath = file;
  ZeroMemory(&wd, sizeof(wd));
  wd.cbStruct = sizeof(wd);
  wd.dwUIChoice = WTD_UI_NONE;
  wd.fdwRevocationChecks = WTD_REVOKE_NONE;      /* no network access while OBS starts an output */
  wd.dwUnionChoice = WTD_CHOICE_FILE;
  wd.pFile = &fi;
  wd.dwStateAction = WTD_STATEACTION_VERIFY;
  wd.dwProvFlags = WTD_CACHE_ONLY_URL_RETRIEVAL;
  if (WinVerifyTrust((HWND)INVALID_HANDLE_VALUE, &action, &wd) == ERROR_SUCCESS) {
    CRYPT_PROVIDER_DATA *pd = WTHelperProvDataFromStateData(wd.hWVTStateData);
    CRYPT_PROVIDER_SGNR *sg = pd ? WTHelperGetProvSignerFromChain(pd, 0, FALSE, 0) : NULL;
    CRYPT_PROVIDER_CERT *pc = sg ? WTHelperGetProvCertFromChain(sg, 0) : NULL;
    if (pc && pc->pCert) {
      WCHAR org[256];
      if (CertGetNameStringW(pc->pCert, CERT_NAME_ATTR_TYPE, 0, (void *)szOID_ORGANIZATION_NAME, org, 256) > 1)
        ok = lstrcmpW(org, L"Apple Inc.") == 0 || lstrcmpW(org, L"Microsoft Corporation") == 0;
    }
  }
  wd.dwStateAction = WTD_STATEACTION_CLOSE;
  WinVerifyTrust((HWND)INVALID_HANDLE_VALUE, &action, &wd);
  return ok;
}

/* TRUE only if the folder contains CoreAudioToolbox.dll and every .dll in it is trusted. */
static BOOL AtwQtFilesTrusted(const WCHAR *dir) {
  WCHAR pattern[ATW_PATH_MAX], file[ATW_PATH_MAX];
  WIN32_FIND_DATAW fd;
  HANDLE h;
  BOOL all = TRUE, found_lib = FALSE;
  if (!AtwJoin(pattern, dir, L"*.dll")) return FALSE;
  h = FindFirstFileW(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) return FALSE;
  do {
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
    if (!AtwJoin(file, dir, fd.cFileName) || !AtwIsTrustedSignedFile(file)) { all = FALSE; break; }
    if (lstrcmpiW(fd.cFileName, LIBNAMEW) == 0) found_lib = TRUE;
  } while (FindNextFileW(h, &fd));
  FindClose(h);
  return all && found_lib;
}

static HMODULE AtwLoadFromQtFiles(void) {
  WCHAR exe[ATW_PATH_MAX], dir[ATW_PATH_MAX];
  DWORD n = GetModuleFileNameW(NULL, exe, ATW_PATH_MAX);
  if (n == 0 || n >= ATW_PATH_MAX) return NULL;
  if (!MyPathRemoveFileSpecW(exe)) return NULL;
  if (!AtwJoin(dir, exe, QTFILES)) return NULL;
  if (!AtwQtFilesTrusted(dir)) return NULL;
  return AtwLoadFromDir(dir);
}

static HMODULE LoadTargetLibrary() {
  HMODULE hLib;
  /* 1. Registry (HKLM) */
  if ((hLib = AtwLoadFromRegistry(L"SOFTWARE\\Apple Inc.\\Apple Application Support"))) return hLib;
  if ((hLib = AtwLoadFromRegistry(L"SOFTWARE\\Apple Computer, Inc.\\iTunes"))) return hLib;
  /* 2. Fixed folders under Program Files */
  if ((hLib = AtwLoadFromKnownFolder(CSIDL_PROGRAM_FILES, L"iTunes"))) return hLib;
  if ((hLib = AtwLoadFromKnownFolder(CSIDL_PROGRAM_FILES_COMMON, L"Apple\\Apple Application Support"))) return hLib;
  /* 3. QTfiles64 next to the executable, only if every DLL in it is signed by Apple or Microsoft */
  return AtwLoadFromQtFiles();
}
'@
    New-Item -ItemType Directory -Force "$ObsDepsDir\deps.ffmpeg\patches\AudioToolboxWrapper" | Out-Null
    Write-TextLF "$ObsDepsDir\deps.ffmpeg\patches\AudioToolboxWrapper\secure-load.c" $SecureLoad
    Write-TextLF "$ObsDepsDir\deps.ffmpeg\90-audiotoolboxwrapper.ps1" $WrapperScript

    # 2) FFmpeg: enable audiotoolbox, and let configure accept the wrapper.
    #    FFmpeg only detects AudioToolbox as an Apple framework (Objective-C check),
    #    which fails with MSVC, so fall back to a plain C link check against the wrapper.
    $FFmpegScriptPath = "$ObsDepsDir\deps.ffmpeg\99-ffmpeg.ps1"
    $FFmpegScript = [System.IO.File]::ReadAllText($FFmpegScriptPath)

    $GplOption = "'--enable-gpl'"
    if (-not $FFmpegScript.Contains($GplOption)) { throw "Could not find $GplOption in 99-ffmpeg.ps1." }
    $FFmpegScript = $FFmpegScript.Replace($GplOption, "$GplOption`n        `$(if ( `$Target -eq 'x64' ) { '--enable-audiotoolbox' })")

    $ConfigurePatch = @'

    # $Path is relative (e.g. "FFmpeg"); Patch has already done Set-Location $Path.
    $ConfigureFile = Join-Path (Get-Location).ProviderPath 'configure'
    $ConfigureText = [System.IO.File]::ReadAllText($ConfigureFile)
    if ( ! $ConfigureText.Contains('AudioToolboxWrapper') ) {
        $Old = '(?m)^enabled audiotoolbox && check_apple_framework AudioToolbox(?=\r?$)'
        $New = 'enabled audiotoolbox && { check_apple_framework AudioToolbox || check_lib audiotoolbox AudioToolbox/AudioToolbox.h AudioConverterNew -lAudioToolboxWrapper -lshlwapi -lshell32; }'
        if ( $ConfigureText -notmatch $Old ) { throw 'AudioToolbox check was not found in FFmpeg configure.' }
        [System.IO.File]::WriteAllText($ConfigureFile, [regex]::Replace($ConfigureText, $Old, $New), (New-Object System.Text.UTF8Encoding($false)))
        Log-Information 'Patched configure for AudioToolboxWrapper'
    }

'@
    Write-TextLF $FFmpegScriptPath (Add-ObsDepsPatchCode $FFmpegScript $ConfigurePatch 'Set-Location $Path')

    # 2b) librist: its MSVC stdatomic.h shim uses "__has_include_next" in an #if. Older MSVC only
    #     warned; the VS 2026 compiler rejects it (C7780). Define it as 0 when not using clang.
    $RistScriptPath = "$ObsDepsDir\deps.ffmpeg\70-librist.ps1"
    if (Test-Path $RistScriptPath) {
        $RistPatch = @'

    # $Path is relative (e.g. "librist"); Patch has already done Set-Location $Path.
    $AtomicFile = Join-Path (Get-Location).ProviderPath 'compat/msvc/stdatomic.h'
    if ( Test-Path $AtomicFile ) {
        $AtomicText = [System.IO.File]::ReadAllText($AtomicFile)
        $Old = '#if defined(__clang__) && __has_include_next(<stdatomic.h>)'
        if ( $AtomicText.Contains($Old) -and ! $AtomicText.Contains('define __has_include_next(x) 0') ) {
            $New = "#if !defined(__clang__) && !defined(__has_include_next)`n#  define __has_include_next(x) 0`n#endif`n" + $Old
            [System.IO.File]::WriteAllText($AtomicFile, $AtomicText.Replace($Old, $New), (New-Object System.Text.UTF8Encoding($false)))
            Log-Information 'Patched compat/msvc/stdatomic.h for MSVC'
        }
    }

'@
        $RistScript = [System.IO.File]::ReadAllText($RistScriptPath) -replace "`r`n", "`n"
        if (-not $RistScript.Contains('stdatomic.h')) {
            Write-TextLF $RistScriptPath (Add-ObsDepsPatchCode $RistScript $RistPatch 'Set-Location $Path')
        }
    }

    # 3) Build FFmpeg and its codec libraries (obs-deps installs MSYS2 etc. via winget if missing)
    #    obs-deps puts C:\msys64\usr\bin first in PATH. If MSYS2 has its own cmake or git,
    #    those would be used: MSYS2's cmake has no Visual Studio generators, and MSYS2's git
    #    mangles "<hash>^{commit}" when started from Windows, so re-runs fail to find commits.
    #    Pin both to the Windows tools with aliases, which PowerShell prefers over PATH.
    $CmakeExe = (Get-Command cmake -CommandType Application | Select-Object -First 1).Source
    $GitExe = (Get-Command git -All -CommandType Application | Where-Object { Test-Path "$(Split-Path $_.Source)\..\usr\bin\patch.exe" } | Select-Object -First 1).Source
    $GitAlias = ""
    if ($GitExe) { $GitAlias = "Set-Alias -Name git -Value '$($GitExe -replace "'", "''")' -Scope Global" }
    $Launcher = @"
Set-Alias -Name cmake -Value '$($CmakeExe -replace "'", "''")' -Scope Global
$GitAlias
& '$("$ObsDepsDir\Build-Dependencies.ps1" -replace "'", "''")' -PackageName ffmpeg -Target x64 -Configuration Release -Clean
if (-not `$?) { exit 1 }
exit `$LASTEXITCODE
"@
    Write-TextLF "$ObsDepsDir\Build-FFmpeg-AacAt.ps1" $Launcher
    Exec-Checked { & $Pwsh.Source -NoProfile -ExecutionPolicy Bypass -File "$ObsDepsDir\Build-FFmpeg-AacAt.ps1" } "Failed to build FFmpeg with aac_at"

    $Bin = "$ObsDepsDir\windows\obs-ffmpeg-x64\bin"
    $FFmpegExe = "$Bin\ffmpeg.exe"
    if (-not (Test-Path $FFmpegExe)) { throw "FFmpeg build output was not found: $Bin" }
    $EncoderInfo = (& $FFmpegExe -hide_banner -h encoder=aac_at 2>&1) -join "`n"
    if ($EncoderInfo -notmatch 'Encoder aac_at') { throw "The rebuilt FFmpeg does not contain the aac_at encoder." }
    Write-Host "FFmpeg with aac_at: $Bin"

    Remove-Item Env:GIT_CONFIG_COUNT, Env:GIT_CONFIG_KEY_0, Env:GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
    $script:AacAtFFmpegBin = $Bin
}

if (-not $SkipAacAt) {
    Build-FFmpegWithAacAt
}

Set-Location $ObsDir
# OBS also configures a 32-bit helper project in build_x86 (cmake/windows/architecture.cmake).
foreach ($ObsBuildDir in Get-ChildItem -Path $ObsDir -Directory -Filter 'build_*' -ErrorAction SilentlyContinue) {
    Remove-MovedCMakeCache $ObsBuildDir.FullName
}
# CMake refuses to change the toolset of an existing build tree: start the configure over then.
$ObsCache = "$ObsDir\build_x64\CMakeCache.txt"
if (Test-Path $ObsCache) {
    $CachedToolset = (Select-String -Path $ObsCache -Pattern '^CMAKE_GENERATOR_TOOLSET:\w+=(.*)$' | Select-Object -First 1)
    $CachedToolset = if ($CachedToolset) { $CachedToolset.Matches[0].Groups[1].Value } else { "" }
    $WantedToolset = if ($CmakeToolsetArgs.Count -gt 0) { $CmakeToolsetArgs[1] } else { $CachedToolset }
    if ($CachedToolset -ne $WantedToolset) {
        Remove-Item -Force $ObsCache
        Remove-Item -Recurse -Force "$ObsDir\build_x64\CMakeFiles" -ErrorAction SilentlyContinue
    }
}
Exec-Checked { cmake --preset windows-x64 @CmakeToolsetArgs -DENABLE_LIBFDK=ON -DLibfdk_INCLUDE_DIR="$FdkInstallDir\include" -DLibfdk_LIBRARY="$FdkInstallDir\lib\fdk-aac.lib" } "Failed to configure OBS Studio"
Exec-Checked { cmake --build build_x64 --config Release } "Failed to build OBS Studio"

if ($AacAtFFmpegBin) {
    # Replace the prebuilt FFmpeg (and the codec DLLs it links to) with the aac_at build.
    # Both come from the same obs-deps version, so the DLL names and ABI match.
    Copy-Item -Path "$AacAtFFmpegBin\*.dll" -Destination $ReleaseBin -Force
    Write-Host "Installed FFmpeg with aac_at into $ReleaseBin"

    $AtDllFound = @(
        "$ReleaseBin\QTfiles64\CoreAudioToolbox.dll",
        "$env:CommonProgramFiles\Apple\Apple Application Support\CoreAudioToolbox.dll",
        "$env:ProgramFiles\iTunes\CoreAudioToolbox.dll"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $AtDllFound) {
        Write-Warning "CoreAudioToolbox.dll was not found. Install iTunes (64-bit desktop version from apple.com) to use aac_at."
    }
}

New-Item -ItemType File -Force -Path "$ReleaseBin\portable_mode.txt" | Out-Null

# App-local VC++ runtime: copy the newest x64 CRT found in any Visual Studio install.
# (VS 2026 installs to "...\Microsoft Visual Studio\18\<edition>". The redist folder also has
# "v143"/"v145" folders that only hold vc_redist installers, so pick real version folders.)
$RedistRoots = @()
if (Test-Path $VsWhere) {
    $RedistRoots += & $VsWhere -all -products * -property installationPath | ForEach-Object { "$_\VC\Redist\MSVC" }
}
foreach ($vsRoot in @("$env:ProgramFiles\Microsoft Visual Studio", "${env:ProgramFiles(x86)}\Microsoft Visual Studio")) {
    $RedistRoots += Get-ChildItem -Path "$vsRoot\*\*\VC\Redist\MSVC" -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }
}
$RedistVersions = $RedistRoots | Select-Object -Unique | Where-Object { Test-Path $_ } |
    ForEach-Object { Get-ChildItem -Path $_ -Directory | Where-Object { $_.Name -match '^\d+(\.\d+)+$' } } |
    Sort-Object { [version]$_.Name } -Descending

$CrtCopied = $false
foreach ($RedistVersion in $RedistVersions) {
    $CrtDir = Get-ChildItem -Path "$($RedistVersion.FullName)\x64" -Directory -Filter "Microsoft.VC*.CRT" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($CrtDir -and (Test-Path "$($CrtDir.FullName)\msvcp140.dll")) {
        Copy-Item -Path "$($CrtDir.FullName)\*.dll" -Destination $ReleaseBin -Force
        Write-Host "VC++ runtime: $($CrtDir.FullName)"
        $CrtCopied = $true
        break
    }
}
if (-not $CrtCopied) {
    Write-Warning "VC++ runtime DLLs were not found in Visual Studio. OBS will use the system-wide VC++ Redistributable."
}

$GstCandidateBins = @(
    "C:\Program Files (x86)\gstreamer\1.0\mingw_x86_64\bin",
    "C:\Program Files (x86)\gstreamer\1.0\msvc_x86_64\bin",
    "C:\Program Files\gstreamer\1.0\mingw_x86_64\bin",
    "C:\Program Files\gstreamer\1.0\msvc_x86_64\bin",
    "C:\gstreamer\1.0\mingw_x86_64\bin",
    "C:\gstreamer\1.0\msvc_x86_64\bin"
)

$FoundGstBins = @()
foreach ($b in $GstCandidateBins) {
    if (Test-Path $b) {
        $FoundGstBins += $b
    }
}

if ($FoundGstBins.Count -eq 0) {
    $GstSearchRoots = @("C:\gstreamer", "C:\Program Files\GStreamer", "C:\Program Files (x86)\GStreamer")
    foreach ($root in $GstSearchRoots) {
        if (Test-Path $root) {
            $FoundDirs = Get-ChildItem -Path $root -Recurse -Directory -Filter "bin" -ErrorAction SilentlyContinue | Where-Object { 
                (Test-Path "$($_.FullName)\gstreamer-1.0-0.dll") -or (Test-Path "$($_.FullName)\libgstreamer-1.0-0.dll")
            }
            foreach ($fd in $FoundDirs) {
                $FoundGstBins += $fd.FullName
            }
        }
    }
}

foreach ($binPath in $FoundGstBins) {
    Copy-Item -Path "$binPath\*.dll" -Destination $ReleaseBin -Force -ErrorAction SilentlyContinue
}

$LauncherPath = "$WorkDir\run_obs.bat"
$LauncherContent = @"
@echo off
set "GST_DIR="
for %%P in (
    "C:\Program Files (x86)\gstreamer\1.0\mingw_x86_64"
    "C:\Program Files (x86)\gstreamer\1.0\msvc_x86_64"
    "C:\Program Files\gstreamer\1.0\mingw_x86_64"
    "C:\Program Files\gstreamer\1.0\msvc_x86_64"
    "C:\gstreamer\1.0\mingw_x86_64"
    "C:\gstreamer\1.0\msvc_x86_64"
) do (
    if not defined GST_DIR if exist "%%~P\bin" set "GST_DIR=%%~P"
)

if not defined GST_DIR (
    for /d %%D in ("C:\Program Files (x86)\gstreamer\1.0\*" "C:\Program Files\gstreamer\1.0\*" "C:\gstreamer\1.0\*") do (
        if not defined GST_DIR if exist "%%D\bin" set "GST_DIR=%%D"
    )
)

if defined GST_DIR (
    set "PATH=%GST_DIR%\bin;%PATH%"
    set "GSTREAMER_1_0_ROOT_MINGW_X86_64=%GST_DIR%"
    set "GSTREAMER_1_0_ROOT_MSVC_X86_64=%GST_DIR%"
)

cd /d "%~dp0obs-studio\build_x64\rundir\Release\bin\64bit"
start "" obs64.exe --portable
"@
Set-Content -Path $LauncherPath -Value $LauncherContent -Encoding ASCII

$ShortcutPath = "$WorkDir\OBS Studio (Portable).lnk"
$WshShell = New-Object -ComObject WScript.Shell
$Shortcut = $WshShell.CreateShortcut($ShortcutPath)
$Shortcut.TargetPath = $LauncherPath
$Shortcut.WorkingDirectory = $WorkDir
$Shortcut.WindowStyle = 7
$Shortcut.Save()

$PluginsTemp = "$WorkDir\plugins_temp"
if (-not (Test-Path $PluginsTemp)) { New-Item -ItemType Directory -Force -Path $PluginsTemp | Out-Null }

function Install-PluginFromGitHub ($Repo, $Name, $DataFolderName) {
    try {
        $Release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{"User-Agent"="Mozilla/5.0"}
        $Asset = $Release.assets | Where-Object { $_.name -like "*.zip" -and ($_.name -like "*win*" -or $_.name -like "*x64*" -or $_.name -like "*x86_64*" -or $_.name -like "*mingw*") } | Select-Object -First 1
        if (-not $Asset) {
            $Asset = $Release.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1
        }
        if (-not $Asset) { return }

        $ZipPath = "$PluginsTemp\$($Asset.name)"
        $ExtractPath = "$PluginsTemp\$Name"
        if (Test-Path $ExtractPath) { Remove-Item -Recurse -Force $ExtractPath }
        Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $ZipPath
        Expand-Archive -Path $ZipPath -DestinationPath $ExtractPath -Force

        $DataObsPluginsDir = Get-ChildItem -Path $ExtractPath -Recurse -Directory | Where-Object { $_.FullName -match 'data[\\/]obs-plugins$' } | Select-Object -First 1
        $ObsPlugins64Dir   = Get-ChildItem -Path $ExtractPath -Recurse -Directory | Where-Object { $_.FullName -match 'obs-plugins[\\/]64bit$' } | Select-Object -First 1

        if ($ObsPlugins64Dir) {
            Copy-Item -Path "$($ObsPlugins64Dir.FullName)\*" -Destination $ObsPluginsDllDir -Recurse -Force
        } else {
            $Dlls = Get-ChildItem -Path $ExtractPath -Recurse -Include "*.dll","*.pdb"
            foreach ($dll in $Dlls) {
                Copy-Item -Path $dll.FullName -Destination $ObsPluginsDllDir -Force
            }
        }

        if ($DataObsPluginsDir) {
            Copy-Item -Path "$($DataObsPluginsDir.FullName)\*" -Destination $ObsPluginsDataDir -Recurse -Force
        } elseif ($DataFolderName) {
            $TargetDataDir = "$ObsPluginsDataDir\$DataFolderName"
            if (-not (Test-Path $TargetDataDir)) { New-Item -ItemType Directory -Force -Path $TargetDataDir | Out-Null }
            $SubDataDir = Get-ChildItem -Path $ExtractPath -Recurse -Directory | Where-Object { $_.Name -eq $DataFolderName -or $_.Name -eq "win-spout" -or $_.Name -eq "Spout2" } | Select-Object -First 1
            if ($SubDataDir) {
                Copy-Item -Path "$($SubDataDir.FullName)\*" -Destination $TargetDataDir -Recurse -Force
            } else {
                $LocaleFolder = Get-ChildItem -Path $ExtractPath -Recurse -Directory -Filter "locale" | Select-Object -First 1
                if ($LocaleFolder) {
                    $TargetLocaleDir = "$TargetDataDir\locale"
                    if (-not (Test-Path $TargetLocaleDir)) { New-Item -ItemType Directory -Force -Path $TargetLocaleDir | Out-Null }
                    Copy-Item -Path "$($LocaleFolder.FullName)\*" -Destination $TargetLocaleDir -Recurse -Force
                }
            }
        }
    } catch {
    }
}

Install-PluginFromGitHub -Repo "Off-World-Live/obs-spout2-plugin" -Name "Spout2" -DataFolderName "win-spout"
Install-PluginFromGitHub -Repo "DistroAV/DistroAV" -Name "DistroAV" -DataFolderName "distroav"
Install-PluginFromGitHub -Repo "fzwoch/obs-gstreamer" -Name "GStreamer" -DataFolderName "obs-gstreamer"

$SearchRoots = @()

$SystemDirs = @("fdk-aac", "fdk-aac-install", "obs-studio", "plugins_temp", "obs-deps", "legacy", "installers_temp", ".git")
$WorkSubDirs = Get-ChildItem -Path $WorkDir -Directory | Where-Object { $SystemDirs -notcontains $_.Name }
foreach ($sd in $WorkSubDirs) {
    $SearchRoots += $sd.FullName
}

$LocalZips = Get-ChildItem -Path $WorkDir -Filter "*.zip" -ErrorAction SilentlyContinue
foreach ($zip in $LocalZips) {
    $ExtractPath = "$PluginsTemp\$($zip.BaseName)"
    if (Test-Path $ExtractPath) { Remove-Item -Recurse -Force $ExtractPath }
    Expand-Archive -Path $zip.FullName -DestinationPath $ExtractPath -Force
    $SearchRoots += $ExtractPath
}

foreach ($sDir in $SearchRoots) {
    $ObsPlugins64Dir = Get-ChildItem -Path $sDir -Recurse -Directory -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match 'obs-plugins[\\/]64bit$' } | Select-Object -First 1
    if ($ObsPlugins64Dir) {
        Copy-Item -Path "$($ObsPlugins64Dir.FullName)\*" -Destination $ObsPluginsDllDir -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        $Dlls = Get-ChildItem -Path $sDir -Recurse -Include "*.dll","*.pdb" -ErrorAction SilentlyContinue
        foreach ($dll in $Dlls) {
            if ($dll.Name -notmatch "unins" -and $dll.DirectoryName -notmatch "unins") {
                Copy-Item -Path $dll.FullName -Destination $ObsPluginsDllDir -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $DataObsPluginsDir = Get-ChildItem -Path $sDir -Recurse -Directory -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match 'data[\\/]obs-plugins$' } | Select-Object -First 1
    if ($DataObsPluginsDir) {
        Copy-Item -Path "$($DataObsPluginsDir.FullName)\*" -Destination $ObsPluginsDataDir -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        $LocaleFolders = Get-ChildItem -Path $sDir -Recurse -Directory -Filter "locale" -ErrorAction SilentlyContinue
        foreach ($lf in $LocaleFolders) {
            $PluginNameFolder = $lf.Parent.Name
            if ($PluginNameFolder -eq "data" -or $PluginNameFolder -eq "obs-plugins" -or $PluginNameFolder -eq "64bit") {
                $PluginNameFolder = (Get-Item $sDir).Name
            }
            $TargetLocaleDir = "$ObsPluginsDataDir\$PluginNameFolder\locale"
            if (-not (Test-Path $TargetLocaleDir)) { New-Item -ItemType Directory -Force -Path $TargetLocaleDir | Out-Null }
            Copy-Item -Path "$($lf.FullName)\*" -Destination $TargetLocaleDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}