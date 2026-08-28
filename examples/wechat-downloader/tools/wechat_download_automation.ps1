[CmdletBinding()]
param(
    [string]$AccountName,
    [string]$WechatSearchName,
    [string]$OutputAccountName,
    [string]$ArticleUrl,
    [datetime]$StartDate = ([datetime]'2026-08-05'),
    [datetime]$EndDate = ([datetime]'2026-08-18'),
    [string]$AppPath = 'C:\Tools\wechatDownload4.6\微信公众号批量下载工具4.6.exe',
    [string]$DownloadRoot = 'C:\Tools\wechatDownload4.6\下载',
    [string]$TargetRoot,
    [int]$TimeoutSeconds = 1800,
    [switch]$SkipHumanCheckpoint,
    [switch]$UseWechatSearchHandoff,
    # Measured valid profile links appeared within about 30s in the current batch.
    # Keep a 15s margin while avoiding a full minute on a dead attempt.
    [int]$WechatHandoffWaitSeconds = 45,
    [int]$WechatProfilePasteDeadlineSeconds = 20,
    [int]$WechatPreSubmitDelaySeconds = 7,
    [int]$WechatIdRequestCount = 1,
    # The downloader can finish key capture well after the handoff itself.
    # Keep this separate from the short link-generation/paste window.
    # Measured successful key results took at most about 153s from link detection
    # in the current batch. Keep a bounded 17s margin over that observation.
    [int]$WechatKeyResultWaitSeconds = 170,
    # Diagnostic switch for handoff-doc Test 1 (automated paste, human Enter).
    # 0 = normal operation: the script sends Enter itself.
    [int]$PauseBeforeEnterSeconds = 0,
    [string]$DiagnosticRunId,
    [int]$WorkerAttempt = 1,
    [switch]$KeyOnly,
    # Diagnostic mode: copy the generated verification link to the clipboard but
    # do not open 搜一搜 and do not send Enter. This mirrors the user's manual
    # observation that key capture can succeed without a WeChat handoff.
    [switch]$NoWechatSubmit,
    # Diagnostic mode: paste into the WeChat top bar but deliberately do not send Enter.
    [switch]$WechatPasteOnly,
    [switch]$KeepOpen,
    [switch]$NoMain
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-TextFingerprint {
    param([AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash) -replace '-', '').Substring(0, 12).ToLowerInvariant()
    } finally {
        $sha256.Dispose()
    }
}

function Write-WechatKeyDiagnostic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$Account,
        [Parameter(Mandatory = $true)][int]$WorkerAttempt,
        [Parameter(Mandatory = $true)][string]$Event,
        [long]$ElapsedMs = -1,
        [hashtable]$Details = @{}
    )
    try {
        $directory = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($directory)) {
            [System.IO.Directory]::CreateDirectory($directory) | Out-Null
        }
        $record = [ordered]@{
            Timestamp = (Get-Date).ToString('o')
            RunId = $RunId
            Account = $Account
            WorkerAttempt = $WorkerAttempt
            WorkerPid = $PID
            Event = $Event
            ElapsedMs = $ElapsedMs
            Details = $Details
        }
        $line = ([pscustomobject]$record | ConvertTo-Json -Depth 6 -Compress) + [Environment]::NewLine
        [System.IO.File]::AppendAllText($Path, $line, [System.Text.UTF8Encoding]::new($false))
    } catch {
        # Diagnostics must never alter the downloader workflow or retry behavior.
    }
}

function Get-ArticlePublishDate {
    param([Parameter(Mandatory = $true)][string]$Html)

    $patterns = @(
        'id=["'']publish_time["''][^>]*>\s*([^<]+)',
        'id=["'']publish_time["''][^>]*value=["'']([^"'']+)',
        'publish_time[^>]*>\s*([^<]+)',
        '(?m)^\s*_+\s*(20\s*\d{2}\s*年\s*\d{1,2}\s*月\s*\d{1,2}\s*日(?:\s+\d{1,2}:\d{2})?)\s*_+'
    )
    foreach ($pattern in $patterns) {
        $match = [regex]::Match($Html, $pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $match.Success) { continue }
        $raw = [System.Net.WebUtility]::HtmlDecode($match.Groups[1].Value).Trim()
        $dateMatch = [regex]::Match($raw, '(?<year>20\s*\d{2})\s*年\s*(?<month>\d{1,2})\s*月\s*(?<day>\d{1,2})\s*日(?:\s+(?<hour>\d{1,2}):(?<minute>\d{2}))?')
        if ($dateMatch.Success) {
            $hour = if ($dateMatch.Groups['hour'].Success) { [int]$dateMatch.Groups['hour'].Value } else { 0 }
            $minute = if ($dateMatch.Groups['minute'].Success) { [int]$dateMatch.Groups['minute'].Value } else { 0 }
            return [datetime]::new(
                [int]([regex]::Replace($dateMatch.Groups['year'].Value, '\s', '')),
                [int]$dateMatch.Groups['month'].Value,
                [int]$dateMatch.Groups['day'].Value,
                $hour,
                $minute,
                0
            )
        }
    }
    return $null
}

function Test-ArticleDateInRange {
    param(
        [Parameter(Mandatory = $true)][datetime]$Date,
        [Parameter(Mandatory = $true)][datetime]$StartDate,
        [Parameter(Mandatory = $true)][datetime]$EndDate
    )
    $day = $Date.Date
    return $day -ge $StartDate.Date -and $day -le $EndDate.Date
}

function New-DownloadFileSnapshot {
    param([Parameter(Mandatory = $true)][string]$SourceDirectory)
    $snapshot = @{}
    if (-not (Test-Path -LiteralPath $SourceDirectory -PathType Container)) { return $snapshot }
    foreach ($file in (Get-ChildItem -LiteralPath $SourceDirectory -File -Force | Where-Object { $_.Extension -in '.md', '.html' })) {
        $snapshot[$file.FullName] = [pscustomobject]@{
            LastWriteTimeUtc = $file.LastWriteTimeUtc
            Length = $file.Length
        }
    }
    return $snapshot
}

function Test-FileChangedSinceSnapshot {
    param(
        [Parameter(Mandatory = $true)][System.IO.FileInfo]$File,
        [Parameter(Mandatory = $true)][hashtable]$Snapshot
    )
    if (-not $Snapshot.ContainsKey($File.FullName)) { return $true }
    $previous = $Snapshot[$File.FullName]
    return $File.Length -ne $previous.Length -or $File.LastWriteTimeUtc -ne $previous.LastWriteTimeUtc
}

function Get-ArticleFilesInRange {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][datetime]$StartDate,
        [Parameter(Mandatory = $true)][datetime]$EndDate,
        [datetime]$RunStartedAt = [datetime]::MinValue,
        [hashtable]$BeforeDownloadSnapshot = $null
    )
    if (-not (Test-Path -LiteralPath $SourceDirectory -PathType Container)) {
        return @()
    }
    $matches = @()
    foreach ($file in (Get-ChildItem -LiteralPath $SourceDirectory -Filter '*.md' -File -Force)) {
        try {
            if ($RunStartedAt -ne [datetime]::MinValue -and $file.LastWriteTime -lt $RunStartedAt.AddSeconds(-2)) {
                continue
            }
            if ($null -ne $BeforeDownloadSnapshot -and -not (Test-FileChangedSinceSnapshot -File $file -Snapshot $BeforeDownloadSnapshot)) {
                continue
            }
            $date = Get-ArticlePublishDate -Html (Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 -ErrorAction Stop)
            if ($null -ne $date -and (Test-ArticleDateInRange -Date $date -StartDate $StartDate -EndDate $EndDate)) {
                $matches += [pscustomobject]@{ File = $file; PublishDate = $date }
            }
        } catch {
            Write-Verbose "跳过无法读取的文件: $($file.FullName) ($($_.Exception.Message))"
        }
    }
    return $matches
}

function Copy-ArticlesInRange {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$DestinationDirectory,
        [Parameter(Mandatory = $true)][datetime]$StartDate,
        [Parameter(Mandatory = $true)][datetime]$EndDate,
        [datetime]$RunStartedAt = [datetime]::MinValue,
        [hashtable]$BeforeDownloadSnapshot = $null
    )
    New-Item -ItemType Directory -Path $DestinationDirectory -Force | Out-Null
    $matches = @(Get-ArticleFilesInRange -SourceDirectory $SourceDirectory -StartDate $StartDate -EndDate $EndDate -RunStartedAt $RunStartedAt -BeforeDownloadSnapshot $BeforeDownloadSnapshot)
    $verified = @()
    foreach ($match in $matches) {
        $destinationPath = Join-Path $DestinationDirectory $match.File.Name
        Copy-Item -LiteralPath $match.File.FullName -Destination $destinationPath -Force
        $destinationFile = Get-Item -LiteralPath $destinationPath -ErrorAction Stop
        if ($destinationFile.Length -ne $match.File.Length) {
            throw "归档后的 Markdown 文件长度不一致：$($match.File.Name)"
        }
        $sourceHash = (Get-FileHash -LiteralPath $match.File.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        $destinationHash = (Get-FileHash -LiteralPath $destinationFile.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($sourceHash -ne $destinationHash) {
            throw "归档后的 Markdown 校验失败：$($match.File.Name)"
        }
        $verified += [pscustomobject]@{
            File = $match.File
            PublishDate = $match.PublishDate
            DestinationFile = $destinationFile
            Sha256 = $sourceHash
        }
    }
    return $verified
}

function Remove-RunHtmlFiles {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][object[]]$CopiedArticles,
        [Parameter(Mandatory = $true)][datetime]$RunStartedAt,
        [hashtable]$BeforeDownloadSnapshot = $null
    )
    $removed = @()
    foreach ($article in $CopiedArticles) {
        $markdown = $article.File
        if ($null -eq $markdown -or $markdown.Extension -ine '.md') { continue }
        if ($markdown.LastWriteTime -lt $RunStartedAt.AddSeconds(-2)) { continue }
        if ($null -ne $BeforeDownloadSnapshot -and -not (Test-FileChangedSinceSnapshot -File $markdown -Snapshot $BeforeDownloadSnapshot)) { continue }
        $htmlPath = Join-Path $SourceDirectory ($markdown.BaseName + '.html')
        if (-not (Test-Path -LiteralPath $htmlPath -PathType Leaf)) { continue }
        $html = Get-Item -LiteralPath $htmlPath
        if ($html.LastWriteTime -lt $RunStartedAt.AddSeconds(-2)) { continue }
        if ($null -ne $BeforeDownloadSnapshot -and -not (Test-FileChangedSinceSnapshot -File $html -Snapshot $BeforeDownloadSnapshot)) { continue }
        Remove-Item -LiteralPath $html.FullName -Force
        $removed += $html
    }
    return $removed
}

