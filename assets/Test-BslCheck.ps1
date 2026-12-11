<#
.SYNOPSIS
    Проверяет, что установленная обёртка линтера работает полноценно.

.DESCRIPTION
    Прогоняет эталонный модуль через Invoke-BslCheck.ps1 и проверяет то, что
    нельзя увидеть по одному «Замечаний: 0»:

    * анализ непустой — заведомые нарушения действительно найдены;
    * контексты платформы 1С загружены, иначе часть диагностик не выполнялась;
    * диагностика UnusedLocalMethod (невызываемая приватная функция) найдена;
    * коды возврата соответствуют ожидаемым: 0 на чистом модуле, 1 на модуле
      с замечаниями, 2 на неверном пути.

    Зачем отдельный скрипт: дефект с потерей контекстов жил незамеченным именно
    потому, что каждый прогон заканчивался «успешно» — отчёт есть, код 0.

.PARAMETER ToolDir
    Каталог инструментов. По умолчанию — $env:DSH_1C_BSL_LINT_HOME,
    иначе <DSH_HOME или ~/.dsh>\tools\dsh-1c-bsl-lint.

.PARAMETER KeepArtifacts
    Не удалять временный каталог с эталонными модулями.

.PARAMETER SkipTempFailureTest
    Пропустить проверку неполного анализа: она временно снимает право записи
    с временного каталога, что требует прав на изменение ACL.

.EXAMPLE
    # Windows PowerShell 5.1 (встроен в Windows)
    powershell -NoProfile -ExecutionPolicy Bypass -File ./Test-BslCheck.ps1

.EXAMPLE
    # PowerShell 7, если установлен
    pwsh -NoProfile -File ./Test-BslCheck.ps1
#>
[CmdletBinding()]
param(
    [string]$ToolDir,
    [switch]$KeepArtifacts,
    [switch]$SkipTempFailureTest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:Failures = 0
$script:Checks = 0

function Write-Check {
    param([string]$Name, [bool]$Passed, [string]$Detail)

    $script:Checks++
    if ($Passed) {
        Write-Host ("  OK   {0}" -f $Name) -ForegroundColor Green
    } else {
        $script:Failures++
        Write-Host ("  FAIL {0}" -f $Name) -ForegroundColor Red
    }
    if ($Detail) { Write-Host ("       {0}" -f $Detail) -ForegroundColor DarkGray }
}

function Resolve-ToolDir {
    param([string]$Requested)

    if ($Requested) { return [System.IO.Path]::GetFullPath($Requested) }
    if ($env:DSH_1C_BSL_LINT_HOME) { return [System.IO.Path]::GetFullPath($env:DSH_1C_BSL_LINT_HOME) }
    $root = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }
    return [System.IO.Path]::GetFullPath((Join-Path $root 'tools\dsh-1c-bsl-lint'))
}

function Get-ReportCodes {
    param([string]$OutDir)

    $path = Join-Path $OutDir 'bsl-json.json'
    $codes = @()
    if (-not (Test-Path $path)) { return $codes }
    $report = Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($fileInfo in $report.fileinfos) {
        if (-not $fileInfo.diagnostics) { continue }
        foreach ($diagnostic in $fileInfo.diagnostics) {
            $codes += [string]$diagnostic.code
        }
    }
    return $codes
}

$resolvedToolDir = Resolve-ToolDir -Requested $ToolDir
$launcher = Join-Path $resolvedToolDir 'Invoke-BslCheck.ps1'

Write-Host ''
Write-Host "Проверка обёртки: $launcher" -ForegroundColor Cyan
Write-Host ''

if (-not (Test-Path $launcher)) {
    Write-Error "Обёртка не найдена: $launcher. Сначала запустите Install-BslLs.ps1."
    exit 2
}

$work = Join-Path $resolvedToolDir 'selftest'
if (Test-Path $work) { Remove-Item $work -Recurse -Force }
New-Item -ItemType Directory -Force -Path $work | Out-Null

