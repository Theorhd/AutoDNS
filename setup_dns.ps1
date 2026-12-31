<#
.SYNOPSIS
    AutoDNS - Gestionnaire automatique de DNS pour Windows (PowerShell 5.1+ / 7+).
.DESCRIPTION
    Lit autodns.conf (même format que macOS/Linux), benchmarke les serveurs DNS en UDP natif
    (sans outil externe comme dig), et applique la configuration optimale sur l'interface active.
#>

[CmdletBinding()]
param(
    [Alias('n')]
    [switch]$DryRun,

    [Alias('f')]
    [switch]$Force,

    [Alias('l')]
    [switch]$ListInterfaces,

    [Alias('s')]
    [switch]$Status,

    [Alias('r')]
    [switch]$ResetDns,

    [Alias('h')]
    [switch]$Help,

    [string]$ConfigPath = '',

    [switch]$SilentLog
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# Constantes & chemins
# ==============================================================================

$InstallDir    = Join-Path $env:ProgramData 'AutoDNS'
$LogFile       = Join-Path $InstallDir 'autodns.log'
$ErrFile       = Join-Path $InstallDir 'autodns.err'
$StateFile     = if ($env:AUTODNS_STATE_FILE) { $env:AUTODNS_STATE_FILE } else { Join-Path $InstallDir 'autodns.state' }
$TaskName      = 'AutoDNS Watcher'
$MaxLogBytes   = 1048576 # 1 Mo

# Priorité : -ConfigPath > AUTODNS_CONFIG > autodns.conf local > ProgramData\AutoDNS\autodns.conf
$LocalConfig  = Join-Path $PSScriptRoot 'autodns.conf'
$SystemConfig = Join-Path $InstallDir 'autodns.conf'

if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigFile = $ConfigPath
} elseif (-not [string]::IsNullOrWhiteSpace($env:AUTODNS_CONFIG)) {
    $ConfigFile = $env:AUTODNS_CONFIG
} elseif (Test-Path -LiteralPath $LocalConfig) {
    $ConfigFile = $LocalConfig
} else {
    $ConfigFile = $SystemConfig
}

# Valeurs par défaut
$Cfg = @{
    SERVICE               = 'auto'
    MODE                  = 'static'
    AUTO_MODE             = 'perf'
    DNS_SERVERS           = '1.1.1.1 1.0.0.1 8.8.8.8'
    CUSTOM_DNS_SERVERS    = ''
    BENCHMARK_DOMAIN      = 'example.com'
    BENCHMARK_SAMPLES     = '2'
    AUTO_SWITCH_MARGIN_MS = '5'
    AUTO_COOLDOWN_SECONDS = '10'
}

# ==============================================================================
# Aide & journalisation
# ==============================================================================

function Show-Help {
    @'
Usage: .\setup_dns.ps1 [OPTIONS]

Options:
  -DryRun, -n          Teste les DNS et affiche la sélection sans modifier la configuration
  -Force, -f           Force un nouveau benchmark (ignore le cooldown et la marge)
  -ListInterfaces, -l  Liste les interfaces réseau Windows disponibles
  -Status, -s          Affiche l'état actuel d'AutoDNS et de la tâche planifiée
  -ResetDns, -r        Réinitialise les DNS de l'interface cible vers DHCP (automatique)
  -ConfigPath <path>   Chemin personnalisé vers autodns.conf
  -SilentLog           Écrit uniquement dans autodns.log / autodns.err (mode tâche planifiée)
  -Help, -h            Affiche cette aide
'@ | Write-Host
}

function Rotate-LogIfNeeded {
    param([string]$Path)
    try {
        if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt $MaxLogBytes)) {
            $backup = "$Path.old"
            Move-Item -LiteralPath $Path -Destination $backup -Force
        }
    } catch { }
}

