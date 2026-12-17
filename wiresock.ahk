#Requires AutoHotkey v2.0 64-bit
#SingleInstance Force

; ==============================================================================
; AUTO-ADMIN ELEVATION
; ==============================================================================
if !A_IsAdmin {
    Run('*RunAs "' A_AhkPath '" "' A_ScriptFullPath '"')
    ExitApp()
}

SetWorkingDir A_InitialWorkingDir

; ==============================================================================
; SETTINGS & PATHS
; ==============================================================================
; The tunnel runs inside this script through the WireSock SDK DLL (no wiresock-client.exe),
; so the script can read the tunnel's traffic counters.
global DllPath        := "C:\Program Files\WireSock Secure Connect\sdk\wgbooster.dll"
global WiresockName   := "wiresock-client.exe"   ; only used to detect a CLI tunnel that would conflict
global ProfileDir     := "C:\ProgramData\WireSock Foundation\WireSock Secure Connect\Profiles"
global IniFile        := A_ScriptDir "\settings.ini"

global CheckInterval  := 2000       ; watchdog + meter poll in ms (one cheap DLL call each)
global SaveInterval   := 600000     ; save usage totals every 10 min (and on exit), only if they changed
global Connected      := false      ; the tunnel is up
global Wanted         := false      ; you want the tunnel up: the watchdog restarts it if it drops
global TunnelHandle   := 0
global Connecting     := false      ; a connect attempt is in progress (the watchdog waits)
global RetryDelay     := 0          ; reconnect backoff in ms (2 s, 4 s, ... up to 60 s)
global NextRetryTick  := 0
global CurrentProfile := IniRead(IniFile, "Settings", "LastProfile", "")
global AutoConnect    := (IniRead(IniFile, "Settings", "AutoConnect", "0") == "1")

; Kill switch: while the tunnel should be up but isn't, these programs are blocked in
; Windows Firewall, so they can't fall back to your real connection.
; Full paths, separated by |. Needs Windows Firewall to be on.
global KillSwitch     := (IniRead(IniFile, "KillSwitch", "Enabled", "1") == "1")
global KillSwitchApps := IniRead(IniFile, "KillSwitch", "Apps", "C:\Program Files\Mozilla Firefox\firefox.exe")
global KillRuleName   := "WireSock Tray kill switch"
global Blocked        := false

; Traffic meter (tunnel bytes only). Day and month totals live in settings.ini under [Usage].
global UsageDay := "", UsageDayRx := 0, UsageDayTx := 0
global UsageMonth := "", UsageMonthRx := 0, UsageMonthTx := 0
global SessionRx := 0, SessionTx := 0
global LastRx := 0, LastTx := 0      ; last raw SDK counter values (they restart at 0 with each tunnel)
global UsageDirty := false

global Api := Map()
global NoOpCallback := 0

; Tray Icons (imageres.dll) — kept for reference
; global IconDisconnected := "imageres.dll"
; global IconDiscNum      := 101
; global IconConnected    := "imageres.dll"
; global IconConnNum      := 102

; Tray Icons (.ico files — place in same folder as this script)
global IconDisconnected := FileExist(A_ScriptDir "\ovpn-red.ico") ? A_ScriptDir "\ovpn-red.ico" : "imageres.dll"
global IconDiscNum      := FileExist(A_ScriptDir "\ovpn-red.ico") ? 1 : 101
global IconConnected    := FileExist(A_ScriptDir "\ovpn-green.ico") ? A_ScriptDir "\ovpn-green.ico" : "imageres.dll"
global IconConnNum      := FileExist(A_ScriptDir "\ovpn-green.ico") ? 1 : 102
; Optional ovpn-yellow.ico: shown while waiting for the handshake. Without it the red icon stays up until connected.
global IconConnecting    := FileExist(A_ScriptDir "\ovpn-yellow.ico") ? A_ScriptDir "\ovpn-yellow.ico" : IconDisconnected
global IconConnectingNum := FileExist(A_ScriptDir "\ovpn-yellow.ico") ? 1 : IconDiscNum

; ==============================================================================
; INITIALIZE
; ==============================================================================
A_IconTip := "Wiresock Tray"
TraySetIcon(IconDisconnected, IconDiscNum)
ApplyMenuTheme()
OnMessage(0x001A, (*) => ApplyMenuTheme())   ; WM_SETTINGCHANGE: follow light/dark switches

