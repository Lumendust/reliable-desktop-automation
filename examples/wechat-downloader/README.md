# WeChat Desktop Downloader Reference Adapter

This directory contains the application-specific PowerShell adapter from the desktop-automation case study.

It is a reference implementation, not a universal one-click downloader. It assumes a Windows desktop session, a logged-in WeChat desktop client, and a locally installed compatible copy of the third-party downloader. The downloader binary is not included.

## What is included

- `tools/wechat_download_automation.ps1`: single-account worker;
- `tools/run_wechat_account_batch.ps1`: batch runner with clean restarts, bounded retries, manifests, and final archive checks;
- `tools/observe_wechat_key_flow.ps1`: optional key-flow observation;
- `tools/wechat_key_log_monitor.ps1`: optional downloader-log monitor;
- `tools/wechat_clipboard_event_monitor.ps1`: optional clipboard monitor;
- `tools/wechat_account_table.example.csv`: placeholder account table. Replace every example row with your own authorized inputs.

The generic workflow is documented in the parent Skill: [reliable-desktop-automation](../../reliable-desktop-automation/SKILL.md).

## Requirements

- Windows PowerShell;
- WeChat desktop already signed in to the intended desktop session;
- a compatible local installation of [qiye45/wechatDownload](https://github.com/qiye45/wechatDownload), or another downloader whose UI and log signals have been adapted;
- permission to access and process the target content;
- local paths supplied through `-AppPath`, `-DownloadRoot`, and `-TargetRoot` as needed.

Windows UI Automation and `user32.dll` are system components used by the scripts; this repository does not ask you to download a separate UI Automation package.

## Configure and run

1. Copy `tools/wechat_account_table.example.csv` to a private CSV file.
2. Replace the placeholder search names, output names, and verified seed article URLs.
3. Set the real downloader paths in the command line. Do not commit private account tables, cookies, logs, or downloaded articles.
4. Start with one account and a short date range. Inspect the logs and manifest before expanding to a batch.

Example command shape:

```powershell
Set-Location .\examples\wechat-downloader

& .\tools\run_wechat_account_batch.ps1 `
  -AccountTablePath '.\tools\wechat_account_table.example.csv' `
  -Accounts 'Example Account A' `
  -StartDate ([datetime]'2026-01-01') `
  -EndDate ([datetime]'2026-01-07') `
  -AppPath 'C:\Tools\wechatDownload4.6\微信公众号批量下载工具4.6.exe' `
  -DownloadRoot 'C:\Tools\wechatDownload4.6\下载' `
  -TargetRoot '.\output\20260101-0107'
```

The command is intentionally explicit about local paths. Relative paths are resolved from the batch caller's working directory, while the worker starts the downloader with the downloader's own working directory.

## Why it may need adaptation

The adapter depends on the target downloader's window names, control types, log wording, file layout, WeChat version, and desktop session. A user may need to update selectors, success/failure tokens, paths, or the seed-link step after a software update.

The reliable part is the engineering pattern: define success evidence, separate timeout from failure, restart poisoned processes, bound retries, log each attempt, and validate the final files. Treat application-specific selectors as an adapter that must be tested locally.

Use this code only for content and accounts you are authorized to access. Review the target applications' terms and copyright requirements.
