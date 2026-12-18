#requires -Version 5.1
<#
.SYNOPSIS
    Hardened x64 PE builder & SHA-256 signer for Tessera (MYRAGE).
.NOTES
    Author : iBrokenShadow
    Version: 5.0.9
.LINK
    https://github.com/iBrokenShadow/tessera
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Meta = @{
    SourceScript   = 'tessera.ps1'
    OutputExe      = 'Tessera.exe'
    IconFile       = 'icon.ico'
    Title          = "Tessera $([char]0x00B7) MYRAGE Stealth Identity Shift"
    Product        = 'Tessera'
    Description    = "MYRAGE $([char]0x00B7) Stealth Identity Shift (https://github.com/iBrokenShadow/tessera)"
    Company        = 'iBrokenShadow'
    Copyright      = 'Copyright (c) 2026 iBrokenShadow'
    Trademark      = 'Tessera'
    RepoUrl        = 'https://github.com/iBrokenShadow/tessera'
    FileVersion    = '5.0.9.0'
    ProductVersion = '5.0.9'
    CertSubject    = 'CN=iBrokenShadow'
    CertFriendly   = 'iBrokenShadow Code Signing'
    PublicCertOut  = 'Tessera_PublicCert.cer'
}

$dot = [char]0x00B7

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    $Host.UI.RawUI.WindowTitle = "TESSERA v$($Meta.ProductVersion) // BUILDER"
} catch {}

# Auto-elevate (prefer Windows PowerShell 5.1 so System.Drawing & PKI cmdlets are guaranteed)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        Write-Host "`n[ERROR] Save this script as Build-TesseraExe.ps1 and run it from disk." -ForegroundColor Red
        exit 1
    }
    $winPs = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $exeToRun = if (Test-Path -LiteralPath $winPs -PathType Leaf) { $winPs } else { (Get-Process -Id $PID).Path }
    try {
        Start-Process -FilePath $exeToRun `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") -Verb RunAs
        exit 0
    } catch {
        Write-Host "`n[ERROR] Administrator elevation was canceled or blocked: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

$script:BuildFail = $null

function Fail-Build {
    param(
        [string]$Stage,
        [string]$Message,
        [string[]]$Details  = @(),
        [string[]]$FixSteps = @()
    )
    $script:BuildFail = @{
        Stage    = $Stage
        Message  = $Message
        Details  = $Details
        FixSteps = $FixSteps
    }
    throw $Message
}

function Remove-FileForcefully {
    param([string]$Path, [string]$Label = '')
    if (-not (Test-Path -LiteralPath $Path)) { return $false }

    if (Test-Path -LiteralPath $Path -PathType Container) {
        Fail-Build -Stage 'CLEANUP' `
            -Message "A folder named '$($Label)' is blocking the output path: $Path" `
            -FixSteps @(
                "Rename or delete the folder at: $Path",
                'Press R to restart the build.'
            )
    }

    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try {
            $fi = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
            if (($fi.Attributes -band ([IO.FileAttributes]::ReadOnly -bor [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)) -ne 0) {
                [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal)
            }
            [System.IO.File]::Delete($Path)
            if (-not (Test-Path -LiteralPath $Path)) { return $true }
        } catch {
            if ($attempt -eq 6) {
                Fail-Build -Stage 'CLEANUP' `
                    -Message "Could not delete old file '$Path' (still locked after 6 retries)." `
                    -Details @("OS Error: $($_.Exception.Message)") `
                    -FixSteps @(
                        'Close any program, antivirus scan, or Explorer preview using this file.',
                        "Manually delete '$Path' if locked by another process.",
                        'Press R to restart the build.'
                    )
            }
            Start-Sleep -Milliseconds 300
        }
    }
    return $true
}

function Stop-RunningTargetProcesses {
    param([string]$ExePath, [string]$ExeName)
    $baseName = [IO.Path]::GetFileNameWithoutExtension($ExeName)
    $procs    = @(Get-Process -Name $baseName -ErrorAction SilentlyContinue)
    $killed   = 0

    foreach ($p in $procs) {
        $match = $false
        try {
            if ($p.Path -ieq $ExePath) { $match = $true }
        } catch {
            # If path cannot be queried on an elevated/exiting matching name, stop it when target file exists
            if (Test-Path -LiteralPath $ExePath -PathType Leaf) { $match = $true }
        }
        if ($match) {
            try {
                Stop-Process -Id $p.Id -Force -ErrorAction Stop
                try { $null = $p.WaitForExit(4000) } catch {}
                $killed++
            } catch {
                Fail-Build -Stage 'PROCESS LOCK' `
                    -Message "Unable to stop running $ExeName (PID $($p.Id))." `
                    -Details @($_.Exception.Message) `
                    -FixSteps @(
                        "Close $ExeName manually or end PID $($p.Id) in Task Manager.",
                        'Press R to restart the build.'
                    )
            }
        }
    }
    if ($killed -gt 0) {
        Start-Sleep -Milliseconds 350
        Write-Host "[CLEAN] Stopped $killed running instance(s) of $ExeName" -ForegroundColor Yellow
    }
}

function Sync-FileUtf8Bom {
    param([string]$FilePath)
    $rawBytes = [System.IO.File]::ReadAllBytes($FilePath)
    $hasBom   = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
    $text     = [System.IO.File]::ReadAllText($FilePath, [System.Text.Encoding]::UTF8)
    $trimmed  = $text.TrimStart("`r", "`n", [char]0xFEFF)
    $changed  = (-not $hasBom) -or ($trimmed.Length -ne $text.Length)

    if ($changed) {
        try {
            $fi = Get-Item -LiteralPath $FilePath -Force
            if (($fi.Attributes -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                [System.IO.File]::SetAttributes($FilePath, [System.IO.FileAttributes]::Normal)
            }
            [System.IO.File]::WriteAllText($FilePath, $trimmed, (New-Object System.Text.UTF8Encoding($true)))
            return @{ Text = $trimmed; Fixed = $true }
        } catch {
            return @{ Text = $trimmed; Fixed = $false }
        }
    }
    return @{ Text = $trimmed; Fixed = $false }
}

function New-TesseraIcon {
    param([string]$OutFile)
    Add-Type -AssemblyName System.Drawing
    $sizes   = @(16, 32, 48, 256)
    $pngList = New-Object System.Collections.Generic.List[byte[]]

    foreach ($sz in $sizes) {
        $bmp = New-Object System.Drawing.Bitmap($sz, $sz, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g   = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode   = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.Clear([System.Drawing.Color]::Transparent)

        $pad  = [float]([Math]::Max(1, $sz * 0.06))
        $w    = [float]($sz - ($pad * 2))
        $d    = [float]($w * 0.48)
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc($pad, $pad, $d, $d, 180, 90)
        $path.AddArc(($pad + $w - $d), $pad, $d, $d, 270, 90)
        $path.AddArc(($pad + $w - $d), ($pad + $w - $d), $d, $d, 0, 90)
        $path.AddArc($pad, ($pad + $w - $d), $d, $d, 90, 90)
        $path.CloseFigure()

        $rect = New-Object System.Drawing.RectangleF($pad, $pad, $w, $w)
        $bgBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            $rect, [System.Drawing.Color]::FromArgb(255, 19, 25, 40),
            [System.Drawing.Color]::FromArgb(255, 9, 12, 18), 45.0
        )
        $g.FillPath($bgBrush, $path)

        $accentBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            $rect, [System.Drawing.Color]::FromArgb(255, 45, 212, 191),
            [System.Drawing.Color]::FromArgb(255, 129, 140, 248), 45.0
        )
        $rimPen = New-Object System.Drawing.Pen($accentBrush, [float]([Math]::Max(1.0, $sz * 0.045)))
        $g.DrawPath($rimPen, $path)

        $cx = [float]($sz / 2.0); $cy = [float]($sz / 2.0); $rO = [float]($sz * 0.28)
        $g.FillPolygon($accentBrush, @(
            (New-Object System.Drawing.PointF($cx, ($cy - $rO))),
            (New-Object System.Drawing.PointF(($cx + $rO), $cy)),
            (New-Object System.Drawing.PointF($cx, ($cy + $rO))),
            (New-Object System.Drawing.PointF(($cx - $rO), $cy))
        ))

        if ($sz -ge 32) {
            $rI = [float]($sz * 0.12)
            $coreBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 11, 14, 21))
            $g.FillPolygon($coreBrush, @(
                (New-Object System.Drawing.PointF($cx, ($cy - $rI))),
                (New-Object System.Drawing.PointF(($cx + $rI), $cy)),
                (New-Object System.Drawing.PointF($cx, ($cy + $rI))),
                (New-Object System.Drawing.PointF(($cx - $rI), $cy))
            ))
            $coreBrush.Dispose()
        }

        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        [void]$pngList.Add($ms.ToArray())
        $ms.Dispose(); $rimPen.Dispose(); $accentBrush.Dispose(); $bgBrush.Dispose(); $path.Dispose(); $g.Dispose(); $bmp.Dispose()
    }

    $fs = [System.IO.File]::Create($OutFile)
    $bw = New-Object System.IO.BinaryWriter($fs)
    try {
        $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
        $offset = 6 + (16 * $sizes.Count)
        for ($i = 0; $i -lt $sizes.Count; $i++) {
            $dim = if ($sizes[$i] -ge 256) { [byte]0 } else { [byte]$sizes[$i] }
            $b   = $pngList[$i]
            $bw.Write($dim); $bw.Write($dim); $bw.Write([byte]0); $bw.Write([byte]0)
            $bw.Write([uint16]1); $bw.Write([uint16]32)
            $bw.Write([uint32]$b.Length); $bw.Write([uint32]$offset)
            $offset += $b.Length
        }
        foreach ($b in $pngList) { $bw.Write($b) }
    } finally {
        $bw.Dispose(); $fs.Dispose()
    }
}

