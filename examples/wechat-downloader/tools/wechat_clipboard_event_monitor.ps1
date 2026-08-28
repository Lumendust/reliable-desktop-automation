param(
    [int]$DurationSeconds = 480
)

$source = @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public sealed class WechatClipboardWatchForm : Form
{
    public event EventHandler ClipboardChanged;

    private const int WM_CLIPBOARDUPDATE = 0x031D;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool AddClipboardFormatListener(IntPtr hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        AddClipboardFormatListener(Handle);
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == WM_CLIPBOARDUPDATE)
        {
            if (ClipboardChanged != null)
            {
                ClipboardChanged(this, EventArgs.Empty);
            }
        }
        base.WndProc(ref message);
    }

    protected override void Dispose(bool disposing)
    {
        if (IsHandleCreated)
        {
            RemoveClipboardFormatListener(Handle);
        }
        base.Dispose(disposing);
    }
}
"@

Add-Type -TypeDefinition $source -ReferencedAssemblies 'System.Windows.Forms'

$state = [hashtable]::Synchronized(@{
    StartedAt = Get-Date
    LastEventTicks = 0L
    EventCount = 0
    Deadline = (Get-Date).AddSeconds($DurationSeconds)
})

$watcher = New-Object WechatClipboardWatchForm
$watcher.ShowInTaskbar = $false
$watcher.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$watcher.Size = New-Object System.Drawing.Size(1, 1)
$watcher.Opacity = 0

$watcher.add_ClipboardChanged({
    $now = [DateTime]::UtcNow
    $ticks = $now.Ticks
    if (($ticks - [int64]$state.LastEventTicks) -lt [TimeSpan]::FromMilliseconds(250).Ticks) {
        return
    }
    $state.LastEventTicks = $ticks
    Start-Sleep -Milliseconds 60
    $value = ''
    try { $value = Get-Clipboard -Raw -Format Text -ErrorAction Stop } catch { }
    if ([string]::IsNullOrWhiteSpace($value)) { return }

    $kind = 'other_text'
    if ($value -match 'https://mp\.weixin\.qq\.com/mp/profile_ext\?') {
        $kind = 'wechat_profile_url'
    }
    elseif ($value -match 'https://mp\.weixin\.qq\.com/s/') {
        $kind = 'wechat_article_url'
    }
    if ($kind -eq 'other_text') { return }

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($value)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').Substring(0, 16)
    }
    finally { $sha.Dispose() }

    $state.EventCount++
    $elapsed = ((Get-Date) - $state.StartedAt).TotalSeconds
    [Console]::WriteLine(('CLIPBOARD_EVENT`t{0}`telapsed={1:N3}s`tkind={2}`tlength={3}`tfingerprint={4}' -f (Get-Date).ToString('o'), $elapsed, $kind, $value.Length, $hash))
    [Console]::Out.Flush()
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.add_Tick({
    if ((Get-Date) -ge $state.Deadline) {
        $timer.Stop()
        $watcher.Close()
    }
})

[Console]::WriteLine(('CLIPBOARD_MONITOR_STARTED`t{0}`tduration={1}s' -f $state.StartedAt.ToString('o'), $DurationSeconds))
[Console]::Out.Flush()
$timer.Start()
$watcher.Show()
[System.Windows.Forms.Application]::Run($watcher)
[Console]::WriteLine(('CLIPBOARD_MONITOR_STOPPED`t{0}`tevents={1}' -f (Get-Date).ToString('o'), $state.EventCount))
