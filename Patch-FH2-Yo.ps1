param(
    [Parameter(Position = 0)]
    [string]$InputZip,
    [Parameter(Position = 1)]
    [string]$GameRoot
)

$ErrorActionPreference = "Stop"

function Read-U32LE {
    param([byte[]]$Bytes, [long]$Offset)
    if ($Offset -lt 0 -or ($Offset + 4) -gt $Bytes.Length) {
        throw "Чтение за пределами файла (offset 0x$('{0:X}' -f $Offset))."
    }
    return [BitConverter]::ToUInt32($Bytes, [int]$Offset)
}

function Write-U32LE {
    param([byte[]]$Bytes, [long]$Offset, [uint32]$Value)
    if ($Offset -lt 0 -or ($Offset + 4) -gt $Bytes.Length) {
        throw "Запись за пределами файла (offset 0x$('{0:X}' -f $Offset))."
    }
    $v = [BitConverter]::GetBytes([uint32]$Value)
    [Array]::Copy($v, 0, $Bytes, [int]$Offset, 4)
}

function Parse-Vfont {
    param([byte[]]$Bytes, [string]$Name)

    if ($Bytes.Length -lt 0xC4) { throw "${Name}: файл слишком короткий." }

    $glyphCount = Read-U32LE $Bytes 0x80
    $kernCount  = Read-U32LE $Bytes 0x8C
    if ($glyphCount -lt 1 -or $glyphCount -gt 10000) { throw "${Name}: подозрительный GlyphCount=$glyphCount." }
    if ($kernCount -gt 100000) { throw "${Name}: подозрительный KernCount=$kernCount." }

    $glyphStart = [long]0xC0
    $glyphEnd = $glyphStart + ([long]$glyphCount * 28)
    $kernEnd = $glyphEnd + ([long]$kernCount * 12)
    if ($kernEnd + 4 -gt $Bytes.Length) { throw "${Name}: таблицы выходят за пределы файла." }

    $glyphOffsets = @{}
    $glyphCodes = New-Object 'System.Collections.Generic.List[uint32]'
    for ($i = 0; $i -lt $glyphCount; $i++) {
        $off = $glyphStart + ([long]$i * 28)
        $cp = Read-U32LE $Bytes $off
        if ($glyphOffsets.ContainsKey([string]$cp)) { throw "${Name}: повтор Unicode U+$('{0:X4}' -f $cp) в таблице глифов." }
        $glyphOffsets[[string]$cp] = $off
        $glyphCodes.Add([uint32]$cp)
    }

    $kernOffset = $glyphEnd
    $geomCount = Read-U32LE $Bytes $kernEnd
    if ($geomCount -ne $glyphCount) {
        throw "${Name}: GeometryCount ($geomCount) не совпадает с GlyphCount ($glyphCount)."
    }

    $pos = [long]($kernEnd + 4)
    $geometryOffsets = @{}
    $geometryCodes = New-Object 'System.Collections.Generic.List[uint32]'
    for ($i = 0; $i -lt $geomCount; $i++) {
        if ($pos + 12 -gt $Bytes.Length) { throw "${Name}: обрезанная запись геометрии." }
        $cp = Read-U32LE $Bytes $pos
        $vertexCount = Read-U32LE $Bytes ($pos + 4)
        $indexCount = Read-U32LE $Bytes ($pos + 8)
        if ($vertexCount -gt 1000000 -or $indexCount -gt 3000000) {
            throw "${Name}: подозрительные размеры геометрии U+$('{0:X4}' -f $cp)."
        }
        if ($geometryOffsets.ContainsKey([string]$cp)) { throw "${Name}: повтор U+$('{0:X4}' -f $cp) в геометрии." }

        $geometryOffsets[[string]$cp] = $pos
        $geometryCodes.Add([uint32]$cp)
        $pos += 12 + ([long]$vertexCount * 8) + ([long]$indexCount * 2)
        if ($pos -gt $Bytes.Length) { throw "${Name}: геометрия выходит за пределы файла." }
    }

    if ($pos -ne $Bytes.Length) {
        throw "${Name}: проверка EOF не пройдена (разобрано $pos байт из $($Bytes.Length))."
    }

    foreach ($cp in $glyphCodes) {
        if (-not $geometryOffsets.ContainsKey([string]$cp)) {
            throw "${Name}: для U+$('{0:X4}' -f $cp) нет записи геометрии."
        }
    }

    $kernRefs = New-Object 'System.Collections.Generic.HashSet[uint32]'
    for ($i = 0; $i -lt $kernCount; $i++) {
        $off = $kernOffset + ([long]$i * 12)
        [void]$kernRefs.Add((Read-U32LE $Bytes $off))
        [void]$kernRefs.Add((Read-U32LE $Bytes ($off + 4)))
    }

    return @{
        GlyphCount = [uint32]$glyphCount
        KernCount = [uint32]$kernCount
        GlyphOffsets = $glyphOffsets
        GeometryOffsets = $geometryOffsets
        GlyphCodes = $glyphCodes
        GeometryCodes = $geometryCodes
        KerningReferences = $kernRefs
    }
}