function Invoke-TesseraBuild {
    $script:BuildFail = $null
    $rootDir = Split-Path -Parent $PSCommandPath
    $selfName = [IO.Path]::GetFileName($PSCommandPath)
    $srcPath = Join-Path $rootDir $Meta.SourceScript
    $exePath = Join-Path $rootDir $Meta.OutputExe
    $icoPath = Join-Path $rootDir $Meta.IconFile
    $cerPath = Join-Path $rootDir $Meta.PublicCertOut

    Write-Host "`n  TESSERA v$($Meta.ProductVersion) // x64 PE BUILDER" -ForegroundColor Cyan
    Write-Host "  $($Meta.Company) $dot $($Meta.RepoUrl)`n" -ForegroundColor DarkGray

    # ========================================================================
    # PHASE 1: PREFLIGHT ENVIRONMENT, FOLDER & SOURCE CHECKS
    # ========================================================================
    if (-not [Environment]::Is64BitOperatingSystem) {
        Fail-Build -Stage 'ENVIRONMENT' `
            -Message '64-bit Windows is required to compile an x64 Tessera.exe.' `
            -FixSteps @('Run Build-TesseraExe.ps1 on a 64-bit Windows 10/11 PC.')
    }

    # Verify folder is writable
    $writeProbe = Join-Path $rootDir ".tessera_write_test_$PID.tmp"
    try {
        [System.IO.File]::WriteAllText($writeProbe, 'ok')
        [System.IO.File]::Delete($writeProbe)
    } catch {
        Fail-Build -Stage 'PERMISSIONS' `
            -Message "Build folder is not writable: $rootDir" `
            -Details @($_.Exception.Message) `
            -FixSteps @(
                'Move the project out of a read-only folder (ISO/DVD/locked cloud sync).',
                'Check folder NTFS write permissions and press R to restart.'
            )
    }

    # Clean stale temp build folders left behind by any earlier crashed builds
    try {
        Get-ChildItem -Path $env:TEMP -Filter 'tessera_build_*' -Directory -Force -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    } catch {}

    # Check source script presence (catch missing file, typo like teressa.ps1, or folder collision)
    if (Test-Path -LiteralPath $srcPath -PathType Container) {
        Fail-Build -Stage 'SOURCE FILE' `
            -Message "Expected script file '$($Meta.SourceScript)', but found a FOLDER with that name." `
            -Details @("Path: $srcPath") `
            -FixSteps @(
                "Rename or remove the folder named '$($Meta.SourceScript)'.",
                "Place your actual '$($Meta.SourceScript)' script in: $rootDir",
                'Press R to restart the build.'
            )
    }

    if (-not (Test-Path -LiteralPath $srcPath -PathType Leaf)) {
        $otherPs1 = @(Get-ChildItem -LiteralPath $rootDir -Filter '*.ps1' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ine $selfName } |
            Select-Object -ExpandProperty Name)

        $det = @("Looked for: $srcPath")
        $fix = @()
        if ($otherPs1.Count -gt 0) {
            $det += "Other .ps1 file(s) found in this folder: $($otherPs1 -join ', ')"
            $fix += "Rename your script (e.g. '$($otherPs1[0])') to exactly '$($Meta.SourceScript)' in: $rootDir"
        } else {
            $det += 'No other .ps1 script files exist in this folder.'
            $fix += "Place '$($Meta.SourceScript)' in the same folder as '$selfName': $rootDir"
        }
        $fix += 'Press R to restart the build.'

        Fail-Build -Stage 'SOURCE FILE' `
            -Message "Required source file '$($Meta.SourceScript)' was not found." `
            -Details $det -FixSteps $fix
    }

    # Verify source script is non-empty and normalize UTF-8 with BOM (fixes PS 5.1 CP1252 mojibake)
    $srcItem = Get-Item -LiteralPath $srcPath -Force
    if ($srcItem.Length -lt 64) {
        Fail-Build -Stage 'SOURCE FILE' `
            -Message "'$($Meta.SourceScript)' is empty or truncated ($($srcItem.Length) bytes)." `
            -FixSteps @(
                "Paste the complete Tessera script into: $srcPath",
                'Save the file and press R to restart the build.'
            )
    }

    $srcSync = Sync-FileUtf8Bom -FilePath $srcPath
    $rawText = $srcSync.Text
    if ($srcSync.Fixed) {
        Write-Host "[FIX] Encoding   : Normalized $($Meta.SourceScript) -> UTF-8 with BOM (trimmed leading blanks)" -ForegroundColor Yellow
    }

    $selfSync = Sync-FileUtf8Bom -FilePath $PSCommandPath
    if ($selfSync.Fixed) {
        Write-Host "[FIX] Encoding   : Normalized $selfName -> UTF-8 with BOM" -ForegroundColor Yellow
    }

    # Parse full AST as UTF-8 and report exact lines/snippets on any syntax error
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($rawText, [ref]$null, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        $srcLines = $rawText -split '\r?\n'
        $errDet   = New-Object System.Collections.Generic.List[string]
        $shown    = [Math]::Min(12, $parseErrors.Count)
        for ($i = 0; $i -lt $shown; $i++) {
            $pe  = $parseErrors[$i]
            $ln  = $pe.Extent.StartLineNumber
            $col = $pe.Extent.StartColumnNumber
            [void]$errDet.Add("Line $ln, Col ${col}: $($pe.Message)")
            if ($ln -ge 1 -and $ln -le $srcLines.Count) {
                $codeSnip = $srcLines[$ln - 1].Trim()
                if ($codeSnip.Length -gt 88) { $codeSnip = $codeSnip.Substring(0, 85) + '...' }
                [void]$errDet.Add("  -> $codeSnip")
            }
        }
        if ($parseErrors.Count -gt $shown) {
            [void]$errDet.Add("... and $($parseErrors.Count - $shown) more syntax error(s).")
        }
        Fail-Build -Stage 'AST SYNTAX CHECK' `
            -Message "Found $($parseErrors.Count) PowerShell syntax error(s) in $($Meta.SourceScript)." `
            -Details $errDet.ToArray() `
            -FixSteps @(
                "Open '$srcPath' and fix the exact line(s) listed above.",
                'Save the file and press R to restart the build.'
            )
    }

    # Detect accidental duplicated code / stacked script copies inside tessera.ps1
    $dupIssues = New-Object System.Collections.Generic.List[string]
    $strictHits = @(Select-String -Path $srcPath -Pattern '^\s*Set-StrictMode\b')
    if ($strictHits.Count -gt 1) {
        $lnList = ($strictHits | ForEach-Object { $_.LineNumber }) -join ', '
        [void]$dupIssues.Add("Multiple 'Set-StrictMode' declarations found at lines: $lnList (script was pasted more than once)")
    }

    if ($ast -and $ast.EndBlock) {
        $topFns = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
        $dupFns = @($topFns | Group-Object Name | Where-Object { $_.Count -gt 1 })
        foreach ($g in $dupFns) {
            $fnLines = ($g.Group | ForEach-Object { $_.Extent.StartLineNumber }) -join ', '
            [void]$dupIssues.Add("Duplicate function '$($g.Name)' defined $($g.Count)x at lines: $fnLines")
        }
    }

    if ($dupIssues.Count -gt 0) {
        Fail-Build -Stage 'DUPLICATE CODE CHECK' `
            -Message "Detected duplicated code inside $($Meta.SourceScript)." `
            -Details $dupIssues.ToArray() `
            -FixSteps @(
                "Open '$srcPath' and delete the duplicate block(s) at the line numbers above.",
                'Save the file and press R to restart the build.'
            )
    }
    Write-Host "[OK] Preflight   : $($Meta.SourceScript) (AST clean $dot 0 duplicates $dot UTF-8 BOM)" -ForegroundColor Green

    # ========================================================================
    # PHASE 2: FORCEFULLY KILL RUNNING INSTANCES & WIPE ALL OLD BUILD OUTPUTS
    # ========================================================================
    Stop-RunningTargetProcesses -ExePath $exePath -ExeName $Meta.OutputExe

    $removedList = New-Object System.Collections.Generic.List[string]
    foreach ($oldTarget in @(
        @{ Path = $exePath; Label = $Meta.OutputExe },
        @{ Path = $cerPath; Label = $Meta.PublicCertOut }
    )) {
        if (Remove-FileForcefully -Path $oldTarget.Path -Label $oldTarget.Label) {
            [void]$removedList.Add($oldTarget.Label)
        }
    }

    # Sweep any stale build temp/pdb debris in project folder
    foreach ($pattern in @("$($Meta.OutputExe).tmp*", 'Tessera.pdb', 'TesseraHost.*', 'TesseraCore.cs')) {
        $staleFiles = @(Get-ChildItem -LiteralPath $rootDir -Filter $pattern -File -Force -ErrorAction SilentlyContinue)
        foreach ($sf in $staleFiles) {
            if (Remove-FileForcefully -Path $sf.FullName -Label $sf.Name) {
                [void]$removedList.Add($sf.Name)
            }
        }
    }

    if ($removedList.Count -gt 0) {
        Write-Host "[CLEAN] Wiped    : $($removedList -join ', ')" -ForegroundColor Yellow
    } else {
        Write-Host '[OK] Workspace   : Clean (no stale build artifacts)' -ForegroundColor Green
    }

    # ========================================================================
    # PHASE 3: VERIFY TOOLCHAIN (.NET 4.x x64 csc.exe + PowerShell Engine DLL)
    # ========================================================================
    $cscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $cscPath -PathType Leaf)) {
        Fail-Build -Stage 'TOOLCHAIN' `
            -Message "64-bit .NET Framework compiler not found: $cscPath" `
            -FixSteps @(
                'Enable/repair .NET Framework 4.8 in Windows Features (Turn Windows features on or off).',
                'Restart PowerShell and press R to rebuild.'
            )
    }

    $smaDll = Get-ChildItem -Path (Join-Path $env:SystemRoot 'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation') `
        -Filter 'System.Management.Automation.dll' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
    if (-not $smaDll -and $PSVersionTable.ContainsKey('PSEdition') -and $PSVersionTable['PSEdition'] -eq 'Desktop') {
        $smaDll = [PSObject].Assembly.Location
    }
    if (-not $smaDll -or -not (Test-Path -LiteralPath $smaDll -PathType Leaf)) {
        Fail-Build -Stage 'TOOLCHAIN' `
            -Message 'System.Management.Automation.dll could not be located in the Windows GAC.' `
            -FixSteps @(
                'Run Build-TesseraExe.ps1 using Windows PowerShell 5.1 (powershell.exe).',
                'Verify Windows PowerShell 2.0/5.1 feature is intact on this OS.'
            )
    }

    if (-not (Get-Command -Name 'New-SelfSignedCertificate' -ErrorAction SilentlyContinue)) {
        Fail-Build -Stage 'TOOLCHAIN' `
            -Message 'PKI cmdlet New-SelfSignedCertificate is unavailable on this OS.' `
            -FixSteps @('Run on Windows 10/11 with the built-in PKI module enabled.')
    }

    # ========================================================================
    # PHASE 4: VALIDATE CUSTOM icon.ico OR AUTO-GENERATE MULTI-RES ICON
    # ========================================================================
    if (Test-Path -LiteralPath $icoPath -PathType Container) {
        Fail-Build -Stage 'ICON' `
            -Message "A folder named '$($Meta.IconFile)' exists at: $icoPath" `
            -FixSteps @(
                "Remove or rename the folder '$($Meta.IconFile)'.",
                'Press R to restart (builder will auto-generate a clean icon if no file exists).'
            )
    }

    if (Test-Path -LiteralPath $icoPath -PathType Leaf) {
        $hdr = [System.IO.File]::ReadAllBytes($icoPath)
        $badType = ''
        if ($hdr.Length -ge 4 -and $hdr[0] -eq 0x89 -and $hdr[1] -eq 0x50 -and $hdr[2] -eq 0x4E -and $hdr[3] -eq 0x47) {
            $badType = 'It is a PNG image simply renamed to .ico.'
        } elseif ($hdr.Length -ge 3 -and $hdr[0] -eq 0xFF -and $hdr[1] -eq 0xD8 -and $hdr[2] -eq 0xFF) {
            $badType = 'It is a JPEG image simply renamed to .ico.'
        } elseif ($hdr.Length -lt 22 -or $hdr[0] -ne 0 -or $hdr[1] -ne 0 -or $hdr[2] -ne 1 -or $hdr[3] -ne 0 -or ([BitConverter]::ToUInt16($hdr, 4) -lt 1)) {
            $badType = 'File header is not a valid Windows ICO container (expected bytes 00 00 01 00).'
        }

        if ($badType) {
            Fail-Build -Stage 'ICON' `
                -Message "Invalid icon file: $icoPath" `
                -Details @($badType) `
                -FixSteps @(
                    "Option 1: Convert your image properly into a real Windows .ico (16/32/48/256px) and replace '$($Meta.IconFile)'.",
                    "Option 2: Delete '$($Meta.IconFile)' so the builder auto-generates the Carbon-Glass icon.",
                    'Press R to restart the build.'
                )
        }
        Write-Host "[OK] Icon        : $icoPath (custom)" -ForegroundColor Green
    } else {
        New-TesseraIcon -OutFile $icoPath
        Write-Host "[OK] Icon        : $icoPath (generated 16/32/48/256px)" -ForegroundColor Green
    }

    # ========================================================================
    # PHASE 5: STAGE, COMPRESS, COMPILE & SIGN ATOMICALLY IN TEMP DIR
    # ========================================================================
    $buildDir = Join-Path $env:TEMP "tessera_build_$PID"
    New-Item -Path $buildDir -ItemType Directory -Force | Out-Null

    try {
        $rawBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($rawText)
        $sha      = [System.Security.Cryptography.SHA256]::Create()
        try {
            $payloadHash = ([BitConverter]::ToString($sha.ComputeHash($rawBytes)) -replace '-', '').ToLowerInvariant()
        } finally { $sha.Dispose() }

        $payloadGz = Join-Path $buildDir 'Tessera.Payload.gz'
        $fsOut     = [System.IO.File]::Create($payloadGz)
        try {
            $gz = New-Object System.IO.Compression.GZipStream($fsOut, [System.IO.Compression.CompressionLevel]::Optimal)
            try { $gz.Write($rawBytes, 0, $rawBytes.Length) } finally { $gz.Dispose() }
        } finally { $fsOut.Dispose() }

        $gzSize = (Get-Item -LiteralPath $payloadGz).Length
        $ratio  = [Math]::Round((1.0 - ($gzSize / [double]$rawBytes.Length)) * 100.0, 1)
        Write-Host "[OK] Payload     : $([Math]::Round($rawBytes.Length / 1KB, 1)) KB -> $([Math]::Round($gzSize / 1KB, 1)) KB GZip (-$ratio%)" -ForegroundColor Green

        $manifestPath = Join-Path $buildDir 'Tessera.manifest'
        $manifestXml  = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="$($Meta.FileVersion)" processorArchitecture="amd64" name="iBrokenShadow.Tessera" type="win32"/>
  <description>$($Meta.Description -replace '&','&amp;')</description>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="requireAdministrator" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application>
      <supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"/>
    </application>
  </compatibility>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2</dpiAwareness>
      <longPathAware xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">true</longPathAware>
      <activeCodePage xmlns="http://schemas.microsoft.com/SMI/2019/WindowsSettings">UTF-8</activeCodePage>
    </windowsSettings>
  </application>
</assembly>
"@
        Set-Content -LiteralPath $manifestPath -Value $manifestXml -Encoding UTF8 -Force

        $csPath     = Join-Path $buildDir 'TesseraHost.cs'
        $csTemplate = @'
using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Resources;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

[assembly: AssemblyTitle("{{TITLE}}")]
[assembly: AssemblyDescription("{{DESC}}")]
[assembly: AssemblyConfiguration("Release")]
[assembly: AssemblyCompany("{{COMPANY}}")]
[assembly: AssemblyProduct("{{PRODUCT}}")]
[assembly: AssemblyCopyright("{{COPYRIGHT}}")]
[assembly: AssemblyTrademark("{{TRADEMARK}}")]
[assembly: AssemblyCulture("")]
[assembly: NeutralResourcesLanguage("en-US")]
[assembly: ComVisible(false)]
[assembly: AssemblyVersion("{{FILEVER}}")]
[assembly: AssemblyFileVersion("{{FILEVER}}")]
[assembly: AssemblyInformationalVersion("{{PRODVER}}")]
[assembly: AssemblyMetadata("Author", "{{COMPANY}}")]
[assembly: AssemblyMetadata("RepositoryUrl", "{{REPO}}")]

internal sealed class TesseraRawUI : PSHostRawUserInterface
{
    public override ConsoleColor BackgroundColor
    {
        get { try { return Console.BackgroundColor; } catch { return ConsoleColor.Black; } }
        set { try { Console.BackgroundColor = value; } catch {} }
    }

    public override ConsoleColor ForegroundColor
    {
        get { try { return Console.ForegroundColor; } catch { return ConsoleColor.Gray; } }
        set { try { Console.ForegroundColor = value; } catch {} }
    }

    public override Size BufferSize
    {
        get { try { return new Size(Console.BufferWidth, Console.BufferHeight); } catch { return new Size(120, 40); } }
        set { try { Console.SetBufferSize(value.Width, value.Height); } catch {} }
    }

    public override Coordinates CursorPosition
    {
        get { try { return new Coordinates(Console.CursorLeft, Console.CursorTop); } catch { return new Coordinates(0, 0); } }
        set { try { Console.SetCursorPosition(value.X, value.Y); } catch {} }
    }

    public override int CursorSize
    {
        get { try { return Console.CursorSize; } catch { return 25; } }
        set { try { Console.CursorSize = value; } catch {} }
    }

    public override bool KeyAvailable
    {
        get { try { return Console.KeyAvailable; } catch { return false; } }
    }

    public override Size MaxPhysicalWindowSize
    {
        get { try { return new Size(Console.LargestWindowWidth, Console.LargestWindowHeight); } catch { return new Size(120, 40); } }
    }

    public override Size MaxWindowSize
    {
        get { try { return new Size(Console.LargestWindowWidth, Console.LargestWindowHeight); } catch { return new Size(120, 40); } }
    }

    public override Coordinates WindowPosition
    {
        get { try { return new Coordinates(Console.WindowLeft, Console.WindowTop); } catch { return new Coordinates(0, 0); } }
        set { try { Console.SetWindowPosition(value.X, value.Y); } catch {} }
    }

    public override Size WindowSize
    {
        get { try { return new Size(Console.WindowWidth, Console.WindowHeight); } catch { return new Size(120, 40); } }
        set { try { Console.SetWindowSize(value.Width, value.Height); } catch {} }
    }

    public override string WindowTitle
    {
        get { try { return Console.Title; } catch { return ""; } }
        set { try { Console.Title = value ?? ""; } catch {} }
    }

    public override void FlushInputBuffer()
    {
        try { while (Console.KeyAvailable) Console.ReadKey(true); } catch {}
    }

    public override KeyInfo ReadKey(ReadKeyOptions options)
    {
        bool noEcho = (options & ReadKeyOptions.NoEcho) != 0;
        ConsoleKeyInfo k = Console.ReadKey(noEcho);
        ControlKeyStates states = 0;
        if ((k.Modifiers & ConsoleModifiers.Alt) != 0)     states |= ControlKeyStates.LeftAltPressed;
        if ((k.Modifiers & ConsoleModifiers.Control) != 0) states |= ControlKeyStates.LeftCtrlPressed;
        if ((k.Modifiers & ConsoleModifiers.Shift) != 0)   states |= ControlKeyStates.ShiftPressed;
        return new KeyInfo((int)k.Key, k.KeyChar, states, true);
    }

    public override BufferCell[,] GetBufferContents(Rectangle rectangle)
    {
        throw new NotSupportedException();
    }

    public override void ScrollBufferContents(Rectangle source, Coordinates destination, Rectangle clip, BufferCell fill)
    {
        throw new NotSupportedException();
    }

    public override void SetBufferContents(Coordinates origin, BufferCell[,] contents)
    {
        throw new NotSupportedException();
    }

    public override void SetBufferContents(Rectangle rectangle, BufferCell fill)
    {
        if (rectangle.Left == -1 && rectangle.Top == -1)
        {
            try { Console.Clear(); } catch {}
        }
    }
}

internal sealed class TesseraHostUI : PSHostUserInterface
{
    private readonly TesseraRawUI _raw = new TesseraRawUI();
    public override PSHostRawUserInterface RawUI { get { return _raw; } }

    public override string ReadLine() { return Console.ReadLine(); }

    public override SecureString ReadLineAsSecureString()
    {
        SecureString ss = new SecureString();
        while (true)
        {
            ConsoleKeyInfo k = Console.ReadKey(true);
            if (k.Key == ConsoleKey.Enter) break;
            if (k.Key == ConsoleKey.Backspace && ss.Length > 0) ss.RemoveAt(ss.Length - 1);
            else if (k.KeyChar != '\0') ss.AppendChar(k.KeyChar);
        }
        ss.MakeReadOnly();
        return ss;
    }

    public override void Write(string value) { if (value != null) Console.Write(value); }

    public override void Write(ConsoleColor fg, ConsoleColor bg, string value)
    {
        if (value == null) return;
        ConsoleColor oldFg = Console.ForegroundColor;
        ConsoleColor oldBg = Console.BackgroundColor;
        try { Console.ForegroundColor = fg; Console.BackgroundColor = bg; Console.Write(value); }
        finally { Console.ForegroundColor = oldFg; Console.BackgroundColor = oldBg; }
    }

    public override void WriteLine(string value) { Console.WriteLine(value ?? ""); }
    public override void WriteErrorLine(string value) { Console.Error.WriteLine(value ?? ""); }
    public override void WriteDebugLine(string message) {}
    public override void WriteVerboseLine(string message) {}
    public override void WriteWarningLine(string message) { Console.WriteLine(message ?? ""); }
    public override void WriteProgress(long sourceId, ProgressRecord record) {}

    public override Dictionary<string, PSObject> Prompt(string caption, string message, Collection<FieldDescription> descriptions)
    {
        Dictionary<string, PSObject> res = new Dictionary<string, PSObject>();
        if (descriptions == null) return res;
        foreach (FieldDescription fd in descriptions)
        {
            Console.Write(fd.Name + ": ");
            res[fd.Name] = PSObject.AsPSObject(Console.ReadLine() ?? "");
        }
        return res;
    }

    public override int PromptForChoice(string caption, string message, Collection<ChoiceDescription> choices, int defaultChoice)
    {
        return defaultChoice;
    }

    public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName)
    {
        throw new NotSupportedException();
    }

    public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName, PSCredentialTypes allowedCredentialTypes, PSCredentialUIOptions options)
    {
        throw new NotSupportedException();
    }
}