function Initialize-UiAutomation {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    Add-Type -AssemblyName System.Windows.Forms
}

function Get-ProcessesByExactPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $matches = @()
    foreach ($process in (Get-Process -ErrorAction SilentlyContinue)) {
        try {
            if ($process.Path -and ([System.IO.Path]::GetFullPath($process.Path) -ieq $fullPath)) {
                $matches += $process
            }
        } catch { }
    }
    return $matches
}

function Get-ProcessByExactPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    return @((Get-ProcessesByExactPath -Path $Path))[0]
}

function Get-UiWindowForProcess {
    param([Parameter(Mandatory = $true)][int]$ProcessId)
    try {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $processCondition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty,
            $ProcessId
        )
        $all = $root.FindAll(
            [System.Windows.Automation.TreeScope]::Children,
            $processCondition
        )
        foreach ($element in $all) {
            try {
                if ($element.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window) {
                    return $element
                }
            } catch { }
        }
        return $null
    } catch {
        return $null
    }
}

function Get-UiWindowByTitle {
    param([Parameter(Mandatory = $true)][string]$TitlePattern)
    try {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $windowCondition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Window
        )
        $all = $root.FindAll(
            [System.Windows.Automation.TreeScope]::Children,
            $windowCondition
        )
        foreach ($element in $all) {
            try {
                if ($element.Current.Name -like "*$TitlePattern*") {
                    return $element
                }
            } catch { }
        }
        return $null
    } catch {
        return $null
    }
}

function Wait-UiWindow {
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [string]$TitlePattern = '微信公众号文章批量下载工具4.6',
        [int]$WaitSeconds = 30
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $window = Get-UiWindowForProcess -ProcessId $ProcessId
        if ($null -eq $window -and -not [string]::IsNullOrWhiteSpace($TitlePattern)) {
            $window = Get-UiWindowByTitle -TitlePattern $TitlePattern
        }
        if ($null -ne $window) { return $window }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    throw "找不到公众号下载软件的 UI 窗口。请确认软件在当前桌面会话中打开。PID=$ProcessId"
}

function Get-UiDescendants {
    param([Parameter(Mandatory = $true)]$Root)
    # Page navigation can invalidate a UI Automation element between discovery
    # and traversal. Treat that transient state as "not ready" so callers can
    # rediscover the live window instead of aborting the account run.
    try {
        return $Root.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition
        )
    } catch {
        return @()
    }
}

function Find-UiElementByName {
    param(
        [Parameter(Mandatory = $true)]$Root,
        [Parameter(Mandatory = $true)][string]$Name,
        [System.Windows.Automation.ControlType]$ControlType
    )
    foreach ($element in (Get-UiDescendants -Root $Root)) {
        try {
            if ($element.Current.Name -ne $Name) { continue }
            if ($null -ne $ControlType -and $element.Current.ControlType -ne $ControlType) { continue }
            return $element
        } catch { }
    }
    return $null
}

function Invoke-UiElement {
    param([Parameter(Mandatory = $true)]$Element)
    try {
        if ($Element.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            $Element.SetFocus()
            [System.Windows.Forms.SendKeys]::SendWait(' ')
            return
        }
    } catch { }
    try {
        $pattern = $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $pattern.Invoke()
        return
    } catch { }
    try {
        $pattern = $Element.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        $pattern.Select()
        return
    } catch { }
    $Element.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
}

function Set-UiText {
    param(
        [Parameter(Mandatory = $true)]$Element,
        [Parameter(Mandatory = $true)][string]$Value
    )
    # Prefer the target control's ValuePattern. Keyboard paste can silently
    # land in a different Qt editor when focus changes during startup, so every
    # write must be read back from the same element before it is accepted.
    try {
        $processId = [int]$Element.Current.ProcessId
        Invoke-UiClickAtCenter -Element $Element -ExpectedProcessId $processId -Description '下载器文本输入框'
        Set-ClipboardWithRetry -Value $Value
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 300
        if ((Get-UiValue -Element $Element) -eq $Value) { return }
    } catch { }
    try {
        $pattern = $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $pattern.SetValue($Value)
        Start-Sleep -Milliseconds 150
        if ((Get-UiValue -Element $Element) -eq $Value) { return }
    } catch {
    }
    throw "无法向 UI 控件写入并校验文本。期望值指纹: $(Get-TextFingerprint -Text $Value)"
}

function ConvertTo-WechatDirectoryName {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { throw '公众号名称不能为空，无法建立归档目录。' }
    $safe = [regex]::Replace($Name, '[\\/:*?"<>|]', '_').Trim()
    $safe = $safe.TrimEnd([char[]]@('.', ' '))
    if ([string]::IsNullOrWhiteSpace($safe)) { throw '公众号名称经文件名清理后为空，无法建立归档目录。' }
    return $safe
}

function Get-DefaultWechatTargetRoot {
    # Keep the public example self-contained. Users can override this with
    # -TargetRoot when they want a different archive location.
    $projectRoot = Split-Path -Parent $PSScriptRoot
    return Join-Path $projectRoot 'output'
}

function Set-ClipboardWithRetry {
    param(
        [Parameter(Mandatory = $true)][string]$Value,
        [int]$MaxAttempts = 4,
        [int]$RetryDelayMilliseconds = 150
    )
    $lastError = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            Set-Clipboard -Value $Value -ErrorAction Stop
            return
        } catch {
            $lastError = $_.Exception
            if ($attempt -lt $MaxAttempts) {
                Start-Sleep -Milliseconds $RetryDelayMilliseconds
            }
        }
    }
    throw "系统剪贴板连续 $MaxAttempts 次写入失败：$($lastError.Message)"
}

function Set-DateSpinnerText {
    param(
        [Parameter(Mandatory = $true)]$Element,
        [Parameter(Mandatory = $true)][string]$Value
    )
    # Qt's date spinner accepts the same direct keystrokes as the manual flow,
    # but can ignore a clipboard paste while the control is being rebuilt.
    $processId = [int]$Element.Current.ProcessId
    Invoke-UiClickAtCenter -Element $Element -ExpectedProcessId $processId -Description '下载器日期输入框'
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    [System.Windows.Forms.SendKeys]::SendWait($Value)
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    Start-Sleep -Milliseconds 300
    if ((Get-UiValue -Element $Element) -ne $Value) {
        throw "日期控件未接受键盘输入：$(Get-TextFingerprint -Text $Value)"
    }
}

function Get-UiValue {
    param([Parameter(Mandatory = $true)]$Element)
    try {
        $pattern = $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        return [string]$pattern.Current.Value
    } catch {
        try { return [string]$Element.Current.Name } catch { return '' }
    }
}

function Get-WechatProfileUrlFromText {
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $matches = [regex]::Matches(
        $Text,
        'https://mp\.weixin\.qq\.com/mp/profile_ext\?[^\s]+',
        [Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    if ($matches.Count -gt 0) { return $matches[$matches.Count - 1].Value }
    return $null
}

function Test-WechatKeyListenerReady {
    param([AllowEmptyString()][string]$Text)
    return -not [string]::IsNullOrWhiteSpace($Text) -and $Text -match '开始获取密钥'
}

function Test-WechatPasteDeadline {
    param(
        [Parameter(Mandatory = $true)][datetime]$StartedAt,
        [Parameter(Mandatory = $true)][datetime]$Now,
        [Parameter(Mandatory = $true)][int]$DeadlineSeconds
    )
    return $Now -le $StartedAt.AddSeconds($DeadlineSeconds)
}

function Get-DateInputValues {
    param(
        [Parameter(Mandatory = $true)][datetime]$StartDate,
        [Parameter(Mandatory = $true)][datetime]$EndDate
    )
    return [pscustomobject]@{
        Start = $StartDate.ToString('yyyy/MM/dd')
        End = $EndDate.ToString('yyyy/MM/dd')
    }
}

function Find-UiElementByAutomationId {
    param(
        [Parameter(Mandatory = $true)]$Root,
        [Parameter(Mandatory = $true)][string]$AutomationId,
        [System.Windows.Automation.ControlType]$ControlType
    )
    foreach ($element in (Get-UiDescendants -Root $Root)) {
        try {
            if ($element.Current.AutomationId -ne $AutomationId) { continue }
            if ($null -ne $ControlType -and $element.Current.ControlType -ne $ControlType) { continue }
            return $element
        } catch { }
    }
    return $null
}

function Find-UiElementByClassName {
    param(
        [Parameter(Mandatory = $true)]$Root,
        [Parameter(Mandatory = $true)][string]$ClassName,
        [System.Windows.Automation.ControlType]$ControlType
    )
    foreach ($element in (Get-UiDescendants -Root $Root)) {
        try {
            if ($element.Current.ClassName -ne $ClassName) { continue }
            if ($null -ne $ControlType -and $element.Current.ControlType -ne $ControlType) { continue }
            return $element
        } catch { }
    }
    return $null
}

function Find-WechatBrowserWindow {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $windows = $root.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition
    )
    foreach ($window in $windows) {
        try {
            if ($window.Current.ClassName -notlike 'Chrome_WidgetWin_*' -or $window.Current.IsOffscreen) { continue }
            $ownerProcName = ''
            try { $ownerProcName = (Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue).ProcessName } catch { $ownerProcName = '' }
            if ($ownerProcName -notmatch 'WeChat|Weixin') { continue }
            $document = Find-UiElementByAutomationId -Root $window -AutomationId 'RootWebArea' -ControlType ([System.Windows.Automation.ControlType]::Document)
            if ($null -eq $document) { continue }
            $documentUrl = Get-UiValue -Element $document
            if ($documentUrl -match '^(?:weixin://|https://mp\.weixin\.qq\.com/)' -or $window.Current.Name -eq '微信') { return $window }
        } catch { }
    }
    return $null
}

function Find-WechatBrowserHandoffTarget {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $windows = $root.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition
    )
    foreach ($window in $windows) {
        try {
            if ($window.Current.ClassName -notlike 'Chrome_WidgetWin_*' -or $window.Current.IsOffscreen) { continue }
            $ownerProcName = ''
            try { $ownerProcName = (Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue).ProcessName } catch { $ownerProcName = '' }
            if ($ownerProcName -notmatch 'WeChat|Weixin') { continue }
            $document = Find-UiElementByAutomationId -Root $window -AutomationId 'RootWebArea' -ControlType ([System.Windows.Automation.ControlType]::Document)
            if ($null -eq $document) { continue }
            $documentUrl = Get-UiValue -Element $document
            if ($documentUrl -notmatch '^(?:weixin://|https://mp\.weixin\.qq\.com/)' -and $window.Current.Name -ne '微信') { continue }
            $locationBar = Find-UiElementByClassName -Root $window -ClassName 'LocationBarView'
            $omnibox = Find-UiElementByClassName -Root $window -ClassName 'OmniboxViewViews' -ControlType ([System.Windows.Automation.ControlType]::Edit)
            if ($null -ne $locationBar -and $null -ne $omnibox) {
                return [pscustomobject]@{ Window = $window; LocationBar = $locationBar; Omnibox = $omnibox }
            }
        } catch { }
    }
    return $null
}

