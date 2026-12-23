$Config = @{
    # ---- required ----
    Username      = 'your-student-id'
    Password      = 'your-password'
    AccountSuffix = '@cmcc'
    SSID          = 'NJUPT-CMCC'
    WlanIface     = 'WLAN'
    PortalHost    = 'p.njupt.edu.cn'
    PortalIP      = '10.10.244.11'
    PortalPort    = 802

    # ---- optional (defaults shown; delete or comment out to use defaults) ----
    # ProbeTimeoutSeconds   = 4      # probe timeout per target, seconds
    # LoginConnectTimeout   = 3      # portal login connect timeout, seconds
    # LoginMaxTime          = 8      # portal login total timeout, seconds
    # LoginWaitSeconds      = 20     # how long to wait for internet after login
    # LoginCooldownSeconds  = 600    # min gap between two portal logins
    # ConnectCooldownSeconds= 60     # min gap between two "netsh wlan connect"
    # RenewCooldownSeconds  = 600    # min gap between two "ipconfig /renew"
    # StuckEscalateSeconds  = 60     # NoGateway/PortalDown must last this long before a wifi reconnect
    # PageMaxTime           = 6      # portal page fetch timeout, seconds
    # PortalCacheMinutes    = 30     # portal settings cache TTL, minutes
    # IdleSeconds           = 60     # poll interval while online
    # IdleStableSeconds     = 120    # poll interval after 10 stable checks
    # LinkDownAlertMinutes  = 10     # write [alert] after this much link downtime
    # LogMaxBytes           = 2097152 # rotate keepalive.log at 2 MB
    # LogKeep               = 3      # keep this many rotated logs
}