LoadSdk()
LoadUsage()

; Clear leftover WireSock driver state from a crashed run, unless a CLI tunnel is using it.
if (Api["wg_reset_network_lock"] && !ProcessExist(WiresockName))
    DllCall(Api["wg_reset_network_lock"], "Int")

; Keep the kill switch on from the start if we're about to connect; otherwise clear a leftover rule.
SetBlock(AutoConnect && CurrentProfile != "", true)
BuildMenu()

OnExit(Cleanup)
SetTimer(Watchdog, CheckInterval)
SetTimer(SaveUsage, SaveInterval)

; Connect after the startup section has finished (the tray icon is fully set up by then).
if (AutoConnect && CurrentProfile != "")
    SetTimer(() => StartWiresock(CurrentProfile, true), -100)   ; true = quiet: no notification

; ==============================================================================
; FUNCTIONS
; ==============================================================================

; Dark/light tray menu that follows Windows' "app mode" (Settings > Personalization > Colors).
; Uses undocumented uxtheme.dll ordinals (Windows 10 1903+): 135 = SetPreferredAppMode, 136 = FlushMenuThemes.
; Mode 1 = AllowDark (follow the system), 2 = ForceDark, 3 = ForceLight.
ApplyMenuTheme(Mode := 1) {
    static SetPreferredAppMode := 0, FlushMenuThemes := 0
    if (!SetPreferredAppMode) {
        uxtheme := DllCall("LoadLibrary", "Str", "uxtheme.dll", "Ptr")
        if (!uxtheme)
            return
        SetPreferredAppMode := DllCall("GetProcAddress", "Ptr", uxtheme, "Ptr", 135, "Ptr")
        FlushMenuThemes     := DllCall("GetProcAddress", "Ptr", uxtheme, "Ptr", 136, "Ptr")
    }
    if (!SetPreferredAppMode || !FlushMenuThemes)
        return   ; older Windows without these exports: keep the default light menu
    DllCall(SetPreferredAppMode, "Int", Mode)
    DllCall(FlushMenuThemes)
}

ShowToast(Title, Message) {
    TrayTip(Message, Title, "Mute")   ; v2 order: text, title, options. Mute = no sound.
    SetTimer(() => TrayTip(), -5000)
}

BuildMenu() {
    TrayMenu := A_TrayMenu
    TrayMenu.Delete()

    ; Profiles Submenu
    ProfileMenu := Menu()
    Loop Files, ProfileDir "\*.conf" {
        ProfileName := StrReplace(A_LoopFileName, ".conf", "")
        ProfileMenu.Add(ProfileName, MenuHandler_ProfileSelect)
        if (ProfileName == CurrentProfile)
            ProfileMenu.Check(ProfileName)
    }

    ; Edit Configs Submenu
    EditMenu := Menu()
    Loop Files, ProfileDir "\*.conf" {
        ProfileName := StrReplace(A_LoopFileName, ".conf", "")
        EditMenu.Add(ProfileName, MenuHandler_EditConfig)
    }

    TrayMenu.Add("Profiles", ProfileMenu)
    TrayMenu.Add("Edit Configs", EditMenu)
    TrayMenu.Add("Auto Connect on Startup", MenuHandler_AutoConnect)
    TrayMenu.Add("Kill Switch", MenuHandler_KillSwitch)
    TrayMenu.Add()
    TrayMenu.Add("Connect...", MenuHandler_SmartConnect)
    TrayMenu.Add("Disconnect", MenuHandler_Disconnect)
    TrayMenu.Add()
    TrayMenu.Add("Exit", MenuHandler_Exit)

    UpdateMenuState()
}

UpdateMenuState() {
    if (Connected)
        A_TrayMenu.Disable("Connect...")
    else
        A_TrayMenu.Enable("Connect...")
    ApplyTrayIcon()

    ; Disconnect also stops reconnect attempts, so allow it whenever the tunnel is wanted.
    if (Connected || Wanted)
        A_TrayMenu.Enable("Disconnect")
    else
        A_TrayMenu.Disable("Disconnect")

    if (AutoConnect)
        A_TrayMenu.Check("Auto Connect on Startup")
    else
        A_TrayMenu.Uncheck("Auto Connect on Startup")

    if (KillSwitch)
        A_TrayMenu.Check("Kill Switch")
    else
        A_TrayMenu.Uncheck("Kill Switch")

    UpdateTip()
}

