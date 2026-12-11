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

.EXAMPLE
    pwsh -NoProfile -File ./Test-BslCheck.ps1
#>
[CmdletBinding()]
param(
    [string]$ToolDir,
    [switch]$KeepArtifacts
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
# `BSLCHECK code=... findings=... contexts=... complete=... report=...`.
function Invoke-Launcher {
    param([string]$Path, [string]$OutDir, [string]$FailOn)

    $arguments = @{ Path = $Path; OutDir = $OutDir }
    if ($FailOn) { $arguments['FailOn'] = $FailOn }
    $output = & $launcher @arguments 2>&1
    $code = $LASTEXITCODE
    $summary = $null
    foreach ($line in $output) {
        $text = [string]$line
        Write-Host "    $text" -ForegroundColor DarkGray
        $match = [regex]::Match($text, '^BSLCHECK code=(\d+) findings=(\d+) contexts=(\d+) complete=(true|false) report=(.+)$')
        if ($match.Success) {
            $summary = @{
                Code = [int]$match.Groups[1].Value
                Findings = [int]$match.Groups[2].Value
                Contexts = [int]$match.Groups[3].Value
                Complete = $match.Groups[4].Value -eq 'true'
                Report = $match.Groups[5].Value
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
& $launcher -Path (Join-Path $work 'НетТакогоФайла.bsl') -OutDir (Join-Path $work 'missing') 2>&1 |
    ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
$missingCode = $LASTEXITCODE
Write-Host ''
Write-Check -Name 'код возврата 2 на неверном пути' -Passed ($missingCode -eq 2) `
    -Detail "получен $missingCode"

if (-not $KeepArtifacts) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ''
if ($script:Failures -eq 0) {
    Write-Host "Все проверки пройдены ($($script:Checks) из $($script:Checks))." -ForegroundColor Green
    exit 0
}

Write-Host "Провалено проверок: $($script:Failures) из $($script:Checks)." -ForegroundColor Red
exit 1