# A module with deliberate violations, one of which needs the platform syntax
# helper: `НевызываемаяФункция` is private and never called.
$dirtyModule = @'
// Эталонный модуль с заведомыми нарушениями.

Функция ВычислитьСкидку(Сумма)
	Путь = "C:\Temp\Данные\Файл.txt";
	Скидка = 0;
	Если Сумма > 1000 Тогда
		Скидка = Сумма * 0.5;
	КонецЕсли;
	Возврат Скидка;
КонецФункции

Функция НевызываемаяФункция()
	Возврат 1;
КонецФункции
'@

$cleanModule = @'
// Эталонный модуль без нарушений.

// Складывает два числа.
//
// Параметры:
//  Слагаемое1 - Число - первое слагаемое.
//  Слагаемое2 - Число - второе слагаемое.
//
// Возвращаемое значение:
//  Число - сумма.
//
Функция СложитьЭталон(Слагаемое1, Слагаемое2) Экспорт
	Возврат Слагаемое1 + Слагаемое2;
КонецФункции
'@

# Each module goes in its own directory: the launcher scans the whole directory
# of a file, so two modules in one folder would be analyzed together.
$dirtyDir = Join-Path $work 'dirty-src'
$cleanDir = Join-Path $work 'clean-src'
New-Item -ItemType Directory -Force -Path $dirtyDir, $cleanDir | Out-Null
$dirtyFile = Join-Path $dirtyDir 'Module.bsl'
$cleanFile = Join-Path $cleanDir 'Clean.bsl'
Set-Content -Path $dirtyFile -Value $dirtyModule -Encoding UTF8
Set-Content -Path $cleanFile -Value $cleanModule -Encoding UTF8

# The launcher reports its outcome on the success stream as a single line:
# `BSLCHECK code=... reason=... findings=... contexts=... complete=... report=...`.
function Invoke-Launcher {
    param([string]$Path, [string]$OutDir, [string]$FailOn, [string]$Reporters)

    $arguments = @{ Path = $Path; OutDir = $OutDir }
    if ($FailOn) { $arguments['FailOn'] = $FailOn }
    if ($Reporters) { $arguments['Reporters'] = $Reporters }
    $output = & $launcher @arguments 2>&1
    $code = $LASTEXITCODE
    $summary = $null
    foreach ($line in $output) {
        $text = [string]$line
        Write-Host "    $text" -ForegroundColor DarkGray
        $match = [regex]::Match($text, '^BSLCHECK code=(\d+) reason=(\S+) findings=(\d+) contexts=(\d+) complete=(true|false) report=(.*)$')
        if ($match.Success) {
            $summary = @{
                Code = [int]$match.Groups[1].Value
                Reason = $match.Groups[2].Value
                Findings = [int]$match.Groups[3].Value
                Contexts = [int]$match.Groups[4].Value
                Complete = $match.Groups[5].Value -eq 'true'
                Report = $match.Groups[6].Value
            }
        }
    }
    return @{ ExitCode = $code; Summary = $summary }
}

Write-Host 'Прогон на модуле с нарушениями:' -ForegroundColor Cyan
$dirtyRun = Invoke-Launcher -Path $dirtyFile -OutDir (Join-Path $work 'dirty-out') -FailOn 'None'
$dirtyCode = $dirtyRun.ExitCode
$dirtySummary = $dirtyRun.Summary
$dirtyCodes = @(Get-ReportCodes -OutDir (Join-Path $work 'dirty-out'))

Write-Host ''
Write-Host 'Результат:' -ForegroundColor Cyan

Write-Check -Name 'сводка разобрана' -Passed ($null -ne $dirtySummary) `
    -Detail $(if ($dirtySummary) { 'строка BSLCHECK найдена' } else { 'строка BSLCHECK отсутствует — обёртка не сообщила результат машинно' })

Write-Check -Name 'код возврата на модуле с нарушениями' -Passed ($dirtyCode -eq 0 -or $dirtyCode -eq 1 -or $dirtyCode -eq 3) `
    -Detail "получен $dirtyCode (ожидался 0, 1 или 3; 2 означал бы сбой запуска)"