function Write-Log {
    param(
        [string]$Message,
        [switch]$IsError
    )
    if (-not $SilentLog) {
        if ($IsError) {
            Write-Host $Message -ForegroundColor Red
        } else {
            Write-Host $Message
        }
    }
    try {
        if (-not (Test-Path -LiteralPath $InstallDir)) {
            return
        }
        $target = if ($IsError) { $ErrFile } else { $LogFile }
        Rotate-LogIfNeeded -Path $target
        Add-Content -LiteralPath $target -Value $Message -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

# ==============================================================================
# Validation & utilitaires
# ==============================================================================

function Strip-Quotes {
    param([string]$Value)
    if ($Value.Length -ge 2) {
        if (($Value.StartsWith('"') -and $Value.EndsWith('"')) -or
            ($Value.StartsWith("'") -and $Value.EndsWith("'"))) {
            return $Value.Substring(1, $Value.Length - 2)
        }
    }
    return $Value
}

function Format-MsX10 {
    param([int]$Val)
    $whole = [math]::Floor($Val / 10)
    $frac  = $Val % 10
    if ($frac -eq 0) {
        return "$whole ms"
    }
    return "$whole.$frac ms"
}

function Test-NonNegativeInt {
    param([string]$Value)
    return ($Value -match '^[0-9]+$')
}

function Test-ValidDomain {
    param([string]$Domain)
    if ([string]::IsNullOrWhiteSpace($Domain) -or $Domain.StartsWith('-') -or $Domain.Contains('..')) {
        return $false
    }
    return ($Domain -match '^[A-Za-z0-9.-]+$')
}

function Test-ValidIp {
    param([string]$Ip)
    if ([string]::IsNullOrWhiteSpace($Ip) -or $Ip -eq '::' -or $Ip -eq '0.0.0.0') {
        return $false
    }
    $parsed = $null
    if ([System.Net.IPAddress]::TryParse($Ip, [ref]$parsed)) {
        # Rejeter les entiers seuls acceptés par IPAddress.TryParse (ex: "12345")
        if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            return ($Ip -match '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$')
        }
        if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
            return $Ip.Contains(':')
        }
    }
    return $false
}

function Test-IsIpv4 {
    param([string]$Ip)
    $parsed = $null
    return ([System.Net.IPAddress]::TryParse($Ip, [ref]$parsed) -and
            $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
            ($Ip -match '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'))
}

function Test-IsAdmin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Load-Config {
    param([string]$Path)
    $lineNum = 0
    foreach ($rawLine in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $lineNum++
        $line = $rawLine.Trim()
        if ([string]::IsNullOrEmpty($line) -or $line.StartsWith('#')) {
            continue
        }
        $eqIdx = $line.IndexOf('=')
        if ($eqIdx -lt 0) {
            Write-Log "⚠️  Ligne ignorée (${Path}:$lineNum) : format invalide '$line'"
            continue
        }
        $key   = $line.Substring(0, $eqIdx).Trim()
        $value = Strip-Quotes ($line.Substring($eqIdx + 1).Trim())
        if ($Cfg.ContainsKey($key)) {
            $Cfg[$key] = $value
        } else {
            Write-Log "⚠️  Clé inconnue ignorée (${Path}:$lineNum) : '$key'"
        }
    }
}

# ==============================================================================
# Détection & gestion des interfaces réseau Windows
# ==============================================================================

function Get-DefaultAdapter {
    # 1. Route IPv4 par défaut avec métrique totale minimale
    try {
        $routes = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -ne '0.0.0.0' }
        if ($routes) {
            $best = $routes | Sort-Object {
                $ifaceMetric = (Get-NetIPInterface -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Select-Object -First 1 -ExpandProperty InterfaceMetric)
                if ($null -eq $ifaceMetric) { $ifaceMetric = 0 }
                $_.RouteMetric + $ifaceMetric
            } | Select-Object -First 1
            if ($best) {
                $adapter = Get-NetAdapter -InterfaceIndex $best.InterfaceIndex -ErrorAction SilentlyContinue
                if ($adapter) { return $adapter }
            }
        }
    } catch { }

    # 2. Fallback : route IPv6 par défaut
    try {
        $routes6 = Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -ne '::' }
        if ($routes6) {
            $best6 = $routes6 | Sort-Object RouteMetric | Select-Object -First 1
            if ($best6) {
                $adapter = Get-NetAdapter -InterfaceIndex $best6.InterfaceIndex -ErrorAction SilentlyContinue
                if ($adapter) { return $adapter }
            }
        }
    } catch { }

    # 3. Fallback : première interface physique connectée
    try {
        $phys = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq 'Up' } |
            Select-Object -First 1
        if ($phys) { return $phys }
    } catch { }

    return $null
}

