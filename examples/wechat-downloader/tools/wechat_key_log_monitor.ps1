param(
    [string]$LogRoot,
    [int]$DurationSeconds = 300,
    [int]$PollMilliseconds = 1000
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$workerPath = Join-Path $PSScriptRoot 'wechat_download_automation.ps1'
if (-not (Test-Path -LiteralPath $workerPath -PathType Leaf)) {
    throw "Worker script not found: $workerPath"
}
if ([string]::IsNullOrWhiteSpace($LogRoot)) {
    $LogRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'output'
}
. $workerPath -NoMain

function Get-LatestDownloaderLogSnapshot {
    # Observe one file only. Get-DownloaderLogText intentionally combines the two
    # newest files for the worker, but a file rollover changes their ordering and can
    # make an old failure look like a new result to a long-lived monitor.
    $file = Get-ChildItem -LiteralPath $LogRoot -Filter 'log*.txt' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc, Name -Descending |
        Select-Object -First 1
    if ($null -eq $file) {
        return [pscustomobject]@{ Path = ''; Length = 0L; Text = '' }
    }
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8) } catch { }
    return [pscustomobject]@{ Path = $file.FullName; Length = [int64]$text.Length; Text = $text }
}

function Get-CurrentRunLogDelta {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][datetime]$Since
    )
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $linesSinceStart = @()
    foreach ($line in ($Text -split '\r?\n')) {
        if ($line -notmatch '^\[(?<stamp>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]') { continue }
        try {
            $stamp = [datetime]::ParseExact($matches['stamp'], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        } catch {
            continue
        }
        if ($stamp -ge $Since.AddSeconds(-1)) {
            $linesSinceStart += $line
        }
    }
    return ($linesSinceStart -join "`n")
}

$startedAt = Get-Date
$baselineSnapshot = Get-LatestDownloaderLogSnapshot
$lastFingerprint = Get-TextFingerprint -Text $baselineSnapshot.Text
$successPattern = '\u83b7\u53d6\u5bc6\u94a5\u6210\u529f|\u5bc6\u94a5\u83b7\u53d6\u6210\u529f|\u5df2\u83b7\u53d6\u5bc6\u94a5|\u83b7\u53d6\u5bc6\u94a5\u5b8c\u6210'
$failurePattern = '\u83b7\u53d6\u5bc6\u94a5\u5931\u8d25|\u5bc6\u94a5\u83b7\u53d6\u5931\u8d25'
$deadline = $startedAt.AddSeconds($DurationSeconds)
$nextProgressAt = $startedAt.AddSeconds(15)

Write-Output ('KEY_LOG_MONITOR_STARTED`t{0}`tduration={1}s`troot={2}' -f $startedAt.ToString('o'), $DurationSeconds, $LogRoot)

while ((Get-Date) -lt $deadline) {
    $currentSnapshot = Get-LatestDownloaderLogSnapshot
    $delta = Get-CurrentRunLogDelta -Text $currentSnapshot.Text -Since $startedAt
    $fingerprint = Get-TextFingerprint -Text $currentSnapshot.Text
    $result = 'pending'
    if ($delta -match $successPattern) {
        $result = 'success'
    } elseif ($delta -match $failurePattern) {
        $result = 'failure'
    }

    if ($fingerprint -ne $lastFingerprint) {
        $elapsed = ((Get-Date) - $startedAt).TotalSeconds
        Write-Output ('KEY_LOG_CHANGE`t{0}`telapsed={1:N3}s`tresult={2}`tlength={3}`ttext={4}' -f (Get-Date).ToString('o'), $elapsed, $result, $delta.Length, (Get-RedactedDownloaderLog -Text $delta))
        $lastFingerprint = $fingerprint
    }

    if ((Get-Date) -ge $nextProgressAt) {
        Write-Output ('KEY_WAIT_PROGRESS`t{0}`telapsed={1:N3}s`tresult=pending`twaited={2}s' -f (Get-Date).ToString('o'), ((Get-Date) - $startedAt).TotalSeconds, [int]((Get-Date) - $startedAt).TotalSeconds)
        $nextProgressAt = $nextProgressAt.AddSeconds(15)
    }

    if ($result -ne 'pending') {
        Write-Output ('KEY_RESULT`t{0}`telapsed={1:N3}s`tsource=file' -f $result, ((Get-Date) - $startedAt).TotalSeconds)
        exit 0
    }
    Start-Sleep -Milliseconds $PollMilliseconds
}

Write-Output ('KEY_RESULT_TIMEOUT`t{0}`telapsed={1:N3}s`twaited={2}s`tnote=no-explicit-success-or-failure' -f (Get-Date).ToString('o'), ((Get-Date) - $startedAt).TotalSeconds, $DurationSeconds)
exit 2
