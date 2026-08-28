# reliable-desktop-automation

A reusable Codex Skill for reliable Windows desktop automation when no suitable API exists and a human can complete the task through the UI.

It turns intermittent click-based workflows into state-based, evidence-driven, and recoverable automations.

## Compatibility

The `.skill` package is intended for the Codex Skill system, so direct installation and automatic triggering are Codex-specific. The underlying method is tool-agnostic: discovery can use ChatGPT computer control, another desktop-control tool, or a human-assisted inspection step.

The reusable core is the state machine, success/failure evidence, clean restart, bounded retry, logging, and final artifact validation. To use it outside Codex, port these instructions to the target agent's skill or prompt format; the archive itself is not a universal plugin.

## Reference implementation

The [WeChat desktop downloader example](examples/wechat-downloader/) shows how to apply the method to a real Windows application. It contains sanitized PowerShell adapters, monitors, and a placeholder CSV; it does not include the third-party downloader binary, accounts, cookies, logs, or downloaded content.

## What it solves

Desktop automation often fails for reasons that a click macro cannot see:

- a clicked button does not prove business success;
- UI messages, process state, and final files can disagree;
- retrying inside a poisoned process can make the result less reliable;
- network timing, focus, window layout, and working directories affect outcomes.

The Skill requires an explicit success oracle, failure boundary, timeout rule, recovery action, and final artifact check for each workflow.

## Core method

1. Record a successful human baseline;
2. Separate business states from UI actions;
3. Use stable window/control targeting and an explicit working directory;
4. Apply bounded retries with clean restarts when necessary;
5. Validate logs, files, manifests, or other observable evidence.

## Files

- `reliable-desktop-automation/SKILL.md`: Skill source;
- `dist/reliable-desktop-automation.skill`: distributable package.

The Skill does not include accounts, cookies, passwords, personal paths, private data, or third-party software binaries. Follow the target application's authorization, terms, copyright rules, and automation policies.

## Design basis

This method was derived from a real Windows WeChat desktop downloader case. The human workflow worked, while direct automation was intermittent. State evidence, clean restarts, bounded retries, and final file validation made it repeatable without binding the Skill to a specific account, public account, or downloader.

## 中文简介

这是一个用于 Codex 的通用 Skill：把“人工可以完成、但没有合适 API 的 Windows 桌面任务”，整理成可验证、可恢复、可重复运行的自动化流程。

它重点解决四类问题：点击成功不等于业务成功；界面、进程和文件状态可能不一致；失败后原地重试可能继续使用污染状态；网络、焦点、窗口结构和启动目录会造成偶发失败。

核心方法是：先记录人工成功基线，再定义成功证据、失败边界和超时规则；必要时完全重启程序；最后用日志、文件和清单验证交付结果。

## 设计来源

这套方法来自一个真实的 Windows 微信桌面下载器案例。人工流程可以成功，但直接脚本运行会偶发失败。通过“状态证据 + 干净重启 + 有界重试 + 最终文件校验”，最终收敛为可重复运行的方案。
