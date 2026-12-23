#Requires -Version 5.1
# Offline unit tests for portal.ps1 pure functions. No network access is used.
$ErrorActionPreference = 'Stop'

$src = Join-Path $PSScriptRoot '..\portal.ps1'
$src = (Resolve-Path $src).Path

$errs = $null; $toks = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($src, [ref]$toks, [ref]$errs)
if ($errs -and $errs.Count -gt 0) { throw ('portal.ps1 has syntax errors: ' + $errs[0].Message) }

foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    . ([scriptblock]::Create($f.Extent.Text))
}

$Config = @{
    Username = 'test-user'; Password = 'test-pass'; AccountSuffix = '@cmcc'
    SSID = 'NJUPT-CMCC'; WlanIface = 'WLAN'
    PortalHost = 'p.njupt.edu.cn'; PortalIP = '10.10.244.11'; PortalPort = 802
}
$script:LogFile = Join-Path $env:TEMP ('selftest-' + [guid]::NewGuid().ToString('N') + '.log')
$script:PortalCacheFile = Join-Path $env:TEMP 'portal.cache.json'
$script:LastPortalSettings = $null

$pass = 0; $fail = 0
function Check([string]$Name, $Actual, $Expected) {
    if ("$Actual" -eq "$Expected") {
        Write-Host ("  PASS  {0} = {1}" -f $Name, $Actual) -ForegroundColor Green
        $script:pass++
    } else {
        Write-Host ("  FAIL  {0}: expected [{1}] got [{2}]" -f $Name, $Expected, $Actual) -ForegroundColor Red
        $script:fail++
    }
}

Write-Host 'Get-Seq'
Check 'seq1' (Get-Seq @(10,20,30,60) 1) 10
Check 'seq2' (Get-Seq @(10,20,30,60) 2) 20
Check 'seq5' (Get-Seq @(10,20,30,60) 5) 60
Check 'seq0' (Get-Seq @(15,30,60) 0) 15

Write-Host 'Format-Duration'
Check 'dur-s'  (Format-Duration ([TimeSpan]::FromSeconds(45))) '45s'
Check 'dur-m'  (Format-Duration ([TimeSpan]::FromSeconds(192))) '3m12s'
Check 'dur-h'  (Format-Duration ([TimeSpan]::FromMinutes(390))) '6h30m'

Write-Host 'Get-NextDelay'
Check 'nd-link'   (Get-NextDelay 'LinkDown' 3) 30
Check 'nd-portal' (Get-NextDelay 'PortalDown' 9) 120
Check 'nd-login'  (Get-NextDelay 'NeedsLogin' 1) 15

Write-Host 'Parse-WlanOutput (English keys)'
$en = @"
There is 1 interface on the system:
    Name                   : WLAN
    State                  : connected
    SSID                   : NJUPT-CMCC
    BSSID                  : 1c:ce:51:5c:ad:d7
    Signal                 : 92%
"@
$p1 = Parse-WlanOutput $en
Check 'ssid-en'   $p1.Ssid   'NJUPT-CMCC'
Check 'bssid-en'  $p1.Bssid  '1c:ce:51:5c:ad:d7'
Check 'sig-en'    $p1.Signal '92%'

Write-Host 'Parse-WlanOutput (Chinese keys)'
$cn = @"
系统上有 1 个接口:
    名称                   : WLAN
    状态                   : 已连接
    SSID                   : NJUPT-CMCC
    BSSID                  : 1c:ce:51:5c:ad:d7
    信号                   : 88%
"@
$p2 = Parse-WlanOutput $cn
Check 'ssid-cn'  $p2.Ssid   'NJUPT-CMCC'
Check 'sig-cn'   $p2.Signal '88%'
Check 'state-cn' $p2.State  '已连接'

Write-Host 'Parse-WlanOutput (disconnected)'
$off = "    Name : WLAN`r`n    State : disconnected`r`n"
$p3 = Parse-WlanOutput $off
Check 'ssid-off' $p3.Ssid ''
Check 'ok-off'   $p3.Ok   $true