function Find-WechatMainWindow {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    foreach ($window in $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
        try {
            if ($window.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window -and
                $window.Current.Name -eq '微信' -and
                $window.Current.ClassName -eq 'Qt51514QWindowIcon') {
                return $window
            }
        } catch { }
    }
    return $null
}

function Test-WechatArticleUrl {
    param([Parameter(Mandatory = $true)][string]$Url)
    if ($Url -match '^https://mp\.weixin\.qq\.com/s/[A-Za-z0-9_-]+(?:[?#]|$)') { return $true }
    return $Url -match '^https://mp\.weixin\.qq\.com/s\?(?=[^\s]*\b__biz=)(?=[^\s]*\bmid=)'
}

function Convert-WechatArticleUrlForDownloader {
    param([Parameter(Mandatory = $true)][string]$Url)
    if ($Url -match '^https://mp\.weixin\.qq\.com/s/[A-Za-z0-9_-]+(?:[?#]|$)') { return $Url }

    try {
        $uri = [Uri]$Url
        if ($uri.Host -ine 'mp.weixin.qq.com' -or $uri.AbsolutePath -ne '/s') { return $Url }
        $parameters = @{}
        foreach ($part in $uri.Query.TrimStart('?').Split('&')) {
            $pair = $part.Split('=', 2)
            if ($pair.Count -eq 2 -and -not [string]::IsNullOrWhiteSpace($pair[0])) {
                $parameters[$pair[0]] = $pair[1]
            }
        }
        foreach ($required in @('__biz', 'mid', 'idx', 'sn')) {
            if (-not $parameters.ContainsKey($required) -or [string]::IsNullOrWhiteSpace($parameters[$required])) {
                return $Url
            }
        }
        return 'https://mp.weixin.qq.com/s?__biz={0}&mid={1}&idx={2}&sn={3}' -f $parameters['__biz'], $parameters['mid'], $parameters['idx'], $parameters['sn']
    } catch {
        return $Url
    }
}

function Restore-WechatWindow {
    param(
        [Parameter(Mandatory = $true)]$Window,
        [int]$WaitMilliseconds = 1500
    )
    Initialize-WechatInputInterop
    $windowHandle = [IntPtr]$Window.Current.NativeWindowHandle
    [WechatHandoffNative]::ShowWindow($windowHandle, 9) | Out-Null
    $deadline = (Get-Date).AddMilliseconds($WaitMilliseconds)
    do {
        $rect = $Window.Current.BoundingRectangle
        $isMinimized = [WechatHandoffNative]::IsIconic($windowHandle)
        if (-not $isMinimized -and -not $rect.IsEmpty -and $rect.Left -gt -10000 -and $rect.Top -gt -10000 -and $rect.Width -gt 100 -and $rect.Height -gt 100) {
            return
        }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    throw '微信主窗口仍处于最小化或不可见状态，已停止搜索。'
}

function Initialize-WechatInputInterop {
    if ($null -ne ('WechatHandoffNative' -as [type])) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WechatHandoffNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extraInfo);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int command);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extraInfo);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
'@
}

function Send-WechatVirtualKey {
    param([Parameter(Mandatory = $true)][byte]$Key)
    Initialize-WechatInputInterop
    [WechatHandoffNative]::keybd_event($Key, 0, 0, [UIntPtr]::Zero)
    [WechatHandoffNative]::keybd_event($Key, 0, 0x0002, [UIntPtr]::Zero)
}

function Send-WechatCtrlShortcut {
    param([Parameter(Mandatory = $true)][byte]$Key)
    Initialize-WechatInputInterop
    [WechatHandoffNative]::keybd_event(0x11, 0, 0, [UIntPtr]::Zero)
    [WechatHandoffNative]::keybd_event($Key, 0, 0, [UIntPtr]::Zero)
    [WechatHandoffNative]::keybd_event($Key, 0, 0x0002, [UIntPtr]::Zero)
    [WechatHandoffNative]::keybd_event(0x11, 0, 0x0002, [UIntPtr]::Zero)
}

function Invoke-WechatMainClick {
    param(
        [Parameter(Mandatory = $true)]$Window,
        [Parameter(Mandatory = $true)][int]$OffsetX,
        [Parameter(Mandatory = $true)][int]$OffsetY,
        [Parameter(Mandatory = $true)][string]$Description
    )
    Initialize-WechatInputInterop
    try { $Window.SetFocus() } catch { }
    [WechatHandoffNative]::BringWindowToTop([IntPtr]$Window.Current.NativeWindowHandle) | Out-Null
    $foregroundRequested = [WechatHandoffNative]::SetForegroundWindow([IntPtr]$Window.Current.NativeWindowHandle)
    Start-Sleep -Milliseconds 150
    $rect = $Window.Current.BoundingRectangle
    if ($rect.IsEmpty) { throw "$Description 没有可点击的屏幕位置。" }
    $point = New-Object WechatHandoffNative+POINT
    $point.X = [int]($rect.Left + $OffsetX)
    $point.Y = [int]($rect.Top + $OffsetY)
    $target = [WechatHandoffNative]::WindowFromPoint($point)
    $targetProcessId = [uint32]0
    [WechatHandoffNative]::GetWindowThreadProcessId($target, [ref]$targetProcessId) | Out-Null
    if ($targetProcessId -ne $Window.Current.ProcessId) {
        $foregroundDetail = if ($foregroundRequested) { '置前后' } else { '未能请求置前后' }
        throw "$Description 在${foregroundDetail}不在微信主窗口（实际 PID=$targetProcessId），已中止以避免误点击。"
    }
    [WechatHandoffNative]::SetCursorPos($point.X, $point.Y) | Out-Null
    [WechatHandoffNative]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    [WechatHandoffNative]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
}

