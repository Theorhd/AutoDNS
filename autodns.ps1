<#
.SYNOPSIS
    AutoDNS CLI - Interface en ligne de commande simple pour Windows.
.DESCRIPTION
    Exemples : autodns up | down | reload | config | mode ads | status | logs | test | reset
#>

$ErrorActionPreference = 'Stop'

$ScriptDir    = $PSScriptRoot
$InstallDir   = Join-Path $env:ProgramData 'AutoDNS'
$TaskName     = 'AutoDNS Watcher'
$LogOut       = Join-Path $InstallDir 'autodns.log'
$LogErr       = Join-Path $InstallDir 'autodns.err'

$TargetScript = Join-Path $InstallDir 'setup_dns.ps1'
$LocalScript  = Join-Path $ScriptDir 'setup_dns.ps1'
$EngineScript = if (Test-Path -LiteralPath $TargetScript) { $TargetScript } elseif (Test-Path -LiteralPath $LocalScript) { $LocalScript } else { $null }

$TargetConfig = Join-Path $InstallDir 'autodns.conf'
$LocalConfig  = Join-Path $ScriptDir 'autodns.conf'
$ConfigFile   = if (-not [string]::IsNullOrWhiteSpace($env:AUTODNS_CONFIG)) {
    $env:AUTODNS_CONFIG
} elseif (Test-Path -LiteralPath $TargetConfig) {
    $TargetConfig
} elseif (Test-Path -LiteralPath $LocalConfig) {
    $LocalConfig
} else {
    $TargetConfig
}

