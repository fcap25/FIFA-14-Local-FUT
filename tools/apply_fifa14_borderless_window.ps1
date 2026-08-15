param(
    [ValidateSet("Prepare", "Watch", "Restore")]
    [string]$Mode = "Watch",

    # Prepare/Restore: fifasetup.ini location. Empty resolves the per-user default.
    [string]$IniPath = "",
    [string]$BackupPath = "",

    # Target monitor device name (e.g. \\.\DISPLAY2). Empty selects the primary.
    [string]$MonitorDevice = "",

    # Watch: the acquired gameplay process. 0 falls back to name resolution.
    [int]$ProcessId = 0,
    [string]$ProcessName = "fifa14",

    [ValidateRange(0, 86400)]
    [int]$TimeoutSeconds = 21600,

    [ValidateRange(100, 5000)]
    [int]$PollMilliseconds = 750,

    # Watch: restyle once and exit. Useful for testing against a running game.
    [switch]$ApplyOnce
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# FIFA 14 has no borderless option: its display mode is either exclusive
# fullscreen or a normal decorated window. This helper produces borderless by
# combining the two halves the game does support - fifasetup.ini selects
# windowed rendering at the monitor's native size, and the Win32 frame styles
# are stripped from the live window afterwards. Nothing here patches the game
# binary or its archives, and both halves are reversible.

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class Fifa14Borderless
{
    public const int GWL_STYLE = -16;
    public const int GWL_EXSTYLE = -20;

    public const int WS_CAPTION     = 0x00C00000;
    public const int WS_THICKFRAME  = 0x00040000;
    public const int WS_MINIMIZEBOX = 0x00020000;
    public const int WS_MAXIMIZEBOX = 0x00010000;
    public const int WS_SYSMENU     = 0x00080000;
    public const int WS_POPUP       = unchecked((int)0x80000000);

    public const int WS_EX_DLGMODALFRAME = 0x00000001;
    public const int WS_EX_WINDOWEDGE    = 0x00000100;
    public const int WS_EX_CLIENTEDGE    = 0x00000200;
    public const int WS_EX_STATICEDGE    = 0x00020000;

    public const uint SWP_NOZORDER    = 0x0004;
    public const uint SWP_NOACTIVATE  = 0x0010;
    public const uint SWP_FRAMECHANGED = 0x0020;

    public const uint MONITOR_DEFAULTTONEAREST = 0x00000002;

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static extern int GetWindowLong32(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
    private static extern IntPtr GetWindowLongPtr64(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    // GetWindowLongPtrW is only exported by 64-bit user32; on 32-bit hosts the
    // Ptr form is a macro for the plain call. Dispatch instead of assuming.
    public static int GetStyle(IntPtr hWnd, int nIndex)
    {
        if (IntPtr.Size == 8) { return (int)GetWindowLongPtr64(hWnd, nIndex).ToInt64(); }
        return GetWindowLong32(hWnd, nIndex);
    }

    public static void SetStyle(IntPtr hWnd, int nIndex, int value)
    {
        if (IntPtr.Size == 8) { SetWindowLongPtr64(hWnd, nIndex, new IntPtr(value)); }
        else { SetWindowLong32(hWnd, nIndex, value); }
    }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")]
    public static extern IntPtr MonitorFromPoint(POINT pt, uint dwFlags);

    [DllImport("shcore.dll")]
    public static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);
}
"@

# Physical pixels only. FIFA 14 declares no DPI awareness, so on a scaled
# display Windows virtualizes its window coordinates. Becoming process-DPI
# aware here means the rectangle we compute and the rectangle we pass to
# SetWindowPos are both real pixels and Windows performs the conversion.
[void][Fifa14Borderless]::SetProcessDPIAware()
Add-Type -AssemblyName System.Windows.Forms

function Write-BorderlessLog {
    param([string]$Message)
    Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $Message)
}

function Resolve-TargetScreen {
    param([string]$DeviceName)

    $screens = @([System.Windows.Forms.Screen]::AllScreens)
    if ($screens.Count -eq 0) { throw "No display devices were reported by Windows." }

    if (-not [string]::IsNullOrWhiteSpace($DeviceName)) {
        $match = $screens | Where-Object { $_.DeviceName -eq $DeviceName } | Select-Object -First 1
        if ($match) { return $match }
        $known = ($screens | ForEach-Object { $_.DeviceName }) -join ", "
        throw "Monitor '$DeviceName' was not found. Available devices: $known"
    }

    $primary = $screens | Where-Object { $_.Primary } | Select-Object -First 1
    if ($primary) { return $primary }
    return $screens[0]
}

function Get-MonitorScalePercent {
    param([int]$CenterX, [int]$CenterY)

    try {
        $point = New-Object Fifa14Borderless+POINT
        $point.X = $CenterX
        $point.Y = $CenterY
        $monitor = [Fifa14Borderless]::MonitorFromPoint($point, [Fifa14Borderless]::MONITOR_DEFAULTTONEAREST)
        $dpiX = 0
        $dpiY = 0
        # 0 = MDT_EFFECTIVE_DPI
        $hr = [Fifa14Borderless]::GetDpiForMonitor($monitor, 0, [ref]$dpiX, [ref]$dpiY)
        if ($hr -ne 0 -or $dpiX -eq 0) { return 0 }
        return [int][math]::Round(($dpiX / 96.0) * 100.0)
    } catch {
        return 0
    }
}

function Resolve-SetupIniPath {
    param([string]$Requested)

    if (-not [string]::IsNullOrWhiteSpace($Requested)) {
        return [IO.Path]::GetFullPath($Requested)
    }
    # GetFolderPath honours a redirected/OneDrive Documents folder, which a
    # literal %USERPROFILE%\Documents join would miss.
    $documents = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyDocuments)
    if ([string]::IsNullOrWhiteSpace($documents)) {
        throw "The Documents folder could not be resolved; pass -IniPath explicitly."
    }
    return (Join-Path $documents "FIFA 14\fifasetup.ini")
}