function Resolve-TargetAdapter {
    param([string]$Requested)
    if ($Requested.ToLowerInvariant() -eq 'auto') {
        $adapter = Get-DefaultAdapter
        if (-not $adapter) {
            throw "Aucune interface réseau active détectée automatiquement."
        }
        return $adapter
    }
    $adapter = Get-NetAdapter -Name $Requested -ErrorAction SilentlyContinue
    if (-not $adapter) {
        throw "Interface réseau '$Requested' introuvable. Utilisez '.\setup_dns.ps1 -ListInterfaces' pour voir les noms valides."
    }
    return $adapter
}

function Get-CurrentDnsString {
    param([int]$InterfaceIndex)
    $servers = New-Object System.Collections.Generic.List[string]
    foreach ($fam in @('IPv4', 'IPv6')) {
        try {
            $entry = Get-DnsClientServerAddress -InterfaceIndex $InterfaceIndex -AddressFamily $fam -ErrorAction SilentlyContinue
            if ($entry -and $entry.ServerAddresses) {
                foreach ($addr in $entry.ServerAddresses) {
                    if (-not [string]::IsNullOrWhiteSpace($addr)) {
                        $servers.Add($addr.Trim())
                    }
                }
            }
        } catch { }
    }
    if ($servers.Count -eq 0) {
        return 'DHCP (aucun DNS)'
    }
    return ($servers -join ' ')
}

function Set-AdapterDns {
    param(
        [Microsoft.Management.Infrastructure.CimInstance]$Adapter,
        [string[]]$DnsList,
        [string]$ExpectedDns
    )
    if ($DryRun) {
        Write-Log "ℹ️  Mode simulation (-DryRun) : mise à jour vers '$ExpectedDns' non appliquée."
        return
    }
    if (-not (Test-IsAdmin)) {
        throw "Privilèges Administrateur requis pour modifier les serveurs DNS."
    }

    Write-Log "Mise à jour DNS vers : $ExpectedDns..."

    $ipv4 = @($DnsList | Where-Object { Test-IsIpv4 $_ })
    $ipv6 = @($DnsList | Where-Object { -not (Test-IsIpv4 $_) })

    # Appliquer les serveurs par famille d'adresse
    if ($ipv4.Count -gt 0 -and $ipv6.Count -gt 0) {
        Set-DnsClientServerAddress -InterfaceIndex $Adapter.InterfaceIndex -ServerAddresses $DnsList
    } elseif ($ipv4.Count -gt 0) {
        Set-DnsClientServerAddress -InterfaceIndex $Adapter.InterfaceIndex -ServerAddresses $ipv4
        # Remettre IPv6 en DHCP pour éviter d'anciens DNS statiques IPv6 résiduels
        try {
            & netsh interface ipv6 set dnsservers "name=$($Adapter.InterfaceIndex)" source=dhcp 2>$null | Out-Null
        } catch { }
    } elseif ($ipv6.Count -gt 0) {
        Set-DnsClientServerAddress -InterfaceIndex $Adapter.InterfaceIndex -ServerAddresses $ipv6
        try {
            & netsh interface ipv4 set dnsservers "name=$($Adapter.InterfaceIndex)" source=dhcp 2>$null | Out-Null
        } catch { }
    }

    try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch { }
    Write-Log "✅ Configuration DNS appliquée avec succès."
}

function Reset-AdapterDns {
    param([Microsoft.Management.Infrastructure.CimInstance]$Adapter)
    if (-not (Test-IsAdmin)) {
        throw "Privilèges Administrateur requis pour réinitialiser les serveurs DNS."
    }
    Set-DnsClientServerAddress -InterfaceIndex $Adapter.InterfaceIndex -ResetServerAddresses
    try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch { }
    Write-Log "✅ Serveurs DNS réinitialisés (DHCP) sur '$($Adapter.Name)'."
}

function Show-Interfaces {
    Write-Host 'Système : Windows (PowerShell)'
    $def = Get-DefaultAdapter
    if ($def) {
        Write-Host "Interface par défaut détectée : $($def.Name) ($($def.InterfaceDescription))"
    }
    Write-Host ''
    Write-Host 'Interfaces réseau disponibles :'
    $adapters = Get-NetAdapter -ErrorAction SilentlyContinue | Sort-Object Status, Name
    foreach ($a in $adapters) {
        Write-Host ("  - {0} [{1}] ({2})" -f $a.Name, $a.Status, $a.InterfaceDescription)
    }
}