function Assert-SortedUnique {
    param($Codes, [string]$Name, [string]$TableName)
    for ($i = 1; $i -lt $Codes.Count; $i++) {
        if ($Codes[$i] -le $Codes[$i - 1]) {
            throw "${Name}: таблица $TableName после изменения не отсортирована или содержит дубликаты."
        }
    }
}

function Patch-Vfont {
    param([byte[]]$Original, [string]$Name)

    $info = Parse-Vfont $Original $Name
    $bytes = [byte[]]$Original.Clone()

    $mapping = @(
        @{ Old = [uint32]0x0401; New = [uint32]0x0402 },
        @{ Old = [uint32]0x0451; New = [uint32]0x0452 }
    )

    foreach ($m in $mapping) {
        $oldKey = [string]$m.Old
        $newKey = [string]$m.New

        if (-not $info.GlyphOffsets.ContainsKey($oldKey) -or
            -not $info.GeometryOffsets.ContainsKey($oldKey)) {
            throw "${Name}: не найдена пара записей U+$('{0:X4}' -f $m.Old). Файл не изменён."
        }
        if ($info.GlyphOffsets.ContainsKey($newKey) -or
            $info.GeometryOffsets.ContainsKey($newKey)) {
            throw "${Name}: целевой код U+$('{0:X4}' -f $m.New) уже занят."
        }
        if ($info.KerningReferences.Contains($m.Old)) {
            throw "${Name}: таблица кернинга ссылается на U+$('{0:X4}' -f $m.Old); правка отменена."
        }

        Write-U32LE $bytes $info.GlyphOffsets[$oldKey] $m.New
        Write-U32LE $bytes $info.GeometryOffsets[$oldKey] $m.New
    }

    $after = Parse-Vfont $bytes $Name
    Assert-SortedUnique $after.GlyphCodes $Name "глифов"
    Assert-SortedUnique $after.GeometryCodes $Name "геометрии"

    foreach ($m in $mapping) {
        if ($after.GlyphOffsets.ContainsKey([string]$m.Old) -or
            $after.GeometryOffsets.ContainsKey([string]$m.Old) -or
            -not $after.GlyphOffsets.ContainsKey([string]$m.New) -or
            -not $after.GeometryOffsets.ContainsKey([string]$m.New)) {
            throw "${Name}: итоговая проверка U+$('{0:X4}' -f $m.Old) -> U+$('{0:X4}' -f $m.New) не пройдена."
        }
    }
    if ($after.GlyphCount -ne $info.GlyphCount -or $after.KernCount -ne $info.KernCount) {
        throw "${Name}: изменились счётчики таблиц."
    }
    return ,$bytes
}

