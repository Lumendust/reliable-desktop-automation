[CmdletBinding()]
param(
    [datetime]$StartDate = ([datetime]'2026-08-05'),
    [datetime]$EndDate = ([datetime]'2026-08-18'),
    [string]$AccountMapPath,
    [string]$AccountTablePath,
    [string[]]$Accounts,
    [hashtable]$SeedUrls = @{},
    [string]$WorkerPath,
    [string]$AppPath = 'C:\Tools\wechatDownload4.6\微信公众号批量下载工具4.6.exe',
    [string]$DownloadRoot = 'C:\Tools\wechatDownload4.6\下载',
    [string]$TargetRoot,
    [int]$TimeoutSeconds = 1800,
    [switch]$Resume,
    [switch]$KeepOpen
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$batchWorkingDirectory = (Get-Location).ProviderPath

if (-not [string]::IsNullOrWhiteSpace($AccountTablePath) -and -not [string]::IsNullOrWhiteSpace($AccountMapPath)) {
    throw '-AccountTablePath 和 -AccountMapPath 只能二选一。'
}
if ([string]::IsNullOrWhiteSpace($AccountTablePath) -and [string]::IsNullOrWhiteSpace($AccountMapPath)) {
    throw '请显式提供 -AccountTablePath。公开示例不包含任何真实账号映射。'
}
if ([string]::IsNullOrWhiteSpace($WorkerPath)) {
    $WorkerPath = Join-Path $PSScriptRoot 'wechat_download_automation.ps1'
}

# Dot-sourcing the worker imports its functions, but the worker also has
# same-named parameters. Preserve the batch caller's values because dot-sourcing
# runs in this scope and would otherwise restore the worker defaults (notably the
# default date range and target directory).
$batchStartDate = $StartDate
$batchEndDate = $EndDate
$batchAppPath = $AppPath
$batchDownloadRoot = $DownloadRoot
$batchTargetRoot = $TargetRoot
$batchTimeoutSeconds = $TimeoutSeconds
. $WorkerPath -NoMain
$StartDate = $batchStartDate
$EndDate = $batchEndDate
$AppPath = $batchAppPath
$DownloadRoot = $batchDownloadRoot
$TargetRoot = $batchTargetRoot
$TimeoutSeconds = $batchTimeoutSeconds
Initialize-UiAutomation

function Save-BatchManifest {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object[]]$Records
    )
    $directory = Split-Path -Parent $Path
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $json = [pscustomobject]@{
        GeneratedAt = (Get-Date).ToString('o')
        StartDate = $StartDate.ToString('yyyy-MM-dd')
        EndDate = $EndDate.ToString('yyyy-MM-dd')
        Records = $Records
    } | ConvertTo-Json -Depth 6
    $temporaryPath = "$Path.tmp"
    [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($true))
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
}

function Import-WechatAccountTable {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "找不到公众号表格：$Path"
    }
    $rows = @(Import-Csv -LiteralPath $Path -Encoding UTF8)
    if ($rows.Count -eq 0) { throw '公众号表格为空。' }
    $requiredColumns = @('SearchName', 'OutputName', 'SeedUrl')
    $actualColumns = @($rows[0].PSObject.Properties.Name)
    foreach ($column in $requiredColumns) {
        if ($column -notin $actualColumns) {
            throw "公众号表格缺少列：$column。必需列为 SearchName,OutputName,SeedUrl。"
        }
    }
    $accountsFromTable = @()
    foreach ($row in $rows) {
        $searchName = ([string]$row.SearchName).Trim()
        $outputName = ([string]$row.OutputName).Trim()
        $seedUrl = ([string]$row.SeedUrl).Trim()
        if ([string]::IsNullOrWhiteSpace($searchName) -or [string]::IsNullOrWhiteSpace($outputName)) {
            throw '公众号表格中 SearchName 和 OutputName 不能留空。'
        }
        if (-not (Test-WechatArticleUrl -Url $seedUrl)) {
            throw "公众号表格中的种子文章链接无效：$searchName"
        }
        $accountsFromTable += @{
            # Directory remains an internal compatibility key for legacy PSD1
            # maps and old manifests; CSV users only maintain SearchName.
            Directory = $searchName
            SearchName = $searchName
            OutputName = $outputName
            SeedUrl = $seedUrl
        }
    }
    if (@($accountsFromTable.SearchName | Sort-Object -Unique).Count -ne $accountsFromTable.Count) {
        throw '公众号表格含有重复 SearchName。'
    }
    return $accountsFromTable
}