; Sets the tray icon from the current state: green = connected (handshake done),
; yellow/red = connecting, red = not connected. When the state changes it is applied
; again a second later, so an icon update Windows misses still lands.
ApplyTrayIcon(Force := false) {
    static Applied := ""
    Key := Connected ? "connected" : Connecting ? "connecting" : "disconnected"
    if (!Force && Key == Applied)
        return
    if (Key == "connected")
        TraySetIcon(IconConnected, IconConnNum)
    else if (Key == "connecting")
        TraySetIcon(IconConnecting, IconConnectingNum)
    else
        TraySetIcon(IconDisconnected, IconDiscNum)
    if (Key != Applied)
        SetTimer(() => ApplyTrayIcon(true), -1000)
    Applied := Key
}

; Width in pixels of Str in the font Windows uses for tooltips (the "status" font from
; SystemParametersInfo). DrawText substitutes fonts for missing characters like Windows'
; tooltips do, so the dash is measured the way it will be drawn.
TextWidth(Str) {
    static hDC := 0
    if (!hDC) {
        NCM := Buffer(504, 0)                       ; NONCLIENTMETRICSW
        NumPut("UInt", 504, NCM, 0)
        DllCall("SystemParametersInfoW", "UInt", 0x29, "UInt", 504, "Ptr", NCM, "UInt", 0)   ; SPI_GETNONCLIENTMETRICS
        hFont := DllCall("CreateFontIndirectW", "Ptr", NCM.Ptr + 316, "Ptr")                   ; lfStatusFont
        hDC := DllCall("CreateCompatibleDC", "Ptr", 0, "Ptr")
        DllCall("SelectObject", "Ptr", hDC, "Ptr", hFont, "Ptr")
    }
    Rect := Buffer(16, 0)
    DllCall("DrawTextW", "Ptr", hDC, "WStr", Str, "Int", -1, "Ptr", Rect, "UInt", 0x400 | 0x20 | 0x800)  ; CALCRECT | SINGLELINE | NOPREFIX
    return NumGet(Rect, 8, "Int")                   ; right edge = width
}

; Tray tooltip: status plus the meter. Windows limits it to 127 characters.
UpdateTip() {
    if (Connected)
        Title := "WireSock: " CurrentProfile
    else if (Wanted)
        Title := "WireSock: reconnecting" (Blocked ? " (kill switch on)" : "")
    else
        Title := "WireSock: disconnected"
    Data := "Today ↓" FormatBytes(UsageDayRx) " ↑" FormatBytes(UsageDayTx)
          . "`nMonth ↓" FormatBytes(UsageMonthRx) " ↑" FormatBytes(UsageMonthTx)
          . "`nSession ↓" FormatBytes(SessionRx) " ↑" FormatBytes(SessionTx)

    ; Divider (U+2500) spanning the widest line, measured in pixels in the tooltip's font.
    ; Rounded up, so it reaches the edge rather than stopping just short.
    static DashWidth := 0
    if (!DashWidth)
        DashWidth := Max(1, TextWidth("─"))
    Widest := TextWidth(Title)
    for L in StrSplit(Data, "`n")
        Widest := Max(Widest, TextWidth(L))
    Dashes := Max(8, Ceil(Widest / DashWidth))
    ; Windows cuts tooltips at 127 characters: keep room for the numbers and some of the title.
    Dashes := Min(Dashes, 127 - StrLen(Data) - 2 - Min(StrLen(Title), 20))
    Dashes := Max(Dashes, 4)
    Line := StrReplace(Format("{:" Dashes "}", ""), " ", "─")

    ; If it's still too long, shorten the title, never the numbers.
    MaxTitle := 127 - StrLen(Line) - StrLen(Data) - 2
    if (StrLen(Title) > MaxTitle)
        Title := SubStr(Title, 1, MaxTitle - 1) "…"
    Tip := Title "`n" Line "`n" Data
    if (A_IconTip != Tip)
        A_IconTip := Tip
}

MenuHandler_ProfileSelect(ItemName, ItemPos, MyMenu) {
    global CurrentProfile
    CurrentProfile := ItemName
    IniWrite(CurrentProfile, IniFile, "Settings", "LastProfile")
    StartWiresock(CurrentProfile)
}

MenuHandler_SmartConnect(*) {
    if (CurrentProfile == "") {
        MsgBox("Please select a profile from the 'Profiles' menu first.")
        return
    }
    StartWiresock(CurrentProfile)
}

