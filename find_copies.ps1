<#
Ищет на диске лишние копии вида "IMG_0001 2.JPG", "IMG_0001 3.JPG".

Файл считается копией, только если выполнены все условия:
  1. имя заканчивается на пробел и число от 2 до 99;
  2. в той же папке есть оригинал: то же имя и расширение, но без этого числа;
  3. содержимое копии и оригинала полностью совпадает (размер и SHA-256).

Если имя совпало, а содержимое нет (прерванная загрузка или другое фото с тем
же номером), файл попадает в отчёт с пометкой "ПРОВЕРИТЬ" и не трогается.

Поиск (ничего не меняет на диске):
  powershell -ExecutionPolicy Bypass -File find_copies.ps1 E:

Убрать копии из готового отчёта в папку "_Копии на удаление" на том же диске:
  powershell -ExecutionPolicy Bypass -File find_copies.ps1 E: -Move kopii.csv

Сам скрипт ничего не удаляет: папку с копиями удаляет человек.

Файл должен храниться в UTF-8 с BOM, иначе Windows PowerShell 5.1 испортит
русские буквы.
#>
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Disk,
    [string]$Report = 'kopii.csv',
    [string]$Move
)

$ErrorActionPreference = 'Stop'
$HoldingDir = '_Копии на удаление'
$SkipDirs = @('$RECYCLE.BIN', 'System Volume Information', $HoldingDir)
$Exact = 'КОПИЯ'
$Check = 'ПРОВЕРИТЬ'
$Separator = [IO.Path]::DirectorySeparatorChar

function Get-FullPath([string]$Path) {
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Get-Key([string]$Name) {
    # Одинаковый вид для букв вроде "й", записанных на Mac и Windows по-разному.
    try { $Name.Normalize() } catch { $Name }
}

function Get-OriginalName([string]$Name) {
    # "IMG_0001 2.JPG" -> "IMG_0001.JPG"; $null, если в конце нет числа.
    $stem = [IO.Path]::GetFileNameWithoutExtension($Name)
    if ($stem -match '^(?<base>.*\S) ([2-9]|[1-9][0-9])$') {
        return $Matches['base'] + [IO.Path]::GetExtension($Name)
    }
    return $null
}

function Get-Sha256([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($stream)) }
    finally { $sha.Dispose(); $stream.Dispose() }
}

function Test-SameContent([string]$A, [string]$B) {
    if (([IO.FileInfo]$A).Length -ne ([IO.FileInfo]$B).Length) { return $false }
    return (Get-Sha256 $A) -eq (Get-Sha256 $B)
}

function Show-Problem($ErrorRecord) {
    Write-Host "  Не удалось обработать: $($ErrorRecord.Exception.Message)" -ForegroundColor Yellow
}

function Format-Size([long]$Bytes) { '{0:N1} МБ' -f ($Bytes / 1e6) }

function Find-Copies([string]$Root) {
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($Root)
    $found = 0
    while ($pending.Count -gt 0) {
        $folder = $pending.Pop()
        try {
            $subfolders = ([IO.DirectoryInfo]$folder).GetDirectories()
            $files = ([IO.DirectoryInfo]$folder).GetFiles()
        } catch { Show-Problem $_; continue }

        foreach ($sub in $subfolders) {
            $isLink = $sub.Attributes -band [IO.FileAttributes]::ReparsePoint
            if (-not $isLink -and -not $sub.Name.StartsWith('.') -and $SkipDirs -notcontains $sub.Name) {
                $pending.Push($sub.FullName)
            }
        }

        $byKey = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
        $visible = @($files | Where-Object { -not $_.Name.StartsWith('.') } | Sort-Object Name)
        foreach ($file in $visible) { $byKey[(Get-Key $file.Name)] = $file }

        foreach ($file in $visible) {
            $wanted = Get-OriginalName $file.Name
            if (-not $wanted -or -not $byKey.ContainsKey((Get-Key $wanted))) { continue }
            $original = $byKey[(Get-Key $wanted)]
            try { $same = Test-SameContent $file.FullName $original.FullName }
            catch { Show-Problem $_; continue }
            $found++
            Write-Progress -Activity 'Поиск копий' -Status "Найдено: $found" -CurrentOperation $file.FullName
            [pscustomobject]@{
                'Статус'           = $(if ($same) { $Exact } else { $Check })
                'Копия'            = $file.FullName.Substring($Root.Length)
                'Оригинал'         = $original.FullName.Substring($Root.Length)
                'Размер копии'     = $file.Length
                'Размер оригинала' = $original.Length
            }
        }
    }
    Write-Progress -Activity 'Поиск копий' -Completed
}