function Set-SetupIniValues {
    param(
        [string[]]$Lines,
        [hashtable]$Values
    )

    $result = New-Object System.Collections.Generic.List[string]
    $written = @{}
    foreach ($line in $Lines) {
        $matchedKey = $null
        foreach ($key in $Values.Keys) {
            if ($line -match ("^\s*" + [regex]::Escape($key) + "\s*=")) {
                $matchedKey = $key
                break
            }
        }
        if ($null -ne $matchedKey) {
            # Collapse duplicate keys onto the first occurrence; FIFA reads the
            # last one it parses, so leaving a stale duplicate would win.
            if (-not $written.ContainsKey($matchedKey)) {
                $result.Add(("{0} = {1}" -f $matchedKey, $Values[$matchedKey]))
                $written[$matchedKey] = $true
            }
            continue
        }
        $result.Add($line)
    }

    foreach ($key in ($Values.Keys | Sort-Object)) {
        if (-not $written.ContainsKey($key)) {
            $result.Add(("{0} = {1}" -f $key, $Values[$key]))
        }
    }
    return $result.ToArray()
}

function Invoke-PrepareMode {
    $screen = Resolve-TargetScreen -DeviceName $MonitorDevice
    $bounds = $screen.Bounds
    $scalePercent = Get-MonitorScalePercent -CenterX ($bounds.X + [int]($bounds.Width / 2)) -CenterY ($bounds.Y + [int]($bounds.Height / 2))

    $ini = Resolve-SetupIniPath -Requested $IniPath
    $existed = Test-Path -LiteralPath $ini -PathType Leaf

    if ($existed -and -not [string]::IsNullOrWhiteSpace($BackupPath)) {
        $backupParent = Split-Path -Parent $BackupPath
        if (-not [string]::IsNullOrWhiteSpace($backupParent)) {
            New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        }
        Copy-Item -LiteralPath $ini -Destination $BackupPath -Force
        Write-BorderlessLog "Backed up fifasetup.ini to $BackupPath"
    }

    $existingLines = @()
    if ($existed) { $existingLines = @(Get-Content -LiteralPath $ini) }

    # A comma decimal separator would make FIFA parse the ratio as garbage, so
    # format it under the invariant culture rather than the operator's locale.
    $ratio = [string]::Format([cultureinfo]::InvariantCulture, "{0:0.#####}", ($bounds.Width / [double]$bounds.Height))
    $values = @{
        "FULLSCREEN"       = "0"
        "RESOLUTIONWIDTH"  = [string]$bounds.Width
        "RESOLUTIONHEIGHT" = [string]$bounds.Height
        "ASPECTRATIO"      = $ratio
    }

    $updated = Set-SetupIniValues -Lines $existingLines -Values $values
    $iniParent = Split-Path -Parent $ini
    if (-not [string]::IsNullOrWhiteSpace($iniParent)) {
        New-Item -ItemType Directory -Path $iniParent -Force | Out-Null
    }
    [IO.File]::WriteAllText($ini, (($updated -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)

    Write-BorderlessLog ("Windowed display prepared: {0} {1}x{2} at ({3},{4}), aspect {5}." -f `
        $screen.DeviceName, $bounds.Width, $bounds.Height, $bounds.X, $bounds.Y, $ratio)
    if ($scalePercent -gt 0 -and $scalePercent -ne 100) {
        Write-Warning ("Display scaling on this monitor is {0}%. FIFA 14 is not DPI aware, so Windows will scale its output to fill the screen and the image can look softer than at 100%." -f $scalePercent)
    }

    [pscustomobject]@{
        iniPath      = $ini
        backupPath   = $BackupPath
        iniExisted   = $existed
        device       = $screen.DeviceName
        left         = $bounds.X
        top          = $bounds.Y
        width        = $bounds.Width
        height       = $bounds.Height
        aspectRatio  = $ratio
        scalePercent = $scalePercent
    } | ConvertTo-Json -Compress | Write-Output
}

function Invoke-RestoreMode {
    $ini = Resolve-SetupIniPath -Requested $IniPath

    if (-not [string]::IsNullOrWhiteSpace($BackupPath) -and (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        Copy-Item -LiteralPath $BackupPath -Destination $ini -Force
        Write-BorderlessLog "Restored the previous fifasetup.ini from $BackupPath"
        return
    }

    # No backup means the file did not exist before this launch. Remove it only
    # if it still carries the windowed setting this helper wrote, so a display
    # configuration the player changed in-game afterwards is left alone.
    if (Test-Path -LiteralPath $ini -PathType Leaf) {
        $current = Get-Content -LiteralPath $ini -Raw
        if ($current -match '(?im)^\s*FULLSCREEN\s*=\s*0\s*$') {
            Remove-Item -LiteralPath $ini -Force
            Write-BorderlessLog "Removed the temporary windowed fifasetup.ini."
        }
    }
}

function Get-GameplayWindowProcess {
    param([int]$PreferredId)

    if ($PreferredId -gt 0) {
        $preferred = Get-Process -Id $PreferredId -ErrorAction SilentlyContinue
        if ($preferred) {
            try { $preferred.Refresh() } catch { }
            if (-not $preferred.HasExited) { return $preferred }
        }
    }

    # The EA/launcher handoff can replace the gameplay process mid-session, so
    # fall back to any live game process that owns a window rather than giving
    # up on the PID the launcher acquired.
    foreach ($candidate in @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
        try { $candidate.Refresh() } catch { continue }
        if ($candidate.HasExited) { continue }
        if ([int64]$candidate.MainWindowHandle -ne 0) { return $candidate }
    }
    return $null
}

function Set-BorderlessWindow {
    param(
        [IntPtr]$Handle,
        [int]$Left,
        [int]$Top,
        [int]$Width,
        [int]$Height
    )

    $style = [Fifa14Borderless]::GetStyle($Handle, [Fifa14Borderless]::GWL_STYLE)
    $exStyle = [Fifa14Borderless]::GetStyle($Handle, [Fifa14Borderless]::GWL_EXSTYLE)

    $frameBits = [Fifa14Borderless]::WS_CAPTION -bor [Fifa14Borderless]::WS_THICKFRAME -bor `
        [Fifa14Borderless]::WS_MINIMIZEBOX -bor [Fifa14Borderless]::WS_MAXIMIZEBOX -bor [Fifa14Borderless]::WS_SYSMENU
    $exFrameBits = [Fifa14Borderless]::WS_EX_DLGMODALFRAME -bor [Fifa14Borderless]::WS_EX_WINDOWEDGE -bor `
        [Fifa14Borderless]::WS_EX_CLIENTEDGE -bor [Fifa14Borderless]::WS_EX_STATICEDGE

    $newStyle = ($style -band (-bnot $frameBits)) -bor [Fifa14Borderless]::WS_POPUP
    $newExStyle = $exStyle -band (-bnot $exFrameBits)

    [Fifa14Borderless]::SetStyle($Handle, [Fifa14Borderless]::GWL_STYLE, $newStyle)
    [Fifa14Borderless]::SetStyle($Handle, [Fifa14Borderless]::GWL_EXSTYLE, $newExStyle)

    # No topmost flag: forcing it makes alt-tabbing out of the game awkward and
    # buys nothing, because the frame is already gone.
    $flags = [Fifa14Borderless]::SWP_NOZORDER -bor [Fifa14Borderless]::SWP_NOACTIVATE -bor [Fifa14Borderless]::SWP_FRAMECHANGED
    return [Fifa14Borderless]::SetWindowPos($Handle, [IntPtr]::Zero, $Left, $Top, $Width, $Height, $flags)
}

function Test-BorderlessApplied {
    param(
        [IntPtr]$Handle,
        [int]$Left,
        [int]$Top,
        [int]$Width,
        [int]$Height
    )

    $style = [Fifa14Borderless]::GetStyle($Handle, [Fifa14Borderless]::GWL_STYLE)
    $frameBits = [Fifa14Borderless]::WS_CAPTION -bor [Fifa14Borderless]::WS_THICKFRAME -bor `
        [Fifa14Borderless]::WS_MINIMIZEBOX -bor [Fifa14Borderless]::WS_MAXIMIZEBOX -bor [Fifa14Borderless]::WS_SYSMENU
    if (($style -band $frameBits) -ne 0) { return $false }

    $rect = New-Object Fifa14Borderless+RECT
    if (-not [Fifa14Borderless]::GetWindowRect($Handle, [ref]$rect)) { return $false }
    if ($rect.Left -ne $Left -or $rect.Top -ne $Top) { return $false }
    if (($rect.Right - $rect.Left) -ne $Width -or ($rect.Bottom - $rect.Top) -ne $Height) { return $false }
    return $true
}

function Invoke-WatchMode {
    $screen = Resolve-TargetScreen -DeviceName $MonitorDevice
    $bounds = $screen.Bounds
    Write-BorderlessLog ("Borderless watcher armed for {0} {1}x{2} at ({3},{4}); tracking PID {5} (process '{6}')." -f `
        $screen.DeviceName, $bounds.Width, $bounds.Height, $bounds.X, $bounds.Y, $ProcessId, $ProcessName)

    $deadline = if ($TimeoutSeconds -gt 0) { (Get-Date).AddSeconds($TimeoutSeconds) } else { [datetime]::MaxValue }
    $trackedId = $ProcessId
    $everApplied = $false
    $missingSince = $null
    $wasIconic = $false

    while ((Get-Date) -lt $deadline) {
        $process = Get-GameplayWindowProcess -PreferredId $trackedId
        if ($null -eq $process) {
            if ($everApplied) {
                if ($null -eq $missingSince) {
                    $missingSince = Get-Date
                    Write-BorderlessLog "No game window is present; waiting for a replacement process."
                } elseif (((Get-Date) - $missingSince).TotalSeconds -ge 60) {
                    Write-BorderlessLog "The game has been gone for 60s. Borderless watcher is exiting."
                    return
                }
            }
            Start-Sleep -Milliseconds $PollMilliseconds
            continue
        }

        $missingSince = $null
        if ([int]$process.Id -ne $trackedId) {
            Write-BorderlessLog ("Re-acquired the gameplay process as PID {0}." -f $process.Id)
            $trackedId = [int]$process.Id
        }

        $handle = [IntPtr][int64]$process.MainWindowHandle
        if ($handle -eq [IntPtr]::Zero -or -not [Fifa14Borderless]::IsWindow($handle)) {
            Start-Sleep -Milliseconds $PollMilliseconds
            continue
        }

        # A minimised game means the player alt-tabbed away. Restyling now would
        # drag the window back on screen and fight them for focus.
        if ([Fifa14Borderless]::IsIconic($handle)) {
            if (-not $wasIconic) {
                Write-BorderlessLog "Game is minimised; holding the current frame until it is restored."
                $wasIconic = $true
            }
            Start-Sleep -Milliseconds $PollMilliseconds
            continue
        }
        $wasIconic = $false

        # FIFA recreates or resizes its window whenever the render device is
        # reset - entering a match is the common case - and that restores the
        # frame. Re-check every tick and only touch the window when it drifted.
        if (-not (Test-BorderlessApplied -Handle $handle -Left $bounds.X -Top $bounds.Y -Width $bounds.Width -Height $bounds.Height)) {
            $applied = Set-BorderlessWindow -Handle $handle -Left $bounds.X -Top $bounds.Y -Width $bounds.Width -Height $bounds.Height
            if ($applied) {
                if (-not $everApplied) {
                    Write-BorderlessLog ("Borderless applied to PID {0} (window 0x{1:X})." -f $trackedId, [int64]$handle)
                    [void][Fifa14Borderless]::SetForegroundWindow($handle)
                } else {
                    Write-BorderlessLog "Window frame returned after a device reset; borderless re-applied."
                }
                $everApplied = $true
            } else {
                Write-BorderlessLog ("SetWindowPos failed for window 0x{0:X}; will retry." -f [int64]$handle)
            }
        }

        if ($ApplyOnce -and $everApplied) {
            Write-BorderlessLog "ApplyOnce requested; borderless watcher is exiting."
            return
        }

        Start-Sleep -Milliseconds $PollMilliseconds
    }

    Write-BorderlessLog "Borderless watcher reached its timeout and is exiting."
}

switch ($Mode) {
    "Prepare" { Invoke-PrepareMode }
    "Restore" { Invoke-RestoreMode }
    "Watch"   { Invoke-WatchMode }
}