MenuHandler_AutoConnect(*) {
    global AutoConnect
    AutoConnect := !AutoConnect
    IniWrite(AutoConnect ? "1" : "0", IniFile, "Settings", "AutoConnect")
    UpdateMenuState()
}

MenuHandler_KillSwitch(*) {
    global KillSwitch
    KillSwitch := !KillSwitch
    IniWrite(KillSwitch ? "1" : "0", IniFile, "KillSwitch", "Enabled")
    SetBlock(Wanted && !Connected, true)
    UpdateMenuState()
}

MenuHandler_EditConfig(ItemName, ItemPos, MyMenu) {
    ConfPath := ProfileDir "\" ItemName ".conf"
    try {
        Run(ConfPath)
    } catch {
        Run("notepad.exe " ConfPath)
    }
}

; ------------------------------------------------------------------------------
; WireSock SDK (wgbooster.dll)
; ------------------------------------------------------------------------------

LoadSdk() {
    global NoOpCallback
    hDll := DllCall("LoadLibrary", "Str", DllPath, "Ptr")
    if !hDll {
        MsgBox("Could not load " DllPath, "WireSock Tray", "Iconx")
        ExitApp()
    }
    for Fn in ["wgb_get_handle", "wgb_release_handle", "wgb_create_tunnel_from_file_w", "wgb_start_tunnel",
               "wgb_stop_tunnel", "wgb_drop_tunnel", "wgb_get_tunnel_state", "wgb_get_tunnel_active"] {
        Api[Fn] := DllCall("GetProcAddress", "Ptr", hDll, "AStr", Fn, "Ptr")
        if !Api[Fn] {
            MsgBox(Fn " not found in " DllPath, "WireSock Tray", "Iconx")
            ExitApp()
        }
    }
    ; Optional (newer SDKs)
    for Fn in ["wgb_set_global_option", "wg_reset_network_lock"]
        Api[Fn] := DllCall("GetProcAddress", "Ptr", hDll, "AStr", Fn, "Ptr")

    ; Turn off the SDK's crash reporting (Sentry).
    if Api["wgb_set_global_option"]
        DllCall(Api["wgb_set_global_option"], "WStr", "sentry", "WStr", "off", "Int")

    ; The SDK calls its log callback from its own threads, which AutoHotkey callbacks can't
    ; handle, so give it a 1-byte native function that just returns (x64 "ret").
    NoOpCallback := DllCall("VirtualAlloc", "Ptr", 0, "UPtr", 16, "UInt", 0x3000, "UInt", 0x04, "Ptr")
    NumPut("UChar", 0xC3, NoOpCallback)
    DllCall("VirtualProtect", "Ptr", NoOpCallback, "UPtr", 16, "UInt", 0x20, "UInt*", &OldProtect := 0)
}

TunnelActive() {
    return TunnelHandle && DllCall(Api["wgb_get_tunnel_active"], "Ptr", TunnelHandle, "Int")
}

; wgb_stats is a 32-byte struct returned by value: on x64 the caller passes a buffer for it
; as a hidden first argument. Offsets: 0 time since handshake, 8 tx, 16 rx, 24 loss, 28 rtt.
GetStats() {
    Buf := Buffer(32, 0)
    DllCall(Api["wgb_get_tunnel_state"], "Ptr", Buf, "Ptr", TunnelHandle, "Ptr")
    S := {}
    S.Handshake := NumGet(Buf, 0, "Int64")   ; seconds since the last handshake, -1 = none yet
    S.Tx        := NumGet(Buf, 8, "UInt64")
    S.Rx        := NumGet(Buf, 16, "UInt64")
    S.Rtt       := NumGet(Buf, 28, "Int")     ; ms, from the last completed handshake, -1 = none
    return S
}

; True once the server has answered a WireGuard handshake: proof the keys and endpoint work.
HandshakeDone() {
    if !TunnelActive()
        return false
    S := GetStats()
    return (S.Handshake >= 0 && S.Rtt >= 0)
}

