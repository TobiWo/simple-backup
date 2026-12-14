<#
.SYNOPSIS
    Back up folders with robocopy. Each config line copies one source folder to 1-3 targets.

.DESCRIPTION
    Config line format:   source ; target1 [; target2 [; target3]]
    Use '|' instead of ';' on lines where a path contains ';'. Lines starting with '#' are
    comments. Paths must be absolute and may contain %ENV% variables.
    A file is skipped when name, size and modified time match (robocopy default).

.PARAMETER ConfigFile
    Config file. Default: backup.conf next to this script.
.PARAMETER DryRun
    Only list what would be copied or deleted (robocopy /L).
.PARAMETER Mirror
    Also delete files in the targets that no longer exist in the source (robocopy /MIR).
.PARAMETER LogDir
    Folder for one log file per run. Default: logs next to this script.

.EXAMPLE
    .\backup.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = (Join-Path $PSScriptRoot 'backup.conf'),
    [switch]$DryRun,
    [switch]$Mirror,
    [string]$LogDir = (Join-Path $PSScriptRoot 'logs')
)

$ErrorActionPreference = 'Stop'
$LogRetentionDays = 90
$MaxTargets = 3

function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    Write-Host $line
    # Unicode (UTF-16) because robocopy appends to the same file via /UNILOG+.
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding Unicode
}

# Full path without trailing '\' (robocopy reads "D:\my dir\" as an escaped quote), except drive roots.
function Get-FullPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full -match ':$') { $full += '\' }
    $full
}

# True if $Path is $Parent itself or lies below it.
function Test-PathInside([string]$Path, [string]$Parent) {
    ($Path.TrimEnd('\') + '\').StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

# Parses one config line into a job; throws a readable message if the line is invalid.
function ConvertTo-Job([string]$Line, [int]$LineNo) {
    $sep = if ($Line.Contains('|')) { '|' } else { ';' }
    $fields = @($Line.Split($sep) | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_.Trim().Trim('"')) })
    if ($fields.Count -lt 2 -or $fields.Count -gt $MaxTargets + 1) {
        throw "expected a source and 1-$MaxTargets targets, found $($fields.Count - 1) target(s)"
    }
    $paths = foreach ($f in $fields) {
        if ($f -eq '') { throw 'empty field (doubled or trailing separator?)' }
        if ($f -notmatch '^([A-Za-z]:\\|\\\\[^\\])') { throw "not an absolute path: '$f'" }
        try { Get-FullPath $f } catch { throw "invalid path: '$f'" }
    }
    $source = $paths[0]
    $targets = @($paths[1..($paths.Count - 1)])
    for ($i = 0; $i -lt $targets.Count; $i++) {
        $t = $targets[$i]
        # Target inside source makes robocopy copy into itself; source inside target gets purged by /MIR.
        if ((Test-PathInside $t $source) -or (Test-PathInside $source $t)) {
            throw "target '$t' overlaps source '$source' (same folder or nested)"
        }
        if ($targets[($i + 1)..$targets.Count] -contains $t) { throw "duplicate target '$t'" }
        if ($Mirror -and $t -eq [IO.Path]::GetPathRoot($t)) {
            throw "refusing to mirror into drive root '$t' (would delete everything else on it); use a subfolder"
        }
    }
    [pscustomobject]@{ Line = $LineNo; Source = $source; Targets = $targets }
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Get-ChildItem -LiteralPath $LogDir -Filter 'backup_*.log' |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
    Remove-Item
$script:LogFile = Join-Path $LogDir ('backup_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

$modeText = $(if ($DryRun) { ' [dry run]' }) + $(if ($Mirror) { ' [mirror]' })
Write-Log "Backup started$modeText. Config: $ConfigFile"

if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
    Write-Log "CONFIG ERROR file not found: $ConfigFile"
    exit 1
}

# Validate the whole config before copying anything.
$jobs = @()
$configErrors = @()
$lineNo = 0
foreach ($raw in Get-Content -LiteralPath $ConfigFile -Encoding UTF8) {
    $lineNo++
    $line = $raw.Trim()
    if ($line -eq '' -or $line.StartsWith('#')) { continue }
    try { $jobs += ConvertTo-Job $line $lineNo }
    catch { $configErrors += "line ${lineNo}: $($_.Exception.Message)" }
}
if (-not $jobs -and -not $configErrors) { $configErrors += 'no backup jobs found' }
if ($configErrors) {
    $configErrors | ForEach-Object { Write-Log "CONFIG ERROR $_" }
    Write-Log 'Nothing copied.'
    exit 1
}

$robocopyArgs = @(
    $(if ($Mirror) { '/MIR' } else { '/E' }),
    '/COPY:DAT', '/DCOPY:DAT',      # data, attributes, timestamps; no ACLs, so no admin needed
    '/R:2', '/W:5',                 # default is 1,000,000 retries x 30 s
    '/MT:8',
    '/XJ',                          # skip junctions/symlinks (loops like "Application Data")
    '/FFT',                         # 2 s time tolerance, else FAT/exFAT targets re-copy everything
    '/NP', '/NDL',
    '/XD', '$RECYCLE.BIN', 'System Volume Information',
    '/XF', 'Thumbs.db', '~$*', '*.tmp',
    "/UNILOG+:$script:LogFile", '/TEE'
)
if ($DryRun) { $robocopyArgs += '/L' }

$failed = $false
foreach ($job in $jobs) {
    $src = $job.Source
    try {
        if (-not (Test-Path -LiteralPath $src -PathType Container)) {
            throw "source folder not found: $src"
        }
        # An empty source with /MIR would wipe the backup (e.g. an unmounted or emptied disk).
        if ($Mirror -and -not (Get-ChildItem -LiteralPath $src -Force | Select-Object -First 1)) {
            throw "source is empty, refusing to mirror: $src"
        }
        foreach ($dst in $job.Targets) {
            $root = [IO.Path]::GetPathRoot($dst)
            if (-not (Test-Path -LiteralPath $root)) {
                Write-Log "FAILED line $($job.Line): target drive/share not available: $root ($dst)"
                $failed = $true
                continue
            }
            Write-Log "START  $src -> $dst"
            & robocopy.exe $src $dst @robocopyArgs
            $rc = $LASTEXITCODE
            # robocopy: 0-7 success (bit 1 = files copied), 8+ = some copies failed.
            $result = if ($rc -ge 8) { 'FAILED' } elseif ($rc -band 1) { if ($DryRun) { 'WOULD COPY' } else { 'COPIED' } } else { 'OK, up to date' }
            if ($rc -ge 8) { $failed = $true }
            Write-Log "$result (robocopy exit $rc)  $src -> $dst"
        }
    } catch {
        Write-Log "FAILED line $($job.Line): $($_.Exception.Message)"
        $failed = $true
    }
}

Write-Log ("Backup finished: {0}. Log: {1}" -f $(if ($failed) { 'with ERRORS' } else { 'OK' }), $script:LogFile)
exit [int]$failed