Write-Host 'Get-PortalKind'
Check 'k-ok'      (Get-PortalKind '{ "result":1,"msg":"" }' 0 '').Kind 'Ok'
Check 'k-closed'  (Get-PortalKind 'dr1003({"result":0,"msg":"目前不在上网时段！(23:30-6:00)","ret_code":1})' 0 '').Kind 'Closed'
Check 'k-pwd'     (Get-PortalKind 'dr1003({"result":0,"msg":"密码错误，请重新输入","ret_code":1})' 0 '').Kind 'ConfigError'
Check 'k-ac999'   (Get-PortalKind 'dr1003({"result":0,"msg":"AC999","ret_code":3})' 0 '').Kind 'AcError'
Check 'k-radius'  (Get-PortalKind 'dr1003({"result":0,"msg":"从Radius获取错误代码失败！","ret_code":1})' 0 '').Kind 'AcError'
Check 'k-timeout' (Get-PortalKind 'dr1003({"result":0,"msg":"Portal协议认证超时！","ret_code":8})' 0 '').Kind 'AcError'
Check 'k-conn'    (Get-PortalKind '' 28 'curl: (28) timed out').Kind 'ConnFail'
Check 'k-other'   (Get-PortalKind 'dr1003({"result":0,"msg":"unknown","ret_code":1})' 0 '').Kind 'Fail'

Write-Host 'Test-PortalWindow'
$w = Test-PortalWindow '目前不在上网时段！(23:30-6:00)'
Check 'win-hour' ($w.Hour) 6
# Test-PortalWindow adds 5 + (0..60) seconds of jitter, so 06:00 + jitter
# can legitimately land in 06:01.
Check 'win-min'  ([int]$w.Minute -le 1) $true
Check 'win-future' ($w -gt (Get-Date)) $true
Check 'win-bad'  ([string](Test-PortalWindow 'no window here')) ''

Write-Host 'Protect-Secret'
Check 'secret' (Protect-Secret 'user=test-user pass=test-pass') 'user=*** pass=***'

Write-Host 'Get-WebProbeKind'
Check 'wp-ok'       (Get-WebProbeKind -CurlExit 0 -HttpCode 200) 'Ok'
Check 'wp-302'      (Get-WebProbeKind -CurlExit 0 -HttpCode 302) 'Ok'
Check 'wp-http'     (Get-WebProbeKind -CurlExit 0 -HttpCode 404) 'Http'
Check 'wp-dns'      (Get-WebProbeKind -CurlExit 6 -HttpCode 0)   'Dns'
Check 'wp-timeout'  (Get-WebProbeKind -CurlExit 28 -HttpCode 0)  'Timeout'
Check 'wp-refused'  (Get-WebProbeKind -CurlExit 7 -HttpCode 0)   'Refused'
Check 'wp-tls'      (Get-WebProbeKind -CurlExit 35 -HttpCode 0)  'Tls'

Write-Host 'Get-NextDelay (NoGateway must not trigger renew)'
Check 'nd-gw' (Get-NextDelay 'NoGateway' 1) 15

Write-Host 'Get-EscalationAction'
Check 'esc-gw-early' (Get-EscalationAction -State 'NoGateway' -Fail 1 -OfflineSeconds 15) 'None'
Check 'esc-gw-late'  (Get-EscalationAction -State 'NoGateway' -Fail 3 -OfflineSeconds 60) 'Reconnect'
Check 'esc-pd-early' (Get-EscalationAction -State 'PortalDown' -Fail 1 -OfflineSeconds 59) 'None'
Check 'esc-pd-late'  (Get-EscalationAction -State 'PortalDown' -Fail 3 -OfflineSeconds 60) 'Reconnect'
Check 'esc-noip-1'   (Get-EscalationAction -State 'NoIP' -Fail 1 -OfflineSeconds 300) 'Renew'
Check 'esc-noip-2'   (Get-EscalationAction -State 'NoIP' -Fail 2 -OfflineSeconds 300) 'Reconnect'
Check 'esc-login'    (Get-EscalationAction -State 'NeedsLogin' -Fail 9 -OfflineSeconds 900) 'None'
Check 'esc-online'   (Get-EscalationAction -State 'Online' -Fail 0 -OfflineSeconds 900) 'None'
Check 'esc-link'     (Get-EscalationAction -State 'LinkDown' -Fail 9 -OfflineSeconds 900) 'None'
Check 'esc-custom'   (Get-EscalationAction -State 'NoGateway' -Fail 3 -OfflineSeconds 120 -StuckSeconds 120) 'Reconnect'

Write-Host ''
if ($fail -eq 0) {
    Write-Host ("ALL TESTS PASSED ({0})" -f $pass) -ForegroundColor Green
    exit 0
} else {
    Write-Host ("{0} passed, {1} FAILED" -f $pass, $fail) -ForegroundColor Red
    exit 1
}
