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
    [switch]$SkipJavaCheck
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Java 21 is the real floor: the JAR carries Build-Jdk-Spec 21 and Spring Boot 4.1.0.
$script:MinimumJavaMajor = 21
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

    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.DefaultRequestHeaders.Add('User-Agent', 'dsh-1c-bsl-lint')
        $client.Timeout = [TimeSpan]::FromSeconds(30)
        return $client.GetStringAsync($Uri).GetAwaiter().GetResult()
    } catch {
        throw "Не удалось обратиться к $Uri : $($_.Exception.Message)"
    } finally {
        if ($client) { $client.Dispose() }
    }
}

function Get-RemoteFile {
    param([string]$Uri, [string]$Destination)

    $client = $null
    try {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $true
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.DefaultRequestHeaders.Add('User-Agent', 'dsh-1c-bsl-lint')
        $client.Timeout = [TimeSpan]::FromMinutes(20)

        $response = $client.GetAsync($Uri, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) {
            throw "HTTP $([int]$response.StatusCode) $($response.ReasonPhrase)"
        }

        $total = $response.Content.Headers.ContentLength
        if ($total) {
            Write-Host ("    размер: {0:N0} МБ" -f ($total / 1MB)) -ForegroundColor DarkGray
        }

        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $file = [System.IO.File]::Create($Destination)
        try {
            $stream.CopyTo($file)
        } finally {
            $file.Dispose()
            $stream.Dispose()
            $response.Dispose()
        }
    } catch {
        throw "Не удалось скачать $Uri : $($_.Exception.Message)"
    } finally {
        if ($client) { $client.Dispose() }
    }
}