Write-Check -Name 'отчёт построен' -Passed ($dirtyCodes.Count -gt 0) `
    -Detail "замечаний в отчёте: $($dirtyCodes.Count)"

$contextsOk = $null -ne $dirtySummary -and $dirtySummary.Contexts -gt 0
Write-Check -Name 'контексты платформы 1С загружены' -Passed $contextsOk `
    -Detail $(if ($contextsOk) { "загружено $($dirtySummary.Contexts)" } else { 'контексты не загрузились — анализ неполный' })

$unusedOk = $dirtyCodes -contains 'UnusedLocalMethod'
Write-Check -Name 'диагностика UnusedLocalMethod найдена' -Passed $unusedOk `
    -Detail $(if ($unusedOk) { 'невызываемая приватная функция обнаружена' } else { 'НЕ найдена: вероятно, контексты платформы не загрузились' })

$completeOk = $null -ne $dirtySummary -and $dirtySummary.Complete
Write-Check -Name 'анализ признан полным' -Passed $completeOk `
    -Detail $(if ($completeOk) { '' } else { 'обёртка сообщила о неполном анализе' })

Write-Host ''
Write-Host 'Прогон на чистом модуле:' -ForegroundColor Cyan
$cleanRun = Invoke-Launcher -Path $cleanFile -OutDir (Join-Path $work 'clean-out')
$cleanCode = $cleanRun.ExitCode
$cleanCodes = @(Get-ReportCodes -OutDir (Join-Path $work 'clean-out'))

Write-Host ''
Write-Host 'Результат:' -ForegroundColor Cyan
Write-Check -Name 'код возврата 0 на чистом модуле' -Passed ($cleanCode -eq 0) `
    -Detail "получен $cleanCode; замечаний: $($cleanCodes.Count)$(if ($cleanCodes.Count -gt 0) { ' (' + ($cleanCodes -join ', ') + ')' } else { '' })"

Write-Host ''
Write-Host 'Прогон на несуществующем пути:' -ForegroundColor Cyan
$missingRun = Invoke-Launcher -Path (Join-Path $work 'НетТакогоФайла.bsl') -OutDir (Join-Path $work 'missing')
$missingCode = $missingRun.ExitCode
Write-Host ''
Write-Check -Name 'код возврата 2 на неверном пути' -Passed ($missingCode -eq 2) `
    -Detail "получен $missingCode"
Write-Check -Name 'причина сбоя названа машинно' -Passed ($null -ne $missingRun.Summary -and $missingRun.Summary.Reason -eq 'path') `
    -Detail $(if ($missingRun.Summary) { "reason=$($missingRun.Summary.Reason)" } else { 'строка BSLCHECK отсутствует' })

# The analyzer does not create its report directory; a missing -OutDir used to
# fail deep inside the JVM with an opaque JacksonIOException.
Write-Host ''
Write-Host 'Прогон с несуществующим -OutDir (каталог должен создаться сам):' -ForegroundColor Cyan
$nestedOut = Join-Path $work ('deep' + [System.IO.Path]::DirectorySeparatorChar + 'nested' + [System.IO.Path]::DirectorySeparatorChar + 'out')
$nestedRun = Invoke-Launcher -Path $cleanFile -OutDir $nestedOut
Write-Host ''
Write-Check -Name 'каталог отчёта создан автоматически' -Passed ($nestedRun.ExitCode -eq 0) `
    -Detail "код $($nestedRun.ExitCode); ожидался 0"