function Show-Group($Rows, [string]$Title) {
    $total = 0
    foreach ($row in $Rows) { $total += $row.'Размер копии' }
    Write-Host "`n${Title}: $($Rows.Count), $(Format-Size $total)"
    foreach ($row in $Rows) {
        Write-Host ("  {0}  ({1})  <-  {2}  ({3})" -f $row.'Копия', (Format-Size $row.'Размер копии'),
            $row.'Оригинал', (Format-Size $row.'Размер оригинала'))
    }
}

function Move-Copies([string]$Root, [string]$ListPath) {
    $rows = @(Import-Csv -LiteralPath $ListPath -Delimiter ';' -Encoding UTF8 | Where-Object { $_.'Статус' -eq $Exact })
    $holding = Join-Path $Root $HoldingDir
    $moved = 0
    $freed = 0
    # Сначала длинные имена: "A 2 2" проверяется, пока "A 2" ещё на месте.
    foreach ($row in ($rows | Sort-Object { $_.'Копия'.Length } -Descending)) {
        $copy = $row.'Копия'
        $source = $Root + $copy
        $target = $holding + $Separator + $copy
        try {
            # Диск мог измениться после отчёта, поэтому всё проверяется заново.
            $wanted = Get-OriginalName ([IO.Path]::GetFileName($source))
            $expected = if ($wanted) { [IO.Path]::GetDirectoryName($source).TrimEnd($Separator) + $Separator + $wanted }
            $original = $Root + $row.'Оригинал'
            $ok = $expected -and
                [string]::Equals((Get-Key $expected), (Get-Key $original), 'OrdinalIgnoreCase') -and
                [IO.File]::Exists($source) -and [IO.File]::Exists($original) -and
                (Test-SameContent $source $original)
            if (-not $ok) {
                Write-Host "  Пропущен, уже не точная копия: $copy" -ForegroundColor Yellow
                continue
            }
            if ([IO.File]::Exists($target)) {
                Write-Host "  Пропущен, такой файл уже перенесён раньше: $copy" -ForegroundColor Yellow
                continue
            }
            $size = ([IO.FileInfo]$source).Length
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            [IO.File]::Move($source, $target)
            $moved++
            $freed += $size
        } catch { Show-Problem $_ }
    }
    Write-Host "`nПеренесено: $moved из $($rows.Count), $(Format-Size $freed)"
    Write-Host "Папка: $holding"
    Write-Host 'Место освободится, когда вы удалите эту папку.'
}

# "E:" без черты означает в Windows текущую папку диска, а нужен весь диск.
if ($Disk -match '^[A-Za-z]:$') { $Disk += '\' }
if (-not (Test-Path -LiteralPath $Disk -PathType Container)) {
    Write-Host "Нет такого диска или папки: $Disk" -ForegroundColor Red
    exit 2
}
$root = (Get-FullPath $Disk).TrimEnd($Separator) + $Separator

if ($Move) {
    $listPath = Get-FullPath $Move
    if (-not [IO.File]::Exists($listPath)) {
        Write-Host "Нет такого списка: $listPath" -ForegroundColor Red
        exit 2
    }
    Move-Copies $root $listPath
    exit 0
}

$reportPath = Get-FullPath $Report
if (Test-Path -LiteralPath $reportPath) {
    Write-Host "Файл $reportPath уже есть. Удалите его или укажите другое имя: -Report kopii2.csv" -ForegroundColor Red
    exit 2
}
$rows = @(Find-Copies $root)
$rows | Export-Csv -LiteralPath $reportPath -Delimiter ';' -Encoding UTF8 -NoTypeInformation
Show-Group @($rows | Where-Object { $_.'Статус' -eq $Exact }) 'Точные копии, оригинал есть'
Show-Group @($rows | Where-Object { $_.'Статус' -eq $Check }) 'Имя совпало, содержимое разное: не трогаем, проверить вручную'
Write-Host "`nПолный список: $reportPath"
