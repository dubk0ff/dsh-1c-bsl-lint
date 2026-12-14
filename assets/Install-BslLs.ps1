<#
.SYNOPSIS
    Устанавливает BSL Language Server и обёртку Invoke-BslCheck.ps1.

.DESCRIPTION
    Скачивает BSL Language Server с GitHub и готовит каталог инструментов к работе.

    Два режима, выбор автоматический:

    * standalone (по умолчанию) — сборка bsl-language-server_win.zip со своей
      приватной JRE. Системная Java не нужна вообще. Подходит для машин, где
      Java нет или она старее 21.
    * jar — bsl-language-server-<версия>-exec.jar, запускается через java из
      PATH. Требует Java 21+ (JAR собран с Build-Jdk-Spec 21, внутри Spring Boot
      4.1.0). Этот режим умеет читать синтаксис-помощник платформы 1С в случаях,
      где standalone-лаунчер спотыкается на ошибке «'other' has different root».

    Режим можно задать явно ключом -Mode. Скрипт идемпотентен: уже установленные
    компоненты переиспользуются.

.PARAMETER ToolDir
    Каталог инструментов. По умолчанию — $env:DSH_1C_BSL_LINT_HOME,
    иначе <DSH_HOME или ~/.dsh>\tools\dsh-1c-bsl-lint.

.PARAMETER Mode
    Auto (по умолчанию), Standalone или Jar.

.PARAMETER Version
    Версия BSL Language Server. По умолчанию 1.0.7. Ключ latest берёт последний релиз.

.PARAMETER Force
    Переустановить, даже если инструменты уже на месте.

.PARAMETER SkipJavaCheck
    Не проверять наличие java.

.EXAMPLE
    pwsh -NoProfile -File ./Install-BslLs.ps1

.EXAMPLE
    pwsh -NoProfile -File ./Install-BslLs.ps1 -Mode Jar -Force
#>
[CmdletBinding()]
param(
    [string]$ToolDir,
    [ValidateSet('Auto', 'Standalone', 'Jar')]
    [string]$Mode = 'Auto',
    [string]$Version = '1.0.7',
    [switch]$Force,
    [switch]$SkipJavaCheck,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Java 21 is the real floor: the JAR carries Build-Jdk-Spec 21 and Spring Boot 4.1.0.
$script:MinimumJavaMajor = 21

# Bumped whenever the generated launcher changes shape. The installed launcher
# carries it so a stale copy can be detected instead of silently running on.
$script:LauncherTemplateVersion = '1.5.0'
$script:Force = $Force

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Resolve-ToolDir {
    param([string]$Requested)

    if ($Requested) { return [System.IO.Path]::GetFullPath($Requested) }
    if ($env:DSH_1C_BSL_LINT_HOME) { return [System.IO.Path]::GetFullPath($env:DSH_1C_BSL_LINT_HOME) }

    $root = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }
    return [System.IO.Path]::GetFullPath((Join-Path $root 'tools\dsh-1c-bsl-lint'))
}

function Get-RemoteText {
    param([string]$Uri)

    # Invoke-RestMethod/-WebRequest exist in both Windows PowerShell 5.1 and
    # PowerShell 7, unlike System.Net.Http, which .NET Framework does not carry.
    try {
        $response = Invoke-WebRequest -Uri $Uri -UseBasicParsing -Headers @{ 'User-Agent' = 'dsh-1c-bsl-lint' } -TimeoutSec 30
        return $response.Content
    } catch {
        throw "Не удалось обратиться к $Uri : $($_.Exception.Message)"
    }
}

