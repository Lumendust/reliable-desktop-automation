param(
    [int]$DurationSeconds = 240,
    [string]$OutputPath = (Join-Path $PSScriptRoot 'wechat_key_flow_trace.log')
)

$ErrorActionPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'wechat_download_automation.ps1') -NoMain
Initialize-UiAutomation
$ErrorActionPreference = 'Continue'

$script:lastStates = @{}
$utf8 = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText($OutputPath, '', $utf8)

function Write-StateChange {
    param([string]$Name, [string]$Value)
    if ($script:lastStates[$Name] -eq $Value) { return }
    $script:lastStates[$Name] = $Value
    $line = '{0} {1}={2}' -f (Get-Date).ToString('HH:mm:ss.fff'), $Name, $Value
    try {
        [System.IO.File]::AppendAllText($OutputPath, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    } catch { }
    Write-Output $line
}

function Get-TextHash {
    param([AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').Substring(0, 12)
    } finally {
        $sha.Dispose()
    }
}

Write-StateChange -Name 'MONITOR' -Value 'READY'
$deadline = (Get-Date).AddSeconds($DurationSeconds)
while ((Get-Date) -lt $deadline) {
    try {
        $clipboardText = [string](Get-Clipboard -Raw)
        $clipboardState = if ($clipboardText -match '^https://mp\.weixin\.qq\.com/mp/profile_ext\?') {
            'PROFILE_LINK'
        } elseif ($clipboardText -match '^https://mp\.weixin\.qq\.com/s') {
            'ARTICLE_LINK'
        } elseif ([string]::IsNullOrWhiteSpace($clipboardText)) {
            'EMPTY'
        } else {
            'OTHER'
        }
        Write-StateChange -Name 'CLIPBOARD' -Value $clipboardState
    } catch {
        Write-StateChange -Name 'CLIPBOARD' -Value 'UNAVAILABLE'
    }

    try {
        $downloader = Get-Process -Name 'wechatdownload' | Select-Object -First 1
        if ($null -eq $downloader) {
            Write-StateChange -Name 'DOWNLOADER' -Value 'CLOSED'
        } else {
            Write-StateChange -Name 'DOWNLOADER' -Value 'OPEN'
            $downloadWindow = Get-UiWindowForProcess -ProcessId $downloader.Id
            if ($null -eq $downloadWindow) {
                $downloadWindow = Get-UiWindowByTitle -TitlePattern '4.6'
            }
            $logElement = Find-UiElementByAutomationId -Root $downloadWindow -AutomationId 'Form.TextEdit' -ControlType ([System.Windows.Automation.ControlType]::Edit)
            if ($null -ne $logElement) {
                $logText = Get-UiValue -Element $logElement
                $profileCount = [regex]::Matches($logText, 'https://mp\.weixin\.qq\.com/mp/profile_ext\?[^\s]+').Count
                Write-StateChange -Name 'DOWNLOADER_LOG' -Value ('HASH:{0};LEN:{1};PROFILE_LINKS:{2}' -f (Get-TextHash $logText), $logText.Length, $profileCount)
            }
        }
    } catch {
        Write-StateChange -Name 'DOWNLOADER' -Value 'UI_UNAVAILABLE'
    }

    try {
        $wechatWindow = Find-WechatBrowserWindow
        if ($null -eq $wechatWindow) {
            Write-StateChange -Name 'WECHAT_PAGE' -Value 'NOT_FOUND'
        } else {
            $document = Find-UiElementByAutomationId -Root $wechatWindow -AutomationId 'RootWebArea' -ControlType ([System.Windows.Automation.ControlType]::Document)
            $documentValue = if ($null -ne $document) { Get-UiValue -Element $document } else { '' }
            $pageState = if ($documentValue -like 'weixin://resourceid/SubscriptionProfile/profile.html*') {
                'PROFILE'
            } elseif ($documentValue -match '^https://mp\.weixin\.qq\.com/s') {
                'ARTICLE'
            } elseif ($null -ne $document) {
                'SEARCH_OR_OTHER'
            } else {
                'DOCUMENT_UNAVAILABLE'
            }
            Write-StateChange -Name 'WECHAT_PAGE' -Value $pageState
            $omnibox = Find-UiElementByClassName -Root $wechatWindow -ClassName 'OmniboxViewViews' -ControlType ([System.Windows.Automation.ControlType]::Edit)
            if ($null -ne $omnibox) {
                $omniboxValue = Get-UiValue -Element $omnibox
                $omniboxState = if ($omniboxValue -match '^https://mp\.weixin\.qq\.com/mp/profile_ext\?') {
                    'PROFILE_LINK'
                } elseif ([string]::IsNullOrWhiteSpace($omniboxValue)) {
                    'EMPTY'
                } else {
                    'OTHER'
                }
                Write-StateChange -Name 'WECHAT_TOP_INPUT' -Value $omniboxState
            } else {
                Write-StateChange -Name 'WECHAT_TOP_INPUT' -Value 'NOT_FOUND'
            }
        }
    } catch {
        Write-StateChange -Name 'WECHAT_PAGE' -Value 'UI_UNAVAILABLE'
    }

    Start-Sleep -Milliseconds 250
}

Write-StateChange -Name 'MONITOR' -Value 'FINISHED'
Write-Output ('TRACE_PATH={0}' -f $OutputPath)
