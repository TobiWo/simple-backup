# End-to-end self-check for backup.ps1 (no Pester needed). Exits 1 if any check fails.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Backup.ps1
$ErrorActionPreference = 'Stop'
$Backup = Join-Path (Split-Path $PSScriptRoot -Parent) 'backup.ps1'
$Root = Join-Path ([IO.Path]::GetTempPath()) ('simple-backup-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$Failures = 0

function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "PASS  $Message" }
    else { Write-Host "FAIL  $Message" -ForegroundColor Red; $script:Failures++ }
}

function P([string]$Rel) { Join-Path $Root $Rel }

# Writes the config as UTF-8 without BOM (like Notepad), runs backup.ps1 quietly, returns its exit code.
function Invoke-Backup([string[]]$Config, [switch]$Mirror, [switch]$DryRun) {
    $conf = P 'backup.conf'
    [IO.File]::WriteAllLines($conf, $Config, (New-Object Text.UTF8Encoding $false))
    & $Backup -ConfigFile $conf -LogDir (P 'logs') -Mirror:$Mirror -DryRun:$DryRun *> $null
    $LASTEXITCODE
}

$U = [char]0x00FC   # u-umlaut: checks the config is read as UTF-8
$Src = P "src-$U"
$Free = @([char[]]'QRSTUVWXYZ' | Where-Object { -not (Test-Path "${_}:\") })
$env:SB_TEST_ROOT = $Root

try {
    New-Item -ItemType Directory -Force (Join-Path $Src 'sub\deep'), (Join-Path $Src 'empty') | Out-Null
    Set-Content (Join-Path $Src 'a.txt') 'hello' -NoNewline
    Set-Content (Join-Path $Src 'sub\deep\b.txt') 'deep'
    Set-Content -LiteralPath (Join-Path $Src "gr${U}n.txt") 'green'

    # 1 + 5: lines with 1, 2 and 3 targets; quotes, '|', %ENV%, comments, blank lines, trailing '\'
    $rc = Invoke-Backup @(
        '# comment', '',
        """$Src"" ; ""$(P t1)""",
        "%SB_TEST_ROOT%\src-$U;%SB_TEST_ROOT%\t2;%SB_TEST_ROOT%\t3\",
        "  $Src | $(P t4) | $(P t5) | $(P t6)  "
    )
    Assert ($rc -eq 0) "first run exits 0 (got $rc)"
    foreach ($t in 't1', 't2', 't3', 't4', 't5', 't6') {
        $ok = (Test-Path (P "$t\a.txt")) -and (Test-Path (P "$t\sub\deep\b.txt")) -and
              (Test-Path (P "$t\empty") -PathType Container) -and (Test-Path -LiteralPath (P "$t\gr${U}n.txt"))
        Assert $ok "full tree incl. empty dir copied to $t"
    }
    $log = Get-ChildItem (P 'logs') -Filter 'backup_*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
    $text = Get-Content -LiteralPath $log.FullName -Raw -Encoding Unicode
    Assert ($text -match 'Backup finished: OK' -and $text -match 'b\.txt') 'log holds script lines and robocopy file list'

    # 2: same name, size and time -> skipped (target keeps its different content)
    $sa = Join-Path $Src 'a.txt'; $ta = P 't1\a.txt'
    Set-Content $ta 'HELLO' -NoNewline
    (Get-Item $ta).LastWriteTimeUtc = (Get-Item $sa).LastWriteTimeUtc
    $rc = Invoke-Backup "$Src;$(P t1)"
    Assert ($rc -eq 0 -and (Get-Content $ta -Raw) -eq 'HELLO') 'same name+size+time: skipped'

    # 3: size changed -> copied
    Add-Content $sa ' world' -NoNewline
    $rc = Invoke-Backup "$Src;$(P t1)"
    Assert ($rc -eq 0 -and (Get-Content $ta -Raw) -eq 'hello world') 'size changed: copied'

    # 4: same size, source touched -> copied
    Set-Content $ta 'XXXXXXXXXXX' -NoNewline
    (Get-Item $ta).LastWriteTimeUtc = (Get-Item $sa).LastWriteTimeUtc
    (Get-Item $sa).LastWriteTime = (Get-Date).AddMinutes(10)
    $rc = Invoke-Backup "$Src;$(P t1)"
    Assert ($rc -eq 0 -and (Get-Content $ta -Raw) -eq 'hello world') 'same size, newer time: copied'

    # 5 + 6: any bad line aborts the whole run before copying (valid line t7 stays uncopied)
    $bad = [ordered]@{
        'no target'        = "$Src"
        '4 targets'        = "$Src;$(P x1);$(P x2);$(P x3);$(P x4)"
        'empty field'      = "$Src;;$(P x1)"
        'trailing sep'     = "$Src;$(P x1);"
        'duplicate target' = "$Src;$(P x1);$((P x1).ToUpper())\"
        'relative path'    = "$Src;backup\x1"
        'target in source' = "$Src;$Src\inner"
        'source in target' = "$Src\sub;$Src"
    }
    foreach ($case in $bad.Keys) {
        $rc = Invoke-Backup @("$Src;$(P t7)", $bad[$case])
        Assert ($rc -eq 1 -and -not (Test-Path (P 't7')) -and -not (Test-Path "$Src\inner")) "config error '$case': exit 1, nothing copied"
        Remove-Item (P 't7'), "$Src\inner" -Recurse -Force -ErrorAction SilentlyContinue   # keep cases independent
    }

    # missing source / missing drive fail only their own job
    $rc = Invoke-Backup @("$(P missing);$(P t8)", "$Src;$($Free[0]):\backup;$(P t9)")
    Assert ($rc -eq 1 -and (Test-Path (P 't9\a.txt'))) 'missing source/drive: exit 1, other jobs still run'

    # 7: extra target files survive a normal run, -Mirror deletes them
    Set-Content (P 't1\extra.txt') 'x'
    $rc = Invoke-Backup "$Src;$(P t1)"
    Assert ($rc -eq 0 -and (Test-Path (P 't1\extra.txt'))) 'normal run keeps extra target files'
    $rc = Invoke-Backup "$Src;$(P t1)" -Mirror
    Assert ($rc -eq 0 -and -not (Test-Path (P 't1\extra.txt')) -and (Test-Path (P 't1\a.txt'))) '-Mirror deletes extra target files'

    # 8: -Mirror guards
    New-Item -ItemType Directory (P 'empty-src'), (P 't10') | Out-Null
    Set-Content (P 't10\keep.txt') 'x'
    $rc = Invoke-Backup "$(P empty-src);$(P t10)" -Mirror
    Assert ($rc -eq 1 -and (Test-Path (P 't10\keep.txt'))) '-Mirror refuses an empty source'

    New-Item -ItemType Directory (P 'fake-drive') | Out-Null
    Set-Content (P 'fake-drive\keep.txt') 'x'
    subst.exe "$($Free[1]):" (P 'fake-drive')   # throwaway drive, so a broken guard cannot hurt a real one
    try {
        $rc = Invoke-Backup "$Src;$($Free[1]):\" -Mirror
        Assert ($rc -eq 1 -and (Test-Path (P 'fake-drive\keep.txt'))) '-Mirror refuses a drive root target'
    } finally { subst.exe "$($Free[1]):" /D }

    # 9: dry run copies nothing
    $rc = Invoke-Backup "$Src;$(P t11)" -DryRun
    Assert ($rc -eq 0 -and -not (Test-Path (P 't11\a.txt'))) '-DryRun copies nothing'
} finally {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($Failures) { Write-Host "$Failures check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed' -ForegroundColor Green