function Get-RemoteFile {
    param([string]$Uri, [string]$Destination)

    # `-UseBasicParsing` is required on 5.1, where the Internet Explorer engine
    # would otherwise be needed, and is accepted (ignored) on 7.
    $previousProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        Invoke-WebRequest -Uri $Uri -OutFile $Destination -UseBasicParsing `
            -Headers @{ 'User-Agent' = 'dsh-1c-bsl-lint' } -TimeoutSec 3600
    } catch {
        throw "Не удалось скачать $Uri : $($_.Exception.Message)"
    } finally {
        $ProgressPreference = $previousProgress
    }

    if (-not (Test-Path $Destination)) {
        throw "Файл не появился после загрузки: $Destination"
    }
    $size = (Get-Item $Destination).Length
    Write-Host ("    размер: {0:N0} МБ" -f ($size / 1MB)) -ForegroundColor DarkGray
}

# Acquire an archive, reusing one that is already valid.
#
# A prepared file is never silently discarded: if it fails validation it is
# renamed with a `.bad-<timestamp>` suffix and kept for inspection, then a fresh
# copy is downloaded.
function Get-ValidatedArchive {
    param(
        [string]$Uri,
        [string]$Destination,
        [long]$MinimumBytes,
        [switch]$Force
    )

    if ((Test-Path $Destination) -and -not $Force) {
        if (Test-ZipArchive -Path $Destination -MinimumBytes $MinimumBytes) {
            Write-Host "    используется готовый архив: $(Split-Path -Leaf $Destination)" -ForegroundColor DarkGray
            return $Destination
        }
        $quarantine = "$Destination.bad-$(Get-Date -Format 'yyyyMMdd_HHmmss')"
        Move-Item -Path $Destination -Destination $quarantine -Force
        Write-Host "    прежний архив повреждён, сохранён как $(Split-Path -Leaf $quarantine)" -ForegroundColor Yellow
    }

    Write-Step "Скачивание $(Split-Path -Leaf $Destination)"
    Get-RemoteFile -Uri $Uri -Destination $Destination

    if (-not (Test-ZipArchive -Path $Destination -MinimumBytes $MinimumBytes)) {
        $quarantine = "$Destination.bad-$(Get-Date -Format 'yyyyMMdd_HHmmss')"
        Move-Item -Path $Destination -Destination $quarantine -Force
        throw "Скачанный архив повреждён или неполон: $Uri (сохранён как $quarantine)"
    }
    return $Destination
}

function Test-ZipArchive {
    param([string]$Path, [long]$MinimumBytes = 1MB)

    if (-not (Test-Path $Path)) { return $false }
    if ((Get-Item $Path).Length -lt $MinimumBytes) { return $false }

    # A ZIP begins with "PK". A truncated download keeps that magic but cannot be
    # opened, so the archive is enumerated rather than trusted by size.
    #
    # `System.IO.Compression.ZipArchive` lives in an assembly that Windows
    # PowerShell 5.1 does not load on its own. On .NET Framework the type is in
    # `System.IO.Compression`; `System.IO.Compression.FileSystem` carries only the
    # `ZipFile` helper, so both are requested. Without this the type lookup throws
    # and a perfectly good archive would be reported as corrupt.
    if (-not ('System.IO.Compression.ZipArchive' -as [type])) {
        foreach ($assembly in 'System.IO.Compression', 'System.IO.Compression.FileSystem') {
            try { Add-Type -AssemblyName $assembly -ErrorAction Stop } catch { }
        }
    }
    if (-not ('System.IO.Compression.ZipArchive' -as [type])) {
        # The type is genuinely unavailable: fall back to the magic-byte check only.
        return $true
    }

    $stream = $null
    $archive = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Read)
        return $archive.Entries.Count -gt 0
    } catch {
        return $false
    } finally {
        if ($archive) { $archive.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

function Get-JavaMajorVersion {
    param([string]$Command)

    $java = Get-Command $Command -ErrorAction SilentlyContinue
    if (-not $java) { return $null }

    try {
        $raw = & $java.Source '-version' 2>&1 | Out-String
    } catch {
        return $null
    }

    # Both forms occur: `"1.8.0_401"` and `"21.0.2"`.
    $match = [regex]::Match($raw, 'version\s+"(?:1\.)?(\d+)')
    if (-not $match.Success) { return $null }
    $major = [int]$match.Groups[1].Value
    # "1.8.0_401" yields 8 via the optional 1. prefix group.
    return $major
}

function Resolve-Mode {
    param([string]$Requested, [switch]$SkipJavaCheck)

    if ($Requested -ne 'Auto') { return $Requested }

    if ($SkipJavaCheck) { return 'Standalone' }

    $major = Get-JavaMajorVersion -Command 'java'
    if ($null -eq $major) {
        Write-Host '    java не найдена — выбран standalone-режим со встроенной JRE' -ForegroundColor DarkGray
        return 'Standalone'
    }

    if ($major -lt $script:MinimumJavaMajor) {
        Write-Host "    java $major старее $($script:MinimumJavaMajor) — выбран standalone-режим со встроенной JRE" -ForegroundColor DarkGray
        return 'Standalone'
    }

    Write-Host "    java $major найдена — выбран режим jar (системная java)" -ForegroundColor DarkGray
    return 'Jar'
}

function Get-ReleaseTag {
    param([string]$Version)

    if ($Version -eq 'latest') {
        $release = Get-RemoteText -Uri 'https://api.github.com/repos/1c-syntax/bsl-language-server/releases/latest' | ConvertFrom-Json
        return $release.tag_name
    }
    return "v$($Version.TrimStart('v'))"
}

function Get-StandaloneRuntime {
    param([string]$ToolDir, [string]$Tag, [switch]$Force)

    $installDir = Join-Path $ToolDir 'standalone'
    $launcher = Join-Path $installDir 'bsl-language-server.exe'
    if ((Test-Path $launcher) -and -not $Force) {
        Write-Host "    используется готовая standalone-сборка: $launcher" -ForegroundColor DarkGray
        return $launcher
    }

    $archiveName = 'bsl-language-server_win.zip'
    $url = "https://github.com/1c-syntax/bsl-language-server/releases/download/$Tag/$archiveName"
    $archive = Join-Path $ToolDir $archiveName

    $null = Get-ValidatedArchive -Uri $url -Destination $archive -MinimumBytes 100MB -Force:$Force

    Write-Step 'Распаковка'
    if (Test-Path $installDir) { Remove-Item $installDir -Recurse -Force }
    $staging = Join-Path $ToolDir 'standalone.tmp'
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force }
    # Same assembly caveat as Test-ZipArchive: 5.1 needs these loaded explicitly,
    # and `ZipFile` comes from `System.IO.Compression.FileSystem`.
    if (-not ('System.IO.Compression.ZipFile' -as [type])) {
        foreach ($assembly in 'System.IO.Compression', 'System.IO.Compression.FileSystem') {
            try { Add-Type -AssemblyName $assembly -ErrorAction Stop } catch { }
        }
    }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($archive, $staging)

    # The archive contains a single top-level `bsl-language-server/` directory.
    $inner = Join-Path $staging 'bsl-language-server'
    if (Test-Path $inner) {
        Move-Item -Path $inner -Destination $installDir
        Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Move-Item -Path $staging -Destination $installDir
    }

    Remove-Item $archive -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path $launcher)) {
        throw "В архиве не найден bsl-language-server.exe: $installDir"
    }
    Write-Host "    сборка: $installDir" -ForegroundColor DarkGray
    return $launcher
}

function Get-JarRuntime {
    param([string]$ToolDir, [string]$Tag, [switch]$Force)

    $jarName = "bsl-language-server-$($Tag.TrimStart('v'))-exec.jar"
    $jar = Join-Path (Join-Path $ToolDir 'jar') $jarName
    if ((Test-Path $jar) -and -not $Force -and (Test-ZipArchive -Path $jar -MinimumBytes 50MB)) {
        Write-Host "    используется готовый JAR: $jarName" -ForegroundColor DarkGray
        return $jar
    }

    $jarDir = Split-Path -Parent $jar
    New-Item -ItemType Directory -Force -Path $jarDir | Out-Null

    $url = "https://github.com/1c-syntax/bsl-language-server/releases/download/$Tag/$jarName"
    $null = Get-ValidatedArchive -Uri $url -Destination $jar -MinimumBytes 50MB -Force:$Force
    Write-Host "    JAR: $jar" -ForegroundColor DarkGray
    return $jar
}

function Remove-SupersededLayout {
    param([string]$ToolDir)

    # Earlier versions of this installer kept the JAR at the tool directory root
    # and the standalone build elsewhere. Both now live in their own subdirectory,
    # so a root-level JAR is a duplicate that costs ~124 MB.
    $stale = Join-Path $ToolDir 'bsl-language-server-*-exec.jar'
    foreach ($file in @(Get-ChildItem -Path $stale -ErrorAction SilentlyContinue)) {
        Remove-Item -Path $file.FullName -Force -ErrorAction SilentlyContinue
        Write-Host "    удалён устаревший дубликат: $($file.Name)" -ForegroundColor DarkGray
    }
}

# Write text as UTF-8 with a BOM.
#
# `Set-Content -Encoding UTF8` means UTF-8 *with* BOM on PowerShell 5.1 but
# UTF-8 *without* BOM on PowerShell 7. A BOM-less PowerShell script that contains
# Cyrillic is read as ANSI by 5.1, which breaks parsing — so generated scripts
# must carry the BOM.
#
# JSON is the opposite: `JSON.parse` in Node rejects a leading BOM outright, and
# the plugin reads `mode.json` with it. Use `Write-Utf8JsonFile` for JSON.
function Write-Utf8BomFile {
    param([string]$Path, [string]$Content)

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($true)))
}

# Write JSON as UTF-8 *without* a BOM, so every JSON reader accepts it.
function Write-Utf8JsonFile {
    param([string]$Path, [string]$Content)

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-Configuration {
    param([string]$ToolDir)

    $path = Join-Path $ToolDir '.bsl-language-server.json'
    if ((Test-Path $path) -and -not $script:Force) {
        Write-Host "    конфигурация уже есть: $path" -ForegroundColor DarkGray
        return $path
    }

    $configuration = [ordered]@{
        '$schema'                 = 'https://raw.githubusercontent.com/1c-syntax/bsl-language-server/master/src/main/resources/com/github/_1c_syntax/bsl/languageserver/configuration/schema.json'
        language                  = 'ru'
        diagnosticLanguage        = 'ru'
        sendErrors                = 'never'
        ordinaryAppSupport        = $false
        minimumLSPDiagnosticLevel = 'Hint'
        diagnostics               = [ordered]@{}
        parameters                = [ordered]@{
            LineLength                      = [ordered]@{ maxLineLength = 120 }
            MissingParameterDescription     = $true
            MissingVariablesDescription     = $true
            MissingReturnedValueDescription = $true
            CyclomaticComplexity            = [ordered]@{ complexityThreshold = 20 }
            CognitiveComplexity             = [ordered]@{ complexityThreshold = 15 }
            MagicNumber                     = $true
            NestedTernaryOperator           = $true
            TimeoutsInExternalResources     = $true
            UsingHardcodeNetworkAddress     = $true
            UsingHardcodePath               = $true
            UsingHardcodeSecretInformation  = $true
            UsingModalWindows               = $true
            UsingObjectNotAvailableUnix     = $true
            UsingServiceTag                 = $true
            UnusedLocalMethod               = 'delete'
            UnusedParameters                = $true
            UnusedVariables                 = $true
            SelfAssign                      = $true
            SelfInsertion                   = $true
            IfElseDuplicatedCodeBlock       = $true
            IfElseDuplicatedCondition       = $true
            IfElseIfEndsWithElse            = $true
            TernaryOperatorMaxNestedLevel   = $true
        }
    }

Write-Utf8JsonFile -Path $path -Content ($configuration | ConvertTo-Json -Depth 10)
    Write-Host "    конфигурация: $path" -ForegroundColor DarkGray
    return $path
}

function Write-Launcher {
    param([string]$ToolDir, [string]$LauncherPath, [string]$Mode, [string]$RuntimePath, [string]$JavaCommand)

    $launcher = @'
<#
.SYNOPSIS
    Прогоняет BSL Language Server по каталогу исходников или одному файлу .bsl.

.DESCRIPTION
    Запускает анализатор в выбранном при установке режиме (standalone со встроенной
    JRE или jar через системную java), складывает отчёты json и sarif в подкаталог
    reports и печатает сводку.

.PARAMETER Path
    Каталог с исходниками или файл .bsl.

.PARAMETER Details
    Печатать каждое замечание.

.PARAMETER Metrics
    Печатать метрики по файлам.

.PARAMETER FailOn
    Уровень, с которого проверка считается проваленной. По умолчанию Warning.

.PARAMETER Reporters
    Набор репортеров через запятую. По умолчанию json,sarif.

.PARAMETER OutDir
    Каталог для отчётов. По умолчанию <каталог инструментов>\reports\<метка времени>.

.OUTPUTS
    Код возврата: 0 — чисто, 1 — есть замечания уровня FailOn и выше, 2 — сбой запуска.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Path,
    [switch]$Details,
    [switch]$Metrics,
    [ValidateSet('Error', 'Warning', 'Information', 'Hint', 'None')]
    [string]$FailOn = 'Warning',
    [string]$Reporters = 'json,sarif',
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# A launcher failure must not be confused with "findings present": the wrapper
# reports findings as 1, so internal faults use 2. Callers tell the failure kinds
# apart from the `reason` field rather than from prose: `temp` (no writable
# temporary directory), `runtime` (analyzer or java missing), `path`, `report`.
$script:LauncherFault = 2
$script:FailReason = 'internal'

function Exit-WithFault {
    param([string]$Reason, [string]$Message)

    if ($Message) { Write-Host "СБОЙ ОБЁРТКИ: $Message" -ForegroundColor Red }
    Write-Output ("BSLCHECK code=2 reason={0} findings=0 contexts=0 complete=false report=" -f $Reason)
    exit 2
}

trap {
    Exit-WithFault -Reason $script:FailReason -Message $_.Exception.Message
}

__MODE__
__RUNTIME__
__TEMPLATE_VERSION__

$configuration = Join-Path $toolDir '.bsl-language-server.json'
if (-not (Test-Path $configuration)) {
    Exit-WithFault -Reason 'runtime' -Message "Конфигурация не найдена: $configuration"
}

$target = Resolve-Path -Path $Path -ErrorAction SilentlyContinue
if (-not $target) {
    Exit-WithFault -Reason 'path' -Message "Путь не найден: $Path"
}
$targetPath = $target.Path

$isContainer = Test-Path -Path $targetPath -PathType Container
$targetIsBsl = $targetPath -match '\.(bsl|os)$'

# Passing a file the analyzer does not handle must fail instead of silently
# widening the analysis to its parent directory: the caller would otherwise
# receive findings for unrelated modules and never notice the substitution.
if (-not $isContainer -and -not $targetIsBsl) {
    Exit-WithFault -Reason 'path' -Message ("Файл не является модулем 1С (.bsl или .os): {0}. " -f $targetPath)
        + 'Передайте каталог с исходниками либо файл .bsl/.os; расширять анализ до соседних модулей небезопасно.'
}

$scanRoot = if ($isContainer) { $targetPath } else { Split-Path -Parent $targetPath }

# An empty directory leaves the analyzer with nothing to parse: the platform
# warmup thread never starts, no context line is printed, and the missing
# contexts would be misread as a permission problem. Report it as its own case.
if ($isContainer) {
    $moduleCount = @(Get-ChildItem -Path $scanRoot -Recurse -File -Include '*.bsl', '*.os' -ErrorAction SilentlyContinue).Count
    if ($moduleCount -eq 0) {
        Exit-WithFault -Reason 'empty' -Message "В каталоге нет модулей 1С (.bsl или .os): $scanRoot"
    }
}

# The 1.0.7 analyzer fails with "'other' has different root" when it unpacks the
# platform syntax helper to a temporary directory on a different drive than the
# workspace. The workaround is therefore only needed when the roots actually
# differ; applying it unconditionally used to point the analyzer at an
# unwritable directory, which silently cost every platform-dependent diagnostic.
function Get-DriveRoot {
    param([string]$Path)

    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        return [System.IO.Path]::GetPathRoot($full)
    } catch {
        return $null
    }
}

# A directory is usable only if a non-empty file can actually be written into it:
# `New-Item` succeeds in directories whose ACL grants create but not write.
function Test-WritableDirectory {
    param([string]$Path)

    if (-not $Path) { return $false }
    try {
        if (-not (Test-Path -Path $Path)) {
            New-Item -ItemType Directory -Force -Path $Path -ErrorAction Stop | Out-Null
        }
        $probe = Join-Path $Path ('probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
        [System.IO.File]::WriteAllBytes($probe, (New-Object byte[] 4096))
        Remove-Item -Path $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

$scanDrive = Get-DriveRoot -Path $scanRoot
$standardTemp = if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }
$standardTempDrive = Get-DriveRoot -Path $standardTemp

$tempOverride = $null
$tempNote = $null

if ($scanDrive -and $standardTempDrive -and ($scanDrive -ieq $standardTempDrive)) {
    # Same drive: the bug does not reproduce, so the standard TEMP stays in use.
    $tempNote = "штатный TEMP ($standardTemp) на одном диске с исходниками — подмена не нужна"
} else {
    # Different drives: try candidates in order and take the first writable one,
    # preferring a directory on the workspace drive so the unpack stays same-root.
    $candidates = @()
    if ($scanDrive) { $candidates += (Join-Path $scanDrive 'Temp\bsl-ls'); $candidates += (Join-Path $scanDrive 'bsl-ls-tmp') }
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Temp\bsl-ls') }
    if ($standardTemp) { $candidates += $standardTemp }
    $candidates += (Join-Path $toolDir 'tmp')

    foreach ($candidate in $candidates) {
        if (Test-WritableDirectory -Path $candidate) {
            $tempOverride = $candidate
            break
        }
    }

    if (-not $tempOverride) {
        Exit-WithFault -Reason 'temp' -Message "Ни один временный каталог не доступен для записи. Проверены: $($candidates -join '; '). Анализатор распаковывает туда синтаксис-помощник платформы 1С, без этого анализ будет неполным."
    }
    $tempNote = "подмена TEMP на $tempOverride (штатный $standardTemp на другом диске с исходниками)"
}

$environment = @{}
if ($tempOverride) {
    $environment['TEMP'] = $tempOverride
    $environment['TMP'] = $tempOverride
}

# The analyzer does not create the output directory and dies with
# JacksonIOException when it is missing, so the launcher creates it first and
# verifies it is actually writable rather than merely present.
$outDirWasDefaulted = -not $OutDir
if ($outDirWasDefaulted) {
    $OutDir = Join-Path $toolDir ('reports\' + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
}
try {
    New-Item -ItemType Directory -Force -Path $OutDir -ErrorAction Stop | Out-Null
} catch {
    Exit-WithFault -Reason 'report' -Message "Не удалось создать каталог отчётов: $OutDir ($($_.Exception.Message))"
}
if (-not (Test-WritableDirectory -Path $OutDir)) {
    Exit-WithFault -Reason 'report' -Message "Каталог отчётов недоступен для записи: $OutDir"
}
$OutDir = (Resolve-Path -Path $OutDir).Path

# The default lives in the tool directory, which is outside the session
# workspace — under a sandbox that is exactly where the write fails. The path is
# reported so the caller can redirect with -OutDir on the next run.
if ($outDirWasDefaulted) {
    Write-Host "Отчёты по умолчанию: $OutDir" -ForegroundColor DarkGray
    Write-Host '    если запись туда запрещена песочницей, укажите -OutDir в рабочей папке' -ForegroundColor DarkGray
}

$arguments = @(
    'analyze',
    '-s', $scanRoot,
    '-o', $OutDir,
    '-c', $configuration,
    '-q'
)
foreach ($reporter in ($Reporters -split ',' | Where-Object { $_.Trim() })) {
    $arguments += @('-r', $reporter.Trim())
}

Write-Host "Режим: $mode" -ForegroundColor DarkGray
Write-Host "Сканируется: $scanRoot" -ForegroundColor DarkGray
if ($tempNote) {
    Write-Host "Временный каталог: $tempNote" -ForegroundColor DarkGray
}

$savedTemp = $env:TEMP
$savedTmp = $env:TMP
$analyzerOutput = New-Object System.Collections.Generic.List[string]
try {
    foreach ($name in $environment.Keys) { Set-Item -Path "env:$name" -Value $environment[$name] }
    Push-Location -Path $scanRoot
    try {
        # The JVM writes a sun.misc.Unsafe deprecation warning to stderr on every
        # run. With $ErrorActionPreference = 'Stop' a native program's stderr is
        # promoted to a terminating error, which would abort a perfectly healthy
        # run — so the preference is relaxed around the call and the outcome is
        # judged by the report file, not by the error stream.
        #
        # The output is still captured: the analyzer reports platform-context
        # loading only on its stream, and losing that line silently hides a
        # partial analysis.
        $nativePreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $runtime @arguments 2>&1 | ForEach-Object {
                $line = [string]$_
                $analyzerOutput.Add($line)
                Write-Verbose $line
            }
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $nativePreference
        }
    } finally {
        Pop-Location
    }
} finally {
    $env:TEMP = $savedTemp
    $env:TMP = $savedTmp
}

# The helper unpack directory, the extraction fragments, and the JVM perf-data
# directory are the analyzer's own artifacts: they carry its naming, not the
# user's, so reclaiming them is safe in the standard TEMP too. Anything else in
# the directory is left untouched.
function Clear-AnalyzerTemp {
    param([string]$Path)

    if (-not $Path -or -not (Test-Path $Path)) { return }

    $reclaimed = 0
    $bytes = 0
    foreach ($item in @(Get-ChildItem -Path $Path -Force -ErrorAction SilentlyContinue)) {
        $isAnalyzerArtifact = ($item.Name -like 'bsl-context-*') `
            -or ($item.Name -like 'packBlock*') `
            -or ($item.Name -like 'hsperfdata_*')
        if (-not $isAnalyzerArtifact) { continue }

        # Only empty context directories are removed: a directory that still holds
        # files may belong to a run in flight.
        if ($item.PSIsContainer) {
            $children = @(Get-ChildItem -Path $item.FullName -Recurse -Force -ErrorAction SilentlyContinue)
            if ($children.Count -gt 0) { continue }
        } elseif ($item.Length) {
            $bytes += $item.Length
        }

        Remove-Item -Path $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
        $reclaimed++
    }

    if ($reclaimed -gt 0) {
        Write-Host ("    очищено во временном каталоге: {0} объектов, {1:N1} МБ" -f $reclaimed, ($bytes / 1MB)) -ForegroundColor DarkGray
    }
}

$contextCount = 0
foreach ($line in $analyzerOutput) {
    $loaded = [regex]::Match($line, 'Loaded (\d+) platform contexts')
    if ($loaded.Success) { $contextCount = [int]$loaded.Groups[1].Value }
}

# Reclaim the analyzer's own unpack artifacts. The overridden directory is wholly
# the launcher's, and the standard TEMP is where the same artifacts accumulate
# when the roots already share a drive; `Clear-AnalyzerTemp` removes only names
# that carry the analyzer's prefix, so nothing of the user's is touched.
if ($tempOverride) {
    Clear-AnalyzerTemp -Path $tempOverride
}
$standardTempForCleanup = if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }
if ($standardTempForCleanup -and (-not $tempOverride -or ($standardTempForCleanup -ine $tempOverride))) {
    Clear-AnalyzerTemp -Path $standardTempForCleanup
}

$platformContextsFailed = $false
foreach ($line in $analyzerOutput) {
    if ($line -match 'Failed to load platform contexts') { $platformContextsFailed = $true }
}

$jsonReport = Join-Path $OutDir 'bsl-json.json'
if (-not (Test-Path $jsonReport)) {
    Exit-WithFault -Reason 'report' -Message "Анализатор не создал отчёт ($jsonReport). Код возврата: $exitCode"
}

$report = Get-Content -Path $jsonReport -Raw -Encoding UTF8 | ConvertFrom-Json
$levels = @{ Error = 4; Warning = 3; Information = 2; Hint = 1 }
$threshold = if ($FailOn -eq 'None') { 0 } else { $levels[$FailOn] }

$counts = @{ Error = 0; Warning = 0; Information = 0; Hint = 0 }
$findings = New-Object System.Collections.Generic.List[object]

foreach ($fileInfo in $report.fileinfos) {
    if (-not $fileInfo.diagnostics) { continue }
    foreach ($diagnostic in $fileInfo.diagnostics) {
        $severity = [string]$diagnostic.severity
        if ($counts.ContainsKey($severity)) { $counts[$severity]++ }
        $findings.Add([pscustomobject]@{
            File     = $fileInfo.path
            Line     = [int]$diagnostic.range.start.line + 1
            Column   = [int]$diagnostic.range.start.character + 1
            Severity = $severity
            Code     = $diagnostic.code
            Message  = $diagnostic.message
        })
    }
}

# The analyzer reports a file URI, and a source tree on another drive has no path
# relative to the scan root, so each path is rendered defensively.
function Format-ReportPath {
    param([string]$Path, [string]$Root)

    $cleaned = $Path
    if ($cleaned.StartsWith('file:')) {
        try { $cleaned = ([System.Uri]$cleaned).LocalPath } catch { }
    }
    $cleaned = $cleaned -replace '^\.\.(\\|/)+file:', ''
    if ($cleaned.StartsWith('file:')) { $cleaned = $cleaned.Substring(5) }

    try {
        $rootPath = (Resolve-Path -Path $Root -ErrorAction Stop).Path
        $relative = [System.IO.Path]::GetRelativePath($rootPath, $cleaned)
        if (-not $relative.StartsWith('..')) { return $relative }
    } catch { }
    return $cleaned
}

$total = $counts.Values | Measure-Object -Sum | Select-Object -ExpandProperty Sum
Write-Host ''
Write-Host "Замечаний: $total  (Error $($counts.Error), Warning $($counts.Warning), Information $($counts.Information), Hint $($counts.Hint))"

# Platform contexts decide whether the platform-aware diagnostics can run at all.
# Without them the report is not merely smaller: an absent UnusedLocalMethod
# proves nothing, so the incompleteness is stated and made machine-readable.
$analysisComplete = -not $platformContextsFailed -and $contextCount -gt 0
if ($analysisComplete) {
    Write-Host "Контексты платформы 1С: $contextCount загружено" -ForegroundColor DarkGray
} else {
    $reason = if ($platformContextsFailed) { 'не удалось распаковать синтаксис-помощник' } else { 'анализатор не сообщил о загрузке контекстов' }
    Write-Host ''
    Write-Host 'ВНИМАНИЕ: контексты платформы 1С не загружены — анализ неполный.' -ForegroundColor Yellow
    Write-Host "  причина: $reason" -ForegroundColor Yellow
    Write-Host '  не работают диагностики, зависящие от синтаксис-помощника: прежде всего' -ForegroundColor Yellow
    Write-Host '  UnusedLocalMethod. Отсутствие такого замечания НЕ доказывает, что код чист.' -ForegroundColor Yellow
    if ($tempNote) { Write-Host "  временный каталог: $tempNote" -ForegroundColor Yellow }
    Write-Host '  проверьте право записи во временный каталог; см. раздел про TEMP в скилле.' -ForegroundColor Yellow
}

if ($Details -and $findings.Count -gt 0) {
    Write-Host ''
    foreach ($finding in ($findings | Sort-Object File, Line, Column)) {
        $relative = Format-ReportPath -Path $finding.File -Root $scanRoot
        Write-Host ("{0}:{1}:{2}: {3} {4} {5}" -f $relative, $finding.Line, $finding.Column, $finding.Severity, $finding.Code, $finding.Message)
    }
}

if ($Metrics) {
    Write-Host ''
    Write-Host 'Метрики:'
    foreach ($fileInfo in $report.fileinfos) {
        $metric = $fileInfo.metrics
        if (-not $metric) { continue }
        $relative = Format-ReportPath -Path $fileInfo.path -Root $scanRoot
        Write-Host ("  {0}: строк {1}, код {2}, когнитивная {3}, цикломатическая {4}" -f `
            $relative, $metric.lines, $metric.ncloc, $metric.cognitiveComplexity, $metric.cyclomaticComplexity)
    }
}

