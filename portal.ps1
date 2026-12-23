#Requires -Version 5.1
#
# 1.4.1 note: this file is intentionally 100% ASCII. Windows PowerShell 5.1
# reads .ps1 files as ANSI unless a BOM is present, so any Chinese literal in
# the source would be decoded incorrectly on a GBK system. Portal reply
# messages are therefore matched with \uXXXX escapes, which the .NET regex
# engine expands at match time.
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.ps1'),
    [switch]$Once,
    [switch]$DebugMode,
    [switch]$ProbeOnly,
    [switch]$ForceLogin,
    [switch]$ForceHttpProbe,
    [switch]$NoRepair
)

$ErrorActionPreference = 'Continue'

$script:KeepAliveVersion     = '1.4.3'
$script:LogFile              = Join-Path $PSScriptRoot 'keepalive.log'
$script:PortalCacheFile      = Join-Path $PSScriptRoot 'portal.cache.json'
$script:FailCount            = 0
$script:AuthConfigFailCount  = 0
$script:LastPortalMessage    = ''
$script:LastPortalKind       = ''
$script:PortalClosedUntil    = $null
$script:NlmSuspectUntil      = [datetime]::MinValue
$script:ResolvedIfaceName    = $null
$script:LastSeenIP           = ''
$script:WlanCache            = $null
$script:WlanCacheAt          = [datetime]::MinValue
$script:LastPortalSettings   = $null
$script:HaveLoggedIn         = $false
$script:LastConnectAt        = $null
$script:LastRenewAt          = $null
$script:LastReconnectAt      = $null
$script:ReconnectCount       = 0
$script:LastLoginAt          = $null
$script:LoginOkStreak        = 0

# --------------------------------------------------------------------------
# logging
# --------------------------------------------------------------------------

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
    } catch { }
    if ($DebugMode) { Write-Host $line }
}

function Rotate-Log {
    $maxBytes = [int64](Get-Cfg 'LogMaxBytes' 2097152)
    $keep     = [int](Get-Cfg 'LogKeep' 3)
    if ($keep -lt 1) { return }
    if (-not (Test-Path -LiteralPath $script:LogFile)) { return }
    $item = Get-Item -LiteralPath $script:LogFile -ErrorAction SilentlyContinue
    if (-not $item -or $item.Length -lt $maxBytes) { return }
    for ($i = $keep - 1; $i -ge 1; $i--) {
        $src = '{0}.{1}' -f $script:LogFile, $i
        $dst = '{0}.{1}' -f $script:LogFile, ($i + 1)
        if (Test-Path -LiteralPath $src) {
            Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction SilentlyContinue
        }
    }
    Move-Item -LiteralPath $script:LogFile -Destination ('{0}.1' -f $script:LogFile) -Force -ErrorAction SilentlyContinue
}

function Format-Duration([TimeSpan]$Span) {
    if ($Span.TotalHours -ge 1) {
        return ('{0}h{1}m' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes)
    }
    if ($Span.TotalMinutes -ge 1) {
        return ('{0}m{1}s' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds)
    }
    return ('{0}s' -f [int]$Span.TotalSeconds)
}

# --------------------------------------------------------------------------
# config helpers
# --------------------------------------------------------------------------

function Get-Cfg([string]$Key, $Default) {
    if ($null -ne $Config -and $Config.ContainsKey($Key)) {
        $v = $Config[$Key]
        if ($null -ne $v -and "$v" -ne '') { return $v }
    }
    return $Default
}

function Get-PortalHost {
    return [string](Get-Cfg 'PortalIP' '10.10.244.11')
}

function Get-PortalPort {
    return [int](Get-Cfg 'PortalPort' 802)
}

function Get-Account([string]$Suffix, [bool]$UsePrefix) {
    $prefix = if ($UsePrefix) { ',0,' } else { '' }
    return ($prefix + $Config.Username + $Suffix)
}

function Protect-Secret([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $safe = $Text
    if ($Config.Username) { $safe = $safe.Replace([string]$Config.Username, '***') }
    if ($Config.Password) { $safe = $safe.Replace([string]$Config.Password, '***') }
    return $safe
}

function ConvertTo-CurlConfigValue([string]$Value) {
    if ($null -eq $Value) { return '' }
    return $Value.Replace('\', '\\').Replace('"', '\"')
}
# --------------------------------------------------------------------------
# native process helper (never blocks longer than TimeoutSec)
# --------------------------------------------------------------------------

function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments,
        [string]$RawArguments,
        [int]$TimeoutSec = 15
    )

    $argText = $RawArguments
    if ([string]::IsNullOrEmpty($argText) -and $Arguments) {
        $parts = @()
        foreach ($a in $Arguments) {
            if ($a -match '[\s"]') { $parts += ('"' + ($a -replace '"', '\"') + '"') } else { $parts += $a }
        }
        $argText = ($parts -join ' ')
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $FilePath
    $psi.Arguments              = $argText
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::Default
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::Default

    $result = [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = ''; TimedOut = $false; DurationMs = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            $result.TimedOut = $true
            try { $proc.Kill() } catch { }
            [void]$proc.WaitForExit(2000)
        }
        $result.StdOut = $outTask.Result
        $result.StdErr = $errTask.Result
        if (-not $result.TimedOut) { $result.ExitCode = $proc.ExitCode }
        $proc.Dispose()
    } catch {
        $result.StdErr = $_.Exception.Message
    }
    $sw.Stop()
    $result.DurationMs = $sw.ElapsedMilliseconds
    return $result
}

# --------------------------------------------------------------------------
# interface / wireless state
# --------------------------------------------------------------------------

function Resolve-WlanInterface {
    # NetworkInterface objects are snapshots: GetIPProperties() returns the
    # addresses that were current when the object was created and hands back
    # the same cached object for the life of the process. Caching the object
    # therefore froze the DHCP address the script had at startup, and every
    # login after a lease change was rejected as "not this terminal".
    # Re-create the object on every call and cache only the interface name.
    $want = [string](Get-Cfg 'WlanIface' 'WLAN')
    $all = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces())

    $found = $all | Where-Object { $_.Name -eq $want } | Select-Object -First 1
    if (-not $found) {
        $found = $all | Where-Object { $_.Name -like ('*' + $want + '*') } | Select-Object -First 1
    }
    if (-not $found) {
        $found = $all | Where-Object {
            $_.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211
        } | Sort-Object { if ($_.OperationalStatus -eq 'Up') { 0 } else { 1 } } | Select-Object -First 1
        if ($found) {
            Write-Log ('[wifi] configured interface "{0}" not found, falling back to "{1}"' -f $want, $found.Name)
        }
    }
    if ($found) { $script:ResolvedIfaceName = $found.Name }
    return $found
}

function Get-WlanInterfaceName {
    if ($script:ResolvedIfaceName) { return $script:ResolvedIfaceName }
    return [string](Get-Cfg 'WlanIface' 'WLAN')
}