function Write-Info    { param([string]$m) Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Write-Ok      { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Write-WarnMsg { param([string]$m) Write-Host "[ATTENTION] $m" -ForegroundColor Yellow }
function Write-ErrMsg  { param([string]$m) Write-Host "[ERREUR] $m" -ForegroundColor Red }

function Test-IsAdmin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Format-ProcessArg {
    param([string]$Arg)
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return "`"$escaped`""
}

function Assert-Admin {
    param([string[]]$OriginalArgs)
    if (Test-IsAdmin) { return }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Format-ProcessArg $PSCommandPath)) + ($OriginalArgs | ForEach-Object {
        Format-ProcessArg $_
    })
    Write-WarnMsg "Privilèges Administrateur requis. Demande d'élévation (UAC)..."
    $proc = Start-Process -FilePath $psExe -ArgumentList $argList -WorkingDirectory $env:SystemRoot -Verb RunAs -Wait -PassThru
    exit $proc.ExitCode
}

function Assert-Engine {
    if (-not $EngineScript) {
        Write-ErrMsg "setup_dns.ps1 introuvable. Lancez .\install.ps1 pour installer AutoDNS."
        exit 1
    }
}

function Test-SimpleIp {
    param([string]$Ip)
    $parsed = $null
    if ([System.Net.IPAddress]::TryParse($Ip, [ref]$parsed)) {
        if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            return ($Ip -match '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$')
        }
        return $Ip.Contains(':')
    }
    return $false
}

function Get-ConfigKey {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    foreach ($raw in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $line = $raw.Trim()
        if ([string]::IsNullOrEmpty($line) -or $line.StartsWith('#')) { continue }
        $eq = $line.IndexOf('=')
        if ($eq -lt 0) { continue }
        $k = $line.Substring(0, $eq).Trim()
        if ($k -eq $Key) {
            $v = $line.Substring($eq + 1).Trim()
            if ($v.Length -ge 2 -and (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'")))) {
                $v = $v.Substring(1, $v.Length - 2)
            }
            return $v
        }
    }
    return ''
}

function Set-ConfigKey {
    param([string]$Path, [string]$Key, [string]$Value)
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        Write-ErrMsg "Refus d'écrire : '$Path' est un lien symbolique / point d'analyse."
        exit 1
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $found = $false
    if (Test-Path -LiteralPath $Path) {
        foreach ($raw in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
            $trimmed = $raw.Trim()
            $eq = $trimmed.IndexOf('=')
            if (-not $trimmed.StartsWith('#') -and $eq -gt 0 -and $trimmed.Substring(0, $eq).Trim() -eq $Key) {
                if (-not $found) {
                    $lines.Add("$Key=`"$Value`"")
                    $found = $true
                }
                continue
            }
            $lines.Add($raw)
        }
    }
    if (-not $found) {
        $lines.Add("$Key=`"$Value`"")
    }
    Set-Content -LiteralPath $Path -Value $lines -Encoding UTF8
}

function Invoke-ServiceUp {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-ErrMsg "Tâche planifiée '$TaskName' introuvable. Lancez .\install.ps1 d'abord."
        exit 1
    }
    Enable-ScheduledTask -TaskName $TaskName | Out-Null
    Write-Ok "Service AutoDNS activé ($TaskName)."
}

function Invoke-ServiceDown {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Info "Aucune tâche planifiée installée."
        return
    }
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Out-Null
    Disable-ScheduledTask -TaskName $TaskName | Out-Null
    Write-Ok "Service AutoDNS mis en pause ($TaskName)."
}

function Invoke-ConfigWizard {
    $curService  = Get-ConfigKey -Path $ConfigFile -Key 'SERVICE'; if (-not $curService) { $curService = 'auto' }
    $curMode     = Get-ConfigKey -Path $ConfigFile -Key 'MODE'; if (-not $curMode) { $curMode = 'auto' }
    $curAutoMode = Get-ConfigKey -Path $ConfigFile -Key 'AUTO_MODE'; if (-not $curAutoMode) { $curAutoMode = 'perf' }
    $curDns      = Get-ConfigKey -Path $ConfigFile -Key 'DNS_SERVERS'; if (-not $curDns) { $curDns = '1.1.1.1 1.0.0.1' }
    $curCustom   = Get-ConfigKey -Path $ConfigFile -Key 'CUSTOM_DNS_SERVERS'

    Write-Host ''
    Write-Host '=================================================='
    Write-Host '     Assistant de configuration AutoDNS           '
    Write-Host '=================================================='
    Write-Host "Fichier : $ConfigFile"
    Write-Host ''

    if ($EngineScript) {
        & $EngineScript -ListInterfaces
        Write-Host ''
    }

    $ifaceChoice = Read-Host "Interface réseau cible [$curService]"
    if ([string]::IsNullOrWhiteSpace($ifaceChoice)) { $ifaceChoice = $curService }

    $defModeNum = if ($curMode -eq 'static') { '2' } else { '1' }
    Write-Host ''
    Write-Host 'Choisissez le mode :'
    Write-Host '  1) auto   - benchmark automatique des DNS les plus rapides (recommandé)'
    Write-Host '  2) static - serveurs DNS fixes'
    $modeChoice = Read-Host "Votre choix [$defModeNum]"
    if ([string]::IsNullOrWhiteSpace($modeChoice)) { $modeChoice = $defModeNum }

    $chosenMode     = $curMode
    $chosenAutoMode = $curAutoMode
    $chosenDns      = $curDns
    $chosenCustom   = $curCustom

    if ($modeChoice -eq '2' -or $modeChoice -eq 'static') {
        $chosenMode = 'static'
        Write-Host ''
        Write-Host 'Choisissez un fournisseur DNS :'
        Write-Host '  1) Cloudflare          (1.1.1.1 1.0.0.1)'
        Write-Host '  2) Cloudflare Security (1.1.1.2 1.0.0.2 - anti-malware)'
        Write-Host '  3) Google              (8.8.8.8 8.8.4.4)'
        Write-Host '  4) Quad9               (9.9.9.9 149.112.112.112 - sécurité)'
        Write-Host '  5) AdGuard DNS         (94.140.14.14 94.140.15.15 - anti-pubs)'
        Write-Host '  6) Personnalisé'
        $preset = Read-Host 'Votre choix [1]'
        switch ($preset) {
            '2' { $chosenDns = '1.1.1.2 1.0.0.2' }
            '3' { $chosenDns = '8.8.8.8 8.8.4.4' }
            '4' { $chosenDns = '9.9.9.9 149.112.112.112' }
            '5' { $chosenDns = '94.140.14.14 94.140.15.15' }
            '6' {
                while ($true) {
                    $raw = Read-Host 'Entrez les IP DNS séparées par des espaces'
                    $ips = @($raw.Trim() -split '\s+' | Where-Object { $_ -ne '' })
                    $ok = ($ips.Count -gt 0)
                    foreach ($ip in $ips) {
                        if (-not (Test-SimpleIp $ip)) {
                            Write-WarnMsg "Adresse IP invalide : $ip"
                            $ok = $false
                        }
                    }
                    if ($ok) { $chosenDns = $ips -join ' '; break }
                }
            }
            default { $chosenDns = '1.1.1.1 1.0.0.1' }
        }
    } else {
        $chosenMode = 'auto'
        $defSub = switch ($curAutoMode) { 'ads' { '2' } 'sec' { '3' } 'custom' { '4' } default { '1' } }
        Write-Host ''
        Write-Host 'Choisissez le profil automatique :'
        Write-Host '  1) perf   - les plus rapides (tous DNS confondus)'
        Write-Host '  2) ads    - les plus rapides anti-publicités & trackers'
        Write-Host '  3) sec    - les plus rapides orientés sécurité / anti-malware'
        Write-Host '  4) custom - votre propre liste de serveurs DNS'
        $sub = Read-Host "Votre choix [$defSub]"
        if ([string]::IsNullOrWhiteSpace($sub)) { $sub = $defSub }
        switch ($sub) {
            '2'      { $chosenAutoMode = 'ads' }
            'ads'    { $chosenAutoMode = 'ads' }
            '3'      { $chosenAutoMode = 'sec' }
            'sec'    { $chosenAutoMode = 'sec' }
            '4'      { $chosenAutoMode = 'custom' }
            'custom' { $chosenAutoMode = 'custom' }
            default  { $chosenAutoMode = 'perf' }
        }
        if ($chosenAutoMode -eq 'custom') {
            while ($true) {
                $inCustom = (Read-Host "Entrez vos DNS (espaces, ou groupes séparés par ';') [$curCustom]").Trim()
                $chosenCustom = if ($inCustom) { $inCustom } else { $curCustom }
                if (-not [string]::IsNullOrWhiteSpace($chosenCustom)) { break }
                Write-WarnMsg 'La liste ne peut pas être vide.'
            }
        }
    }

    $customLine = if ($chosenMode -eq 'auto' -and $chosenAutoMode -eq 'custom') {
        "CUSTOM_DNS_SERVERS=`"$chosenCustom`""
    } elseif ($chosenCustom) {
        "# CUSTOM_DNS_SERVERS=`"$chosenCustom`""
    } else {
        '# CUSTOM_DNS_SERVERS=""'
    }

    $content = @"
# ==============================================================================
# Configuration AutoDNS
# ==============================================================================
# Utilisez 'autodns config' pour reconfigurer facilement.
# Utilisez 'autodns reload' après une édition manuelle.
# ==============================================================================

SERVICE="$ifaceChoice"
MODE="$chosenMode"
AUTO_MODE="$chosenAutoMode"
$customLine

# Options avancées du mode auto (optionnelles) :
# BENCHMARK_DOMAIN="example.com"
# BENCHMARK_SAMPLES="2"
# AUTO_SWITCH_MARGIN_MS="5"
# AUTO_COOLDOWN_SECONDS="10"

# Serveurs utilisés lorsque MODE="static" :
DNS_SERVERS="$chosenDns"
"@
    if ($ifaceChoice -match '[\r\n"\\]') {
        Write-ErrMsg "Nom d'interface invalide : '$ifaceChoice'."
        exit 1
    }
    if ($chosenCustom -match '[\r\n"\\]') {
        Write-ErrMsg 'Liste CUSTOM_DNS_SERVERS invalide.'
        exit 1
    }
    if ((Test-Path -LiteralPath $ConfigFile) -and ((Get-Item -LiteralPath $ConfigFile -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        Write-ErrMsg "Refus d'écrire : '$ConfigFile' est un lien symbolique / point d'analyse."
        exit 1
    }
    Set-Content -LiteralPath $ConfigFile -Value $content -Encoding UTF8
    Write-Ok "Configuration enregistrée dans $ConfigFile"

    if ($EngineScript) {
        $applyNow = Read-Host 'Appliquer la nouvelle configuration maintenant ? [O/n]'
        if ([string]::IsNullOrWhiteSpace($applyNow) -or $applyNow -match '^[OoYy]') {
            & $EngineScript -ConfigPath $ConfigFile -Force
        }
    }
}

function Show-Help {
    @'
Usage: autodns <commande> [options]

Commandes principales :
  up                      Active la tâche planifiée et applique les DNS
  down                    Met en pause la tâche planifiée (sans désinstaller)
  reload, restart         Recharge la config, redémarre le service et réapplique les DNS
  apply, run              Applique les DNS immédiatement (-Force par défaut, ou -DryRun)
  config, configure       Assistant interactif de configuration (--edit pour Notepad)
  mode <nom>              Change rapidement de mode : perf | ads | sec | custom | static
  status                  Affiche l'état complet d'AutoDNS et de la tâche planifiée
  test, dry-run           Simule un benchmark et affiche le meilleur DNS sans rien modifier
  logs, log               Affiche les journaux (-f pour suivre, --err pour erreurs)
  interfaces, ls          Liste les interfaces réseau Windows
  reset                   Réinitialise les serveurs DNS vers DHCP (automatique)
  uninstall               Désinstalle AutoDNS (-ResetDns pour rétablir DHCP)
  help                    Affiche cette aide

Exemples :
  autodns up              # Active la surveillance automatique et applique les DNS
  autodns down            # Met en pause AutoDNS
  autodns reload          # Recharge la configuration et force un benchmark
  autodns mode ads        # Passe en mode anti-publicités et applique immédiatement
  autodns config          # Ouvre l'assistant de configuration interactif
  autodns config --edit   # Ouvre autodns.conf dans Notepad
  autodns logs -f         # Suit l'activité en direct
  autodns test            # Teste les latences sans rien modifier
'@ | Write-Host
}

$cmd = if ($args.Count -gt 0) { $args[0].ToLowerInvariant() } else { 'help' }
$rest = if ($args.Count -gt 1) { @($args[1..($args.Count - 1)]) } else { @() }

switch ($cmd) {
    { $_ -in @('up', 'start', 'enable') } {
        Assert-Admin -OriginalArgs $args
        Assert-Engine
        Invoke-ServiceUp
        & $EngineScript -ConfigPath $ConfigFile -Force
    }
    { $_ -in @('down', 'stop', 'disable') } {
        Assert-Admin -OriginalArgs $args
        Invoke-ServiceDown
    }
    { $_ -in @('reload', 'restart') } {
        Assert-Admin -OriginalArgs $args
        Assert-Engine
        Write-Info "Rechargement d'AutoDNS..."
        Invoke-ServiceDown | Out-Null
        Invoke-ServiceUp
        & $EngineScript -ConfigPath $ConfigFile -Force
        Write-Ok 'AutoDNS rechargé avec succès.'
    }
    { $_ -in @('apply', 'run') } {
        $isDry = ($rest -contains '-DryRun' -or $rest -contains '--dry-run' -or $rest -contains '-n')
        if (-not $isDry) { Assert-Admin -OriginalArgs $args }
        Assert-Engine
        if ($isDry) {
            & $EngineScript -ConfigPath $ConfigFile -DryRun
        } else {
            & $EngineScript -ConfigPath $ConfigFile -Force
        }
    }
    { $_ -in @('test', 'dry-run') } {
        Assert-Engine
        & $EngineScript -ConfigPath $ConfigFile -DryRun
    }
    { $_ -in @('config', 'configure') } {
        if ($rest -contains '--edit' -or $rest -contains '-e') {
            Assert-Admin -OriginalArgs $args
            if ((Test-Path -LiteralPath $ConfigFile) -and ((Get-Item -LiteralPath $ConfigFile -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                Write-ErrMsg "Refus d'éditer : '$ConfigFile' est un lien symbolique / point d'analyse."
                exit 1
            }
            $notepadExe = Join-Path $env:SystemRoot 'System32\notepad.exe'
            Start-Process -FilePath $notepadExe -ArgumentList (Format-ProcessArg $ConfigFile) -WorkingDirectory $env:SystemRoot -Wait
            Write-Info 'Pour appliquer vos modifications, lancez : autodns reload'
            exit 0
        }
        Assert-Admin -OriginalArgs $args
        Invoke-ConfigWizard
    }
    'mode' {
        if ($rest.Count -eq 0) {
            $m  = Get-ConfigKey -Path $ConfigFile -Key 'MODE'
            $am = Get-ConfigKey -Path $ConfigFile -Key 'AUTO_MODE'
            Write-Host "Mode actuel : $m (profil : $am)"
            Write-Host 'Usage : autodns mode <perf|ads|sec|custom|static>'
            exit 0
        }
        $newMode = $rest[0].ToLowerInvariant()
        if ($newMode -notin @('perf', 'ads', 'sec', 'custom', 'static')) {
            Write-ErrMsg "Mode invalide : '$newMode' (valeurs : perf, ads, sec, custom, static)."
            exit 1
        }
        Assert-Admin -OriginalArgs $args
        Assert-Engine
        if ($newMode -eq 'static') {
            Set-ConfigKey -Path $ConfigFile -Key 'MODE' -Value 'static'
            Write-Ok 'Mode basculé sur : static'
        } else {
            if ($newMode -eq 'custom' -and [string]::IsNullOrWhiteSpace((Get-ConfigKey -Path $ConfigFile -Key 'CUSTOM_DNS_SERVERS'))) {
                Write-ErrMsg "CUSTOM_DNS_SERVERS est vide dans $ConfigFile."
                Write-Info "Lancez 'autodns config' pour définir vos serveurs personnalisés."
                exit 1
            }
            Set-ConfigKey -Path $ConfigFile -Key 'MODE' -Value 'auto'
            Set-ConfigKey -Path $ConfigFile -Key 'AUTO_MODE' -Value $newMode
            Write-Ok "Mode basculé sur : auto ($newMode)"
        }
        & $EngineScript -ConfigPath $ConfigFile -Force
    }
    'status' {
        Assert-Engine
        & $EngineScript -ConfigPath $ConfigFile -Status
    }
    { $_ -in @('interfaces', 'ls') } {
        Assert-Engine
        & $EngineScript -ListInterfaces
    }
    { $_ -in @('logs', 'log') } {
        $follow = ($rest -contains '-f' -or $rest -contains '--follow')
        $useErr = ($rest -contains '--err' -or $rest -contains '-e')
        $target = if ($useErr) { $LogErr } else { $LogOut }
        if (-not (Test-Path -LiteralPath $target)) {
            Write-Info "Aucun journal trouvé pour le moment ($target)."
            exit 0
        }
        if ($follow) {
            Get-Content -LiteralPath $target -Tail 50 -Wait -Encoding UTF8
        } else {
            Get-Content -LiteralPath $target -Tail 50 -Encoding UTF8
        }
    }
    'reset' {
        Assert-Admin -OriginalArgs $args
        Assert-Engine
        & $EngineScript -ConfigPath $ConfigFile -ResetDns
    }
    'uninstall' {
        $uninst = Join-Path $ScriptDir 'uninstall.ps1'
        if (-not (Test-Path -LiteralPath $uninst)) {
            $uninst = Join-Path $InstallDir 'uninstall.ps1'
        }
        if (Test-Path -LiteralPath $uninst) {
            if ($rest -contains '-ResetDns' -or $rest -contains '--reset-dns' -or $rest -contains '-r') {
                & $uninst -ResetDns
            } else {
                & $uninst
            }
        } else {
            Write-ErrMsg 'uninstall.ps1 introuvable.'
            exit 1
        }
    }
    { $_ -in @('help', '-h', '--help') } {
        Show-Help
    }
    default {
        Write-ErrMsg "Commande inconnue : '$cmd'"
        Write-Host ''
        Show-Help
        exit 1
    }
}