Write-Host ''
Write-Host "Отчёты: $OutDir" -ForegroundColor DarkGray

# Codes: 0 clean and complete, 1 findings, 2 launch failure, 3 report exists but
# the analysis is incomplete.
#
# Incompleteness outranks findings: a report that lost the platform-aware
# diagnostics cannot be trusted for its verdict, so "3" must not be masked by
# the "1" a partial report happens to satisfy.
$failed = $false
foreach ($finding in $findings) {
    $level = if ($levels.ContainsKey($finding.Severity)) { $levels[$finding.Severity] } else { 0 }
    if ($threshold -gt 0 -and $level -ge $threshold) { $failed = $true; break }
}

$finalCode = 0
$reason = 'ok'
if (-not $analysisComplete) {
    $finalCode = 3
    $reason = 'contexts'
} elseif ($failed) {
    $finalCode = 1
    $reason = 'findings'
}

# One machine-readable line lets callers assert on the outcome without parsing
# prose or scraping the colored host output, which `Write-Host` keeps out of the
# success stream entirely. `reason` names the cause: `contexts` for an
# incomplete analysis, `findings` for a tripped -FailOn threshold.
Write-Output ("BSLCHECK code={0} reason={1} findings={2} contexts={3} complete={4} report={5}" -f `
    $finalCode, $reason, $total, $contextCount, ($(if ($analysisComplete) { 'true' } else { 'false' })), $OutDir)

exit $finalCode
'@

    # `$runtime` is a call operator target: either a quoted path to the .exe or the
    # java command, so the same body drives both modes.
    if ($Mode -eq 'Standalone') {
        $modeLine = "  `$toolDir = '$ToolDir'`n  `$mode = 'standalone (встроенная JRE)'"
        $runtimeLine = "  `$runtime = '$RuntimePath'"
    } else {
        $modeLine = "  `$toolDir = '$ToolDir'`n  `$mode = 'jar (системная java)'"
        $runtimeLine = "  `$java = Get-Command '$JavaCommand' -ErrorAction SilentlyContinue`n"
        $runtimeLine += "  if (-not `$java) {`n"
        $runtimeLine += "      Exit-WithFault -Reason 'runtime' -Message 'java не найдена в PATH, а установлен jar-режим. Переустановите инструменты с -Mode Standalone.'`n"
        $runtimeLine += "  }`n"
        # The JAR carries Build-Jdk-Spec 21 and Spring Boot 4.1.0. Java 8 or 11
        # would fail with an opaque JVM error, so the major version is checked
        # here and reported as a concrete instruction.
        $versionCheck = @'
  $savedPreference = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
      $rawVersion = (& $java.Source '-version' 2>&1 | Out-String)
  } finally {
      $ErrorActionPreference = $savedPreference
  }
  $majorMatch = [regex]::Match($rawVersion, 'version\s+"(?:1\.)?(\d+)')
  if ($majorMatch.Success) {
      $major = [int]$majorMatch.Groups[1].Value
      if ($major -lt 21) {
          Exit-WithFault -Reason 'runtime' -Message "jar-режим требует Java 21+, а в PATH java $major. Переустановите инструменты с -Mode Standalone: там своя среда выполнения."
      }
  }