try {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    if ([string]::IsNullOrWhiteSpace($InputZip)) {
        $InputZip = Read-Host "Перетащите сюда оригинальный Fonts.zip и нажмите Enter"
        $InputZip = $InputZip.Trim('"')
    }
    $InputZip = [IO.Path]::GetFullPath($InputZip)
    if (-not (Test-Path -LiteralPath $InputZip -PathType Leaf)) { throw "Файл не найден: $InputZip" }
    if ([IO.Path]::GetFileName($InputZip) -ne "Fonts.zip") { throw "Ожидается оригинальный файл с именем Fonts.zip." }

    if ([string]::IsNullOrWhiteSpace($GameRoot)) {
        # Typical original location: <game>\Mount\media\ui\Fonts.zip
        $uiDir = Split-Path -Parent $InputZip
        $mediaDir = Split-Path -Parent $uiDir
        $mountDir = Split-Path -Parent $mediaDir
        $candidateRoot = Split-Path -Parent $mountDir

        if ((Split-Path -Leaf $uiDir) -ieq "ui" -and
            (Split-Path -Leaf $mediaDir) -ieq "media" -and
            (Split-Path -Leaf $mountDir) -ieq "Mount") {
            $GameRoot = $candidateRoot
        }
        else {
            $GameRoot = Read-Host "Укажите корневую папку игры (папку, внутри которой находится Mount)"
            $GameRoot = $GameRoot.Trim('"')
        }
    }

    $GameRoot = [IO.Path]::GetFullPath($GameRoot)
    if (-not (Test-Path -LiteralPath (Join-Path $GameRoot "Mount") -PathType Container)) {
        throw "В указанной папке не найдена подпапка Mount: $GameRoot"
    }

    $required = @("Anthem_A.vfont", "Anthem_B.vfont", "Anthem_C.vfont", "Anthem_D.vfont", "verdana.vfont")
    $patchedNames = @("Anthem_A.vfont", "Anthem_B.vfont", "Anthem_C.vfont", "Anthem_D.vfont")
    $results = @{}

    $inputStream = [IO.File]::OpenRead($InputZip)
    try {
        $archive = [IO.Compression.ZipArchive]::new($inputStream, [IO.Compression.ZipArchiveMode]::Read, $false)
        try {
            $entryMap = @{}
            foreach ($entry in $archive.Entries) {
                if ($entryMap.ContainsKey($entry.FullName)) { throw "В ZIP повторяется имя записи: $($entry.FullName)" }
                $entryMap[$entry.FullName] = $entry
            }
            foreach ($name in $required) {
                if (-not $entryMap.ContainsKey($name)) { throw "В архиве не найден $name. Выбран не тот Fonts.zip?" }
            }

            # Validate original fallback font; it is deliberately not copied to the override folder.
            $vStream = $entryMap["verdana.vfont"].Open()
            try {
                $vMem = New-Object IO.MemoryStream
                $vStream.CopyTo($vMem)
                $vInfo = Parse-Vfont ($vMem.ToArray()) "verdana.vfont"
                foreach ($cp in @([uint32]0x0401, [uint32]0x0451)) {
                    if (-not $vInfo.GlyphOffsets.ContainsKey([string]$cp) -or
                        -not $vInfo.GeometryOffsets.ContainsKey([string]$cp)) {
                        throw "В verdana.vfont отсутствует U+$('{0:X4}' -f $cp)."
                    }
                }
            }
            finally {
                $vStream.Dispose()
                if ($vMem) { $vMem.Dispose() }
            }

            foreach ($name in $patchedNames) {
                $stream = $entryMap[$name].Open()
                try {
                    $mem = New-Object IO.MemoryStream
                    $stream.CopyTo($mem)
                    $results[$name] = Patch-Vfont ($mem.ToArray()) $name
                }
                finally {
                    $stream.Dispose()
                    if ($mem) { $mem.Dispose() }
                }
            }
        }
        finally { $archive.Dispose() }
    }
    finally { $inputStream.Dispose() }

    $targetDir = Join-Path $GameRoot "Mount\mediaoverride\ui\Fonts"
    if (-not (Test-Path -LiteralPath $targetDir -PathType Container)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }

    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    foreach ($name in $patchedNames) {
        $target = Join-Path $targetDir $name
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            $backup = "$target.backup-$timestamp"
            Copy-Item -LiteralPath $target -Destination $backup
            Write-Host "Резервная копия существующего override: $backup" -ForegroundColor Yellow
        }
    }

    foreach ($name in $patchedNames) {
        $target = Join-Path $targetDir $name
        [IO.File]::WriteAllBytes($target, [byte[]]$results[$name])
        Write-Host "Создан: $target" -ForegroundColor Green
    }

    Write-Host ""
    Write-Host "ГОТОВО!" -ForegroundColor Green
    Write-Host "Исправленные Anthem-файлы установлены в mediaoverride."
    Write-Host "Исходный Fonts.zip и игровые архивы не изменялись."
    Write-Host "Для возврата достаточно удалить четыре созданных override-файла."
}
catch {
    Write-Host ""
    Write-Host "ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
