$ErrorActionPreference = 'Continue'
$log = Join-Path $env:USERPROFILE 'komorebi-start.log'
function Log($m) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m" | Out-File $log -Append -Encoding utf8
}

Log '=== startup begin ==='
Start-Sleep -Seconds 1

# A deliberate quit from the tray menu sets this flag; a new logon starts a new
# tray, so the flag must not block the watchdog for the rest of the session.
Remove-Item (Join-Path $env:USERPROFILE '.workspace-tray-quit') -ErrorAction SilentlyContinue

$bin = Join-Path $env:ProgramFiles 'komorebi\bin'
$env:PATH = "$bin;$env:PATH"
$komorebi = Join-Path $bin 'komorebi.exe'
$komorebic = Join-Path $bin 'komorebic.exe'

function Test-Komorebi {
    & $komorebic state *> $null
    return ($LASTEXITCODE -eq 0)
}

# Session/foreground probes and a harmless modifier tap.
#
# komorebi's first call is AllowSetForegroundWindow(own pid), fatal when it is
# refused. Right after logon the session refuses it for a while even to a
# process started by explorer (seen on 12-07: every attempt 11:01:51-11:02:46
# returned False/5, then 11:02:49 succeeded). The one thing that changed in
# between was user input, so each retry now taps Left Shift (no focus change,
# no text) and logs the ASFW result before/after the tap.
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class StartupProbe {
  [DllImport("user32.dll", SetLastError=true)] public static extern bool AllowSetForegroundWindow(uint pid);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint n, IntPtr inputs, int size);

  public static bool CanSetForeground() {
    return AllowSetForegroundWindow((uint)System.Diagnostics.Process.GetCurrentProcess().Id);
  }
  public static string Foreground() {
    IntPtr h = GetForegroundWindow(); uint pid;
    GetWindowThreadProcessId(h, out pid);
    var c = new StringBuilder(128); GetClassName(h, c, 128);
    return "pid=" + pid + " class=" + c;
  }
  // INPUT is 40 bytes on x64 (type 4 + pad 4 + union 32); KEYBDINPUT starts at 8.
  public static void TapShift() {
    IntPtr p = Marshal.AllocHGlobal(80);
    try {
      for (int i = 0; i < 80; i++) Marshal.WriteByte(p, i, 0);
      Marshal.WriteInt32(p, 0, 1);      // INPUT_KEYBOARD
      Marshal.WriteInt16(p, 8, 0xA0);   // VK_LSHIFT down
      Marshal.WriteInt32(p, 40, 1);
      Marshal.WriteInt16(p, 48, 0xA0);
      Marshal.WriteInt32(p, 52, 2);     // KEYEVENTF_KEYUP
      SendInput(2, p, 40);
    } finally { Marshal.FreeHGlobal(p); }
  }
}
"@

# komorebi is started from here on purpose (Startup shortcut -> explorer), and
# it is retried for ~6 minutes: the first attempt usually lands inside the
# window where the session still denies ASFW, and there is no point giving up
# before the permission appears.
$up = Test-Komorebi
if (-not $up) {
    Log 'komorebi is not running; retrying until the session allows ASFW'
    for ($attempt = 1; $attempt -le 120 -and -not $up; $attempt++) {
        $fg = '?'
        $can0 = $false
        $can1 = $false
        try {
            $fg = [StartupProbe]::Foreground()
            $can0 = [StartupProbe]::CanSetForeground()
            [StartupProbe]::TapShift()
            Start-Sleep -Milliseconds 200
            $can1 = [StartupProbe]::CanSetForeground()
        } catch { }

        Start-Process -FilePath $komorebi -WindowStyle Hidden `
            -RedirectStandardError (Join-Path $env:USERPROFILE 'komorebi-stderr.log') `
            -RedirectStandardOutput (Join-Path $env:USERPROFILE 'komorebi-stdout.log') `
            -ErrorAction SilentlyContinue

        for ($i = 0; $i -lt 6; $i++) {
            Start-Sleep -Milliseconds 500
            if (Test-Komorebi) { $up = $true; break }
        }

        if ($up) {
            Log "komorebi is up (attempt $attempt, asfw before=$can0 afterTap=$can1, $fg)"
            break
        }

        $err = Get-Content (Join-Path $env:USERPROFILE 'komorebi-stderr.log') -Raw -ErrorAction SilentlyContinue
        $first = (($err -split "`n") | Select-Object -First 1)
        Log "attempt $attempt failed (asfw before=$can0 afterTap=$can1, $fg): $first"
        Get-Process komorebi -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500
    }
}

if ($up) {
    Log 'komorebi is up'
} else {
    $err = Get-Content (Join-Path $env:USERPROFILE 'komorebi-stderr.log') -Raw -ErrorAction SilentlyContinue
    Log "WARNING: komorebi did not come up: $($err.Trim())"
}

# whkd is started (and supervised) by WorkspaceTray: that way the tray owns the
# process, redirects its stdout/stderr and can log the exit code when it dies.

$tray = Join-Path $env:LOCALAPPDATA 'Programs\WorkspaceTray\WorkspaceTray.exe'
if (Test-Path $tray) {
    if (-not (Get-Process WorkspaceTray -ErrorAction SilentlyContinue)) {
        # Through the scheduled task, not Start-Process: a child of this script
        # inherits the job object of the terminal that ran it, and terminals
        # that use kill-on-job-close would take the tray (and whkd) down with
        # them when they exit.
        Log 'starting workspace tray through its scheduled task'
        try { Start-ScheduledTask -TaskName komorebi-tray }
        catch { Log "could not start komorebi-tray: $($_.Exception.Message)" }
    } else {
        Log 'workspace tray already running'
    }
} else {
    Log "workspace tray not installed at $tray"
}

Log '=== startup done ==='