'@
        $runtimeLine += $versionCheck
        $runtimeLine += "  `$runtime = `$java.Source`n"
        $runtimeLine += "  `$jar = '$RuntimePath'"
    }

    # The generated launcher records the template generation that produced it.
    # A copy left over from an older plugin has no marker (or an older one), which
    # is how a stale launcher silently kept running after the plugin was upgraded.
    $launcherVersionLine = "`n# Template generation: $script:LauncherTemplateVersion"
    $launcher = $launcher.Replace('__MODE__', $modeLine).Replace('__RUNTIME__', $runtimeLine)
    $launcher = $launcher.Replace('__TEMPLATE_VERSION__', $launcherVersionLine)

    # A quoted .exe path needs the call operator via a scriptblock-free array; the
    # jar mode prepends the JVM flags.
    if ($Mode -eq 'Jar') {
        $launcher = $launcher.Replace(
            '& $runtime @arguments',
            "& `$runtime '-XX:+IgnoreUnrecognizedVMOptions' '--sun-misc-unsafe-memory-access=allow' -jar `$jar @arguments")
    }

    Write-Utf8BomFile -Path $LauncherPath -Content $launcher
    Write-Host "    обёртка: $LauncherPath" -ForegroundColor DarkGray
}

function Write-ModeFile {
    param([string]$ToolDir, [string]$Mode, [string]$RuntimePath)

    $path = Join-Path $ToolDir 'mode.json'
    $payload = [ordered]@{
        mode        = $Mode
        runtime     = $RuntimePath
        installedAt = (Get-Date).ToString('o')
    }
Write-Utf8JsonFile -Path $path -Content ($payload | ConvertTo-Json)
    return $path
}