function Parse-WlanOutput([string]$Text) {
    $info = [pscustomobject]@{ Ok = $false; Ssid = ''; Bssid = ''; Signal = ''; State = ''; Error = '' }
    if ([string]::IsNullOrWhiteSpace($Text)) { return $info }
    $info.Ok = $true

    $m = [regex]::Match($Text, '(?im)^\s*SSID\s*:\s*(.+?)\s*$')
    if ($m.Success) { $info.Ssid = $m.Groups[1].Value.Trim() }

    $m = [regex]::Match($Text, '(?im)^\s*BSSID\s*:\s*(.+?)\s*$')
    if ($m.Success) { $info.Bssid = $m.Groups[1].Value.Trim() }

    # Signal (localized key: xinhao)
    $m = [regex]::Match($Text, '(?im)^\s*(Signal|\u4fe1\u53f7)\s*:\s*(.+?)\s*$')
    if ($m.Success) { $info.Signal = $m.Groups[2].Value.Trim() }

    # State (localized key: zhuangtai)
    $m = [regex]::Match($Text, '(?im)^\s*(State|\u72b6\u6001)\s*:\s*(.+?)\s*$')
    if ($m.Success) { $info.State = $m.Groups[2].Value.Trim() }

    return $info
}

function Get-WlanInfo([switch]$NoCache) {
    if (-not $NoCache -and $script:WlanCache -and ((Get-Date) - $script:WlanCacheAt).TotalSeconds -lt 2) {
        return $script:WlanCache
    }
    $r = Invoke-Native -FilePath 'netsh.exe' -Arguments @('wlan', 'show', 'interfaces') -TimeoutSec 8
    if ($r.ExitCode -eq 0 -and $r.StdOut) {
        $info = Parse-WlanOutput $r.StdOut
        $info.Ok = $true
    } else {
        $info = [pscustomobject]@{ Ok = $false; Ssid = ''; Bssid = ''; Signal = ''; State = ''; Error = '' }
        if ($r.TimedOut) {
            $info.Error = 'timeout'
        } elseif ($r.StdErr) {
            $info.Error = $r.StdErr.Trim()
        } else {
            $info.Error = 'exit=' + $r.ExitCode
        }
    }
    $script:WlanCache   = $info
    $script:WlanCacheAt = Get-Date
    return $info
}

function Test-PingAddress([string]$Address, [int]$TimeoutMs = 1000) {
    if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
    try {
        $ping  = New-Object System.Net.NetworkInformation.Ping
        $reply = $ping.Send($Address, $TimeoutMs)
        $ok    = ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
        $ping.Dispose()
        return $ok
    } catch {
        return $false
    }
}

function Test-TcpPort([string]$Address, [int]$Port, [int]$TimeoutMs = 1000) {
    if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($Address, $Port)
        if (-not $task.Wait($TimeoutMs)) { return $false }
        return [bool]$client.Connected
    } catch {
        return $false
    } finally {
        try { $client.Close() } catch { }
    }
}

function Get-WebProbeKind([int]$CurlExit, [int]$HttpCode) {
    if ($CurlExit -eq 0) {
        if ($HttpCode -ge 200 -and $HttpCode -lt 400) { return 'Ok' }
        return 'Http'
    }
    switch ($CurlExit) {
        6  { return 'Dns' }
        7  { return 'Refused' }
        28 { return 'Timeout' }
        35 { return 'Tls' }
        52 { return 'Empty' }
        60 { return 'Tls' }
        default { return 'Other' }
    }
}