function Show-Status {
    Write-Host '=================================================='
    Write-Host "              Statut d'AutoDNS                    "
    Write-Host '=================================================='
    Write-Host 'Système       : Windows (PowerShell)'
    Write-Host "Configuration : $ConfigFile"
    if (Test-Path -LiteralPath $ConfigFile) {
        Load-Config -Path $ConfigFile
    } else {
        Write-Host '⚠️  Fichier introuvable (valeurs par défaut utilisées).'
    }
    $mode = $Cfg['MODE'].ToLowerInvariant()
    $autoMode = $Cfg['AUTO_MODE'].ToLowerInvariant()
    try {
        $adapter = Resolve-TargetAdapter -Requested $Cfg['SERVICE']
        $cur = Get-CurrentDnsString -InterfaceIndex $adapter.InterfaceIndex
        Write-Host "Interface cfg : $($Cfg['SERVICE'])"
        Write-Host "Interface act : $($adapter.Name) ($($adapter.Status))"
        $modeLabel = if ($mode -eq 'auto') { "$mode ($autoMode)" } else { $mode }
        Write-Host "Mode          : $modeLabel"
        Write-Host "DNS Actuels   : $cur"
    } catch {
        Write-Host "Interface cfg : $($Cfg['SERVICE']) ($($_.Exception.Message))"
    }

    if (Test-Path -LiteralPath $StateFile) {
        try {
            $lines = @(Get-Content -LiteralPath $StateFile -Encoding UTF8 -ErrorAction SilentlyContinue)
            if ($lines.Count -ge 2 -and (Test-NonNegativeInt $lines[0])) {
                $now = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                $age = $now - [int64]$lines[0]
                Write-Host "Dernier run   : il y a ${age}s ($($lines[1]))"
            }
        } catch { }
    }

    Write-Host "Logs          : $LogFile (err: $ErrFile)"
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task) {
            Write-Host "Tâche planif. : $($task.State) ($TaskName)"
        } else {
            Write-Host "Tâche planif. : non installée"
        }
    } catch {
        Write-Host "Tâche planif. : inaccessible (essayez en Administrateur)"
    }
    Write-Host '=================================================='
}

# ==============================================================================
# Cooldown & état persistant
# ==============================================================================