function Write-SampleModule {
    param([string]$ToolDir)

    $sampleDir = Join-Path $ToolDir 'sample'
    New-Item -ItemType Directory -Force -Path $sampleDir | Out-Null
    $path = Join-Path $sampleDir 'Module.bsl'
    if (Test-Path $path) { return $path }

    $sample = @'
// Тестовый модуль для самопроверки установки.

// Складывает два числа.
//
// Параметры:
//  Слагаемое1 - Число - первое слагаемое.
//  Слагаемое2 - Число - второе слагаемое.
//
// Возвращаемое значение:
//  Число - сумма.
//
Функция Сложить(Слагаемое1, Слагаемое2) Экспорт
    Возврат Слагаемое1 + Слагаемое2;
КонецФункции
'@

    Write-Utf8BomFile -Path $path -Content $sample
    return $path
}

$resolvedToolDir = Resolve-ToolDir -Requested $ToolDir
Write-Step "Каталог инструментов: $resolvedToolDir"
New-Item -ItemType Directory -Force -Path $resolvedToolDir | Out-Null

# A plugin upgrade does not touch the generated launcher: only running this
# installer does. `-Check` reports that drift without downloading or rewriting
# anything, so a stale launcher is diagnosed rather than silently trusted.
if ($Check) {
    $launcherPath = Join-Path $resolvedToolDir 'Invoke-BslCheck.ps1'
    $modePath = Join-Path $resolvedToolDir 'mode.json'
    $problems = New-Object System.Collections.Generic.List[string]

    if (-not (Test-Path $launcherPath)) {
        $problems.Add("обёртка отсутствует: $launcherPath")
    } else {
        $marker = Select-String -Path $launcherPath -Pattern '^# Template generation: (\S+)$' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $marker) {
            $problems.Add('обёртка без маркера версии — она создана до 1.4.0, переустановите инструменты')
        } else {
            $found = $marker.Matches[0].Groups[1].Value
            if ($found -ne $script:LauncherTemplateVersion) {
                $problems.Add("обёртка от шаблона $found, а ожидается $($script:LauncherTemplateVersion) — переустановите инструменты")
            }
        }
    }

    if (-not (Test-Path $modePath)) {
        $problems.Add('mode.json отсутствует — состояние установки неизвестно')
    }

    if ($problems.Count -eq 0) {
        Write-Host 'Установка согласована с шаблоном.' -ForegroundColor Green
        exit 0
    }

    Write-Host 'Обнаружены расхождения:' -ForegroundColor Yellow
    foreach ($problem in $problems) { Write-Host "  - $problem" -ForegroundColor Yellow }
    Write-Host ''
    Write-Host "Исправление: pwsh -NoProfile -File '$PSCommandPath' -ToolDir '$resolvedToolDir' -Force" -ForegroundColor Green
    exit 1
}