function Test-WebAlive {
    param([int]$TimeoutSec = 4)

    # Deliberately avoids www.msftconnecttest.com: campus networks whitelist it
    # for NCSI, so it answers "200 + Microsoft Connect Test" even while the
    # device is still unauthenticated. Only ordinary HTTPS sites are used.
    $targets = @(
        'https://www.baidu.com/',
        'https://www.qq.com/',
        'https://www.aliyun.com/'
    )

    $last = [pscustomobject]@{ Ok = $false; Kind = 'Other'; Url = ''; Http = 0; CurlExit = -1; ElapsedMs = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    foreach ($uri in $targets) {
        $tmp = Join-Path $env:TEMP ('probe-' + [guid]::NewGuid().ToString('N') + '.out')
        try {
            $curlArgs = @('--noproxy', '*', '-k', '-sS', '--connect-timeout', '2',
                          '-m', "$TimeoutSec", '-o', $tmp, '-w', '%{http_code}', $uri)
            $r = Invoke-Native -FilePath 'curl.exe' -Arguments $curlArgs -TimeoutSec ($TimeoutSec + 3)
            $http = 0
            if ($r.StdOut) { [void][int]::TryParse($r.StdOut.Trim(), [ref]$http) }
            $kind = Get-WebProbeKind -CurlExit $r.ExitCode -HttpCode $http
            $last = [pscustomobject]@{
                Ok = ($kind -eq 'Ok'); Kind = $kind; Url = $uri
                Http = $http; CurlExit = $r.ExitCode; ElapsedMs = $r.DurationMs
            }
            if ($last.Ok) {
                $sw.Stop(); $last.ElapsedMs = [int]$sw.ElapsedMilliseconds
                return $last
            }
        } catch {
            $last = [pscustomobject]@{ Ok = $false; Kind = 'Other'; Url = $uri; Http = 0; CurlExit = -1; ElapsedMs = [int]$sw.ElapsedMilliseconds }
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
    }

    $sw.Stop()
    $last.ElapsedMs = [int]$sw.ElapsedMilliseconds
    return $last
}

function Test-NlmOnline {
    if ($ForceHttpProbe) { return $false }
    if ($script:NlmSuspectUntil -and (Get-Date) -lt $script:NlmSuspectUntil) { return $false }
    try {
        # Instantiate by CLSID: the "NetworkListManager" ProgID is not
        # registered on every machine, which made this always throw and
        # silently return $false (log: "NLM=offline" for days).
        $nlmType = [Type]::GetTypeFromCLSID([Guid]'DCB00C01-570F-4A9B-8D69-199FDBA5723B')
        $nlm = [Activator]::CreateInstance($nlmType)
        $v = $nlm.IsConnectedToInternet
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($nlm)
        return [bool]$v
    } catch {
        return $false
    }
}
# --------------------------------------------------------------------------
# one snapshot per iteration
#
# States: Online | PortalClosed | NoAdapter | LinkDown | SsidMismatch |
#         NoIP | NoGateway | PortalDown | NeedsLogin
# --------------------------------------------------------------------------

function Get-NetSnapshot {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $snap = [pscustomobject]@{
        State           = 'Unknown'
        Ssid            = ''
        Bssid           = ''
        Signal          = ''
        IP              = ''
        Gateway         = ''
        Internet        = $false
        PortalReachable = $false
        Detail          = ''
        DurationMs      = 0
    }

    if ($script:PortalClosedUntil -and (Get-Date) -lt $script:PortalClosedUntil) {
        $snap.State      = 'PortalClosed'
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    # 1. cheapest possible check: the OS already knows whether it has internet.
    if (Test-NlmOnline) {
        $snap.State      = 'Online'
        $snap.Internet   = $true
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    # 2. link layer
    $iface = Resolve-WlanInterface
    if (-not $iface) {
        $snap.State      = 'NoAdapter'
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    $ip = ''
    $gw = ''
    try {
        $props = $iface.GetIPProperties()
        $v4 = @($props.UnicastAddresses | Where-Object {
            $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork
        })
        $good = @($v4 | Where-Object { $_.Address.IPAddressToString -notlike '169.254.*' })
        if ($good.Count -gt 0) { $ip = $good[0].Address.IPAddressToString }
        elseif ($v4.Count -gt 0) { $ip = $v4[0].Address.IPAddressToString }

        $g = @($props.GatewayAddresses | Where-Object {
            $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
            $_.Address.IPAddressToString -ne '0.0.0.0'
        })
        if ($g.Count -gt 0) { $gw = $g[0].Address.IPAddressToString }
    } catch { }

    if ($ip -and $script:LastSeenIP -and $script:LastSeenIP -ne $ip) {
        Write-Log ('[net] WLAN address changed {0} -> {1}' -f $script:LastSeenIP, $ip)
    }
    if ($ip) { $script:LastSeenIP = $ip }
    $snap.IP      = $ip
    $snap.Gateway = $gw

    if ($iface.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) {
        $snap.State      = 'LinkDown'
        $snap.Detail     = 'iface-' + $iface.OperationalStatus
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    $wlan = Get-WlanInfo
    if ($wlan.Error) { $snap.Detail = 'netsh:' + $wlan.Error }
    if ($wlan.Ok) {
        $snap.Ssid   = $wlan.Ssid
        $snap.Bssid  = $wlan.Bssid
        $snap.Signal = $wlan.Signal
        if (-not $wlan.Ssid) {
            $snap.State      = 'LinkDown'
            $snap.Detail     = 'no-ssid'
            $snap.DurationMs = $sw.ElapsedMilliseconds
            return $snap
        }
        if ($wlan.Ssid -ne [string]$Config.SSID) {
            $snap.State      = 'SsidMismatch'
            $snap.Detail     = 'on:' + $wlan.Ssid
            $snap.DurationMs = $sw.ElapsedMilliseconds
            return $snap
        }
    }

    if (-not $ip) {
        $snap.State      = 'NoIP'
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }
    if ($ip -like '169.254.*') {
        $snap.State      = 'NoIP'
        $snap.Detail     = 'apipa'
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    # 3. probe an ordinary HTTPS site. www.msftconnecttest.com is deliberately
    #    not used here: campus networks whitelist it for NCSI, so it answers
    #    200 even while the device is still unauthenticated.
    $web = Test-WebAlive -TimeoutSec ([int](Get-Cfg 'ProbeTimeoutSeconds' 4))
    if ($snap.Detail) { $snap.Detail = $snap.Detail + ';web:' + $web.Kind }
    else { $snap.Detail = 'web:' + $web.Kind }
    if ($web.Ok) {
        if (-not $script:NlmSuspectUntil -or (Get-Date) -gt $script:NlmSuspectUntil) {
            $script:NlmSuspectUntil = (Get-Date).AddMinutes(5)
            Write-Log ('[net] NLM=offline but {0} answered {1}; trusting probe for 5m' -f $web.Url, $web.Http)
        }
        $snap.State      = 'Online'
        $snap.Internet   = $true
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    # 4. is the portal itself reachable?
    $snap.PortalReachable = Test-TcpPort (Get-PortalHost) (Get-PortalPort) 1000
    if ($snap.PortalReachable) {
        $snap.State      = 'NeedsLogin'
        $snap.DurationMs = $sw.ElapsedMilliseconds
        return $snap
    }

    # 5. portal unreachable: the gateway only decides the label, never the action
    if (-not (Test-PingAddress $gw 1000)) {
        $snap.State = 'NoGateway'
    } else {
        $snap.State = 'PortalDown'
    }
    $snap.DurationMs = $sw.ElapsedMilliseconds
    return $snap
}

# --------------------------------------------------------------------------
# backoff
# --------------------------------------------------------------------------

function Get-Seq([int[]]$Seq, [int]$Fail) {
    if ($Seq.Count -eq 0) { return 60 }
    $i = [Math]::Min([Math]::Max($Fail - 1, 0), $Seq.Count - 1)
    return [int]$Seq[$i]
}

function Get-NextDelay([string]$State, [int]$Fail) {
    switch ($State) {
        'LinkDown'     { return (Get-Seq @(10, 20, 30, 60) $Fail) }
        'SsidMismatch' { return (Get-Seq @(10, 20, 30, 60) $Fail) }
        'NoIP'         { return (Get-Seq @(15, 30, 60) $Fail) }
        'NoGateway'    { return (Get-Seq @(15, 30, 60) $Fail) }
        'PortalDown'   { return (Get-Seq @(15, 30, 60, 120) $Fail) }
        'NeedsLogin'   { return (Get-Seq @(15, 30, 60, 120) $Fail) }
        default        { return 60 }
    }
}

# --------------------------------------------------------------------------
# escalation: when does a stuck state earn a wifi disconnect/connect cycle
# --------------------------------------------------------------------------

function Get-EscalationAction {
    param(
        [string]$State,
        [int]$Fail = 0,
        [double]$OfflineSeconds = 0,
        [double]$StuckSeconds = 60
    )
    switch ($State) {
        'NoGateway'  { if ($OfflineSeconds -ge $StuckSeconds) { return 'Reconnect' }; return 'None' }
        'PortalDown' { if ($OfflineSeconds -ge $StuckSeconds) { return 'Reconnect' }; return 'None' }
        'NoIP'       { if ($Fail -ge 2) { return 'Reconnect' }; return 'Renew' }
        default      { return 'None' }
    }
}

# --------------------------------------------------------------------------
# wifi repair: only non-disruptive actions (no adapter disable/enable)
# --------------------------------------------------------------------------

function Invoke-WifiRepair {
    param([ValidateSet('Connect', 'Renew', 'Reconnect')][string]$Level)

    $ssid      = [string]$Config.SSID
    $ifaceName = Get-WlanInterfaceName
    $now       = Get-Date

    if ($Level -eq 'Connect') {
        $cooldown = [int](Get-Cfg 'ConnectCooldownSeconds' 60)
        if ($script:LastConnectAt) {
            $left = $cooldown - ($now - $script:LastConnectAt).TotalSeconds
            if ($left -gt 0) {
                Write-Log ('[wifi] connect skipped, cooldown {0}s left' -f [int]$left)
                return $false
            }
        }
        $script:LastConnectAt = $now

        $before = Get-WlanInfo -NoCache
        if ($before.Ok -and -not $before.Ssid -and $script:HaveLoggedIn) {
            $r0 = Invoke-Native -FilePath 'netsh.exe' -RawArguments ('wlan disconnect interface="{0}"' -f $ifaceName) -TimeoutSec 8
            Write-Log ('[wifi] R0 disconnect exit={0} dur={1}ms' -f $r0.ExitCode, $r0.DurationMs)
            Start-Sleep -Milliseconds 1500
        }

        $r1 = Invoke-Native -FilePath 'netsh.exe' -RawArguments ('wlan connect name="{0}" interface="{1}"' -f $ssid, $ifaceName) -TimeoutSec 10
        $outText = ''
        if ($r1.StdOut) { $outText = ($r1.StdOut -replace '\s+', ' ').Trim() }
        if ($r1.StdErr) { $outText = ($outText + ' ' + ($r1.StdErr -replace '\s+', ' ')).Trim() }
        Write-Log ('[wifi] R1 connect exit={0} timeout={1} dur={2}ms out="{3}"' -f $r1.ExitCode, $r1.TimedOut, $r1.DurationMs, (Protect-Secret $outText))

        $after = $before
        for ($i = 0; $i -lt 6; $i++) {
            Start-Sleep -Seconds 2
            $after = Get-WlanInfo -NoCache
            if ($after.Ok -and $after.Ssid -eq $ssid) { break }
        }
        $ok = [bool]($after.Ok -and $after.Ssid -eq $ssid)
        Write-Log ('[wifi] R1 result ssid="{0}" signal={1} ok={2}' -f $after.Ssid, $after.Signal, $ok)
        if ($ok) { $script:HaveLoggedIn = $true }
        return $ok
    }

    if ($Level -eq 'Reconnect') {
        # Escalation for a stuck association: the link is still up but nothing
        # behind the AP answers (HTTP probes fail, portal TCP fails, gateway
        # ping fails, DHCP goes 0x79). Same as a user disconnecting and
        # connecting again from the Wi-Fi flyout.
        $seq      = @(60, 120, 300, 600)
        $cooldown = [int](Get-Seq $seq $script:ReconnectCount)
        if ($script:LastReconnectAt) {
            $left = $cooldown - ($now - $script:LastReconnectAt).TotalSeconds
            if ($left -gt 0) {
                Write-Log ('[wifi] reconnect skipped, cooldown {0}s left' -f [int]$left)
                return $false
            }
        }
        $script:LastReconnectAt = $now
        $script:ReconnectCount++
        $script:LastConnectAt   = $now

        $r0 = Invoke-Native -FilePath 'netsh.exe' -RawArguments ('wlan disconnect interface="{0}"' -f $ifaceName) -TimeoutSec 8
        Write-Log ('[wifi] R3 disconnect exit={0} dur={1}ms' -f $r0.ExitCode, $r0.DurationMs)
        Start-Sleep -Milliseconds 1500

        # Windows may auto-reconnect the saved profile by itself.
        $after = Get-WlanInfo -NoCache
        if ($after.Ok -and $after.Ssid -eq $ssid) {
            Write-Log ('[wifi] R3 auto-reconnected ssid="{0}" attempt={1}' -f $after.Ssid, $script:ReconnectCount)
            $script:HaveLoggedIn = $true
            return $true
        }

        $r1 = Invoke-Native -FilePath 'netsh.exe' -RawArguments ('wlan connect name="{0}" interface="{1}"' -f $ssid, $ifaceName) -TimeoutSec 10
        $outText = ''
        if ($r1.StdOut) { $outText = ($r1.StdOut -replace '\s+', ' ').Trim() }
        if ($r1.StdErr) { $outText = ($outText + ' ' + ($r1.StdErr -replace '\s+', ' ')).Trim() }
        Write-Log ('[wifi] R3 connect exit={0} timeout={1} dur={2}ms out="{3}"' -f $r1.ExitCode, $r1.TimedOut, $r1.DurationMs, (Protect-Secret $outText))

        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Seconds 2
            $after = Get-WlanInfo -NoCache
            if ($after.Ok -and $after.Ssid -eq $ssid) { break }
        }
        $ok = [bool]($after.Ok -and $after.Ssid -eq $ssid)
        Write-Log ('[wifi] R3 result ssid="{0}" ok={1} attempt={2}' -f $after.Ssid, $ok, $script:ReconnectCount)
        if ($ok) { $script:HaveLoggedIn = $true }
        return $ok
    }

    if ($Level -eq 'Renew') {
        $cooldown = [int](Get-Cfg 'RenewCooldownSeconds' 600)
        if ($script:LastRenewAt) {
            $left = $cooldown - ($now - $script:LastRenewAt).TotalSeconds
            if ($left -gt 0) {
                Write-Log ('[wifi] renew skipped, cooldown {0}s left' -f [int]$left)
                return $false
            }
        }
        $script:LastRenewAt = $now
        # A single renew only. No /release: releasing the lease can leave the
        # machine in a half-authenticated state that looks "online" to NCSI.
        $r = Invoke-Native -FilePath 'ipconfig.exe' -Arguments @('/renew', $ifaceName) -TimeoutSec 20
        Write-Log ('[wifi] R2 renew exit={0} timeout={1} dur={2}ms' -f $r.ExitCode, $r.TimedOut, $r.DurationMs)
        if ($DebugMode -and $r.StdOut) { Write-Log ('[wifi] renew output: ' + (Protect-Secret (($r.StdOut -replace '\s+', ' ').Trim()))) }
        return ($r.ExitCode -eq 0)
    }
    return $false
}

function Invoke-FlushDns {
    $r = Invoke-Native -FilePath 'ipconfig.exe' -Arguments @('/flushdns') -TimeoutSec 5
    Write-Log ('[dns] flushdns exit={0} dur={1}ms' -f $r.ExitCode, $r.DurationMs)
    return ($r.ExitCode -eq 0)
}
# --------------------------------------------------------------------------
# portal page / settings
# --------------------------------------------------------------------------

function New-PortalPageResult {
    return [pscustomobject]@{
        HttpCode             = ''
        CurlExit             = -1
        ClientIP             = ''
        JsVersion            = '4.5.1'
        AccountSuffix        = $null
        LoginMethod          = 1
        AccountPrefixEnabled = $true
        NoFilterAccAndPwd    = 0
        EnableR3             = 0
        EnableUuid           = 0
        Rcn                  = ''
        SettingsLoaded       = $false
    }
}

function Get-PortalPage {
    param([int]$TimeoutSec = 6)

    $result = New-PortalPageResult
    $tmp         = Join-Path $env:TEMP ('portal-' + [guid]::NewGuid().ToString('N') + '.html')
    $err         = Join-Path $env:TEMP ('portal-' + [guid]::NewGuid().ToString('N') + '.err')
    $jsTmp       = Join-Path $env:TEMP ('portal-js-' + [guid]::NewGuid().ToString('N') + '.js')
    $settingsTmp = Join-Path $env:TEMP ('portal-settings-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $errPath = $err.Replace('\', '/')
        $pageUrl = 'https://{0}/a79.htm' -f (Get-PortalHost)
        $result.HttpCode = (& curl.exe -k -sS --connect-timeout 3 -m $TimeoutSec --stderr $errPath -o $tmp -w '%{http_code}' $pageUrl | Out-String).Trim()
        $result.CurlExit = $LASTEXITCODE
        if (-not (Test-Path $tmp -PathType Leaf)) { return $result }

        $html = Get-Content -Path $tmp -Raw -Encoding Default -ErrorAction SilentlyContinue
        if ($null -eq $html) { $html = '' }

        $m = [regex]::Match($html, "v46ip\s*=\s*'([0-9.]+)'")
        if ($m.Success) { $result.ClientIP = $m.Groups[1].Value }

        $fileVersion = ''
        $m = [regex]::Match($html, 'fileVersion\s*=\s*"([^"]+)"')
        if ($m.Success) { $fileVersion = $m.Groups[1].Value }

        $jsUrl = 'https://{0}/a59.js' -f (Get-PortalHost)
        if ($fileVersion) { $jsUrl += '?v=_' + $fileVersion }
        & curl.exe -k -sS --connect-timeout 3 -m $TimeoutSec --stderr NUL -o $jsTmp $jsUrl | Out-Null
        if (Test-Path $jsTmp -PathType Leaf) {
            $js = Get-Content -Path $jsTmp -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($null -ne $js) {
                $m = [regex]::Match($js, "var\s+jsVersion\s*=\s*'([^']+)'")
                if ($m.Success) { $result.JsVersion = $m.Groups[1].Value }
            }
        }

        if ($result.ClientIP) {
            $encodedIp = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($result.ClientIP))
            $settingsUrl = 'https://{0}:{1}/eportal/portal/page/loadConfig' -f (Get-PortalHost), (Get-PortalPort)
            & curl.exe -k -sS -G --connect-timeout 3 -m $TimeoutSec --stderr NUL `
                --data-urlencode 'callback=dr1003' `
                --data-urlencode 'program_index=1' `
                --data-urlencode 'wlan_vlan_id=0' `
                --data-urlencode "wlan_user_ip=$encodedIp" `
                --data-urlencode 'wlan_user_ipv6=' `
                --data-urlencode "wlan_user_ssid=$($Config.SSID)" `
                --data-urlencode 'wlan_user_areaid=' `
                --data-urlencode 'wlan_ac_ip=' `
                --data-urlencode 'wlan_ap_mac=' `
                --data-urlencode 'gw_id=' `
                --data-urlencode "jsVersion=$($result.JsVersion)" `
                -o $settingsTmp $settingsUrl | Out-Null

            if (Test-Path $settingsTmp -PathType Leaf) {
                $settingsText = Get-Content -Path $settingsTmp -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                $settingsMatch = if ($null -ne $settingsText) { [regex]::Match($settingsText, '\{.*\}', [Text.RegularExpressions.RegexOptions]::Singleline) } else { $null }
                if ($settingsMatch -and $settingsMatch.Success) {
                    try {
                        $settings = $settingsMatch.Value | ConvertFrom-Json
                        if ($settings.code -eq 1 -and $settings.data) {
                            $result.AccountSuffix        = [string]$settings.data.account_suffix
                            $result.LoginMethod          = [int]$settings.data.login_method
                            $result.AccountPrefixEnabled = ([int]$settings.data.account_prefix -eq 1)
                            $result.NoFilterAccAndPwd    = [int]$settings.data.no_filter_accandpwd
                            $result.EnableR3             = [int]$settings.data.enable_r3
                            $result.EnableUuid           = [int]$settings.data.enable_uuid
                            $result.Rcn                  = [string]$settings.data.rcn
                            $result.SettingsLoaded       = $true
                        }
                    } catch { }
                }
            }
        }
        return $result
    } catch {
        $result.CurlExit = -1
        return $result
    } finally {
        foreach ($f in @($tmp, $err, $jsTmp, $settingsTmp)) {
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Read-PortalCache {
    if (-not (Test-Path -LiteralPath $script:PortalCacheFile)) { return $null }
    try {
        $text = Get-Content -LiteralPath $script:PortalCacheFile -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        $o = $text | ConvertFrom-Json
        return [pscustomobject]@{
            FetchedAt            = [datetime]$o.FetchedAt
            ClientIP             = [string]$o.ClientIP
            JsVersion            = [string]$o.JsVersion
            AccountSuffix        = [string]$o.AccountSuffix
            LoginMethod          = [int]$o.LoginMethod
            AccountPrefixEnabled = [bool]$o.AccountPrefixEnabled
            NoFilterAccAndPwd    = [int]$o.NoFilterAccAndPwd
            EnableR3             = [int]$o.EnableR3
            EnableUuid           = [int]$o.EnableUuid
            Rcn                  = [string]$o.Rcn
            SettingsLoaded       = [bool]$o.SettingsLoaded
        }
    } catch {
        return $null
    }
}

function Write-PortalCache($Settings) {
    try {
        $o = [ordered]@{
            FetchedAt            = $Settings.FetchedAt.ToString('o')
            ClientIP             = $Settings.ClientIP
            JsVersion            = $Settings.JsVersion
            AccountSuffix        = $Settings.AccountSuffix
            LoginMethod          = $Settings.LoginMethod
            AccountPrefixEnabled = $Settings.AccountPrefixEnabled
            NoFilterAccAndPwd    = $Settings.NoFilterAccAndPwd
            EnableR3             = $Settings.EnableR3
            EnableUuid           = $Settings.EnableUuid
            Rcn                  = $Settings.Rcn
            SettingsLoaded       = $Settings.SettingsLoaded
        }
        $json = $o | ConvertTo-Json -Depth 4
        [IO.File]::WriteAllText($script:PortalCacheFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Get-PortalSettings {
    param([switch]$Force)

    $ttl = [int](Get-Cfg 'PortalCacheMinutes' 30)
    $now = Get-Date

    $stale = $script:LastPortalSettings
    if (-not $stale) { $stale = Read-PortalCache }

    if (-not $Force -and $stale) {
        if (($now - $stale.FetchedAt).TotalMinutes -lt $ttl) {
            $script:LastPortalSettings = $stale
            return $stale
        }
    }

    $page = Get-PortalPage -TimeoutSec ([int](Get-Cfg 'PageMaxTime' 6))
    $fresh = [pscustomobject]@{
        FetchedAt            = $now
        ClientIP             = $page.ClientIP
        JsVersion            = $page.JsVersion
        AccountSuffix        = $page.AccountSuffix
        LoginMethod          = $page.LoginMethod
        AccountPrefixEnabled = $page.AccountPrefixEnabled
        NoFilterAccAndPwd    = $page.NoFilterAccAndPwd
        EnableR3             = $page.EnableR3
        EnableUuid           = $page.EnableUuid
        Rcn                  = $page.Rcn
        SettingsLoaded       = $page.SettingsLoaded
    }

    $fetchedOk = ($page.HttpCode -eq '200' -and $page.CurlExit -eq 0)
    if ($fetchedOk) {
        $script:LastPortalSettings = $fresh
        Write-PortalCache $fresh
        return $fresh
    }

    if ($stale) {
        Write-Log ('[portal] page fetch failed (http={0} curl={1}), using stale cache' -f $page.HttpCode, $page.CurlExit)
        return $stale
    }

    Write-Log ('[portal] page fetch failed (http={0} curl={1}), no cache available' -f $page.HttpCode, $page.CurlExit)
    $script:LastPortalSettings = $fresh
    return $fresh
}
# --------------------------------------------------------------------------
# portal login
# --------------------------------------------------------------------------

function Get-PortalKind {
    param(
        [string]$Response,
        [int]$CurlExit,
        [string]$ErrorMessage
    )

    $clean = ''
    if ($Response) { $clean = $Response.Trim() }
    $msg = ''
    if ($clean) {
        $m = [regex]::Match($clean, '"msg"\s*:\s*"([^"]*)"')
        if ($m.Success) { $msg = $m.Groups[1].Value }
    }

    if ($clean -match '"result"\s*:\s*1') { return [pscustomobject]@{ Kind = 'Ok'; Msg = $msg } }
    if (-not $clean) {
        if ($CurlExit -ne 0) { return [pscustomobject]@{ Kind = 'ConnFail'; Msg = $ErrorMessage } }
        return [pscustomobject]@{ Kind = 'Fail'; Msg = '' }
    }

    # "not in service hours"
    if ($msg -match '\u4e0d\u5728\u4e0a\u7f51\u65f6\u6bb5') { return [pscustomobject]@{ Kind = 'Closed'; Msg = $msg } }

    # account / password / carrier problems - stop after 3 to avoid portal limits
    if ($msg -match '\u5bc6\u7801\u9519\u8bef|\u8d26\u53f7|\u8fd0\u8425\u5546|\u8ba4\u8bc1\u51fa\u73b0\u5f02\u5e38|\u7528\u6237\u4e0d\u5b58\u5728|\u5df2\u6b20\u8d39') {
        return [pscustomobject]@{ Kind = 'ConfigError'; Msg = $msg }
    }

    # AC / radius side problems
    if ($msg -match 'AC999|Radius|\u8d85\u65f6') { return [pscustomobject]@{ Kind = 'AcError'; Msg = $msg } }

    # "authentication is not this terminal": stale wlan_user_ip after a DHCP
    # lease change, or the account is bound to another device
    if ($msg -match '\u975e\u672c\u673a\u7ec8\u7aef') { return [pscustomobject]@{ Kind = 'WrongTerminal'; Msg = $msg } }

    return [pscustomobject]@{ Kind = 'Fail'; Msg = $msg }
}

function Invoke-PortalLogin {
    param(
        [string]$ClientIPHint = '',
        [switch]$ForceRefresh
    )

    $settings = Get-PortalSettings -Force:$ForceRefresh
    $portalHost = Get-PortalHost
    $portalPort = Get-PortalPort

    # the live interface address wins (it is re-read on every snapshot); the
    # portal page value is the fallback when the hint is empty, and the main
    # loop retries with it when the portal answers "not this terminal"
    $clientIp = [string]$ClientIPHint
    if ([string]::IsNullOrWhiteSpace($clientIp)) { $clientIp = [string]$settings.ClientIP }
    if ([string]::IsNullOrWhiteSpace($clientIp)) { $clientIp = Get-LocalIPFallback }

    $version = Get-Random -Minimum 1000 -Maximum 10000
    $uuid = if ($settings.EnableUuid -eq 1) { [guid]::NewGuid().ToString() } else { '' }
    $userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36 Edg/156.0.0.0'

    $effectiveSuffix = if ([string]::IsNullOrEmpty([string]$settings.AccountSuffix)) {
        [string](Get-Cfg 'AccountSuffix' '')
    } else {
        [string]$settings.AccountSuffix
    }
    $accountValue = Get-Account $effectiveSuffix ([bool]$settings.AccountPrefixEnabled)
    if ($settings.NoFilterAccAndPwd -eq 1) {
        $accountValue = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($accountValue))
    }
    $passwordValue = [string]$Config.Password
    if ($settings.NoFilterAccAndPwd -eq 1) {
        $passwordValue = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($passwordValue))
    }

    Write-Log ('[portal] request ip={0} js={1} suffix="{2}" method={3} cached={4}' -f $clientIp, $settings.JsVersion, $effectiveSuffix, $settings.LoginMethod, (-not $ForceRefresh))

    $tmp        = Join-Path $env:TEMP ('login-' + [guid]::NewGuid().ToString('N') + '.json')
    $err        = Join-Path $env:TEMP ('login-' + [guid]::NewGuid().ToString('N') + '.err')
    $curlConfig = Join-Path $env:TEMP ('login-' + [guid]::NewGuid().ToString('N') + '.cfg')
    $curlOutputPath = $tmp.Replace('\', '/')
    $curlErrorPath  = $err.Replace('\', '/')

    $connectTimeout = [int](Get-Cfg 'LoginConnectTimeout' 3)
    $maxTime        = [int](Get-Cfg 'LoginMaxTime' 8)

    try {
        # Credentials are kept out of the process command line: they are passed
        # through a temporary curl config file written without a BOM.
        $requestConfig = @(
            ('url = "https://{0}:{1}/eportal/portal/login"' -f $portalHost, $portalPort),
            'get',
            'silent',
            'show-error',
            'insecure',
            ('connect-timeout = {0}' -f $connectTimeout),
            ('max-time = {0}' -f $maxTime),
            ('user-agent = "{0}"' -f (ConvertTo-CurlConfigValue $userAgent)),
            'write-out = "%{http_code}"',
            ('output = "{0}"' -f $curlOutputPath),
            ('stderr = "{0}"' -f $curlErrorPath),
            'data-urlencode = "callback=dr1003"',
            ('data-urlencode = "login_method={0}"' -f $settings.LoginMethod),
            ('data-urlencode = "is_base64encode={0}"' -f $settings.NoFilterAccAndPwd),
            ('data-urlencode = "user_account={0}"' -f (ConvertTo-CurlConfigValue $accountValue)),
            ('data-urlencode = "user_password={0}"' -f (ConvertTo-CurlConfigValue $passwordValue)),
            ('data-urlencode = "wlan_user_ip={0}"' -f $clientIp),
            'data-urlencode = "wlan_user_ipv6="',
            'data-urlencode = "wlan_user_mac=000000000000"',
            'data-urlencode = "wlan_vlan_id=0"',
            'data-urlencode = "wlan_ac_ip="',
            'data-urlencode = "wlan_ac_name="',
            'data-urlencode = "authex_enable="',
            ('data-urlencode = "jsVersion={0}"' -f $settings.JsVersion),
            ('data-urlencode = "user_agent={0}"' -f (ConvertTo-CurlConfigValue $userAgent)),
            'data-urlencode = "terminal_type=1"',
            ('data-urlencode = "enable_r3={0}"' -f $settings.EnableR3),
            'data-urlencode = "mac_type=0"',
            ('data-urlencode = "rcn={0}"' -f (ConvertTo-CurlConfigValue ([string]$settings.Rcn))),
            'data-urlencode = "operate=portal_login"',
            'data-urlencode = "business_type=0"',
            ('data-urlencode = "uuid={0}"' -f $uuid),
            'data-urlencode = "lang=zh-cn"',
            ('data-urlencode = "v={0}"' -f $version)
        )
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllLines($curlConfig, [string[]]$requestConfig, $utf8NoBom)

        $httpCode = (& curl.exe --config $curlConfig | Out-String).Trim()
        $curlExit = $LASTEXITCODE

        $resp = ''
        if (Test-Path -LiteralPath $tmp -PathType Leaf) {
            $resp = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($null -eq $resp) { $resp = '' }
        }

        $curlError = ''
        if (Test-Path -LiteralPath $err -PathType Leaf) {
            $curlErrorText = Get-Content -LiteralPath $err -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($null -ne $curlErrorText) { $curlError = $curlErrorText.Trim() }
        }

        Write-Log ('[portal] result http={0} curl={1}' -f $httpCode, $curlExit)

        $clean = ''
        if ($resp) { $clean = (Protect-Secret $resp.Trim()) }
        $kind = Get-PortalKind -Response $clean -CurlExit $curlExit -ErrorMessage (Protect-Secret $curlError)

        if ($DebugMode -and $clean) { Write-Log ('[portal] response: ' + $clean) }
        if ($kind.Kind -ne 'Ok' -and $clean) { Write-Log ('[portal] returned: ' + $clean) }
        if ($kind.Kind -eq 'ConnFail' -and $curlError) { Write-Log ('[portal] curl error: ' + (Protect-Secret $curlError)) }

        $script:LastPortalMessage = [string]$kind.Msg
        $script:LastPortalKind    = [string]$kind.Kind

        return [pscustomobject]@{
            Kind     = $kind.Kind
            Msg      = $kind.Msg
            HttpCode = $httpCode
            CurlExit = $curlExit
        }
    } catch {
        Write-Log ('[portal] exception: ' + (Protect-Secret $_.Exception.Message))
        return [pscustomobject]@{ Kind = 'Fail'; Msg = ''; HttpCode = ''; CurlExit = -1 }
    } finally {
        foreach ($f in @($tmp, $err, $curlConfig)) {
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Get-LocalIPFallback {
    $iface = Resolve-WlanInterface
    if (-not $iface) { return '' }
    try {
        $v4 = @($iface.GetIPProperties().UnicastAddresses | Where-Object {
            $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
            $_.Address.IPAddressToString -notlike '169.254.*'
        })
        if ($v4.Count -gt 0) { return $v4[0].Address.IPAddressToString }
    } catch { }
    return ''
}

function Wait-Online([int]$TimeoutSec = 20) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $ok = $false
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        Start-Sleep -Seconds 2
        if ((Test-WebAlive -TimeoutSec 3).Ok) { $ok = $true; break }
    }
    $sw.Stop()
    return [pscustomobject]@{ Online = $ok; Elapsed = $sw.Elapsed }
}

function Test-PortalWindow([string]$Message) {
    if ([string]::IsNullOrWhiteSpace($Message)) { return $null }
    $m = [regex]::Match($Message, '(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})')
    if (-not $m.Success) { return $null }
    $endHour   = [int]$m.Groups[3].Value
    $endMinute = [int]$m.Groups[4].Value
    if ($endHour -gt 23 -or $endMinute -gt 59) { return $null }
    $now = Get-Date
    $end = $now.Date.AddHours($endHour).AddMinutes($endMinute)
    if ($end -le $now) { $end = $end.AddDays(1) }
    $jitter = Get-Random -Minimum 0 -Maximum 61
    return $end.AddSeconds(5 + $jitter)
}
# --------------------------------------------------------------------------
# entry point
# --------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw 'config.ps1 not found. Run install.bat first.'
}

. $ConfigPath

foreach ($requiredKey in @('Username', 'Password', 'SSID', 'WlanIface')) {
    if (-not $Config.ContainsKey($requiredKey) -or [string]::IsNullOrWhiteSpace([string]$Config[$requiredKey])) {
        throw ('config.ps1 is missing a required value: ' + $requiredKey)
    }
}

if ($ProbeOnly) {
    $page = Get-PortalPage -TimeoutSec ([int](Get-Cfg 'PageMaxTime' 6))
    $port = Get-PortalPort
    $serverSuffix = if ($null -eq $page.AccountSuffix) { '<unknown>' } else { [string]$page.AccountSuffix }
    Write-Log ('portal probe: host={0} port={1} page_http={2} page_curl={3} client_ip={4} js_version={5} configured_suffix="{6}" server_suffix="{7}" login_method={8} account_prefix={9}' -f (Get-PortalHost), $port, $page.HttpCode, $page.CurlExit, $page.ClientIP, $page.JsVersion, $Config.AccountSuffix, $serverSuffix, $page.LoginMethod, $page.AccountPrefixEnabled)
    Write-Host ('Portal: https://{0}:{1}' -f (Get-PortalHost), $port)
    Write-Host ('Page HTTP: {0}, curl exit: {1}, client IP: {2}' -f $page.HttpCode, $page.CurlExit, $page.ClientIP)
    Write-Host ('Portal JavaScript version: {0}' -f $page.JsVersion)
    Write-Host ('Configured suffix: {0}; server suffix: {1}' -f $Config.AccountSuffix, $serverSuffix)
    if ($page.HttpCode -eq '200' -and $page.CurlExit -eq 0) { exit 0 }
    exit 1
}

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\NJUPT-Net-KeepAlive', [ref]$createdNew)
if (-not $createdNew) {
    Write-Log 'another keepalive instance is already running, exiting'
    exit 0
}

try {
    Rotate-Log
    Write-Log ('keepalive started, version={0}' -f $script:KeepAliveVersion)

    $exitCode     = 0
    $lastState    = 'Unknown'
    $offlineSince = $null
    $lastCause    = ''
    $nextDelay    = 10
    $lastIterAt   = Get-Date
    $alerted      = $false
    $stableCount  = 0

    while ($true) {
        try {
            $now    = Get-Date
            $gapSec = [int](($now - $lastIterAt).TotalSeconds)

            # resume from sleep / hibernate: re-check immediately
            if ($gapSec -gt [Math]::Max(3 * $nextDelay, 90)) {
                Write-Log ('[loop] resume detected gap={0}s' -f $gapSec)
                $nextDelay = 5
                $alerted   = $false
            }
            $lastIterAt = $now

            Rotate-Log

            $snap = Get-NetSnapshot
            if ($ForceLogin -and $snap.State -eq 'Online') {
                $snap.State = 'NeedsLogin'
                $snap.Detail = 'forced'
            }

            # ---------------- online ----------------
            if ($snap.State -eq 'Online') {
                if ($offlineSince) {
                    Write-Log ('[metric] down_duration={0} cause={1} portal={2} web={3}' -f (Format-Duration ($now - $offlineSince)), $lastCause, $snap.PortalReachable, $snap.Detail)
                    $offlineSince = $null
                }
                if ($lastState -ne 'Online') { Write-Log ('[state] {0} -> Online' -f $lastState) }
                $lastState = 'Online'
                $script:FailCount           = 0
                $script:AuthConfigFailCount = 0
                $script:LoginOkStreak       = 0
                $script:ReconnectCount      = 0
                $alerted     = $false
                $stableCount++

                if ($Once) { break }
                $nextDelay = if ($stableCount -ge 10) {
                    [int](Get-Cfg 'IdleStableSeconds' 120)
                } else {
                    [int](Get-Cfg 'IdleSeconds' 60)
                }
                Start-Sleep -Seconds $nextDelay
                continue
            }

            # ---------------- portal closed (23:30-06:00) ----------------
            if ($snap.State -eq 'PortalClosed') {
                $wait = [int][Math]::Ceiling(($script:PortalClosedUntil - (Get-Date)).TotalSeconds)
                if ($wait -lt 5) { $wait = 5 }
                Write-Log ('[loop] portal closed, sleeping {0}s' -f $wait)
                if ($Once) { break }
                Start-Sleep -Seconds $wait
                $lastIterAt = Get-Date
                $script:PortalClosedUntil = $null
                $nextDelay = 5
                continue
            }

            # ---------------- state transition ----------------
            if ($snap.State -ne $lastState) {
                if (-not $offlineSince) {
                    $offlineSince = $now
                    $lastCause    = $snap.State
                }
                $script:FailCount           = 0
                $script:AuthConfigFailCount = 0
                $alerted     = $false
                $stableCount = 0
                Write-Log ('[state] {0} -> {1} ssid="{2}" sig={3} ip={4} gw={5} portal={6} dur={7}ms' -f $lastState, $snap.State, $snap.Ssid, $snap.Signal, $snap.IP, $snap.Gateway, $snap.PortalReachable, $snap.DurationMs)
                $lastState = $snap.State
            } elseif ($snap.Detail -and $DebugMode) {
                Write-Log ('[state] {0} detail={1}' -f $snap.State, $snap.Detail)
            }

            # ---------------- single decision point ----------------
            $script:FailCount++
            $stop = $false

            # M3: never act on a single failed probe. A 1.4.0 run logged in
            # again while it was already online, because one probe blipped.
            if ($snap.State -in @('NeedsLogin', 'PortalDown') -and -not $NoRepair) {
                Start-Sleep -Seconds 2
                $confirm = Test-WebAlive -TimeoutSec 3
                if ($confirm.Ok) {
                    Write-Log ('[net] probe recovered on retry ({0}), skipping action' -f $confirm.Url)
                    if ($offlineSince) {
                        Write-Log ('[metric] down_duration={0} cause={1} portal={2} web={3}' -f (Format-Duration ($now - $offlineSince)), $lastCause, $snap.PortalReachable, $snap.Detail)
                        $offlineSince = $null
                    }
                    $lastState = 'Online'
                    $script:FailCount     = 0
                    $script:LoginOkStreak = 0
                    if ($Once) { break }
                    Start-Sleep -Seconds 30
                    continue
                }
            }

            $offlineSec = 0.0
            if ($offlineSince) { $offlineSec = ($now - $offlineSince).TotalSeconds }
            $escAction = Get-EscalationAction -State $snap.State -Fail $script:FailCount -OfflineSeconds $offlineSec -StuckSeconds ([double](Get-Cfg 'StuckEscalateSeconds' 60))
            $reconnectedOk = $false

            switch ($snap.State) {
                'NoAdapter' { }
                'LinkDown' {
                    if ($NoRepair) { Write-Log '[dry] would reconnect wifi (LinkDown)' }
                    else { [void](Invoke-WifiRepair -Level Connect) }
                }
                'SsidMismatch' {
                    if ($NoRepair) { Write-Log '[dry] would reconnect wifi (SSID mismatch)' }
                    else { [void](Invoke-WifiRepair -Level Connect) }
                }
                'NoIP' {
                    if ($NoRepair) { Write-Log '[dry] would renew DHCP lease (no ip)' }
                    elseif ($escAction -eq 'Reconnect') {
                        Write-Log '[wifi] still no IP after renew, escalating to reconnect'
                        $reconnectedOk = Invoke-WifiRepair -Level Reconnect
                    }
                    else { [void](Invoke-WifiRepair -Level Renew) }
                }
                # NoGateway / PortalDown: the link is associated, but nothing
                # behind the AP answers. Campus gateways often drop ICMP, so
                # never act on a single snapshot: wait StuckEscalateSeconds
                # (60 s by default, several failed snapshots) and only then
                # do what a user would do: disconnect and connect the Wi-Fi.
                # Still no ipconfig /renew here (it broke a working link in 1.4.0).
                'NoGateway' {
                    if ($escAction -eq 'Reconnect') {
                        if ($NoRepair) { Write-Log '[dry] would reconnect wifi (no gateway)' }
                        else {
                            Write-Log '[wifi] no gateway for a while, escalating to reconnect'
                            $reconnectedOk = Invoke-WifiRepair -Level Reconnect
                        }
                    }
                }
                'PortalDown' {
                    if ($escAction -eq 'Reconnect') {
                        if ($NoRepair) { Write-Log '[dry] would reconnect wifi (portal unreachable)' }
                        else {
                            Write-Log '[wifi] portal unreachable for a while, escalating to reconnect'
                            $reconnectedOk = Invoke-WifiRepair -Level Reconnect
                        }
                    }
                }
                default {
                    $cooldown = [int](Get-Cfg 'LoginCooldownSeconds' 600)
                    $left = 0
                    if ($script:LastLoginAt) { $left = [int]($cooldown - ($now - $script:LastLoginAt).TotalSeconds) }

                    if ($NoRepair) {
                        Write-Log ('[dry] would login (portal={0} {1})' -f $snap.PortalReachable, $snap.Detail)
                    } elseif ($script:LoginOkStreak -ge 2) {
                        Write-Log ('[portal] login suppressed: {0} ok logins in a row without internet' -f $script:LoginOkStreak)
                    } elseif ($left -gt 0) {
                        Write-Log ('[portal] login skipped, cooldown {0}s left' -f $left)
                    } else {
                        $script:LastLoginAt = $now
                        $forceRefresh = @('Fail', 'AcError', 'ConnFail') -contains $script:LastPortalKind
                        $login = Invoke-PortalLogin -ClientIPHint $snap.IP -ForceRefresh:$forceRefresh
                        if ($login.Kind -eq 'WrongTerminal') {
                            Write-Log ('[portal] portal rejected {0} as a different terminal; retrying with the address reported by the portal page' -f $snap.IP)
                            $login = Invoke-PortalLogin -ClientIPHint '' -ForceRefresh
                        }

                        switch ($login.Kind) {
                            'Ok' { $script:AuthConfigFailCount = 0 }
                            'Closed' {
                                $until = Test-PortalWindow $login.Msg
                                if ($until) {
                                    $script:PortalClosedUntil = $until
                                    Write-Log ('[loop] portal closed until {0:yyyy-MM-dd HH:mm:ss}' -f $until)
                                } else {
                                    Write-Log '[loop] portal closed but window not parsed, using backoff'
                                }
                            }
                            'ConfigError' {
                                $script:AuthConfigFailCount++
                                Write-Log ('[auth] configuration failure {0}: {1}' -f $script:AuthConfigFailCount, $script:LastPortalMessage)
                                if ($script:AuthConfigFailCount -ge 3) {
                                    Write-Log '[auth] stopping after 3 configuration failures to avoid portal limits'
                                    $exitCode = 3
                                    $stop = $true
                                }
                            }
                            default { $script:AuthConfigFailCount = 0 }
                        }

                        if (-not $stop -and $login.Kind -ne 'Closed') {
                            $wait = Wait-Online -TimeoutSec ([int](Get-Cfg 'LoginWaitSeconds' 20))
                            Write-Log ('[portal] login kind={0} online={1} dur={2}' -f $login.Kind, $wait.Online, (Format-Duration $wait.Elapsed))
                            if ($wait.Online) {
                                $script:FailCount         = 0
                                $script:PortalClosedUntil = $null
                                $script:HaveLoggedIn      = $true
                                $script:LoginOkStreak     = 0
                                if (-not $NoRepair) { [void](Invoke-FlushDns) }
                            } elseif ($login.Kind -eq 'Ok') {
                                $script:LoginOkStreak++
                            }
                        }
                    }
                }
            }

            if ($reconnectedOk) {
                # Association is back; give DHCP a moment, then re-check soon.
                $lastIterAt = Get-Date
                Start-Sleep -Seconds 5
                continue
            }

            if ($stop) { break }

            # ---------------- persistent link failure alert ----------------
            $alertMinutes = [int](Get-Cfg 'LinkDownAlertMinutes' 10)
            if (-not $alerted -and $offlineSince -and ($now - $offlineSince).TotalMinutes -ge $alertMinutes) {
                if ($snap.State -in @('NoAdapter', 'LinkDown', 'SsidMismatch', 'NoIP', 'NoGateway', 'PortalDown')) {
                    Write-Log ('[alert] wifi not usable for {0} (state={1} fails={2}); still retrying with backoff (auto reconnect included), see README' -f (Format-Duration ($now - $offlineSince)), $snap.State, $script:FailCount)
                    $alerted = $true
                }
            }

            if ($Once) { break }

            $nextDelay = Get-NextDelay $snap.State $script:FailCount
            $downText  = '-'
            if ($offlineSince) { $downText = Format-Duration ($now - $offlineSince) }
            Write-Log ('[loop] retry in {0}s state={1} fail={2} down={3}' -f $nextDelay, $snap.State, $script:FailCount, $downText)
            Start-Sleep -Seconds $nextDelay
        } catch {
            Write-Log ('error: ' + (Protect-Secret $_.Exception.Message))
            if ($Once) { break }
            Start-Sleep -Seconds 30
        }
    }
} finally {
    try { $mutex.ReleaseMutex() } catch { }
    $mutex.Dispose()
}

if ($exitCode -ne 0) { exit $exitCode }