function Get-SeedUrlForAccount {
    param(
        [Parameter(Mandatory = $true)]$Account,
        [Parameter(Mandatory = $true)][hashtable]$SeedUrls
    )
    if ($SeedUrls.ContainsKey($Account.SearchName)) {
        $url = [string]$SeedUrls[$Account.SearchName]
    } elseif ($SeedUrls.ContainsKey($Account.Directory)) {
        $url = [string]$SeedUrls[$Account.Directory]
    } elseif ($Account -is [hashtable] -and $Account.ContainsKey('SeedUrl') -and -not [string]::IsNullOrWhiteSpace([string]$Account.SeedUrl)) {
        $url = [string]$Account.SeedUrl
    } else {
        $url = Get-WechatSeedArticleUrl -AccountSearchName $Account.SearchName
    }
    if (-not (Test-WechatArticleUrl -Url $url)) {
        throw "种子文章链接无效：$($Account.Directory)"
    }
    return $url
}

function Ensure-DownloaderStopped {
    param([Parameter(Mandatory = $true)][string]$AppPath)
    $processes = @(Get-ProcessesByExactPath -Path $AppPath)
    if ($processes.Count -eq 0) { return }
    foreach ($process in $processes) {
        Close-DownloadProcess -Process $process
    }
    $deadline = (Get-Date).AddSeconds(10)
    do {
        if (@(Get-ProcessesByExactPath -Path $AppPath).Count -eq 0) { return }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    throw '下载器进程未能退出；为避免账号状态串扰，已停止后续公众号。'
}

function Get-SelectedAccounts {
    param(
        [Parameter(Mandatory = $true)][object[]]$ConfiguredAccounts,
        [string[]]$RequestedAccounts
    )
    if ($null -eq $RequestedAccounts -or $RequestedAccounts.Count -eq 0) { return $ConfiguredAccounts }
    # CSV selection uses SearchName directly. Directory is accepted only for
    # backward compatibility with the legacy PSD1 map and old commands.
    $selected = @($ConfiguredAccounts | Where-Object { $_.SearchName -in $RequestedAccounts -or $_.Directory -in $RequestedAccounts })
    $selectedNames = @($selected | ForEach-Object { $_.SearchName; $_.Directory } | Sort-Object -Unique)
    $missing = @($RequestedAccounts | Where-Object { $_ -notin $selectedNames })
    if ($missing.Count -gt 0) { throw "账号表中不存在公众号：$($missing -join '、')" }
    return $selected
}

if ($EndDate.Date -lt $StartDate.Date) { throw '结束日期不能早于开始日期。' }
if ([string]::IsNullOrWhiteSpace($TargetRoot)) {
    $TargetRoot = Get-DefaultWechatTargetRoot
}
if (-not [System.IO.Path]::IsPathRooted($TargetRoot)) {
    $TargetRoot = Join-Path $batchWorkingDirectory $TargetRoot
}
$TargetRoot = [System.IO.Path]::GetFullPath($TargetRoot)
Write-Output "TARGET_ROOT=$TargetRoot"
if (-not (Test-Path -LiteralPath $WorkerPath -PathType Leaf)) { throw "找不到单账号脚本: $WorkerPath" }
if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) { throw "找不到下载器: $AppPath" }
if (-not [string]::IsNullOrWhiteSpace($AccountTablePath)) {
    $configuredAccounts = @(Import-WechatAccountTable -Path $AccountTablePath)
} else {
    if (-not (Test-Path -LiteralPath $AccountMapPath -PathType Leaf)) { throw "找不到公众号映射表: $AccountMapPath" }
    $accountMap = Import-PowerShellDataFile -Path $AccountMapPath
    $configuredAccounts = @($accountMap.Accounts)
}
if (@($configuredAccounts.Directory | Sort-Object -Unique).Count -ne $configuredAccounts.Count) { throw '映射表含有重复目录名。' }
$selectedAccounts = @(Get-SelectedAccounts -ConfiguredAccounts $configuredAccounts -RequestedAccounts $Accounts)
$manifestPath = Join-Path $TargetRoot '_wechat_download_manifest.json'
$records = @()
if ($Resume -and (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    $records = @((Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json).Records)
}

foreach ($account in $selectedAccounts) {
    $prior = @($records | Where-Object { $_.Directory -eq $account.Directory } | Select-Object -Last 1)
    if ($Resume -and $prior.Count -eq 1 -and $prior[0].Status -eq 'archived') {
        Write-Output "SKIP_ARCHIVED=$($account.Directory)"
        continue
    }

    $outputAccountName = [string]$account.SearchName
    if ($account -is [hashtable] -and $account.ContainsKey('OutputName') -and -not [string]::IsNullOrWhiteSpace([string]$account.OutputName)) {
        $outputAccountName = [string]$account.OutputName
    }
    $outputDirectoryName = ConvertTo-WechatDirectoryName -Name $outputAccountName
    New-Item -ItemType Directory -Path (Join-Path $TargetRoot $outputDirectoryName) -Force | Out-Null
    $startedAt = Get-Date
    $output = @()
    $status = 'failed'
    $diagnosticRunId = [guid]::NewGuid().ToString('N')
    try {
        $seedUrl = Get-SeedUrlForAccount -Account $account -SeedUrls $SeedUrls
        if ([string]::IsNullOrWhiteSpace($seedUrl)) {
            $status = 'awaiting_seed_link'
            $output += '尚未取得经验证的种子文章链接。'
        } else {
            $workerExitCode = $null
            # A pending key result is allowed three minutes. Then the worker
            # exits and the next attempt starts with a genuinely fresh downloader.
            # The worker has its own bounded key wait. Keep a larger outer guard,
            # but do not leave a hung attempt alive for a full six minutes.
            $AttemptTimeoutSeconds = 330
            for ($attempt = 1; $attempt -le 5; $attempt++) {
                Ensure-DownloaderStopped -AppPath $AppPath
                $watchdog = Start-Job -ScriptBlock {
                    param($sec, $appPath)
                    Start-Sleep -Seconds $sec
                    $dir = Split-Path -Parent $appPath
                    Get-WmiObject Win32_Process -Filter "Name='powershell.exe'" |
                        Where-Object { $_.CommandLine -like '*wechat_download_automation.ps1*' } |
                        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
                    Get-Process -ErrorAction SilentlyContinue |
                        Where-Object { $_.Path -and $_.Path.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase) } |
                        ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
                } -ArgumentList $AttemptTimeoutSeconds, $AppPath
                $attemptOutput = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $WorkerPath `
                    -AccountName $account.Directory `
                    -WechatSearchName $account.SearchName `
                    -OutputAccountName $outputAccountName `
                    -ArticleUrl $seedUrl `
                    -StartDate $StartDate `
                    -EndDate $EndDate `
                    -AppPath $AppPath `
                    -DownloadRoot $DownloadRoot `
                    -TargetRoot $TargetRoot `
                    -TimeoutSeconds $TimeoutSeconds `
                    -DiagnosticRunId $diagnosticRunId `
                    -WorkerAttempt $attempt `
                    -UseWechatSearchHandoff)
                $workerExitCode = $LASTEXITCODE
                $attemptTimedOut = ($watchdog.State -eq 'Completed')
                Stop-Job -Job $watchdog -ErrorAction SilentlyContinue
                Remove-Job -Job $watchdog -Force -ErrorAction SilentlyContinue
                if ($attemptTimedOut) {
                    Ensure-DownloaderStopped -AppPath $AppPath
                    $output += "ATTEMPT_TIMEOUT=$($account.Directory):attempt=$attempt;seconds=$AttemptTimeoutSeconds"
                }
                $output += "WORKER_ATTEMPT=$attempt"
                $output += $attemptOutput
                if ($workerExitCode -eq 0) { break }
                if ($attempt -lt 5) {
                    $keyFailure = Test-WechatKeyConfirmationFailure -Text ($attemptOutput -join "`n")
                    Write-Output "KEY_RETRY=$($account.Directory):attempt=$attempt;keyFailure=$keyFailure"
                    Ensure-DownloaderStopped -AppPath $AppPath
                    Start-Sleep -Seconds 1
                    continue
                }
                break
            }
            if ($workerExitCode -ne 0) { throw "单账号脚本退出码：$workerExitCode" }
            $copyMatch = [regex]::Match(($output -join "`n"), '(?m)^COPIED=(?<count>\d+)$')
            if (-not $copyMatch.Success) { throw '单账号脚本没有返回归档数量，未标记为完成。' }
            $status = if ([int]$copyMatch.Groups['count'].Value -gt 0) { 'archived' } else { 'no_in_range_articles' }
        }
    } catch {
        $output += $_.Exception.Message
    } finally {
        if (-not $KeepOpen) { Ensure-DownloaderStopped -AppPath $AppPath }
    }
    $records += [pscustomobject]@{
        Directory = $account.Directory; SearchName = $account.SearchName; OutputName = $outputAccountName; Status = $status
        OutputDirectory = $outputDirectoryName
        StartedAt = $startedAt.ToString('o'); FinishedAt = (Get-Date).ToString('o'); Detail = ($output -join "`n")
    }
    Save-BatchManifest -Path $manifestPath -Records $records
    Write-Output "ACCOUNT_STATUS=$($account.Directory):$status"
    if ($status -eq 'failed') {
        $detail = (($output -join "`n") -replace "[\r\n]+", ' | ')
        Write-Output "ACCOUNT_DETAIL=$detail"
    }
}