Write-Step 'Выбор режима'
$resolvedMode = Resolve-Mode -Requested $Mode -SkipJavaCheck:$SkipJavaCheck

if ($resolvedMode -eq 'Jar' -and -not $SkipJavaCheck) {
    $major = Get-JavaMajorVersion -Command 'java'
    if ($null -eq $major -or $major -lt $script:MinimumJavaMajor) {
        throw "jar-режим требует Java $($script:MinimumJavaMajor)+, найдена: $(if ($null -eq $major) { 'нет' } else { $major }). Используйте -Mode Standalone."
    }
}

$tag = Get-ReleaseTag -Version $Version
Write-Host "    версия: $tag" -ForegroundColor DarkGray

Remove-SupersededLayout -ToolDir $resolvedToolDir
$null = Write-Configuration -ToolDir $resolvedToolDir

if ($resolvedMode -eq 'Standalone') {
    $runtimePath = Get-StandaloneRuntime -ToolDir $resolvedToolDir -Tag $tag -Force:$Force
    $javaCommand = 'java'
} else {
    $runtimePath = Get-JarRuntime -ToolDir $resolvedToolDir -Tag $tag -Force:$Force
    $javaCommand = 'java'
}

$launcherPath = Join-Path $resolvedToolDir 'Invoke-BslCheck.ps1'
Write-Launcher -ToolDir $resolvedToolDir -LauncherPath $launcherPath -Mode $resolvedMode `
    -RuntimePath $runtimePath -JavaCommand $javaCommand
$null = Write-ModeFile -ToolDir $resolvedToolDir -Mode $resolvedMode -RuntimePath $runtimePath
$samplePath = Write-SampleModule -ToolDir $resolvedToolDir

Write-Step 'Самопроверка'
Write-Host '    разбирается тестовый модуль sample\Module.bsl' -ForegroundColor DarkGray

# The launcher runs in this same host. `pwsh` is not guaranteed to exist, and
# requiring it would fail the install after the download has already happened.
$selfTestOut = Join-Path $resolvedToolDir 'self-test'
& $launcherPath -Path $samplePath -OutDir $selfTestOut -FailOn None
$selfTest = $LASTEXITCODE
$selfTestReport = Join-Path $selfTestOut 'bsl-json.json'
Write-Host ''

# Success is "the analyzer ran and produced a report" — not "the demo module is
# clean". The demo module is a fixture, and a finding on it still proves the
# toolchain works.
if ($selfTest -eq 0 -and (Test-Path $selfTestReport)) {
    Write-Host "Установка завершена (режим $resolvedMode): линтер запустился и построил отчёт." -ForegroundColor Green
    Write-Host "Отчёт самопроверки: $selfTestOut" -ForegroundColor DarkGray
} elseif (Test-Path $selfTestReport) {
    Write-Host "Установка завершена (режим $resolvedMode): линтер запустился и построил отчёт (код $selfTest)." -ForegroundColor Green
    Write-Host "Отчёт самопроверки: $selfTestOut" -ForegroundColor DarkGray
} else {
    Write-Error "Самопроверка провалилась (код $selfTest): линтер не запустился или не построил отчёт."
    exit 2
}

if ($resolvedMode -eq 'Standalone') {
    Write-Host ''
    Write-Host 'Режим standalone: Java не нужна, всё внутри сборки.' -ForegroundColor DarkGray
    Write-Host 'Если исходники 1С лежат на другом диске, чем каталог инструментов, обёртка' -ForegroundColor DarkGray
    Write-Host 'переносит временный каталог на диск исходников (обход бага BSL LS 1.0.7).' -ForegroundColor DarkGray
} else {
    Write-Host ''
    Write-Host "Режим jar использует java из PATH. Проверка при запуске обёртки." -ForegroundColor DarkGray
}

Write-Host ''
Write-Host "Запуск: & '$launcherPath' -Path '<каталог или файл .bsl>' -Details" -ForegroundColor Green
exit 0