; Creates and starts the tunnel. Returns true if the SDK accepted it.
CreateTunnel(ConfPath) {
    global TunnelHandle, LastRx, LastTx
    H := DllCall(Api["wgb_get_handle"], "Ptr", NoOpCallback, "Int", 0, "Int", 0, "Ptr")   ; log level error, no capture
    if (!H || H == -1)
        return false
    if !DllCall(Api["wgb_create_tunnel_from_file_w"], "Ptr", H, "WStr", ConfPath, "Int") {
        DllCall(Api["wgb_release_handle"], "Ptr", H)
        return false
    }
    if !DllCall(Api["wgb_start_tunnel"], "Ptr", H, "Int") {
        DllCall(Api["wgb_drop_tunnel"], "Ptr", H, "Int", 0)
        DllCall(Api["wgb_release_handle"], "Ptr", H)
        return false
    }
    TunnelHandle := H
    LastRx := 0
    LastTx := 0
    return true
}

; Stops and frees the tunnel, counting its last bytes first.
StopTunnel() {
    global TunnelHandle, Connected
    if (TunnelHandle) {
        UpdateUsage()
        DllCall(Api["wgb_stop_tunnel"], "Ptr", TunnelHandle, "Int")
        DllCall(Api["wgb_drop_tunnel"], "Ptr", TunnelHandle, "Int", 0)   ; 0 = don't keep a network lock
        DllCall(Api["wgb_release_handle"], "Ptr", TunnelHandle)
        TunnelHandle := 0
    }
    Connected := false
}

; Only one connect attempt at a time: a menu click and the watchdog timer must not overlap.
StartWiresock(ProfileName, Quiet := false) {
    global Connecting
    if (Connecting)
        return false
    Connecting := true
    try {
        return DoStartWiresock(ProfileName, Quiet)
    } finally {
        Connecting := false
        ApplyTrayIcon()   ; leave the "connecting" icon if the attempt failed
    }
}

DoStartWiresock(ProfileName, Quiet) {
    global Connected, Wanted, RetryDelay

    ConfPath := ProfileDir "\" ProfileName ".conf"

    if !FileExist(ConfPath) {
        ShowToast("WireSock Error", "Profile not found: " ConfPath)
        return false
    }

    Wanted := true
    SetBlock(true)    ; block the kill-switch apps until the new tunnel is up
    StopTunnel()

    if (OtherPID := ProcessExist(WiresockName)) {
        if (!Quiet)
            ShowToast("WireSock Error", "wiresock-client.exe is running (PID " OtherPID "). Close it first.")
        BuildMenu()
        return false
    }

    ApplyTrayIcon()   ; "connecting" icon
    A_IconTip := "WireSock: connecting to " ProfileName "..."

    ; Stay on the "connecting" icon until the server answers the handshake (up to 15 s;
    ; WireGuard retries a handshake every 5 s).
    if CreateTunnel(ConfPath) {
        Loop 75 {
            if HandshakeDone()
                break
            Sleep(200)
        }
    }

    if HandshakeDone() {
        Connected := true
        RetryDelay := 0
        SetBlock(false)
        if (!Quiet)
            ShowToast("WireSock", "Connected: " ProfileName " (handshake done, " GetStats().Rtt " ms)")
    } else {
        StopTunnel()
        if (!Quiet)
            ShowToast("WireSock Error", "No handshake from " ProfileName " within 15 s. Retrying in the background.")
    }

    BuildMenu()
    return Connected
}

MenuHandler_Disconnect(*) {
    global Wanted
    Wanted := false
    StopTunnel()
    SetBlock(false)
    BuildMenu()
}

; ------------------------------------------------------------------------------
; Traffic meter
; ------------------------------------------------------------------------------

LoadUsage() {
    global
    UsageDay     := IniRead(IniFile, "Usage", "Day", "")
    UsageDayRx   := ToInt(IniRead(IniFile, "Usage", "DayRx", "0"))
    UsageDayTx   := ToInt(IniRead(IniFile, "Usage", "DayTx", "0"))
    UsageMonth   := IniRead(IniFile, "Usage", "Month", "")
    UsageMonthRx := ToInt(IniRead(IniFile, "Usage", "MonthRx", "0"))
    UsageMonthTx := ToInt(IniRead(IniFile, "Usage", "MonthTx", "0"))
    RollOver()
}

; Starts a new day / month when the date changes.
RollOver() {
    global
    Today := FormatTime(, "yyyyMMdd")
    if (UsageDay != Today) {
        UsageDay := Today
        UsageDayRx := 0
        UsageDayTx := 0
        UsageDirty := true
    }
    if (UsageMonth != SubStr(Today, 1, 6)) {
        UsageMonth := SubStr(Today, 1, 6)
        UsageMonthRx := 0
        UsageMonthTx := 0
        UsageDirty := true
    }
}