function Test-ZipArchive {
    param([string]$Path, [long]$MinimumBytes = 1MB)

    if (-not (Test-Path $Path)) { return $false }
    if ((Get-Item $Path).Length -lt $MinimumBytes) { return $false }

    # A ZIP begins with "PK". A truncated download keeps that magic but cannot be
    # opened, so the archive is enumerated rather than trusted by size.
    $stream = $null
    $archive = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        $archive = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Read)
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

    Write-Host "    java $major найдена — выбран режим jar (полный синтаксис-помощник платформы)" -ForegroundColor DarkGray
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

    Write-Step "Скачивание $archiveName (со встроенной JRE, ~168 МБ)"
    Get-RemoteFile -Uri $url -Destination $archive

    if (-not (Test-ZipArchive -Path $archive -MinimumBytes 100MB)) {
        if (Test-Path $archive) { Remove-Item $archive -Force -ErrorAction SilentlyContinue }
        throw "Скачанный архив повреждён или неполон: $url"
    }

    Write-Step 'Распаковка'
    if (Test-Path $installDir) { Remove-Item $installDir -Recurse -Force }
    $staging = Join-Path $ToolDir 'standalone.tmp'
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force }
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
    Write-Step "Скачивание $jarName (~124 МБ)"
    Get-RemoteFile -Uri $url -Destination $jar

    if (-not (Test-ZipArchive -Path $jar -MinimumBytes 50MB)) {
        if (Test-Path $jar) { Remove-Item $jar -Force -ErrorAction SilentlyContinue }
        throw "Скачанный JAR повреждён или неполон: $url"
    }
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

    Set-Content -Path $path -Value ($configuration | ConvertTo-Json -Depth 10) -Encoding UTF8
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
# reports findings as 1, so internal faults use 2 and a distinct marker file is
# written for the installer's self-test to read.
$script:LauncherFault = 2
trap {
    Write-Host "СБОЙ ОБЁРТКИ: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

__MODE__
__RUNTIME__

$configuration = Join-Path $toolDir '.bsl-language-server.json'
if (-not (Test-Path $configuration)) {
    Write-Error "Конфигурация не найдена: $configuration"
    exit 2
}

$target = Resolve-Path -Path $Path -ErrorAction SilentlyContinue
if (-not $target) {
    Write-Error "Путь не найден: $Path"
    exit 2
}
$targetPath = $target.Path

# JVM is asked for its temp directory on the same drive as the scan root: in 1.0.7
# the platform syntax helper fails with "'other' has different root" when its own
# unpack directory and the sources live on different drives.
$scanRoot = if (Test-Path -Path $targetPath -PathType Container) {
    $targetPath
} else {
    Split-Path -Parent $targetPath
}
$scanDrive = [System.IO.Path]::GetPathRoot($scanRoot)
$sameDriveTemp = Join-Path $scanDrive 'Temp\bsl-ls'
try {
    New-Item -ItemType Directory -Force -Path $sameDriveTemp -ErrorAction Stop | Out-Null
} catch {
    $sameDriveTemp = $null
}

$environment = @{}
if ($sameDriveTemp) {
    $environment['TEMP'] = $sameDriveTemp
    $environment['TMP'] = $sameDriveTemp
}

if (-not $OutDir) {
    $OutDir = Join-Path $toolDir ('reports\' + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -Path $OutDir).Path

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
if ($sameDriveTemp) {
    Write-Host "Временный каталог: $sameDriveTemp" -ForegroundColor DarkGray
}

$savedTemp = $env:TEMP
$savedTmp = $env:TMP
try {
    foreach ($name in $environment.Keys) { Set-Item -Path "env:$name" -Value $environment[$name] }
    Push-Location -Path $scanRoot
    try {
        & $runtime @arguments
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
} finally {
    $env:TEMP = $savedTemp
    $env:TMP = $savedTmp
}

$jsonReport = Join-Path $OutDir 'bsl-json.json'
if (-not (Test-Path $jsonReport)) {
    Write-Error "Анализатор не создал отчёт ($jsonReport). Код возврата: $exitCode"
    exit 2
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

$failed = $false
foreach ($finding in $findings) {
    $level = if ($levels.ContainsKey($finding.Severity)) { $levels[$finding.Severity] } else { 0 }
    if ($threshold -gt 0 -and $level -ge $threshold) { $failed = $true; break }
}

if ($failed) { exit 1 }
exit 0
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
        $runtimeLine += "      Write-Error 'java не найдена в PATH, а установлен jar-режим. Переустановите инструменты без -Mode Jar.'`n"
        $runtimeLine += "      exit 2`n"
        $runtimeLine += "  }`n"
        $runtimeLine += "  `$runtime = `$java.Source`n"
        $runtimeLine += "  `$jar = '$RuntimePath'"
    }

    $launcher = $launcher.Replace('__MODE__', $modeLine).Replace('__RUNTIME__', $runtimeLine)

    # A quoted .exe path needs the call operator via a scriptblock-free array; the
    # jar mode prepends the JVM flags.
    if ($Mode -eq 'Jar') {
        $launcher = $launcher.Replace(
            '& $runtime @arguments',
            "& `$runtime '-XX:+IgnoreUnrecognizedVMOptions' '--sun-misc-unsafe-memory-access=allow' -jar `$jar @arguments")
    }

    Set-Content -Path $LauncherPath -Value $launcher -Encoding UTF8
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
    Set-Content -Path $path -Value ($payload | ConvertTo-Json) -Encoding UTF8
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

    Set-Content -Path $path -Value $sample -Encoding UTF8
    return $path
}

$resolvedToolDir = Resolve-ToolDir -Requested $ToolDir
Write-Step "Каталог инструментов: $resolvedToolDir"
New-Item -ItemType Directory -Force -Path $resolvedToolDir | Out-Null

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
Write-Host '    разбирается тестовый модуль sample\Module.bsl — ожидается 0 замечаний' -ForegroundColor DarkGray
& pwsh -NoProfile -File $launcherPath -Path $samplePath -Details
$selfTest = $LASTEXITCODE
Write-Host ''

if ($selfTest -eq 0) {
    Write-Host "Установка завершена (режим $resolvedMode): тестовый модуль разобран без замечаний." -ForegroundColor Green
} elseif ($selfTest -eq 1) {
    Write-Host "Установка завершена (режим $resolvedMode), но на тестовом модуле есть замечания." -ForegroundColor Yellow
    Write-Host 'Сам линтер работает: он запустился и построил отчёт.' -ForegroundColor Yellow
} else {
    Write-Error "Самопроверка провалилась (код $selfTest): линтер не запустился или не построил отчёт."
    exit 2
}

if ($resolvedMode -eq 'Standalone') {
    Write-Host ''
    Write-Host 'Важно: standalone-сборка не читает синтаксис-помощник платформы 1С.' -ForegroundColor Yellow
    Write-Host 'Синтаксис, стандарты, мёртвый код переменных, магические числа и длины строк она находит,' -ForegroundColor Yellow
    Write-Host 'но диагностика UnusedLocalMethod (невызываемые методы) не срабатывает.' -ForegroundColor Yellow
    Write-Host 'Если на машине появится Java 21+, переустановите с -Mode Jar, чтобы вернуть помощник.' -ForegroundColor Yellow
} else {
    Write-Host ''
    Write-Host "Режим jar использует java из PATH. Проверка при запуске обёртки." -ForegroundColor DarkGray
}

Write-Host ''
Write-Host "Запуск: pwsh -NoProfile -File '$launcherPath' -Path '<каталог или файл .bsl>' -Details" -ForegroundColor Green
exit 0
