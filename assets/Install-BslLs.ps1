<#
.SYNOPSIS
    Устанавливает BSL Language Server и обёртку Invoke-BslCheck.ps1.

.DESCRIPTION
    Скачивает релиз BSL Language Server с GitHub, распаковывает его в каталог
    инструментов, создаёт обёртку для запуска проверки, файл настроек
    .bsl-language-server.json и тестовый модуль для самопроверки.

    Скрипт идемпотентен: уже установленные компоненты переиспользуются.
    Сеть нужна только для скачивания релиза и только при первом запуске.
    Требуется JDK 11 или новее.

.PARAMETER ToolDir
    Каталог инструментов. По умолчанию — $env:DSH_1C_BSL_LINT_HOME,
    иначе <DSH_HOME или ~/.dsh>\tools\dsh-1c-bsl-lint.

.PARAMETER Version
    Версия BSL Language Server. По умолчанию 1.0.7. Ключ latest берёт
    последний релиз.

.PARAMETER Force
    Переустановить, даже если инструменты уже на месте.

.PARAMETER SkipJavaCheck
    Не проверять наличие java.

.EXAMPLE
    pwsh -NoProfile -File ./Install-BslLs.ps1
#>
[CmdletBinding()]
param(
    [string]$ToolDir,
    [string]$Version = '1.0.7',
    [switch]$Force,
    [switch]$SkipJavaCheck
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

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

function Assert-Java {
    param([switch]$Skip)

    if ($Skip) { return }
    $java = Get-Command java -ErrorAction SilentlyContinue
    if (-not $java) {
        throw 'java не найдена в PATH. Анализатору нужен JDK 11 или новее: установите JDK и повторите запуск.'
    }
    Write-Host "    java: $($java.Source)" -ForegroundColor DarkGray
}

function Get-RemoteText {
    param([string]$Uri)

    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.DefaultRequestHeaders.Add('User-Agent', 'dsh-1c-bsl-lint')
        $response = $client.GetStringAsync($Uri).GetAwaiter().GetResult()
        return $response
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
        $client.Timeout = [TimeSpan]::FromMinutes(5)

        $response = $client.GetAsync($Uri, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) {
            throw "HTTP $([int]$response.StatusCode) $($response.ReasonPhrase)"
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

function Test-BslLsJar {
    param([string]$Path)

    if (-not (Test-Path $Path)) { return $false }
    $file = Get-Item $Path
    if ($file.Length -lt 1MB) { return $false }

    # A ZIP begins with "PK". A truncated download keeps that magic but cannot be
    # opened, so the archive is actually enumerated rather than trusted by size.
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

function Get-BslLsRelease {
    param([string]$ToolDir, [string]$Version, [switch]$Force)

    $candidates = @(Get-ChildItem -Path $ToolDir -Filter 'bsl-language-server-*-exec.jar' -ErrorAction SilentlyContinue) |
        Select-Object -First 1
    if ($candidates -and -not $Force -and (Test-BslLsJar -Path $candidates.FullName)) {
        Write-Host "    используется готовый JAR: $($candidates.Name)" -ForegroundColor DarkGray
        return $candidates.FullName
    }

    $tag = if ($Version -eq 'latest') {
        $release = Get-RemoteText -Uri 'https://api.github.com/repos/1c-syntax/bsl-language-server/releases/latest' | ConvertFrom-Json
        $release.tag_name
    } else {
        "v$($Version.TrimStart('v'))"
    }

    $assetName = "bsl-language-server-$($tag.TrimStart('v'))-exec.jar"
    $url = "https://github.com/1c-syntax/bsl-language-server/releases/download/$tag/$assetName"
    $destination = Join-Path $ToolDir $assetName

    Write-Step "Скачивание $assetName"
    Get-RemoteFile -Uri $url -Destination $destination

    if (-not (Test-BslLsJar -Path $destination)) {
        if (Test-Path $destination) { Remove-Item -Path $destination -Force -ErrorAction SilentlyContinue }
        throw "Скачанный JAR повреждён или неполон: $url"
    }
    Write-Host "    JAR: $destination" -ForegroundColor DarkGray
    return $destination
}

function Write-Configuration {
    param([string]$ToolDir)

    $path = Join-Path $ToolDir '.bsl-language-server.json'
    if ((Test-Path $path) -and -not $script:ForceConfig) {
        Write-Host "    конфигурация уже есть: $path" -ForegroundColor DarkGray
        return $path
    }

    $configuration = [ordered]@{
        '$schema'                   = 'https://raw.githubusercontent.com/1c-syntax/bsl-language-server/master/src/main/resources/com/github/_1c_syntax/bsl/languageserver/configuration/schema.json'
        language                    = 'ru'
        diagnosticLanguage          = 'ru'
        sendErrors                  = 'never'
        ordinaryAppSupport          = $false
        minimumLSPDiagnosticLevel   = 'Hint'
        diagnostics                 = [ordered]@{}
        parameters                  = [ordered]@{
            LineLength                          = [ordered]@{ maxLineLength = 120 }
            MissingParameterDescription         = $true
            MissingVariablesDescription         = $true
            MissingReturnedValueDescription     = $true
            CyclomaticComplexity               = [ordered]@{ complexityThreshold = 20 }
            CognitiveComplexity                = [ordered]@{ complexityThreshold = 15 }
            MagicNumber                        = $true
            NestedTernaryOperator              = $true
            TimeoutsInExternalResources        = $true
            UsingHardcodeNetworkAddress        = $true
            UsingHardcodePath                  = $true
            UsingHardcodeSecretInformation     = $true
            UsingModalWindows                  = $true
            UsingObjectNotAvailableUnix        = $true
            UsingServiceTag                    = $true
            UnusedLocalMethod                  = 'delete'
            UnusedParameters                   = $true
            UnusedVariables                    = $true
            SelfAssign                         = $true
            SelfInsertion                      = $true
            IfElseDuplicatedCodeBlock          = $true
            IfElseDuplicatedCondition          = $true
            IfElseIfEndsWithElse               = $true
            TernaryOperatorMaxNestedLevel      = $true
        }
    }

    $json = $configuration | ConvertTo-Json -Depth 10
    Set-Content -Path $path -Value $json -Encoding UTF8
    Write-Host "    конфигурация: $path" -ForegroundColor DarkGray
    return $path
}

function Write-Launcher {
    param([string]$ToolDir, [string]$LauncherPath)

    $launcher = @'
<#
.SYNOPSIS
    Прогоняет BSL Language Server по каталогу исходников или одному файлу .bsl.

.DESCRIPTION
    Находит JAR и конфигурацию в каталоге инструментов, запускает `analyze`
    из каталога исходников (это обходит баг с путями на разных дисках в 1.0.7),
    складывает отчёты json и sarif в подкаталог reports и печатает сводку.

.PARAMETER Path
    Каталог с исходниками или файл .bsl.

.PARAMETER Details
    Печатать каждое замечание.

.PARAMETER Metrics
    Печатать метрики по файлам.

.PARAMETER FailOn
    Уровень, начиная с которого проверка считается проваленной: Error, Warning,
    Information, Hint или None. По умолчанию Warning.

.PARAMETER Reporters
    Набор репортеров через запятую. По умолчанию json,sarif.

.PARAMETER OutDir
    Каталог для отчётов. По умолчанию <каталог инструментов>\reports\<метка времени>.

.OUTPUTS
    Код возврата: 0 — чисто, 1 — есть замечания уровня FailOn и выше,
    2 — сбой запуска.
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

$toolDir = Split-Path -Parent $PSCommandPath
$jar = $null
foreach ($candidate in @(Get-ChildItem -Path $toolDir -Filter 'bsl-language-server-*-exec.jar' -ErrorAction SilentlyContinue)) {
    try {
        $stream = [System.IO.File]::OpenRead($candidate.FullName)
        $archive = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Read)
        $entryCount = $archive.Entries.Count
        $archive.Dispose()
        $stream.Dispose()
        if ($entryCount -gt 0) { $jar = $candidate; break }
    } catch {
        if ($stream) { $stream.Dispose() }
        continue
    }
}
if (-not $jar) {
    Write-Error "Рабочий JAR не найден в $toolDir. Запусти Install-BslLs.ps1."
    exit 2
}

$configuration = Join-Path $toolDir '.bsl-language-server.json'
if (-not (Test-Path $configuration)) {
    Write-Error "Конфигурация не найдена: $configuration"
    exit 2
}

$java = Get-Command java -ErrorAction SilentlyContinue
if (-not $java) {
    Write-Error 'java не найдена в PATH. Нужен JDK 11 или новее.'
    exit 2
}

$target = (Resolve-Path -Path $Path -ErrorAction SilentlyContinue)
if (-not $target) {
    Write-Error "Путь не найден: $Path"
    exit 2
}
$targetPath = $target.Path

# Каталог сканирования и рабочий каталог процесса должны лежать на одном диске:
# в 1.0.7 `analyze` падает с "'other' has different root" и не создаёт отчёт.
$scanRoot = if (Test-Path -Path $targetPath -PathType Container) {
    $targetPath
} else {
    Split-Path -Parent $targetPath
}

if (-not $OutDir) {
    $OutDir = Join-Path $toolDir ('reports\' + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -Path $OutDir).Path

$reporterArguments = @()
foreach ($reporter in ($Reporters -split ',' | Where-Object { $_.Trim() })) {
    $reporterArguments += @('-r', $reporter.Trim())
}

Write-Host "BSL LS: $($jar.Name)" -ForegroundColor DarkGray
Write-Host "Сканируется: $scanRoot" -ForegroundColor DarkGray

Push-Location -Path $scanRoot
try {
    # --sun-misc-unsafe-memory-access=allow silences the JDK 24+ deprecation
    # warning ehcache prints via sun.misc.Unsafe on every run.
    & $java.Source '-XX:+IgnoreUnrecognizedVMOptions' '--sun-misc-unsafe-memory-access=allow' -jar $jar.FullName analyze -s $scanRoot -o $OutDir -c $configuration -q @reporterArguments
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
}

$jsonReport = Join-Path $OutDir 'bsl-json.json'
if (-not (Test-Path $jsonReport)) {
    Write-Error "Анализатор не создал отчёт ($jsonReport). Код возврата java: $exitCode"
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

$total = $counts.Values | Measure-Object -Sum | Select-Object -ExpandProperty Sum
Write-Host ''
Write-Host "Замечаний: $total  (Error $($counts.Error), Warning $($counts.Warning), Information $($counts.Information), Hint $($counts.Hint))"

# The analyzer reports a file URI, and a source tree on another drive has no
# path relative to the scan root, so each path is rendered defensively.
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
    if ($level -ge $threshold -and $threshold -gt 0) { $failed = $true; break }
}

if ($failed) { exit 1 }
exit 0
'@

    Set-Content -Path $LauncherPath -Value $launcher -Encoding UTF8
    Write-Host "    обёртка: $LauncherPath" -ForegroundColor DarkGray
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

$script:ForceConfig = $Force

$resolvedToolDir = Resolve-ToolDir -Requested $ToolDir
Write-Step "Каталог инструментов: $resolvedToolDir"
New-Item -ItemType Directory -Force -Path $resolvedToolDir | Out-Null

Assert-Java -Skip:$SkipJavaCheck
$null = Get-BslLsRelease -ToolDir $resolvedToolDir -Version $Version -Force:$Force
$null = Write-Configuration -ToolDir $resolvedToolDir

$launcherPath = Join-Path $resolvedToolDir 'Invoke-BslCheck.ps1'
Write-Launcher -ToolDir $resolvedToolDir -LauncherPath $launcherPath
$samplePath = Write-SampleModule -ToolDir $resolvedToolDir

Write-Step 'Самопроверка'
Write-Host '    разбирается тестовый модуль sample\Module.bsl — ожидается 0 замечаний' -ForegroundColor DarkGray
& pwsh -NoProfile -File $launcherPath -Path $samplePath -Details
$selfTest = $LASTEXITCODE
Write-Host ''

if ($selfTest -eq 0) {
    Write-Host 'Установка завершена: линтер разобрал тестовый модуль без замечаний.' -ForegroundColor Green
    Write-Host "Запуск: pwsh -NoProfile -File '$launcherPath' -Path '<каталог или файл .bsl>' -Details" -ForegroundColor Green
    exit 0
}

if ($selfTest -eq 1) {
    Write-Host 'Установка завершена, но на тестовом модуле есть замечания (см. вывод выше).' -ForegroundColor Yellow
    Write-Host 'Сам линтер работает: он запустился и построил отчёт. Проверьте вывод на неожиданные ошибки.' -ForegroundColor Yellow
    Write-Host "Запуск: pwsh -NoProfile -File '$launcherPath' -Path '<каталог или файл .bsl>' -Details" -ForegroundColor Yellow
    exit 0
}

Write-Error "Самопроверка провалилась (код $selfTest): линтер не смог разобрать тестовый модуль."
exit 2