; Adds the bytes moved since the last reading to the session, day and month totals.
UpdateUsage() {
    global
    if (!TunnelHandle)
        return
    S := GetStats()
    DeltaRx := (S.Rx >= LastRx) ? S.Rx - LastRx : S.Rx    ; counter restarted: count from 0
    DeltaTx := (S.Tx >= LastTx) ? S.Tx - LastTx : S.Tx
    LastRx := S.Rx
    LastTx := S.Tx
    if (!DeltaRx && !DeltaTx)
        return
    RollOver()
    SessionRx += DeltaRx, SessionTx += DeltaTx
    UsageDayRx += DeltaRx, UsageDayTx += DeltaTx
    UsageMonthRx += DeltaRx, UsageMonthTx += DeltaTx
    UsageDirty := true
}

; One small write of the [Usage] section, only when something changed.
SaveUsage(*) {
    global UsageDirty
    RollOver()
    if (!UsageDirty)
        return
    IniWrite("Day=" UsageDay "`nDayRx=" UsageDayRx "`nDayTx=" UsageDayTx
           . "`nMonth=" UsageMonth "`nMonthRx=" UsageMonthRx "`nMonthTx=" UsageMonthTx, IniFile, "Usage")
    UsageDirty := false
}

ToInt(V) {
    return IsInteger(V) ? Integer(V) : 0
}

FormatBytes(N) {
    for Unit in ["B", "KB", "MB", "GB", "TB"] {
        if (N < 1024 || Unit == "TB")
            return (Unit == "B" ? N : Format("{:.1f}", N)) " " Unit
        N /= 1024
    }
}

; ------------------------------------------------------------------------------
; Kill switch (Windows Firewall rule)
; ------------------------------------------------------------------------------

SetBlock(On, Force := false) {
    global Blocked
    if (!Force && On == Blocked)
        return
    RunWait('netsh advfirewall firewall delete rule name="' KillRuleName '"', , "Hide")
    Blocked := false
    if (!On || !KillSwitch)
        return
    for App in StrSplit(KillSwitchApps, "|", " `t") {
        if (App == "")
            continue
        if !FileExist(App) {
            ShowToast("Kill switch", "Program not found, not blocked: " App)
            continue
        }
        RunWait('netsh advfirewall firewall add rule name="' KillRuleName '" dir=out action=block enable=yes program="' App '"', , "Hide")
    }
    Blocked := true
}

; ------------------------------------------------------------------------------

Watchdog() {
    global Connected, RetryDelay, NextRetryTick

    if (Connecting)
        return   ; a connect is in progress; check again next tick

    UpdateUsage()

    if (Wanted && !(Connected && TunnelActive())) {
        ; The tunnel should be up but isn't: block first, then reconnect with backoff.
        if (Connected) {
            Connected := false
            SetBlock(true)
            ShowToast("WireSock", "Tunnel dropped — reconnecting" (Blocked ? ". Kill switch on." : "."))
            BuildMenu()
            RetryDelay := 0
            NextRetryTick := 0
        }
        if (A_TickCount >= NextRetryTick) {
            if StartWiresock(CurrentProfile, true) {
                ShowToast("WireSock", "Reconnected")
            } else {
                RetryDelay := RetryDelay ? Min(RetryDelay * 2, 60000) : 2000
                NextRetryTick := A_TickCount + RetryDelay
            }
        }
    }

    UpdateTip()
}

MenuHandler_Exit(*) {
    if (Connected) {
        Result := MsgBox("Disconnect and Exit?", "WireSock", "YesNo Icon?")
        if (Result != "Yes")
            return
    }
    ExitApp()
}

; Runs on every exit: menu, reload, logoff, shutdown.
Cleanup(Reason, Code) {
    global Wanted
    Wanted := false
    StopTunnel()       ; counts the last bytes
    SaveUsage()
    ; Keep the kill switch across a script reload, and across a reboot when the tunnel
    ; auto-connects at startup. Remove it when you exit on purpose.
    KeepBlock := (Reason = "Reload" || Reason = "Single")
              || ((Reason = "Shutdown" || Reason = "Logoff") && AutoConnect)
    if (!KeepBlock)
        SetBlock(false, true)
}