function Wait-WechatArticleForAccount {
    param(
        [Parameter(Mandatory = $true)][string]$AccountSearchName,
        [int]$WaitSeconds = 12
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $window = Find-WechatBrowserWindow
        if ($null -ne $window) {
            $document = Find-UiElementByAutomationId -Root $window -AutomationId 'RootWebArea' -ControlType ([System.Windows.Automation.ControlType]::Document)
            $publisher = Find-UiElementByAutomationId -Root $window -AutomationId 'js_name' -ControlType ([System.Windows.Automation.ControlType]::Button)
            if ($null -ne $document -and $null -ne $publisher) {
                $url = Get-UiValue -Element $document
                if ((Test-WechatArticleUrl -Url $url) -and $publisher.Current.Name -eq $AccountSearchName) {
                    return [pscustomobject]@{ Url = $url; Title = $document.Current.Name; Publisher = $publisher.Current.Name }
                }
            }
        }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    throw ("微信未能打开并验证「{0}」的文章页面。" -f $AccountSearchName)
}

function Activate-WechatMainWindow {
    param([Parameter(Mandatory = $true)]$Window)
    Initialize-WechatInputInterop
    try { $Window.SetFocus() } catch { }
    [WechatHandoffNative]::BringWindowToTop([IntPtr]$Window.Current.NativeWindowHandle) | Out-Null
    [WechatHandoffNative]::SetForegroundWindow([IntPtr]$Window.Current.NativeWindowHandle) | Out-Null
    Start-Sleep -Milliseconds 250
}

function Submit-WechatGlobalSearch {
    param([Parameter(Mandatory = $true)][string]$AccountSearchName)
    $mainWindow = Find-WechatMainWindow
    if ($null -eq $mainWindow) { throw '找不到已登录的微信主窗口。' }
    Restore-WechatWindow -Window $mainWindow
    Activate-WechatMainWindow -Window $mainWindow
    Send-WechatCtrlShortcut -Key 0x46
    Start-Sleep -Milliseconds 300
    Set-ClipboardWithRetry -Value $AccountSearchName
    Send-WechatCtrlShortcut -Key 0x41
    Send-WechatCtrlShortcut -Key 0x56
    Start-Sleep -Milliseconds 500
    Send-WechatVirtualKey -Key 0x0D
}

function Find-WechatAccountSearchResult {
    param([Parameter(Mandatory = $true)][string]$AccountSearchName)
    $expectedPattern = '^{0}\s+公众号\s+账号描述' -f [regex]::Escape($AccountSearchName)
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    foreach ($window in $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
        try {
            if ($window.Current.ClassName -notlike 'Chrome_WidgetWin_*' -or $window.Current.IsOffscreen) { continue }
            $ownerProcName = ''
            try { $ownerProcName = (Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue).ProcessName } catch { $ownerProcName = '' }
            if ($ownerProcName -notmatch 'WeChat|Weixin') { continue }
            foreach ($element in (Get-UiDescendants -Root $window)) {
                if ($element.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
                    $element.Current.Name -match $expectedPattern) {
                    return [pscustomobject]@{ Window = $window; Element = $element }
                }
            }
        } catch { }
    }
    return $null
}

function Wait-WechatAccountSearchResult {
    param(
        [Parameter(Mandatory = $true)][string]$AccountSearchName,
        [int]$WaitSeconds = 30
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $result = Find-WechatAccountSearchResult -AccountSearchName $AccountSearchName
        if ($null -ne $result) { return $result }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    throw "微信没有显示「$AccountSearchName」的公众号搜索结果。"
}

function Open-WechatAccountProfile {
    param(
        [Parameter(Mandatory = $true)][string]$AccountSearchName,
        [int]$WaitSeconds = 30
    )
    Submit-WechatGlobalSearch -AccountSearchName $AccountSearchName
    $result = Wait-WechatAccountSearchResult -AccountSearchName $AccountSearchName -WaitSeconds $WaitSeconds
    Invoke-UiClickAtCenter -Element $result.Element -ExpectedProcessId $result.Window.Current.ProcessId -Description "公众号搜索结果「$AccountSearchName」"

    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $profileWindow = Find-WechatBrowserWindow
        if ($null -ne $profileWindow) { return $profileWindow }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    throw "微信未能打开「$AccountSearchName」的公众号主页。"
}

function Get-WechatSeedArticleUrl {
    param(
        [Parameter(Mandatory = $true)][string]$AccountSearchName,
        [int]$WaitSeconds = 12
    )
    Submit-WechatGlobalSearch -AccountSearchName $AccountSearchName
    $article = Wait-WechatArticleForAccount -AccountSearchName $AccountSearchName -WaitSeconds $WaitSeconds
    return Convert-WechatArticleUrlForDownloader -Url $article.Url
}

function Ensure-WechatBrowserWindow {
    param(
        [Parameter(Mandatory = $true)][string]$AccountSearchName,
        [int]$WaitSeconds = 30
    )
    $window = Find-WechatBrowserWindow
    if ($null -ne $window) { return $window }

    Open-WechatAccountProfile -AccountSearchName $AccountSearchName -WaitSeconds $WaitSeconds | Out-Null
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $window = Find-WechatBrowserWindow
        if ($null -ne $window) { return $window }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    throw '微信未能打开文章窗口，无法提交公众号验证链接。'
}

function Invoke-UiClickAtCenter {
    param(
        [Parameter(Mandatory = $true)]$Element,
        [Parameter(Mandatory = $true)][int]$ExpectedProcessId,
        [Parameter(Mandatory = $true)][string]$Description
    )
    Initialize-WechatInputInterop
    $ownerWindow = Get-UiWindowForProcess -ProcessId $ExpectedProcessId
    if ($null -eq $ownerWindow) {
        throw "$Description 找不到目标微信窗口（PID=$ExpectedProcessId），已中止以避免误点击。"
    }
    $ownerHandle = [IntPtr]$ownerWindow.Current.NativeWindowHandle
    if ($ownerHandle -eq [IntPtr]::Zero) {
        throw "$Description 找到的微信窗口没有有效句柄（PID=$ExpectedProcessId），已中止以避免误点击。"
    }
    # The UIA element can still be readable while another app covers its screen
    # coordinates. Bring the exact owner window to the foreground before resolving
    # the point, then re-read the element bounds after activation.
    [WechatHandoffNative]::ShowWindow($ownerHandle, 9) | Out-Null
    try { $ownerWindow.SetFocus() } catch { }
    [WechatHandoffNative]::BringWindowToTop($ownerHandle) | Out-Null
    [WechatHandoffNative]::SetForegroundWindow($ownerHandle) | Out-Null
    Start-Sleep -Milliseconds 200
    try { $Element.SetFocus() } catch { }
    Start-Sleep -Milliseconds 100
    $rect = $Element.Current.BoundingRectangle
    if ($rect.IsEmpty) { throw "$Description 没有可点击的屏幕位置。" }
    $point = New-Object WechatHandoffNative+POINT
    $point.X = [int]($rect.Left + ($rect.Width / 2))
    $point.Y = [int]($rect.Top + ($rect.Height / 2))
    $target = [WechatHandoffNative]::WindowFromPoint($point)
    $targetProcessId = 0
    [WechatHandoffNative]::GetWindowThreadProcessId($target, [ref]$targetProcessId) | Out-Null
    if ($targetProcessId -ne $ExpectedProcessId) {
        throw "$Description 不在微信前台（实际 PID=$targetProcessId），已中止以避免误点击。"
    }
    [WechatHandoffNative]::SetCursorPos($point.X, $point.Y) | Out-Null
    [WechatHandoffNative]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    [WechatHandoffNative]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
}

function Paste-UiTextWithRealInput {
    # Returns WHICH path put the text in the box. This distinction was previously
    # invisible and it matters a lot:
    #
    #   real_keyboard -> SendKeys ^a ^v actually reached the omnibox.
    #   value_pattern -> the keyboard path failed and UIA ValuePattern.SetValue was used.
    #
    # A Chromium omnibox filled via ValuePattern shows the text but carries no
    # user-input state in its internal edit model, so a following Enter can be a no-op.
    # Either way the read-back check passes, which is why "link written and verified"
    # was never proof that real typing happened.
    param(
        [Parameter(Mandatory = $true)]$Element,
        [Parameter(Mandatory = $true)][string]$Value
    )
    if (-not $Element.Current.IsKeyboardFocusable) {
        throw '目标输入框未进入真实键盘输入状态。'
    }
    $Element.SetFocus()
    try {
        Set-ClipboardWithRetry -Value $Value
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 250
        if ((Get-UiValue -Element $Element) -eq $Value) { return 'real_keyboard' }
    } catch { }
    try {
        $pattern = $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $pattern.SetValue($Value)
        Start-Sleep -Milliseconds 150
        if ((Get-UiValue -Element $Element) -eq $Value) { return 'value_pattern' }
    } catch { }
    throw '验证链接未写入微信顶栏输入框。'
}

function Normalize-WechatAccountName {
    param([AllowEmptyString()][string]$Name)
    if ($null -eq $Name) { return '' }
    return (($Name -replace '\s', '').Trim())
}

function Test-WechatProfileNameMatch {
    param(
        [AllowEmptyCollection()][string[]]$ExpectedNames,
        [AllowEmptyString()][string]$ActualName
    )
    $normalizedActual = Normalize-WechatAccountName -Name $ActualName
    if ([string]::IsNullOrWhiteSpace($normalizedActual)) { return $false }
    $hasExpectedName = $false
    foreach ($expectedName in @($ExpectedNames)) {
        $normalizedExpected = Normalize-WechatAccountName -Name $expectedName
        if ([string]::IsNullOrWhiteSpace($normalizedExpected)) { continue }
        $hasExpectedName = $true
        if ($normalizedActual -eq $normalizedExpected -or
            $normalizedActual.Contains($normalizedExpected) -or
            $normalizedExpected.Contains($normalizedActual)) {
            return $true
        }
    }
    return (-not $hasExpectedName)
}

function Wait-WechatSubscriptionProfile {
    param(
        [Parameter(Mandatory = $true)]$Window,
        [AllowEmptyCollection()][string[]]$ExpectedNames,
        [int]$WaitSeconds = 15
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        # Enter changes the embedded WeChat page, invalidating the previous
        # AutomationElement on some machines. Always use a freshly discovered
        # window for the next observation.
        $liveWindow = Find-WechatBrowserWindow
        if ($null -ne $liveWindow) { $Window = $liveWindow }
        $document = Find-UiElementByAutomationId -Root $Window -AutomationId 'RootWebArea' -ControlType ([System.Windows.Automation.ControlType]::Document)
        if ($null -ne $document) {
            $value = Get-UiValue -Element $document
            $profileName = $document.Current.Name
            if ($value -like 'weixin://resourceid/SubscriptionProfile/profile.html*' -and
                -not [string]::IsNullOrWhiteSpace($document.Current.Name)) {
                if (-not (Test-WechatProfileNameMatch -ExpectedNames $ExpectedNames -ActualName $profileName)) {
                    Start-Sleep -Milliseconds 500
                    continue
                }
                return [pscustomobject]@{ Name = $profileName; Value = $value }
            }
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    throw '微信没有打开公众号主页，已停止后续下载。'
}

function Get-RedactedDownloaderLog {
    # The downloader log is the most direct evidence we have, but it embeds the
    # time-limited profile link. Strip the link, keep the diagnostics.
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $redacted = [regex]::Replace($Text, 'https://mp\.weixin\.qq\.com/mp/profile_ext\?[^\s]*', '<PROFILE_LINK_REDACTED>')
    $redacted = [regex]::Replace($redacted, 'https://mp\.weixin\.qq\.com/s\?[^\s]*', '<ARTICLE_LINK_REDACTED>')
    return ($redacted -replace '\s+', ' ').Trim()
}

function Get-WechatKeyLogDelta {
    param(
        [AllowEmptyString()][AllowNull()][string]$BaselineText,
        [AllowEmptyString()][AllowNull()][string]$CurrentText
    )
    if ([string]::IsNullOrEmpty($CurrentText)) { return '' }
    if ([string]::IsNullOrEmpty($BaselineText)) { return $CurrentText }
    if ($CurrentText.StartsWith($BaselineText, [System.StringComparison]::Ordinal)) {
        return $CurrentText.Substring($BaselineText.Length)
    }
    # If the downloader rewrites its log instead of appending, the current text is
    # the only observable result. The common append case above is what prevents old
    # failure text from contaminating a new key request.
    return $CurrentText
}

function Get-DownloaderLogText {
    # The UI Automation tree does not expose the Qt log contents reliably. The
    # downloader also appends the same key milestones to logYYYYMMDD.txt, which
    # is the stable observation channel for delayed results.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Root,
        [int]$FileCount = 2
    )
    if ([string]::IsNullOrWhiteSpace($Root) -or -not (Test-Path -LiteralPath $Root -PathType Container)) {
        return ''
    }
    $parts = @()
    $files = @(Get-ChildItem -LiteralPath $Root -Filter 'log*.txt' -File -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending |
        Select-Object -First $FileCount)
    foreach ($file in $files) {
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrEmpty($text)) {
                $parts += "[$($file.Name)]`n$text"
            }
        } catch { }
    }
    return ($parts -join "`n")
}

function Get-SystemProxyState {
    # This downloader intercepts the key with a local MITM proxy and repoints the
    # Windows system proxy at itself. If that is not active during the key window the
    # request never reaches it, however correct the UI actions are.
    #
    # Read-only measurement via reg.exe query. The previous HKCU: provider read failed
    # in the worker context and returned ProxyEnable=-1 / ProxyServer=<unreadable>,
    # which was wrongly read as "proxy off". reg.exe query is more reliable here and
    # ProxyReadOk distinguishes a real read from a failed read. This NEVER writes the
    # registry and NEVER changes the system proxy, PAC file, or certificates.
    $regPath = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $proxyEnable = -1
    $proxyServer = '<unreadable>'
    $autoConfigPresent = $false
    $readOk = $false
    try {
        $raw = & reg.exe query $regPath 2>$null
        if ($LASTEXITCODE -eq 0 -and $raw) {
            $readOk = $true
            $proxyEnable = 0
            $proxyServer = ''
            foreach ($line in $raw) {
                if ($line -match '^\s*ProxyEnable\s+REG_DWORD\s+0x([0-9a-fA-F]+)\s*$') {
                    $proxyEnable = [Convert]::ToInt32($matches[1], 16)
                }
                elseif ($line -match '^\s*ProxyServer\s+REG_SZ\s+(.+?)\s*$') {
                    $proxyServer = $matches[1]
                }
                elseif ($line -match '^\s*AutoConfigURL\s+REG_SZ\s+(.+?)\s*$') {
                    $autoConfigPresent = -not [string]::IsNullOrWhiteSpace($matches[1])
                }
            }
        }
    } catch {
        $readOk = $false
    }
    return [pscustomobject]@{
        ProxyEnable          = [int]$proxyEnable
        ProxyServer          = [string]$proxyServer
        AutoConfigUrlPresent = $autoConfigPresent
        ProxyReadOk          = $readOk
    }
}

function Test-WechatOnSubscriptionProfile {
    # WeChat renders an account profile as an internal weixin:// resource, NOT as the
    # https://mp.weixin.qq.com/mp/profile_ext link that was pasted to reach it.
    param([AllowEmptyString()][AllowNull()][string]$DocumentValue)
    if ([string]::IsNullOrWhiteSpace($DocumentValue)) { return $false }
    return $DocumentValue -like 'weixin://resourceid/SubscriptionProfile/profile.html*'
}

function Test-WechatPageNavigated {
    # Proof of navigation must be a CHANGE, never an absolute state.
    #
    # Why: after a failed run WeChat sits on the target account's profile page, and
    # every check the flow performed was already satisfied by that stale state --
    # the omnibox read-back passed, and Wait-WechatSubscriptionProfile's three
    # conditions (weixin:// profile value, non-empty Name, Name == account) were all
    # true BEFORE Enter was ever sent. So the handoff looked successful even if
    # nothing happened.
    #
    # NOTE: it is still unproven whether the stale page actually suppresses the
    # navigation. The pasted URL differs from the rendered document URL, so Chromium
    # may navigate regardless. That is exactly what this measurement settles.
    param(
        [AllowEmptyString()][AllowNull()][string]$BeforeFingerprint,
        [AllowEmptyString()][AllowNull()][string]$AfterFingerprint
    )
    if ([string]::IsNullOrWhiteSpace($AfterFingerprint)) { return $false }
    return $BeforeFingerprint -ne $AfterFingerprint
}

function Get-WechatBrowserPageFingerprint {
    # Read-only. Fingerprint only: the verification link is time limited and must
    # never be written to disk in full.
    param($Window)
    if ($null -eq $Window) { $Window = Find-WechatBrowserWindow }
    if ($null -eq $Window) { return $null }
    $document = Find-UiElementByAutomationId -Root $Window -AutomationId 'RootWebArea' -ControlType ([System.Windows.Automation.ControlType]::Document)
    if ($null -eq $document) { return $null }
    $value = [string](Get-UiValue -Element $document)
    return [pscustomobject]@{
        Fingerprint = Get-TextFingerprint -Text $value
        Name        = $document.Current.Name
        IsProfile   = Test-WechatOnSubscriptionProfile -DocumentValue $value
    }
}

function Get-WechatSearchHandoffTarget {
    # Resolve the slow UI Automation tree before the downloader creates its
    # time-limited verification link. These elements remain valid until Enter
    # navigates the already open 搜一搜 page.
    $window = Find-WechatBrowserWindow
    if ($null -eq $window) { throw '找不到已打开的微信窗口。请先登录并打开微信搜一搜。' }
    $locationBar = Find-UiElementByClassName -Root $window -ClassName 'LocationBarView'
    $omnibox = Find-UiElementByClassName -Root $window -ClassName 'OmniboxViewViews' -ControlType ([System.Windows.Automation.ControlType]::Edit)
    if ($null -eq $locationBar -or $null -eq $omnibox) {
        throw '找不到微信右上角搜索入口或顶栏输入框。请先打开微信搜一搜页面。'
    }
    return [pscustomobject]@{ Window = $window; LocationBar = $locationBar; Omnibox = $omnibox }
}

function Invoke-WechatSearchHandoff {
    param(
        [Parameter(Mandatory = $true)][string]$ProfileUrl,
        [Parameter(Mandatory = $true)]$HandoffTarget,
        [string]$ExpectedAccountName,
        [int]$WaitSeconds = 15,
        [datetime]$StartedAt,
        [int]$PasteDeadlineSeconds = 10,
        [int]$PauseBeforeEnterSeconds = 0,
        [switch]$SkipEnter
    )
    $window = $HandoffTarget.Window
    $locationBar = $HandoffTarget.LocationBar
    $omnibox = $HandoffTarget.Omnibox
    Invoke-UiClickAtCenter -Element $locationBar -ExpectedProcessId $window.Current.ProcessId -Description '微信右上角搜索入口'
    $focusDeadline = (Get-Date).AddSeconds(3)
    do { Start-Sleep -Milliseconds 100 } while (-not $omnibox.Current.IsKeyboardFocusable -and (Get-Date) -lt $focusDeadline)
    if ($StartedAt -ne [datetime]::MinValue -and -not (Test-WechatPasteDeadline -StartedAt $StartedAt -Now (Get-Date) -DeadlineSeconds $PasteDeadlineSeconds)) {
        throw "公众号验证链接已超过 $PasteDeadlineSeconds 秒提交时限，未粘贴；请重新获取公众号 ID。"
    }
    $pasteMethod = Paste-UiTextWithRealInput -Element $omnibox -Value $ProfileUrl
    if (-not $omnibox.Current.IsKeyboardFocusable) {
        throw '真实粘贴后微信顶栏失焦，未发送 Enter。'
    }

    # IsKeyboardFocusable only says the control CAN take focus. HasKeyboardFocus says it
    # actually owns it right now, which is what Enter depends on. Record both, plus
    # whether the WeChat window is genuinely foreground, at the exact moment of Enter.
    Initialize-WechatInputInterop
    $hasKeyboardFocus = $false
    try { $hasKeyboardFocus = [bool]$omnibox.Current.HasKeyboardFocus } catch { }
    $foregroundHandle = [WechatHandoffNative]::GetForegroundWindow()
    $targetHandle = [IntPtr]$window.Current.NativeWindowHandle
    $foregroundMatched = ($foregroundHandle -eq $targetHandle)

    $submittedAt = Get-Date
    $enterSent = $false
    if ($SkipEnter) {
        # Keep the helper's pipeline output a single handoff result object. The caller
        # emits the diagnostic marker after it has received that object.
    } elseif ($PauseBeforeEnterSeconds -gt 0) {
        # Test 1 from the handoff doc: automated paste, HUMAN Enter.
        # Deliberately no Read-Host -- that would pull PowerShell to the foreground and
        # steal focus from the omnibox we just filled. A plain sleep keeps WeChat
        # foreground so the physical Enter lands where it must.
        Write-Host "WECHAT_PAUSE_BEFORE_ENTER=$PauseBeforeEnterSeconds"
        Write-Host '>>> 现在请立即按一次物理键盘 Enter（不要点鼠标、不要切窗口）<<<'
        Start-Sleep -Seconds $PauseBeforeEnterSeconds
    } else {
        if ($StartedAt -ne [datetime]::MinValue -and -not (Test-WechatPasteDeadline -StartedAt $StartedAt -Now $submittedAt -DeadlineSeconds $PasteDeadlineSeconds)) {
            throw '公众号验证链接已超过提交时限，未发送 Enter；请重新获取公众号 ID。'
        }
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        $enterSent = $true
    }
    return [pscustomobject]@{
        Window = $window
        SubmittedAt = $submittedAt
        PasteMethod = $pasteMethod
        HasKeyboardFocus = $hasKeyboardFocus
        ForegroundMatched = $foregroundMatched
        EnterSent = $enterSent
    }
}

function Wait-WechatKeySuccess {
    param(
        [Parameter(Mandatory = $true)]$LogElement,
        [int]$WaitSeconds = 300,
        [AllowEmptyString()][AllowNull()][string]$BaselineText = '',
        [AllowEmptyString()][AllowNull()][string]$FileLogBaselineText = '',
        [AllowEmptyString()][string]$LogRoot = '',
        [scriptblock]$DiagnosticCallback,
        [switch]$ReturnResult
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $lastFingerprint = $null
    $waitStartedAt = Get-Date
    $nextProgressAt = $waitStartedAt.AddSeconds(15)
    do {
        $uiLog = Get-UiValue -Element $LogElement
        $fileLog = Get-DownloaderLogText -Root $LogRoot
        $uiDelta = Get-WechatKeyLogDelta -BaselineText $BaselineText -CurrentText $uiLog
        $fileDelta = Get-WechatKeyLogDelta -BaselineText $FileLogBaselineText -CurrentText $fileLog
        $logDelta = ($uiDelta + "`n" + $fileDelta).Trim()
        $combinedLog = ($uiLog + "`n" + $fileLog).Trim()
        $fingerprint = Get-TextFingerprint -Text $combinedLog
        $hasSuccess = $logDelta -match '获取密钥成功|密钥获取成功|已获取密钥|获取密钥完成'
        $hasFailure = $logDelta -match '获取密钥失败|密钥获取失败'
        $evidenceSource = $(if ($uiDelta -and $fileDelta) { 'ui+file' } elseif ($fileDelta) { 'file' } else { 'ui' })
        if ($null -ne $DiagnosticCallback -and $fingerprint -ne $lastFingerprint) {
            & $DiagnosticCallback 'downloader_log_changed' @{
                LogFingerprint = $fingerprint
                LogLength = $combinedLog.Length
                UiLogLength = $uiLog.Length
                FileLogLength = $fileLog.Length
                EvidenceSource = $evidenceSource
                ProfileLinkCount = [regex]::Matches($combinedLog, 'https://mp\.weixin\.qq\.com/mp/profile_ext\?').Count
                HasSuccess = $hasSuccess
                HasFailure = $hasFailure
                # The downloader's own words, link-redacted. Recording only a hash here
                # is what kept its failure reason hidden for eight rounds.
                LogText = Get-RedactedDownloaderLog -Text $logDelta
            }
            $lastFingerprint = $fingerprint
        }
        if ($hasSuccess) {
            if ($null -ne $DiagnosticCallback) { & $DiagnosticCallback 'key_result' @{ Result = 'success'; EvidenceSource = $evidenceSource } }
            if ($ReturnResult) { return 'success' }
            return $true
        }
        if ($hasFailure) {
            if ($null -ne $DiagnosticCallback) { & $DiagnosticCallback 'key_result' @{ Result = 'failure'; EvidenceSource = $evidenceSource } }
            if ($ReturnResult) { return 'failure' }
            return $false
        }
        if ($null -ne $DiagnosticCallback -and (Get-Date) -ge $nextProgressAt) {
            & $DiagnosticCallback 'key_wait_progress' @{
                Result = 'pending'
                WaitedSeconds = [int]((Get-Date) - $waitStartedAt).TotalSeconds
                WaitLimitSeconds = $WaitSeconds
                LogFingerprint = $fingerprint
                EvidenceSource = $evidenceSource
                LogLength = $logDelta.Length
                LogText = Get-RedactedDownloaderLog -Text $logDelta
            }
            $nextProgressAt = $nextProgressAt.AddSeconds(15)
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    if ($null -ne $DiagnosticCallback) { & $DiagnosticCallback 'key_result' @{ Result = 'timeout'; EvidenceSource = 'ui+file' } }
    if ($ReturnResult) { return 'timeout' }
    return $false
}

function Find-ArticleEditor {
    param([Parameter(Mandatory = $true)]$Window)
    $edits = @(
        Get-UiDescendants -Root $Window | Where-Object {
            try { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Edit } catch { $false }
        }
    )
    $ranked = @(
        foreach ($edit in $edits) {
            try {
                $rect = $edit.Current.BoundingRectangle
                if (-not $rect.IsEmpty) {
                    [pscustomobject]@{ Element = $edit; Top = [double]$rect.Top; Height = [double]$rect.Height }
                }
            } catch { }
        }
    ) | Sort-Object Top
    if ($ranked.Count -gt 0) { return $ranked[0].Element }
    return $null
}

function Find-DownloaderLogEditor {
    param([Parameter(Mandatory = $true)]$Window)
    $edits = @(
        Get-UiDescendants -Root $Window | Where-Object {
            try { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Edit } catch { $false }
        }
    )
    $ranked = @(
        foreach ($edit in $edits) {
            try {
                $rect = $edit.Current.BoundingRectangle
                if (-not $rect.IsEmpty) {
                    [pscustomobject]@{ Element = $edit; Height = [double]$rect.Height; Top = [double]$rect.Top }
                }
            } catch { }
        }
    ) | Sort-Object Height, Top -Descending
    if ($ranked.Count -gt 0) { return $ranked[0].Element }
    return $null
}

function Find-DateEditors {
    param([Parameter(Mandatory = $true)]$Window)
    $start = Find-UiElementByAutomationId -Root $Window -AutomationId 'Form.layoutWidget.dateEdit' -ControlType ([System.Windows.Automation.ControlType]::Spinner)
    $end = Find-UiElementByAutomationId -Root $Window -AutomationId 'Form.layoutWidget.dateEdit_2' -ControlType ([System.Windows.Automation.ControlType]::Spinner)
    $result = @()
    if ($null -ne $start) { $result += $start }
    if ($null -ne $end) { $result += $end }
    return $result
}

function Set-ExportCheckboxState {
    param(
        [Parameter(Mandatory = $true)]$Window,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][bool]$Enabled
    )
    $checkbox = Find-UiElementByName -Root $Window -Name $Name -ControlType ([System.Windows.Automation.ControlType]::CheckBox)
    if ($null -eq $checkbox) { throw "找不到导出选项「$Name」。" }
    try {
        $toggle = $checkbox.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        $isEnabled = $toggle.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On
        if ($isEnabled -ne $Enabled) {
            $toggle.Toggle()
            Start-Sleep -Milliseconds 200
        }
        $actualEnabled = $toggle.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On
        if ($actualEnabled -ne $Enabled) {
            throw '状态未写入。'
        }
    } catch {
        throw "无法设置导出选项「$Name」：$($_.Exception.Message)"
    }
}

function Ensure-MarkdownOnlyExport {
    param([Parameter(Mandatory = $true)]$Window)
    Set-ExportCheckboxState -Window $Window -Name '导出MD文件' -Enabled $true
    foreach ($optionalName in @('导出WORD', '导出PDF', '导出MHTML文件')) {
        Set-ExportCheckboxState -Window $Window -Name $optionalName -Enabled $false
    }
}

function Test-WechatKeyConfirmationFailure {
    param([AllowEmptyString()][string]$Text)
    return -not [string]::IsNullOrWhiteSpace($Text) -and $Text -match '下载器没有确认密钥成功'
}

function Test-DownloadCompletionText {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return $Text -match '下载完成(?:!|！)*'
}

function Wait-DownloadComplete {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][datetime]$StartedAt,
        $Window = $null,
        [int]$WaitSeconds = 1800
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $logs = @(Get-ChildItem -LiteralPath $Root -Filter 'log*.txt' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $StartedAt.AddSeconds(-2) } |
            Sort-Object LastWriteTime -Descending)
        foreach ($log in $logs) {
            $tail = Get-Content -LiteralPath $log.FullName -Tail 80 -ErrorAction SilentlyContinue
            if (Test-DownloadCompletionText -Text ($tail -join "`n")) {
                return [pscustomobject]@{ Source = 'file'; Path = $log.FullName }
            }
        }
        if ($null -ne $Window) {
            $logEditor = Find-DownloaderLogEditor -Window $Window
            if ($null -ne $logEditor -and (Test-DownloadCompletionText -Text (Get-UiValue -Element $logEditor))) {
                return [pscustomobject]@{ Source = 'ui'; Path = $null }
            }
        }
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    throw "等待下载完成超时（$WaitSeconds 秒）。请检查软件日志: $Root"
}

function Close-DownloadProcess {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)
    if ($Process.HasExited) { return }
    try {
        $window = Get-UiWindowForProcess -ProcessId $Process.Id
        if ($null -eq $window) {
            $window = Get-UiWindowByTitle -TitlePattern '微信公众号文章批量下载工具4.6'
        }
        if ($null -ne $window) {
            $closePattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
            $closePattern.Close()
        }
    } catch { }
    # Do not sleep a fixed two seconds when the UI close completes immediately.
    # Preserve the same two-second maximum grace period before the force fallback.
    $deadline = (Get-Date).AddSeconds(2)
    do {
        try {
            if ($Process.HasExited) { return }
        } catch {
            return
        }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    if (-not $Process.HasExited) {
        Stop-Process -Id $Process.Id -Force
    }
}

function Invoke-WechatDownloadOnce {
    param(
        [Parameter(Mandatory = $true)][string]$AccountName,
        [Parameter(Mandatory = $true)][string]$WechatSearchName,
        [Parameter(Mandatory = $true)][string]$ArticleUrl,
        [Parameter(Mandatory = $true)][datetime]$StartDate,
        [Parameter(Mandatory = $true)][datetime]$EndDate,
        [Parameter(Mandatory = $true)][string]$AppPath,
        [Parameter(Mandatory = $true)][string]$DownloadRoot,
        [Parameter(Mandatory = $true)][string]$TargetRoot,
        [Parameter(Mandatory = $true)][int]$TimeoutSeconds,
        [bool]$SkipHumanCheckpoint,
        [bool]$UseWechatSearchHandoff,
        [int]$WechatHandoffWaitSeconds,
        [int]$WechatProfilePasteDeadlineSeconds,
        [int]$WechatPreSubmitDelaySeconds,
        [int]$WechatIdRequestCount,
        [int]$WechatKeyResultWaitSeconds,
        [int]$PauseBeforeEnterSeconds = 0,
        [string]$DiagnosticPath,
        [string]$DiagnosticRunId,
        [int]$WorkerAttempt,
        [bool]$KeyOnly,
        [bool]$NoWechatSubmit,
        [bool]$WechatPasteOnly,
        [bool]$KeepOpen
    )
    $diagnosticClock = [System.Diagnostics.Stopwatch]::StartNew()
    $writeDiagnostic = {
        param([string]$Event, [hashtable]$Details)
        Write-WechatKeyDiagnostic -Path $DiagnosticPath -RunId $DiagnosticRunId -Account $AccountName -WorkerAttempt $WorkerAttempt -Event $Event -ElapsedMs $diagnosticClock.ElapsedMilliseconds -Details $Details
    }
    & $writeDiagnostic 'worker_started' @{}
    Initialize-UiAutomation
    $existingProcesses = @(Get-ProcessesByExactPath -Path $AppPath)
    if ($existingProcesses.Count -gt 1) {
        throw '检测到多个下载器进程；为避免账号状态串扰，已停止本次运行。'
    }
    $process = $null
    if ($existingProcesses.Count -eq 1) { $process = $existingProcesses[0] }
    $reusedDownloader = $null -ne $process
    $appDirectory = Split-Path -Parent ([System.IO.Path]::GetFullPath($AppPath))
    if ($null -eq $process) {
        $process = Start-Process -FilePath $AppPath -WorkingDirectory $appDirectory -PassThru
    }
    $processStartTime = $null
    try { $processStartTime = $process.StartTime.ToString('o') } catch { }
    & $writeDiagnostic 'downloader_started' @{
        DownloaderPid = $process.Id
        Reused = $reusedDownloader
        ProcessStartTime = $processStartTime
        ProcessWorkingDirectory = $appDirectory
    }
    $window = Wait-UiWindow -ProcessId $process.Id -WaitSeconds 75

    $editor = Find-ArticleEditor -Window $window
    if ($null -eq $editor) { throw '找不到文章链接输入框。' }
    $ArticleUrl = Convert-WechatArticleUrlForDownloader -Url $ArticleUrl
    Set-UiText -Element $editor -Value $ArticleUrl

    if (-not $KeyOnly) {
        $custom = Find-UiElementByName -Root $window -Name '自定义' -ControlType ([System.Windows.Automation.ControlType]::RadioButton)
        if ($null -eq $custom) { throw '找不到“自定义”日期选项。' }
        Invoke-UiElement -Element $custom

        $dateEditors = @()
        $dateDeadline = (Get-Date).AddSeconds(8)
        do {
            $dateEditors = @(Find-DateEditors -Window $window)
            if ($dateEditors.Count -ge 2) { break }
            Start-Sleep -Milliseconds 500
        } while ((Get-Date) -lt $dateDeadline)
        if ($dateEditors.Count -lt 2) {
            throw '找不到两个自定义日期输入框。请在 Accessibility Insights 中确认日期控件的当前值或名称。'
        }
        $dateValues = Get-DateInputValues -StartDate $StartDate -EndDate $EndDate
        $startText = $dateValues.Start
        $endText = $dateValues.End
        $startEditor = $dateEditors[0]
        $endEditor = $dateEditors[1]
        # Retry the date write. A freshly created Qt date spinner can reject the first
        # programmatic value, which previously aborted the whole run less than a second
        # after startup -- before any of the key diagnostics could be collected.
        $dateWriteAttempts = 0
        $dateWritten = $false
        $actualStart = $null
        $actualEnd = $null
        while ($dateWriteAttempts -lt 5 -and -not $dateWritten) {
            $dateWriteAttempts++
            try {
                # Selecting or editing the first Qt date spinner can rebuild both
                # controls. Resolve the pair immediately before each write so the
                # end-date element is never a stale object from before that rebuild.
                $freshDateEditors = @(Find-DateEditors -Window $window)
                if ($freshDateEditors.Count -lt 2) { throw '日期控件在写入前暂不可用。' }
                $startEditor = $freshDateEditors[0]
                Set-DateSpinnerText -Element $startEditor -Value $startText
                # Qt's two date spinners share focus/clipboard state. Commit the
                # first field before targeting the second, otherwise the second
                # paste can be silently ignored and leave today's end date intact.
                Start-Sleep -Milliseconds 500
                $freshDateEditors = @(Find-DateEditors -Window $window)
                if ($freshDateEditors.Count -lt 2) { throw '开始日期写入后日期控件被重建，暂未重新出现。' }
                $endEditor = $freshDateEditors[1]
                Set-DateSpinnerText -Element $endEditor -Value $endText
            } catch { }
            Start-Sleep -Milliseconds 500
            $observedDateEditors = @(Find-DateEditors -Window $window)
            if ($observedDateEditors.Count -ge 2) {
                $startEditor = $observedDateEditors[0]
                $endEditor = $observedDateEditors[1]
            }
            $actualStart = Get-UiValue -Element $startEditor
            $actualEnd = Get-UiValue -Element $endEditor
            if ($actualStart -eq $startText -and $actualEnd -eq $endText) {
                $dateWritten = $true
                break
            }
            # Re-resolve the spinners: the downloader may have rebuilt them after the
            # 自定义 radio button was selected, leaving the old elements stale.
            $refreshed = @(Find-DateEditors -Window $window)
            if ($refreshed.Count -ge 2) {
                $startEditor = $refreshed[0]
                $endEditor = $refreshed[1]
            }
        }
        & $writeDiagnostic 'custom_date_written' @{
            Succeeded = $dateWritten
            Attempts = $dateWriteAttempts
            ExpectedStart = $startText
            ExpectedEnd = $endText
            ActualStart = $actualStart
            ActualEnd = $actualEnd
        }
        if (-not $dateWritten) {
            throw "自定义日期未写入下载器（期望 $startText 至 $endText，实际 $actualStart 至 $actualEnd，已重试 $dateWriteAttempts 次）。"
        }
        Ensure-MarkdownOnlyExport -Window $window
    }

    $getId = Find-UiElementByName -Root $window -Name '1.获取公众号id' -ControlType ([System.Windows.Automation.ControlType]::Button)
    if ($null -eq $getId) { throw '找不到“1.获取公众号id”按钮。' }

    $hasExplicitOutputAccountName = -not [string]::IsNullOrWhiteSpace($OutputAccountName)
    if (-not $hasExplicitOutputAccountName) { $OutputAccountName = $WechatSearchName }
    $resolvedWechatAccountName = $OutputAccountName
    if ($UseWechatSearchHandoff) {
        $logEditor = Find-DownloaderLogEditor -Window $window
        if ($null -eq $logEditor) { throw '找不到下载器日志框，无法读取公众号验证链接。' }
        if (($NoWechatSubmit -or $WechatPasteOnly) -and -not $KeyOnly) {
            throw '不提交或不按回车的诊断模式只能用于 -KeyOnly 密钥测试。'
        }
        if ($NoWechatSubmit -and $WechatPasteOnly) {
            throw '不能同时启用“不提交微信”和“粘贴但不按回车”两种互斥诊断模式。'
        }
        $handoffTarget = $null
        $preSubmitFingerprint = $null
        if (-not $NoWechatSubmit) {
            # Read-only snapshot of the embedded browser page before anything is pasted.
            # Nothing is clicked or activated here: an earlier attempt to *reset* this page
            # brought WeChat's Qt shell to the foreground and occluded the CEF location bar,
            # which broke the click guard. Observe, do not perturb.
            $pageStateBefore = Get-WechatBrowserPageFingerprint
            $preSubmitFingerprint = $(if ($null -ne $pageStateBefore) { $pageStateBefore.Fingerprint } else { $null })
            & $writeDiagnostic 'handoff_page_before' @{
                PageFingerprint = $preSubmitFingerprint
                IsProfilePage = $(if ($null -ne $pageStateBefore) { $pageStateBefore.IsProfile } else { $null })
                PageReadable = ($null -ne $pageStateBefore)
            }

            $handoffTarget = Get-WechatSearchHandoffTarget
            & $writeDiagnostic 'handoff_controls_ready' @{}
        }
        $keyLogBaseline = Get-UiValue -Element $logEditor
        $fileKeyLogBaseline = Get-DownloaderLogText -Root $DownloadRoot
        $requestCount = [math]::Max(1, $WechatIdRequestCount)
        for ($idRequest = 1; $idRequest -le $requestCount; $idRequest++) {
            Invoke-UiElement -Element $getId
            if ($idRequest -lt $requestCount) { Start-Sleep -Milliseconds 500 }
        }
        & $writeDiagnostic 'id_requested' @{}
        $profileDeadline = (Get-Date).AddSeconds($WechatHandoffWaitSeconds)
        $profileUrl = $null
        $profileDetectedAt = $null
        $listenerReady = $false
        do {
            $profileLog = Get-UiValue -Element $logEditor
            $candidateProfileUrl = Get-WechatProfileUrlFromText -Text $profileLog
            if ($null -ne $candidateProfileUrl) {
                $profileUrl = $candidateProfileUrl
                if ($null -eq $profileDetectedAt) {
                    $profileDetectedAt = Get-Date
                    & $writeDiagnostic 'profile_link_detected' @{
                        ProfileUrlFingerprint = Get-TextFingerprint -Text $profileUrl
                        ProfileUrlLength = $profileUrl.Length
                        ListenerReadyAtDetection = Test-WechatKeyListenerReady -Text $profileLog
                    }
                }
            }
            $listenerReady = Test-WechatKeyListenerReady -Text $profileLog
            if ($null -ne $profileUrl -and $listenerReady) { break }
            if ($null -ne $profileDetectedAt -and -not (Test-WechatPasteDeadline -StartedAt $profileDetectedAt -Now (Get-Date) -DeadlineSeconds $WechatProfilePasteDeadlineSeconds)) {
                throw '公众号验证链接已经生成，但下载器没有在提交时限内进入“开始获取密钥”状态；未向微信提交。'
            }
            Start-Sleep -Milliseconds 200
        } while ((Get-Date) -lt $profileDeadline)
        if ($null -eq $profileUrl) {
            throw "下载器没有在 $WechatHandoffWaitSeconds 秒内生成公众号验证链接；请重新获取公众号 ID。"
        }
        if (-not $listenerReady) {
            throw "下载器没有在 $WechatHandoffWaitSeconds 秒内进入开始获取密钥状态；未向微信提交。"
        }
        $proxyAtArm = Get-SystemProxyState
        & $writeDiagnostic 'key_listener_ready' @{
            ReadyElapsedSeconds = [math]::Round(((Get-Date) - $profileDetectedAt).TotalSeconds, 2)
            ProxyEnable = $proxyAtArm.ProxyEnable
            ProxyServer = $proxyAtArm.ProxyServer
            ProxyAutoConfigPresent = $proxyAtArm.AutoConfigUrlPresent
        }
        $navigated = $false
        $submission = $null
        if ($NoWechatSubmit) {
            # Do not touch WeChat in this branch. The clipboard write is only a local
            # reproduction aid; success/failure is determined solely by the downloader
            # log after the listener is armed.
            if ($WechatPreSubmitDelaySeconds -gt 0) {
                Start-Sleep -Seconds $WechatPreSubmitDelaySeconds
            }
            Set-ClipboardWithRetry -Value $profileUrl
            & $writeDiagnostic 'wechat_link_copied_no_submit' @{
                ProfileUrlFingerprint = Get-TextFingerprint -Text $profileUrl
                SubmitSkipped = $true
                DelayBeforeCopySeconds = $WechatPreSubmitDelaySeconds
            }
            Write-Output 'WECHAT_HANDOFF=NOT_SUBMITTED'
        } else {
            if ($WechatPreSubmitDelaySeconds -gt 0) {
                Start-Sleep -Seconds $WechatPreSubmitDelaySeconds
            }
            $submission = Invoke-WechatSearchHandoff `
                -ProfileUrl $profileUrl `
                -HandoffTarget $handoffTarget `
                -ExpectedAccountName $WechatSearchName `
                -WaitSeconds $WechatHandoffWaitSeconds `
                -StartedAt $profileDetectedAt `
                -PasteDeadlineSeconds $WechatProfilePasteDeadlineSeconds `
                -PauseBeforeEnterSeconds $PauseBeforeEnterSeconds `
                -SkipEnter:$WechatPasteOnly
            $submitElapsed = [math]::Round(($submission.SubmittedAt - $profileDetectedAt).TotalSeconds, 2)
            & $writeDiagnostic 'wechat_link_submitted' @{
                SubmitElapsedSeconds = $submitElapsed
                PasteMethod = $submission.PasteMethod
                HasKeyboardFocus = $submission.HasKeyboardFocus
                ForegroundMatched = $submission.ForegroundMatched
                EnterSentByScript = $submission.EnterSent
            }
            Write-Output "WECHAT_PASTE_METHOD=$($submission.PasteMethod) FOCUS=$($submission.HasKeyboardFocus) FOREGROUND=$($submission.ForegroundMatched)"
            Write-Output "WECHAT_LINK_SUBMITTED_SECONDS=$submitElapsed"
            if ($WechatPasteOnly) {
                Write-Output 'WECHAT_ENTER_SKIPPED=TRUE'
                Write-Output 'WECHAT_HANDOFF=PASTED_WITHOUT_ENTER'
            }

            # The single fact the previous diagnostics could not establish: did Enter move
            # the page at all? Recorded BEFORE the key verdict so it is available even when
            # the key fails. Purely observational -- it never changes the outcome.
            $postSubmitFingerprint = $null
            # Navigation is diagnostic only; key confirmation is observed
            # independently. Three seconds avoids adding an 8-second pause to
            # every attempt while retaining the common navigation observation.
            $navDeadline = (Get-Date).AddSeconds(3)
            do {
                Start-Sleep -Milliseconds 250
                $observed = Get-WechatBrowserPageFingerprint
                if ($null -ne $observed) {
                    $postSubmitFingerprint = $observed.Fingerprint
                    if (Test-WechatPageNavigated -BeforeFingerprint $preSubmitFingerprint -AfterFingerprint $postSubmitFingerprint) {
                        $navigated = $true
                        break
                    }
                }
            } while ((Get-Date) -lt $navDeadline)
            & $writeDiagnostic 'wechat_navigation_observed' @{
                Navigated = $navigated
                PageFingerprintAfterSubmit = $postSubmitFingerprint
                FirstChangeMs = $(if ($navigated) { [int]((Get-Date) - $submission.SubmittedAt).TotalMilliseconds } else { $null })
            }
            Write-Output "WECHAT_NAVIGATED=$navigated"

            $proxyAfterNav = Get-SystemProxyState
            & $writeDiagnostic 'proxy_state_after_navigation' @{
                ProxyEnable = $proxyAfterNav.ProxyEnable
                ProxyServer = $proxyAfterNav.ProxyServer
                ProxyAutoConfigPresent = $proxyAfterNav.AutoConfigUrlPresent
            }
            Write-Output "WECHAT_PROXY_ENABLE=$($proxyAfterNav.ProxyEnable) PROXY_SERVER=$($proxyAfterNav.ProxyServer)"
        }

        $keyResult = Wait-WechatKeySuccess -LogElement $logEditor -WaitSeconds $WechatKeyResultWaitSeconds -BaselineText $keyLogBaseline -FileLogBaselineText $fileKeyLogBaseline -LogRoot $DownloadRoot -DiagnosticCallback $writeDiagnostic -ReturnResult
        if ($keyResult -ne 'success') {
            if ($keyResult -eq 'timeout') {
                throw "[KEY_RESULT_TIMEOUT] 下载器在 $WechatKeyResultWaitSeconds 秒内没有明确报告密钥成功或失败；当前状态按‘仍在处理中’处理，已停止本轮以避免无限等待。"
            }
            & $writeDiagnostic 'key_failure_stop' @{ StopImmediately = $true; SubmitSkipped = $NoWechatSubmit }
            Write-Output 'KEY_FAILURE_STOPPED=TRUE'
            if ($NoWechatSubmit) {
                throw '[KEY_FAILURE_NO_SUBMIT] 未向微信提交链接，但下载器已明确报告获取密钥失败；立即关闭本实例并重新启动。'
            }
            if (-not $navigated) {
                # NO_NAVIGATION_ROOT_CAUSE: page never moved, so the downloader had no
                # request to intercept.
                throw '[NO_NAVIGATION_ROOT_CAUSE] 提交后微信页面指纹没有变化，说明 Enter 没有触发新的页面导航，下载器因此收不到验证请求。'
            }
            # NAVIGATED_BUT_KEY_FAILED: rules out page state, focus and key delivery.
            # Next target is the downloader capture path or the manual-vs-automated
            # difference in HOW the profile page is opened (search result click vs
            # omnibox Enter).
            throw '[NAVIGATED_BUT_KEY_FAILED] 微信页面确实发生了跳转，但下载器仍未确认密钥成功；问题不在窗口焦点或按键，应转向下载器抓包路径，或手工流程与自动流程打开公众号方式的差异。'
        }
        Write-Output 'WECHAT_KEY=SUCCESS'
        if ($NoWechatSubmit) {
            Write-Output 'KEY_ONLY=SUCCESS'
            return
        }
        $profile = Wait-WechatSubscriptionProfile -Window $submission.Window -ExpectedNames @($WechatSearchName, $OutputAccountName) -WaitSeconds $WechatHandoffWaitSeconds
        & $writeDiagnostic 'wechat_profile_ready' @{
            ExpectedNameFingerprints = @($WechatSearchName, $OutputAccountName) | ForEach-Object { Get-TextFingerprint -Text $_ }
            ActualNameFingerprint = Get-TextFingerprint -Text $profile.Name
            NameMatched = Test-WechatProfileNameMatch -ExpectedNames @($WechatSearchName, $OutputAccountName) -ActualName $profile.Name
        }
        Write-Output "WECHAT_PROFILE=$($profile.Name)"
        if (-not $hasExplicitOutputAccountName) {
            $resolvedWechatAccountName = $profile.Name
        }
    } else {
        Invoke-UiElement -Element $getId
        if (-not $SkipHumanCheckpoint) {
            Read-Host '请在微信中打开这篇文章链接，等待公众号页面加载并让软件自动获取公众号 ID/密钥；不要点击批量下载，完成后回到此窗口按 Enter 继续'
        }
    }

    if ($KeyOnly) {
        Write-Output 'KEY_ONLY=SUCCESS'
        return
    }

    $batch = Find-UiElementByName -Root $window -Name '2.批量下载文章' -ControlType ([System.Windows.Automation.ControlType]::Button)
    if ($null -eq $batch) { throw '找不到“2.批量下载文章”按钮。' }
    # Both the downloader source and the archive destination use the verified
    # full public-account name. AccountName remains only the stable mapping key
    # used to select an account from the batch configuration.
    $directoryName = ConvertTo-WechatDirectoryName -Name $resolvedWechatAccountName
    $sourceDirectory = Join-Path $DownloadRoot $directoryName
    $destinationDirectory = Join-Path $TargetRoot $directoryName
    & $writeDiagnostic 'download_source_directory' @{
        SourceDirectory = $sourceDirectory
        DestinationDirectory = $destinationDirectory
        DirectoryName = $directoryName
    }
    $beforeDownloadSnapshot = New-DownloadFileSnapshot -SourceDirectory $sourceDirectory
    $startedAt = Get-Date
    Invoke-UiElement -Element $batch
    $log = Wait-DownloadComplete -Root $DownloadRoot -StartedAt $startedAt -Window $window -WaitSeconds $TimeoutSeconds

    $copied = @(Copy-ArticlesInRange -SourceDirectory $sourceDirectory -DestinationDirectory $destinationDirectory -StartDate $StartDate -EndDate $EndDate -RunStartedAt $startedAt -BeforeDownloadSnapshot $beforeDownloadSnapshot)
    $removedHtml = @()
    if ($copied.Count -gt 0) {
        $removedHtml = @(Remove-RunHtmlFiles -SourceDirectory $sourceDirectory -CopiedArticles $copied -RunStartedAt $startedAt -BeforeDownloadSnapshot $beforeDownloadSnapshot)
    }
    $runMarkdownCount = @(
        Get-ChildItem -LiteralPath $sourceDirectory -Filter '*.md' -File -Force -ErrorAction SilentlyContinue |
            Where-Object {
                $_.LastWriteTime -ge $startedAt.AddSeconds(-2) -and
                ($null -eq $beforeDownloadSnapshot -or (Test-FileChangedSinceSnapshot -File $_ -Snapshot $beforeDownloadSnapshot))
            }
    ).Count
    Write-Output "ACCOUNT=$AccountName"
    Write-Output "COMPLETION_SOURCE=$($log.Source)"
    if (-not [string]::IsNullOrWhiteSpace($log.Path)) { Write-Output "LOG=$($log.Path)" }
    Write-Output "RUN_MARKDOWN_COUNT=$runMarkdownCount"
    Write-Output "COPIED=$($copied.Count)"
    Write-Output "DELETED_HTML=$($removedHtml.Count)"
    foreach ($item in $copied) {
        Write-Output "  $($item.PublishDate.ToString('yyyy-MM-dd HH:mm')) $($item.File.Name)"
    }
    if (-not $KeepOpen) { Close-DownloadProcess -Process $process }
}

if (-not $NoMain) {
    if ([string]::IsNullOrWhiteSpace($AccountName)) { throw '必须提供 -AccountName。' }
    if ([string]::IsNullOrWhiteSpace($WechatSearchName)) { $WechatSearchName = $AccountName }
    if ([string]::IsNullOrWhiteSpace($ArticleUrl)) { throw '必须提供 -ArticleUrl。' }
    if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) { throw "找不到软件: $AppPath" }
    if ($EndDate.Date -lt $StartDate.Date) { throw '结束日期不能早于开始日期。' }
    if ([string]::IsNullOrWhiteSpace($TargetRoot)) {
        $TargetRoot = Get-DefaultWechatTargetRoot
    }
    if ([string]::IsNullOrWhiteSpace($DiagnosticRunId)) { $DiagnosticRunId = [guid]::NewGuid().ToString('N') }
    $safeAccountName = $AccountName -replace '[\\/:*?"<>|]', '_'
    $diagnosticDirectory = Join-Path $TargetRoot '_wechat_key_diagnostics'
    $DiagnosticPath = Join-Path $diagnosticDirectory ("${safeAccountName}_${DiagnosticRunId}.jsonl")
    Write-Output "WECHAT_DIAGNOSTIC=$DiagnosticPath"
    try {
        Invoke-WechatDownloadOnce `
            -AccountName $AccountName `
            -WechatSearchName $WechatSearchName `
            -ArticleUrl $ArticleUrl `
            -StartDate $StartDate `
            -EndDate $EndDate `
            -AppPath $AppPath `
            -DownloadRoot $DownloadRoot `
            -TargetRoot $TargetRoot `
            -TimeoutSeconds $TimeoutSeconds `
            -SkipHumanCheckpoint:$SkipHumanCheckpoint `
            -UseWechatSearchHandoff:$UseWechatSearchHandoff `
            -WechatHandoffWaitSeconds $WechatHandoffWaitSeconds `
            -WechatProfilePasteDeadlineSeconds $WechatProfilePasteDeadlineSeconds `
            -WechatPreSubmitDelaySeconds $WechatPreSubmitDelaySeconds `
            -WechatIdRequestCount $WechatIdRequestCount `
            -WechatKeyResultWaitSeconds $WechatKeyResultWaitSeconds `
            -PauseBeforeEnterSeconds $PauseBeforeEnterSeconds `
            -DiagnosticPath $DiagnosticPath `
            -DiagnosticRunId $DiagnosticRunId `
            -WorkerAttempt $WorkerAttempt `
            -KeyOnly:$KeyOnly `
            -NoWechatSubmit:$NoWechatSubmit `
            -WechatPasteOnly:$WechatPasteOnly `
            -KeepOpen:$KeepOpen
    } catch {
        Write-WechatKeyDiagnostic -Path $DiagnosticPath -RunId $DiagnosticRunId -Account $AccountName -WorkerAttempt $WorkerAttempt -Event 'worker_exception' -Details @{
            ExceptionType = $_.Exception.GetType().FullName
            MessageFingerprint = Get-TextFingerprint -Text $_.Exception.Message
        }
        throw
    } finally {
        if (-not $KeepOpen) {
            foreach ($activeProcess in @(Get-ProcessesByExactPath -Path $AppPath)) {
                Close-DownloadProcess -Process $activeProcess
            }
        }
    }
}