function Test-ShouldSkipCooldown {
    param(
        [string]$CurrentDns,
        [string]$TargetName,
        [string]$StateSig,
        [int]$CooldownSeconds
    )
    if ($Force -or $DryRun -or $CooldownSeconds -eq 0) {
        return $false
    }
    if (-not (Test-Path -LiteralPath $StateFile)) {
        return $false
    }
    try {
        $lines = @(Get-Content -LiteralPath $StateFile -Encoding UTF8 -ErrorAction Stop)
        if ($lines.Count -lt 4) { return $false }
        if (-not (Test-NonNegativeInt $lines[0])) { return $false }
        $lastTs      = [int64]$lines[0]
        $lastDns     = $lines[1]
        $lastService = $lines[2]
        $lastSig     = $lines[3]
        $now         = [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        if ($now -ge $lastTs -and ($now - $lastTs) -lt $CooldownSeconds) {
            if ($lastDns -eq $CurrentDns -and $lastService -eq $TargetName -and $lastSig -eq $StateSig) {
                $elapsed = $now - $lastTs
                Write-Log "⏳ Cooldown actif (${elapsed}s / ${CooldownSeconds}s) et DNS déjà appliqués. Aucune action."
                return $true
            }
        }
    } catch { }
    return $false
}

function Write-StateFile {
    param(
        [string]$AppliedDns,
        [string]$TargetName,
        [string]$StateSig
    )
    if ($DryRun) { return }
    try {
        $parent = Split-Path -Parent $StateFile
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            return
        }
        $now = [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Set-Content -LiteralPath $StateFile -Value @($now, $AppliedDns, $TargetName, $StateSig) -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

# ==============================================================================
# Benchmark DNS UDP natif (RFC 1035, zéro dépendance externe)
# ==============================================================================

function New-DnsQueryPacket {
    param(
        [string]$Domain,
        [uint16]$TransactionId
    )
    $bytes = New-Object System.Collections.Generic.List[byte]
    # Header (12 octets)
    $bytes.Add([byte](($TransactionId -shr 8) -band 0xFF))
    $bytes.Add([byte]($TransactionId -band 0xFF))
    $bytes.Add(0x01); $bytes.Add(0x00) # Flags: RD = 1
    $bytes.Add(0x00); $bytes.Add(0x01) # QDCOUNT = 1
    $bytes.Add(0x00); $bytes.Add(0x00) # ANCOUNT = 0
    $bytes.Add(0x00); $bytes.Add(0x00) # NSCOUNT = 0
    $bytes.Add(0x00); $bytes.Add(0x00) # ARCOUNT = 0

    # QNAME
    $trimmedDomain = $Domain.TrimEnd('.')
    foreach ($label in $trimmedDomain.Split('.')) {
        $labelBytes = [System.Text.Encoding]::ASCII.GetBytes($label)
        if ($labelBytes.Length -eq 0 -or $labelBytes.Length -gt 63) {
            throw "Label DNS invalide dans '$Domain'."
        }
        $bytes.Add([byte]$labelBytes.Length)
        foreach ($b in $labelBytes) { $bytes.Add($b) }
    }
    $bytes.Add(0x00) # Fin QNAME
    $bytes.Add(0x00); $bytes.Add(0x01) # QTYPE = A (1)
    $bytes.Add(0x00); $bytes.Add(0x01) # QCLASS = IN (1)
    return $bytes.ToArray()
}

function Measure-DnsLatencyX10 {
    param(
        [string]$ServerIp,
        [string]$Domain,
        [int]$Samples
    )
    $ipObj = $null
    if (-not [System.Net.IPAddress]::TryParse($ServerIp, [ref]$ipObj)) {
        return $null
    }

    $totalMs = 0.0
    $okCount = 0
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $idBytes = New-Object byte[] 2

    try {
        for ($s = 0; $s -lt $Samples; $s++) {
            $client = $null
            try {
                $rng.GetBytes($idBytes)
                $txId = [uint16](([uint16]$idBytes[0] -shl 8) -bor [uint16]$idBytes[1])
                if ($txId -eq 0) { $txId = [uint16]1 }
                $query = New-DnsQueryPacket -Domain $Domain -TransactionId $txId

                $client = New-Object System.Net.Sockets.UdpClient($ipObj.AddressFamily)
                $client.Client.ReceiveTimeout = 1000
                $client.Client.SendTimeout = 1000

                $endpoint = New-Object System.Net.IPEndPoint($ipObj, 53)
                $client.Connect($endpoint)
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                [void]$client.Send($query, $query.Length)
                $remoteEp = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
                if ($ipObj.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                    $remoteEp = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::IPv6Any, 0)
                }
                $resp = $client.Receive([ref]$remoteEp)
                $sw.Stop()

                if ($resp -and $resp.Length -ge 12 -and $remoteEp.Address.Equals($ipObj) -and $remoteEp.Port -eq 53) {
                    $respId = ([uint16]$resp[0] -shl 8) -bor [uint16]$resp[1]
                    $isResponse = (($resp[2] -band 0x80) -ne 0)
                    $rcode = ($resp[3] -band 0x0F)
                    $qdCount = ([uint16]$resp[4] -shl 8) -bor [uint16]$resp[5]
                    $anCount = ([uint16]$resp[6] -shl 8) -bor [uint16]$resp[7]
                    if ($respId -eq $txId -and $isResponse -and $rcode -eq 0 -and ($qdCount -ge 1 -or $anCount -ge 1)) {
                        $totalMs += $sw.Elapsed.TotalMilliseconds
                        $okCount++
                    }
                }
            } catch {
                # Timeout ou serveur injoignable
            } finally {
                if ($null -ne $client) {
                    $client.Close()
                }
            }
        }
    } finally {
        if ($null -ne $rng) {
            $rng.Dispose()
        }
    }

    if ($okCount -eq 0) {
        return $null
    }

    return [int][math]::Round(($totalMs * 10.0) / $okCount)
}

function Get-Candidates {
    param([string]$AutoMode)
    switch ($AutoMode) {
        'perf' {
            return @(
                @{ Name = 'Cloudflare';  Group = '1.1.1.1 1.0.0.1' },
                @{ Name = 'Google';      Group = '8.8.8.8 8.8.4.4' },
                @{ Name = 'Quad9';       Group = '9.9.9.9 149.112.112.112' },
                @{ Name = 'Control D';   Group = '76.76.2.0 76.76.10.0' },
                @{ Name = 'DNS4EU';      Group = '86.54.11.100 86.54.11.200' },
                @{ Name = 'OpenDNS';     Group = '208.67.222.222 208.67.220.220' },
                @{ Name = 'AdGuard DNS'; Group = '94.140.14.14 94.140.15.15' }
            )
        }
        'ads' {
            return @(
                @{ Name = 'AdGuard DNS';   Group = '94.140.14.14 94.140.15.15' },
                @{ Name = 'Control D Ads'; Group = '76.76.2.2 76.76.10.2' },
                @{ Name = 'DNS4EU Ads';    Group = '86.54.11.13 86.54.11.213' },
                @{ Name = 'Alternate DNS'; Group = '76.76.19.19 76.223.122.150' }
            )
        }
        'sec' {
            return @(
                @{ Name = 'Cloudflare Security';   Group = '1.1.1.2 1.0.0.2' },
                @{ Name = 'Quad9';                 Group = '9.9.9.9 149.112.112.112' },
                @{ Name = 'DNS4EU Protective';     Group = '86.54.11.1 86.54.11.201' },
                @{ Name = 'Control D Malware';     Group = '76.76.2.1 76.76.10.1' },
                @{ Name = 'CleanBrowsing Security';Group = '185.228.168.9 185.228.169.9' },
                @{ Name = 'OpenDNS';               Group = '208.67.222.222 208.67.220.220' }
            )
        }
        'custom' {
            $raw = $Cfg['CUSTOM_DNS_SERVERS'].Trim()
            if ([string]::IsNullOrWhiteSpace($raw)) {
                throw "CUSTOM_DNS_SERVERS est vide pour AUTO_MODE=`"custom`" dans $ConfigFile."
            }
            $result = New-Object System.Collections.Generic.List[hashtable]
            if ($raw.Contains(';') -or $raw.Contains('|')) {
                $idx = 0
                foreach ($chunk in ($raw -split '[;|]')) {
                    $clean = $chunk.Trim()
                    if ([string]::IsNullOrEmpty($clean)) { continue }
                    $ips = @($clean -split '\s+' | Where-Object { $_ -ne '' })
                    foreach ($ip in $ips) {
                        if (-not (Test-ValidIp $ip)) {
                            throw "Adresse DNS invalide '$ip' dans CUSTOM_DNS_SERVERS ($ConfigFile)."
                        }
                    }
                    $idx++
                    $result.Add(@{ Name = "Custom #$idx"; Group = ($ips -join ' ') })
                }
            } else {
                $ips = @($raw -split '\s+' | Where-Object { $_ -ne '' })
                foreach ($ip in $ips) {
                    if (-not (Test-ValidIp $ip)) {
                        throw "Adresse DNS invalide '$ip' dans CUSTOM_DNS_SERVERS ($ConfigFile)."
                    }
                }
                $idx = 0
                for ($i = 0; $i -lt $ips.Count; $i += 2) {
                    $idx++
                    if (($i + 1) -lt $ips.Count) {
                        $result.Add(@{ Name = "Custom #$idx"; Group = "$($ips[$i]) $($ips[$i + 1])" })
                    } else {
                        $result.Add(@{ Name = "Custom #$idx"; Group = $ips[$i] })
                    }
                }
            }
            if ($result.Count -eq 0) {
                throw "Aucun groupe DNS valide dans CUSTOM_DNS_SERVERS ($ConfigFile)."
            }
            return $result.ToArray()
        }
        default {
            throw "AUTO_MODE invalide '$AutoMode' (valeurs acceptées : perf, ads, sec, custom)."
        }
    }
}

function Select-BestAutoDns {
    param(
        [string]$AutoMode,
        [string]$CurrentDns,
        [string]$Domain,
        [int]$Samples,
        [int]$MarginMs
    )
    $candidates = @(Get-Candidates -AutoMode $AutoMode)
    $marginX10  = $MarginMs * 10

    Write-Log "Mode auto   : $AutoMode ($($candidates.Count) candidat(s), domaine: $Domain, essais: $Samples)"
    Write-Log 'Benchmark DNS en cours...'

    $bestName    = $null
    $bestScore   = $null
    $bestApplied = $null
    $currMatched = $false
    $currScore   = $null

    foreach ($cand in $candidates) {
        $name      = $cand.Name
        $origGroup = $cand.Group
        $groupIps  = @($origGroup -split '\s+' | Where-Object { $_ -ne '' })

        $ipScores = @()
        $okIps    = New-Object System.Collections.Generic.List[string]
        $failIps  = New-Object System.Collections.Generic.List[string]

        foreach ($ip in $groupIps) {
            $lat = Measure-DnsLatencyX10 -ServerIp $ip -Domain $Domain -Samples $Samples
            $ipScores += $lat
            if ($null -ne $lat) {
                $okIps.Add($ip)
            } else {
                $failIps.Add($ip)
            }
        }

        if ($okIps.Count -eq 0) {
            Write-Log "  - $name ($origGroup) : ❌ injoignable"
            continue
        }

        $statusNote = ''
        if ($null -ne $ipScores[0]) {
            $groupScore = [int]$ipScores[0]
            $applied    = $origGroup
            if ($failIps.Count -gt 0) {
                $statusNote = ' (partiel : secondaire KO)'
            }
        } else {
            $groupScore = [int]($ipScores | Where-Object { $null -ne $_ } | Select-Object -First 1)
            $applied    = (@($okIps) + @($failIps)) -join ' '
            $statusNote = ' (fallback : primaire KO)'
        }

        Write-Log ("  - {0} ({1}) : {2}{3}" -f $name, $origGroup, (Format-MsX10 $groupScore), $statusNote)

        if ($CurrentDns -eq $origGroup -or $CurrentDns -eq $applied) {
            $currMatched = $true
            $currScore   = $groupScore
        }

        if ($null -eq $bestScore -or $groupScore -lt $bestScore) {
            $bestName    = $name
            $bestScore   = $groupScore
            $bestApplied = $applied
        }
    }

    if ($null -eq $bestApplied) {
        Write-Log '⚠️  Aucun serveur DNS candidat n''a répondu. Configuration actuelle conservée.'
        return $null
    }

    Write-Log ("Meilleur    : {0} ({1}) — {2}" -f $bestName, $bestApplied, (Format-MsX10 $bestScore))

    if (-not $Force -and $currMatched -and $CurrentDns -ne $bestApplied) {
        if (($bestScore + $marginX10) -gt $currScore) {
            Write-Log ("✅ Gain inférieur à la marge ({0} ms : actuel {1} vs meilleur {2}). Conservation des DNS actuels." -f $MarginMs, (Format-MsX10 $currScore), (Format-MsX10 $bestScore))
            return $CurrentDns
        }
    }

    return $bestApplied
}

# ==============================================================================
# Exécution principale
# ==============================================================================

if ($Help) {
    Show-Help
    exit 0
}

if ($ListInterfaces) {
    Show-Interfaces
    exit 0
}

if ($Status) {
    Show-Status
    exit 0
}

# Verrou fichier exclusif dans $InstallDir (empêche le squatting de mutex Global\ par un compte non privilégié)
$lockStream = $null

try {
    if (-not $DryRun -and -not $ResetDns -and (Test-IsAdmin)) {
        if (Test-Path -LiteralPath $InstallDir) {
            $lockPath = Join-Path $InstallDir 'autodns.lock'
            if ((Test-Path -LiteralPath $lockPath) -and ((Get-Item -LiteralPath $lockPath -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                throw "Refus d'utiliser '$lockPath' : lien symbolique / point d'analyse détecté."
            }
            try {
                $lockStream = [System.IO.File]::Open(
                    $lockPath,
                    [System.IO.FileMode]::OpenOrCreate,
                    [System.IO.FileAccess]::ReadWrite,
                    [System.IO.FileShare]::None
                )
            } catch [System.IO.IOException] {
                Write-Log '⏳ Une autre exécution d''AutoDNS est déjà en cours. Ignoré.'
                exit 0
            }
        }
    }

    if ($ResetDns) {
        if (Test-Path -LiteralPath $ConfigFile) {
            Load-Config -Path $ConfigFile
        }
        $adapter = Resolve-TargetAdapter -Requested $Cfg['SERVICE']
        Reset-AdapterDns -Adapter $adapter
        exit 0
    }

    Write-Log '----------------------------------------'
    Write-Log ("[{0}] Vérification DNS (Windows)" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))

    if (Test-Path -LiteralPath $ConfigFile) {
        Write-Log "Configuration : $ConfigFile"
        Load-Config -Path $ConfigFile
    } else {
        Write-Log "⚠️  Fichier de configuration introuvable ($ConfigFile). Utilisation des valeurs par défaut."
    }

    if ([string]::IsNullOrWhiteSpace($Cfg['SERVICE'])) {
        throw "SERVICE est vide dans $ConfigFile."
    }

    $mode     = $Cfg['MODE'].ToLowerInvariant()
    $autoMode = $Cfg['AUTO_MODE'].ToLowerInvariant()

    if ($mode -ne 'static' -and $mode -ne 'auto') {
        throw "MODE invalide '$mode' (valeurs acceptées : static, auto)."
    }

    $adapter    = Resolve-TargetAdapter -Requested $Cfg['SERVICE']
    $currentDns = Get-CurrentDnsString -InterfaceIndex $adapter.InterfaceIndex

    Write-Log "Interface   : '$($adapter.Name)'"
    Write-Log "Mode        : $mode"
    Write-Log "DNS Actuels : $currentDns"

    if ($mode -eq 'static') {
        $dnsList = @($Cfg['DNS_SERVERS'].Trim() -split '\s+' | Where-Object { $_ -ne '' })
        if ($dnsList.Count -eq 0) {
            throw "DNS_SERVERS est vide dans $ConfigFile."
        }
        foreach ($ip in $dnsList) {
            if (-not (Test-ValidIp $ip)) {
                throw "Adresse DNS invalide '$ip' dans $ConfigFile."
            }
        }
        $expectedDns = $dnsList -join ' '
        Write-Log "DNS Attendus: $expectedDns"
        if ($currentDns -ne $expectedDns) {
            Set-AdapterDns -Adapter $adapter -DnsList $dnsList -ExpectedDns $expectedDns
        } else {
            Write-Log '✅ Configuration déjà correcte. Aucune action.'
        }
        exit 0
    }

    # Validation mode auto
    $domain  = $Cfg['BENCHMARK_DOMAIN']
    $samples = $Cfg['BENCHMARK_SAMPLES']
    $margin  = $Cfg['AUTO_SWITCH_MARGIN_MS']
    $cool    = $Cfg['AUTO_COOLDOWN_SECONDS']

    if (-not (Test-ValidDomain $domain)) {
        throw "BENCHMARK_DOMAIN invalide '$domain'."
    }
    if (-not (Test-NonNegativeInt $samples) -or [int]$samples -lt 1) {
        throw "BENCHMARK_SAMPLES doit être un entier >= 1 (reçu : '$samples')."
    }
    if (-not (Test-NonNegativeInt $margin)) {
        throw "AUTO_SWITCH_MARGIN_MS doit être un entier >= 0 (reçu : '$margin')."
    }
    if (-not (Test-NonNegativeInt $cool)) {
        throw "AUTO_COOLDOWN_SECONDS doit être un entier >= 0 (reçu : '$cool')."
    }

    $stateSig = "$mode|$autoMode|$($Cfg['CUSTOM_DNS_SERVERS'])"
    if (Test-ShouldSkipCooldown -CurrentDns $currentDns -TargetName $adapter.Name -StateSig $stateSig -CooldownSeconds ([int]$cool)) {
        exit 0
    }

    $selected = Select-BestAutoDns -AutoMode $autoMode -CurrentDns $currentDns -Domain $domain -Samples ([int]$samples) -MarginMs ([int]$margin)
    if ($null -eq $selected) {
        exit 0
    }

    Write-Log "DNS Attendus: $selected"
    if ($currentDns -ne $selected) {
        $dnsList = @($selected -split '\s+' | Where-Object { $_ -ne '' })
        Set-AdapterDns -Adapter $adapter -DnsList $dnsList -ExpectedDns $selected
    } else {
        Write-Log '✅ Configuration déjà optimale. Aucune action.'
    }
    Write-StateFile -AppliedDns $selected -TargetName $adapter.Name -StateSig $stateSig
} catch {
    Write-Log ("❌ Erreur : {0}" -f $_.Exception.Message) -IsError
    exit 1
} finally {
    if ($null -ne $lockStream) {
        try { $lockStream.Dispose() } catch { }
    }
}