internal sealed class TesseraPSHost : PSHost
{
    private readonly Guid _id = Guid.NewGuid();
    private readonly TesseraHostUI _ui = new TesseraHostUI();
    private readonly Version _ver = Assembly.GetExecutingAssembly().GetName().Version;

    public int ExitCode { get; private set; }
    public override CultureInfo CurrentCulture   { get { return Thread.CurrentThread.CurrentCulture; } }
    public override CultureInfo CurrentUICulture { get { return Thread.CurrentThread.CurrentUICulture; } }
    public override Guid InstanceId              { get { return _id; } }
    public override string Name                  { get { return "TesseraHost"; } }
    public override PSHostUserInterface UI       { get { return _ui; } }
    public override Version Version              { get { return _ver; } }

    public override void EnterNestedPrompt() {}
    public override void ExitNestedPrompt() {}
    public override void NotifyBeginApplication() {}
    public override void NotifyEndApplication() {}
    public override void SetShouldExit(int exitCode) { ExitCode = exitCode; }
}

internal static class TesseraProgram
{
    private const string ExpectedSha256 = "{{SHA256}}";
    private const int SW_RESTORE = 9;

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetDllDirectory(string lpPathName);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    private static void FocusExistingTessera()
    {
        IntPtr found = IntPtr.Zero;
        uint selfPid = (uint)Process.GetCurrentProcess().Id;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (!IsWindowVisible(hWnd)) return true;
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pid == selfPid) return true;
            StringBuilder sb = new StringBuilder(256);
            if (GetWindowText(hWnd, sb, sb.Capacity) > 0 &&
                sb.ToString().IndexOf("TESSERA //", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                found = hWnd;
                return false;
            }
            return true;
        }, IntPtr.Zero);

        if (found != IntPtr.Zero)
        {
            if (IsIconic(found)) ShowWindow(found, SW_RESTORE);
            SetForegroundWindow(found);
        }
    }

    private static string LoadVerifiedPayload()
    {
        byte[] raw;
        using (Stream res = Assembly.GetExecutingAssembly().GetManifestResourceStream("Tessera.Payload.gz"))
        {
            if (res == null)
                throw new InvalidOperationException("Embedded payload missing.");

            using (GZipStream gz = new GZipStream(res, CompressionMode.Decompress))
            using (MemoryStream ms = new MemoryStream())
            {
                gz.CopyTo(ms);
                raw = ms.ToArray();
            }
        }

        using (SHA256 sha = SHA256.Create())
        {
            string actual = BitConverter.ToString(sha.ComputeHash(raw)).Replace("-", "").ToLowerInvariant();
            if (!string.Equals(actual, ExpectedSha256, StringComparison.Ordinal))
                throw new SecurityException("Payload integrity check failed (SHA-256 mismatch).");
        }

        return Encoding.UTF8.GetString(raw);
    }

    [STAThread]
    private static int Main(string[] args)
    {
        try { SetDllDirectory(""); } catch {}

        Mutex scriptLock;
        if (Mutex.TryOpenExisting("Global\\Tessera_SingleInstance_509", out scriptLock))
        {
            scriptLock.Dispose();
            FocusExistingTessera();
            return 0;
        }

        bool ownsHostLock = false;
        Mutex hostMutex = null;
        try
        {
            hostMutex = new Mutex(false, "Global\\Tessera_HostLock_509");
            try { ownsHostLock = hostMutex.WaitOne(0, false); }
            catch (AbandonedMutexException) { ownsHostLock = true; }

            if (!ownsHostLock)
            {
                FocusExistingTessera();
                return 0;
            }

            try
            {
                Console.OutputEncoding = Encoding.UTF8;
                Console.InputEncoding  = Encoding.UTF8;
                Console.Title          = "TESSERA // MYRAGE \u00B7 STEALTH IDENTITY SHIFT";
            }
            catch {}

            string exeDir  = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
            string exePath = Assembly.GetExecutingAssembly().Location;
            Environment.CurrentDirectory = exeDir;
            Environment.SetEnvironmentVariable("TESSERA_EXE_DIR", exeDir);

            string scriptText = LoadVerifiedPayload();

            TesseraPSHost host = new TesseraPSHost();
            InitialSessionState iss = InitialSessionState.CreateDefault();
            iss.AuthorizationManager = new AuthorizationManager("Tessera");

            using (Runspace rs = RunspaceFactory.CreateRunspace(host, iss))
            {
                rs.Open();
                rs.SessionStateProxy.SetVariable("ProgressPreference", "SilentlyContinue");
                rs.SessionStateProxy.SetVariable("TESSERA_EXE_PATH",   exePath);
                rs.SessionStateProxy.SetVariable("TESSERA_EXE_DIR",    exeDir);

                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddScript(scriptText);
                    if (args != null && args.Length > 0)
                    {
                        for (int i = 0; i < args.Length; i++) ps.AddArgument(args[i]);
                    }
                    ps.Invoke();

                    if (ps.HadErrors && ps.Streams.Error.Count > 0)
                    {
                        foreach (ErrorRecord err in ps.Streams.Error)
                            Console.Error.WriteLine("[TESSERA] " + err.ToString());
                        if (host.ExitCode == 0) return 1;
                    }
                }
            }
            return host.ExitCode;
        }
        catch (Exception ex)
        {
            try
            {
                Console.Write("\x1b[0m\x1b[?25h\x1b[?1049l");
                Console.ResetColor();
                Console.WriteLine();
                Console.WriteLine("[TESSERA FATAL ERROR]");
                Console.WriteLine(ex.Message);
                Console.WriteLine();
                Console.WriteLine("Press any key to exit...");
                Console.ReadKey(true);
            }
            catch {}
            return 1;
        }
        finally
        {
            if (hostMutex != null)
            {
                if (ownsHostLock) { try { hostMutex.ReleaseMutex(); } catch {} }
                hostMutex.Dispose();
            }
        }
    }
}
'@

        $escCs  = { param([string]$s) $s.Replace('\','\\').Replace('"','\"') }
        $tokens = @{
            '{{TITLE}}'     = (& $escCs $Meta.Title)
            '{{DESC}}'      = (& $escCs $Meta.Description)
            '{{COMPANY}}'   = (& $escCs $Meta.Company)
            '{{PRODUCT}}'   = (& $escCs $Meta.Product)
            '{{COPYRIGHT}}' = (& $escCs $Meta.Copyright)
            '{{TRADEMARK}}' = (& $escCs $Meta.Trademark)
            '{{REPO}}'      = (& $escCs $Meta.RepoUrl)
            '{{FILEVER}}'   = (& $escCs $Meta.FileVersion)
            '{{PRODVER}}'   = (& $escCs $Meta.ProductVersion)
            '{{SHA256}}'    = $payloadHash
        }
        $csCode = $csTemplate
        foreach ($k in $tokens.Keys) {
            $csCode = $csCode.Replace($k, [string]$tokens[$k])
        }
        Set-Content -LiteralPath $csPath -Value $csCode -Encoding UTF8 -Force

        # Pre-compile TesseraCore C# engine directly into Tessera.exe (zero runtime csc.exe spawning)
        $coreMatch  = [regex]::Match($rawText, '(?s)Add-Type\s+-TypeDefinition\s+@"\r?\n(.*?)\r?\n"@')
        $coreCsPath = $null
        if ($coreMatch.Success) {
            $coreCsPath = Join-Path $buildDir 'TesseraCore.cs'
            Set-Content -LiteralPath $coreCsPath -Value $coreMatch.Groups[1].Value -Encoding UTF8 -Force
        } else {
            Write-Host '[WARN] Pre-compile: TesseraCore C# block not matched; host will fall back to runtime Add-Type' -ForegroundColor Yellow
        }

        $stageExe = Join-Path $buildDir $Meta.OutputExe
        $cscArgs  = @(
            '/nologo'
            '/target:exe'
            '/platform:x64'
            '/optimize+'
            '/debug-'
            '/highentropyva+'
            '/subsystemversion:6.02'
            '/utf8output'
            "/out:`"$stageExe`""
            "/win32icon:`"$icoPath`""
            "/win32manifest:`"$manifestPath`""
            "/resource:`"$payloadGz`",Tessera.Payload.gz"
            "/reference:`"$smaDll`""
            '/reference:System.dll'
            '/reference:System.Core.dll'
            "`"$csPath`""
        )
        if ($coreCsPath) { $cscArgs += "`"$coreCsPath`"" }

        Write-Host '[..] Compiling hardened x64 PE...' -ForegroundColor Yellow
        $compileOut = @(& $cscPath $cscArgs 2>&1 | ForEach-Object { [string]$_ })
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $stageExe -PathType Leaf)) {
            Fail-Build -Stage 'C# COMPILATION' `
                -Message "csc.exe failed with exit code $LASTEXITCODE." `
                -Details $compileOut `
                -FixSteps @(
                    'Check the compiler error line(s) above (if inside TesseraCore.cs, fix the C# block in tessera.ps1).',
                    'Save your changes and press R to restart the build.'
                )
        }

        # Verify PE DllCharacteristics (HighEntropyVA + ASLR + DEP/NX)
        $peBytes  = [System.IO.File]::ReadAllBytes($stageExe)
        $peOff    = [BitConverter]::ToInt32($peBytes, 0x3C)
        $dllChars = [BitConverter]::ToUInt16($peBytes, ($peOff + 24 + 70))
        $peFlags  = @()
        if (($dllChars -band 0x0020) -ne 0) { $peFlags += 'HighEntropyVA' }
        if (($dllChars -band 0x0040) -ne 0) { $peFlags += 'ASLR' }
        if (($dllChars -band 0x0100) -ne 0) { $peFlags += 'DEP/NX' }
        $coreTag  = if ($coreCsPath) { 'PreCompiledCore' } else { 'RuntimeCore' }
        Write-Host "[OK] Built       : $([Math]::Round($peBytes.Length / 1KB, 1)) KB $dot $($peFlags -join " $dot ") $dot $coreTag" -ForegroundColor Green

        # Reuse valid cert with private key, or generate a fresh 4096-bit RSA SHA-256 cert
        $cert = Get-ChildItem -Path 'Cert:\CurrentUser\My' -CodeSigningCert -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -eq $Meta.CertSubject -and $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date).AddMonths(1) } |
            Sort-Object NotAfter -Descending | Select-Object -First 1

        if (-not $cert) {
            Write-Host '[..] Generating 4096-bit RSA SHA-256 certificate...' -ForegroundColor Yellow
            $cert = New-SelfSignedCertificate `
                -Type CodeSigningCert `
                -Subject $Meta.CertSubject `
                -FriendlyName $Meta.CertFriendly `
                -KeyAlgorithm RSA `
                -KeyLength 4096 `
                -HashAlgorithm SHA256 `
                -CertStoreLocation 'Cert:\CurrentUser\My' `
                -NotAfter (Get-Date).AddYears(5)
        }

        $stageCer = Join-Path $buildDir $Meta.PublicCertOut
        $pubBytes = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
        [System.IO.File]::WriteAllBytes($stageCer, $pubBytes)
        $pubCert  = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($stageCer)

        foreach ($storeName in @('Root', 'TrustedPublisher')) {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store($storeName, 'LocalMachine')
            $store.Open('ReadWrite')
            try {
                if ($store.Certificates.Find('FindByThumbprint', $pubCert.Thumbprint, $false).Count -eq 0) {
                    $store.Add($pubCert)
                }
            } finally { $store.Close() }
        }

        # Sign staged EXE with retry backoff (protects against brief AV scan lock)
        $sig      = $null
        $signedTs = ''
        foreach ($tsUrl in @('http://timestamp.digicert.com', 'http://timestamp.sectigo.com', 'http://tsa.starfieldtech.com')) {
            for ($try = 1; $try -le 2; $try++) {
                try {
                    $sig = Set-AuthenticodeSignature -FilePath $stageExe -Certificate $cert -HashAlgorithm SHA256 -TimestampServer $tsUrl -ErrorAction Stop
                    if ($sig.Status -eq 'Valid') { $signedTs = $tsUrl; break }
                } catch {}
                Start-Sleep -Milliseconds 300
            }
            if ($signedTs) { break }
        }

        if ($signedTs) {
            Write-Host "[OK] Signed      : SHA-256 + RFC 3161 ($signedTs)" -ForegroundColor Green
        } else {
            for ($try = 1; $try -le 3; $try++) {
                try {
                    $sig = Set-AuthenticodeSignature -FilePath $stageExe -Certificate $cert -HashAlgorithm SHA256 -ErrorAction Stop
                    if ($sig.Status -eq 'Valid') { break }
                } catch {}
                Start-Sleep -Milliseconds 350
            }
            if (-not $sig -or $sig.Status -ne 'Valid') {
                $statusMsg = if ($sig) { "$($sig.Status): $($sig.StatusMessage)" } else { 'No signature returned.' }
                Fail-Build -Stage 'CODE SIGNING' `
                    -Message 'Authenticode signing failed.' `
                    -Details @($statusMsg) `
                    -FixSteps @(
                        'Check if antivirus quarantined or locked the temp build EXE.',
                        'Verify your certificate in Cert:\CurrentUser\My has a valid private key.',
                        'Press R to restart the build.'
                    )
            }
            Write-Host '[OK] Signed      : SHA-256 (offline, no timestamp server reached)' -ForegroundColor Yellow
        }

        # Atomic publish from staging directory into project folder
        [void](Remove-FileForcefully -Path $exePath -Label $Meta.OutputExe)
        [void](Remove-FileForcefully -Path $cerPath -Label $Meta.PublicCertOut)
        Move-Item -LiteralPath $stageExe -Destination $exePath -Force -ErrorAction Stop
        Move-Item -LiteralPath $stageCer -Destination $cerPath -Force -ErrorAction Stop

        $verify  = Get-AuthenticodeSignature -FilePath $exePath
        $vi      = (Get-Item -LiteralPath $exePath).VersionInfo
        $exeHash = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash

        Write-Host "`n  ==================== RELEASE SUMMARY ====================" -ForegroundColor Cyan
        Write-Host "  Binary      : $exePath" -ForegroundColor White
        Write-Host "  SHA-256     : $exeHash" -ForegroundColor White
        Write-Host "  Product     : $($vi.ProductName) v$($vi.ProductVersion) ($($vi.FileVersion))" -ForegroundColor Gray
        Write-Host "  Description : $($vi.FileDescription)" -ForegroundColor Gray
        Write-Host "  Publisher   : $($vi.CompanyName) $dot $($vi.LegalCopyright)" -ForegroundColor Gray
        Write-Host "  Hardening   : x64 $dot $($peFlags -join " $dot ") $dot PerMonitorV2 $dot UTF-8 $dot SetDllDirectory $dot $coreTag" -ForegroundColor Gray
        Write-Host "  Signature   : $($verify.Status) ($($verify.SignerCertificate.Subject))" -ForegroundColor Green
        Write-Host "  Public Cert : $cerPath" -ForegroundColor DarkGray
        Write-Host "  =========================================================`n" -ForegroundColor Cyan
    }
    finally {
        if (Test-Path -LiteralPath $buildDir) {
            Remove-Item -LiteralPath $buildDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================================
# INTERACTIVE BUILD LOOP (EXACT ERROR REPORT + PRESS R TO RESTART)
# ============================================================================
$exitCode = 0
while ($true) {
    try {
        Invoke-TesseraBuild
        $exitCode = 0
        if ([Console]::IsInputRedirected) { break }
        Write-Host '  Press R to rebuild again, or any other key to close...' -ForegroundColor DarkGray
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::R) { Clear-Host; continue }
        break
    }
    catch {
        $exitCode = 1
        Write-Host "`n  ==================== BUILD FAILED ======================" -ForegroundColor Red
        if ($script:BuildFail) {
            Write-Host "  STAGE   : $($script:BuildFail.Stage)" -ForegroundColor Yellow
            Write-Host "  ERROR   : $($script:BuildFail.Message)" -ForegroundColor Red
            if ($script:BuildFail.Details -and $script:BuildFail.Details.Count -gt 0) {
                Write-Host "`n  DETAILS :" -ForegroundColor White
                foreach ($d in $script:BuildFail.Details) {
                    Write-Host "    $d" -ForegroundColor Gray
                }
            }
            if ($script:BuildFail.FixSteps -and $script:BuildFail.FixSteps.Count -gt 0) {
                Write-Host "`n  HOW TO FIX :" -ForegroundColor Cyan
                for ($idx = 0; $idx -lt $script:BuildFail.FixSteps.Count; $idx++) {
                    Write-Host "    $($idx + 1). $($script:BuildFail.FixSteps[$idx])" -ForegroundColor White
                }
            }
        } else {
            Write-Host "  STAGE   : UNEXPECTED ERROR" -ForegroundColor Yellow
            Write-Host "  ERROR   : $($_.Exception.Message)" -ForegroundColor Red
            if ($_.InvocationInfo -and $_.InvocationInfo.ScriptLineNumber) {
                Write-Host "  LINE    : $($_.InvocationInfo.ScriptLineNumber) -> $($_.InvocationInfo.Line.Trim())" -ForegroundColor Gray
            }
            Write-Host "`n  HOW TO FIX :" -ForegroundColor Cyan
            Write-Host '    1. Review the error and line shown above.' -ForegroundColor White
            Write-Host '    2. Fix the issue, save, and press R to restart the build.' -ForegroundColor White
        }
        Write-Host "  ========================================================`n" -ForegroundColor Red

        if ([Console]::IsInputRedirected) { break }
        Write-Host '  Fix the issue above, then press R to restart build (or any other key to exit)...' -ForegroundColor Yellow
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::R) { Clear-Host; continue }
        break
    }
}

exit $exitCode