# `-Reporters` takes a comma-separated value; unquoted, PowerShell 7 refuses the
# argument instead of splitting it.
Write-Host ''
Write-Host 'Прогон с -Reporters в кавычках:' -ForegroundColor Cyan
$reportersRun = Invoke-Launcher -Path $cleanFile -OutDir (Join-Path $work 'reporters-out') -Reporters 'json,sarif'
Write-Host ''
Write-Check -Name '-Reporters ''json,sarif'' принимается' -Passed ($reportersRun.ExitCode -eq 0) `
    -Detail "код $($reportersRun.ExitCode); ожидался 0"
$sarifPresent = Test-Path (Join-Path $work 'reporters-out\bsl-ls.sarif')
Write-Check -Name 'sarif-отчёт создан' -Passed $sarifPresent `
    -Detail $(if ($sarifPresent) { 'bsl-ls.sarif на месте' } else { 'bsl-ls.sarif не найден' })

# Context loss is the failure this suite exists for: it is invisible in
# "Замечаний: N" and silently drops the platform-aware diagnostics.
if (-not $SkipTempFailureTest) {
    Write-Host ''
    Write-Host 'Прогон с недоступным временным каталогом (ожидается код 3):' -ForegroundColor Cyan
    Write-Host '    снимаю право записи с временного каталога на время проверки' -ForegroundColor DarkGray

    function Set-TempWriteDenied {
        param([string]$Path, [bool]$Deny)

        $acl = Get-Acl $Path
        if ($Deny) {
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $env:USERNAME, 'Write', 'ContainerInherit,ObjectInherit', 'None', 'Deny')
            $acl.AddAccessRule($rule)
        } else {
            $existing = $acl.Access | Where-Object { $_.AccessControlType -eq 'Deny' -and $_.IdentityReference -like "*$env:USERNAME*" }
            foreach ($entry in @($existing)) { $acl.RemoveAccessRule($entry) | Out-Null }
        }
        Set-Acl -Path $Path -AclObject $acl
    }

    $tempTarget = if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }
    $applied = $false
    try {
        Set-TempWriteDenied -Path $tempTarget -Deny $true
        $applied = $true
    } catch {
        Write-Host "    не удалось изменить ACL: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    if ($applied) {
        try {
            $brokenRun = Invoke-Launcher -Path $dirtyFile -OutDir (Join-Path $work 'noctx-out') -FailOn 'None'
            Write-Host ''
            Write-Check -Name 'код 3 при потере контекстов' -Passed ($brokenRun.ExitCode -eq 3) `
                -Detail "получен $($brokenRun.ExitCode); ожидался 3"
            $reasonOk = $null -ne $brokenRun.Summary -and $brokenRun.Summary.Reason -eq 'contexts'
            Write-Check -Name 'причина неполного анализа названа' -Passed $reasonOk `
                -Detail $(if ($brokenRun.Summary) { "reason=$($brokenRun.Summary.Reason) contexts=$($brokenRun.Summary.Contexts) complete=$($brokenRun.Summary.Complete)" } else { 'строка BSLCHECK отсутствует' })
            Write-Check -Name 'код 3 не маскируется кодом 1' -Passed ($brokenRun.ExitCode -ne 1) `
                -Detail $(if ($brokenRun.ExitCode -eq 1) { 'вернулся 1 — неполнота потерялась' } else { 'приоритет кода 3 соблюдён' })
        } finally {
            Set-TempWriteDenied -Path $tempTarget -Deny $false
            Write-Host '    право записи восстановлено' -ForegroundColor DarkGray
        }
    } else {
        Write-Check -Name 'проверка потери контекстов' -Passed $false `
            -Detail 'пропущена: нет прав на изменение ACL временного каталога'
    }
}

if (-not $KeepArtifacts) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ''
if ($script:Failures -eq 0) {
    Write-Host "Все проверки пройдены ($($script:Checks) из $($script:Checks))." -ForegroundColor Green
    exit 0
}

Write-Host "Провалено проверок: $($script:Failures) из $($script:Checks)." -ForegroundColor Red
exit 1
