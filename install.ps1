<#
.SYNOPSIS
    Installeur AutoDNS pour Windows (tâche planifiée sur changement réseau + démarrage).
#>

[CmdletBinding()]
param(
    [Alias('c')]
    [switch]$Configure,

    [Alias('s')]
    [switch]$Status,

    [Alias('u')]
    [switch]$Uninstall,

    [Alias('r')]
    [switch]$ResetDns,

    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

$ScriptDir       = $PSScriptRoot
$SourceScript    = Join-Path $ScriptDir 'setup_dns.ps1'
$SourceCliPs1    = Join-Path $ScriptDir 'autodns.ps1'
$SourceCliCmd    = Join-Path $ScriptDir 'autodns.cmd'
$SourceConfig    = Join-Path $ScriptDir 'autodns.conf'
$SourceUninstall = Join-Path $ScriptDir 'uninstall.ps1'
$SourceUninstBat = Join-Path $ScriptDir 'uninstall.bat'

$InstallDir      = Join-Path $env:ProgramData 'AutoDNS'
$TargetScript    = Join-Path $InstallDir 'setup_dns.ps1'
$TargetCliPs1    = Join-Path $InstallDir 'autodns.ps1'
$TargetCliCmd    = Join-Path $InstallDir 'autodns.cmd'
$TargetConfig    = Join-Path $InstallDir 'autodns.conf'
$TargetUninstall = Join-Path $InstallDir 'uninstall.ps1'
$TargetUninstBat = Join-Path $InstallDir 'uninstall.bat'
$LogOut          = Join-Path $InstallDir 'autodns.log'
$LogErr          = Join-Path $InstallDir 'autodns.err'
$TaskName        = 'AutoDNS Watcher'

function Write-Info    { param([string]$m) Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Write-Ok      { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Write-WarnMsg { param([string]$m) Write-Host "[ATTENTION] $m" -ForegroundColor Yellow }
function Write-ErrMsg  { param([string]$m) Write-Host "[ERREUR] $m" -ForegroundColor Red }

if ($Help) {
    @'
Usage: .\install.ps1 [OPTIONS]

Options:
  -Configure, -c   Lance l'assistant de configuration interactif avant installation
  -Status, -s      Affiche le statut actuel d'AutoDNS
  -Uninstall, -u   Désinstalle AutoDNS (redirection vers uninstall.ps1)
  -ResetDns, -r    Avec -Uninstall : réinitialise les DNS vers DHCP
  -Help, -h        Affiche cette aide
'@ | Write-Host
    exit 0
}

if ($Status) {
    & $SourceScript -Status
    exit $LASTEXITCODE
}

function Test-IsAdmin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-SelfElevated {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($Configure) { $argList += '-Configure' }
    if ($Uninstall) { $argList += '-Uninstall' }
    if ($ResetDns)  { $argList += '-ResetDns' }
    Write-WarnMsg "Privilèges Administrateur requis. Demande d'élévation (UAC)..."
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $proc = Start-Process -FilePath $psExe -ArgumentList $argList -WorkingDirectory $env:SystemRoot -Verb RunAs -Wait -PassThru
    exit $proc.ExitCode
}

if (-not (Test-IsAdmin)) {
    Invoke-SelfElevated
}

# Vérification précoce des sources et du dossier $ScriptDir (avant wizard et exécution de setup_dns.ps1)
$systemSid      = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
$adminsSid      = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
$usersSid       = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
$currentUserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User

function Assert-SafeSourcePath {
    param([string]$Path, [switch]$IsDirectory)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        Write-ErrMsg "Refus d'utiliser '$Path' : lien symbolique / point d'analyse détecté."
        exit 1
    }
    if ($IsDirectory -and -not $item.PSIsContainer) {
        Write-ErrMsg "Refus d'utiliser '$Path' : ce n'est pas un répertoire valide."
        exit 1
    }
    $ownerSid = (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier])
    if ($ownerSid -ne $systemSid -and $ownerSid -ne $adminsSid -and $ownerSid -ne $currentUserSid) {
        Write-ErrMsg "Refus d'utiliser '$Path' : propriétaire non fiable ($($ownerSid.Value))."
        exit 1
    }
}

Assert-SafeSourcePath -Path $ScriptDir -IsDirectory
foreach ($src in @($SourceScript, $SourceConfig, $SourceCliPs1, $SourceCliCmd, $SourceUninstall, $SourceUninstBat)) {
    Assert-SafeSourcePath -Path $src
}

if ($Uninstall) {
    if (Test-Path -LiteralPath $SourceUninstall) {
        $uArgs = @()
        if ($ResetDns) { $uArgs += '-ResetDns' }
        & $SourceUninstall @uArgs
        exit $LASTEXITCODE
    }
    Write-ErrMsg "uninstall.ps1 est introuvable dans $ScriptDir."
    exit 1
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

function Invoke-ConfigWizard {
    Write-Host ''
    Write-Host '=================================================='
    Write-Host '     Assistant de configuration AutoDNS           '
    Write-Host '=================================================='
    Write-Host ''

    if (Test-Path -LiteralPath $SourceScript) {
        & $SourceScript -ListInterfaces
        Write-Host ''
    }

    $ifaceChoice = Read-Host 'Interface réseau cible [auto]'
    if ([string]::IsNullOrWhiteSpace($ifaceChoice)) { $ifaceChoice = 'auto' }

    Write-Host ''
    Write-Host 'Choisissez le mode :'
    Write-Host '  1) auto   - benchmark automatique des DNS les plus rapides (recommandé)'
    Write-Host '  2) static - serveurs DNS fixes'
    $modeChoice = Read-Host 'Votre choix [1]'
    if ([string]::IsNullOrWhiteSpace($modeChoice)) { $modeChoice = '1' }

    $chosenMode     = 'auto'
    $chosenAutoMode = 'perf'
    $chosenDns      = '1.1.1.1 1.0.0.1'
    $chosenCustom   = ''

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
                    if ($ok) {
                        $chosenDns = $ips -join ' '
                        break
                    }
                }
            }
            default { $chosenDns = '1.1.1.1 1.0.0.1' }
        }
    } else {
        Write-Host ''
        Write-Host 'Choisissez le profil automatique :'
        Write-Host '  1) perf   - les plus rapides (tous DNS confondus)'
        Write-Host '  2) ads    - les plus rapides anti-publicités & trackers'
        Write-Host '  3) sec    - les plus rapides orientés sécurité / anti-malware'
        Write-Host '  4) custom - votre propre liste de serveurs DNS'
        $sub = Read-Host 'Votre choix [1]'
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
                $chosenCustom = (Read-Host "Entrez vos DNS (espaces, ou groupes séparés par ';')").Trim()
                if (-not [string]::IsNullOrWhiteSpace($chosenCustom)) { break }
                Write-WarnMsg 'La liste ne peut pas être vide.'
            }
        }
    }

    $customLine = if ($chosenMode -eq 'auto' -and $chosenAutoMode -eq 'custom') {
        "CUSTOM_DNS_SERVERS=`"$chosenCustom`""
    } else {
        '# CUSTOM_DNS_SERVERS=""'
    }

    $content = @"
# ==============================================================================
# Configuration AutoDNS (générée par l'assistant interactif)
# ==============================================================================
# Relancez .\install.ps1 -Configure (ou ./install.sh --configure) pour modifier.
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
    if ((Test-Path -LiteralPath $SourceConfig) -and ((Get-Item -LiteralPath $SourceConfig -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        Write-ErrMsg "Refus d'écrire : '$SourceConfig' est un lien symbolique / point d'analyse."
        exit 1
    }
    Set-Content -LiteralPath $SourceConfig -Value $content -Encoding UTF8
    Write-Ok "Configuration enregistrée dans $SourceConfig"
    Write-Host ''
}

if ($Configure -or -not (Test-Path -LiteralPath $SourceConfig)) {
    if (-not $Configure) {
        Write-WarnMsg "Fichier $SourceConfig introuvable : lancement de l'assistant de configuration."
    }
    Invoke-ConfigWizard
}

Write-Host '=================================================='
Write-Host "      Installation d'AutoDNS sur Windows          "
Write-Host '=================================================='

# 1. Vérification des fichiers sources
Write-Info 'Vérification des fichiers sources...'
if (-not (Test-Path -LiteralPath $SourceScript)) {
    Write-ErrMsg "Fichier introuvable : $SourceScript"
    exit 1
}
if (-not (Test-Path -LiteralPath $SourceConfig)) {
    Write-ErrMsg "Fichier introuvable : $SourceConfig"
    exit 1
}
Write-Ok 'Fichiers sources validés.'

# 2. Création du dossier système et sécurisation stricte des ACL (anti-squatting/TOCTOU %ProgramData% + SID indépendants de la langue)
if (Test-Path -LiteralPath $InstallDir) {
    $existingDir = Get-Item -LiteralPath $InstallDir -Force
    if (-not $existingDir.PSIsContainer -or ($existingDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        Write-ErrMsg "Refus d'installer : '$InstallDir' n'est pas un répertoire standard ou est un lien symbolique / jonction."
        exit 1
    }
    $existingOwnerSid = (Get-Acl -LiteralPath $InstallDir).GetOwner([System.Security.Principal.SecurityIdentifier])
    if ($existingOwnerSid -ne $systemSid -and $existingOwnerSid -ne $adminsSid) {
        Write-ErrMsg "Refus d'installer : '$InstallDir' appartient à un compte non privilégié ($($existingOwnerSid.Value)). Supprimez-le ou vérifiez-le manuellement."
        exit 1
    }
} else {
    Write-Info "Création du dossier $InstallDir..."
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
}

Write-Info "Sécurisation des permissions sur $InstallDir..."
& icacls $InstallDir /setowner '*S-1-5-32-544' /L /Q | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-ErrMsg "Échec de icacls /setowner sur $InstallDir (code $LASTEXITCODE)."
    exit 1
}
$dirAcl = New-Object System.Security.AccessControl.DirectorySecurity
$dirAcl.SetAccessRuleProtection($true, $false) # Supprime toutes les ACE héritées et explicites existantes
$inheritFlags = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
$propFlags    = [System.Security.AccessControl.PropagationFlags]::None
$dirAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, [System.Security.AccessControl.AccessControlType]::Allow)))
$dirAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminsSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, [System.Security.AccessControl.AccessControlType]::Allow)))
$dirAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid,  [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inheritFlags, $propFlags, [System.Security.AccessControl.AccessControlType]::Allow)))
Set-Acl -LiteralPath $InstallDir -AclObject $dirAcl

# Réinitialiser propriétaire et ACE de TOUS les enfants (après Set-Acl pour fermer la fenêtre TOCTOU)
& icacls $InstallDir /setowner '*S-1-5-32-544' /T /L /Q | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-ErrMsg "Échec de icacls /setowner /T sur $InstallDir (code $LASTEXITCODE)."
    exit 1
}
$postChildren = @(Get-ChildItem -LiteralPath $InstallDir -Force -Recurse -ErrorAction SilentlyContinue)
foreach ($child in $postChildren) {
    if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        Write-ErrMsg "Refus d'installer : '$($child.FullName)' est un lien symbolique / jonction."
        exit 1
    }
}
if ($postChildren.Count -gt 0) {
    & icacls (Join-Path $InstallDir '*') /reset /T /L /Q | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-ErrMsg "Échec de icacls /reset sur le contenu de $InstallDir (code $LASTEXITCODE)."
        exit 1
    }
}
Write-Ok 'Permissions appliquées (SYSTEM/Administrateurs : complet, Utilisateurs : lecture seule).'

# 3. Copie des fichiers
Write-Info "Copie des fichiers vers $InstallDir..."
foreach ($src in @($SourceScript, $SourceConfig, $SourceCliPs1, $SourceCliCmd, $SourceUninstall, $SourceUninstBat)) {
    Assert-SafeSourcePath -Path $src
}
Copy-Item -LiteralPath $SourceScript -Destination $TargetScript -Force
Copy-Item -LiteralPath $SourceConfig -Destination $TargetConfig -Force
if (Test-Path -LiteralPath $SourceCliPs1) {
    Copy-Item -LiteralPath $SourceCliPs1 -Destination $TargetCliPs1 -Force
}
if (Test-Path -LiteralPath $SourceCliCmd) {
    Copy-Item -LiteralPath $SourceCliCmd -Destination $TargetCliCmd -Force
}
if (Test-Path -LiteralPath $SourceUninstall) {
    Copy-Item -LiteralPath $SourceUninstall -Destination $TargetUninstall -Force
}
if (Test-Path -LiteralPath $SourceUninstBat) {
    Copy-Item -LiteralPath $SourceUninstBat -Destination $TargetUninstBat -Force
}
Write-Ok 'Fichiers copiés.'

# 3b. Ajout de C:\ProgramData\AutoDNS au PATH système (en préservant REG_EXPAND_SZ)
$envKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
try {
    $rawMachinePath = $envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($null -eq $rawMachinePath) { $rawMachinePath = '' }
    $pathKind = try { $envKey.GetValueKind('Path') } catch { [Microsoft.Win32.RegistryValueKind]::ExpandString }
    $pathEntries = @($rawMachinePath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $alreadyInPath = $false
    foreach ($p in $pathEntries) {
        if ($p.TrimEnd('\') -ieq $InstallDir.TrimEnd('\')) {
            $alreadyInPath = $true
            break
        }
    }
    if (-not $alreadyInPath) {
        Write-Info "Ajout de $InstallDir au PATH système..."
        $newPath = ($pathEntries + $InstallDir) -join ';'
        $envKey.SetValue('Path', $newPath, $pathKind)
        $env:Path = "$env:Path;$InstallDir"
        Write-Ok "Commande 'autodns' ajoutée au PATH (rouvrez un terminal si déjà ouvert)."
    } else {
        Write-Info "Le dossier $InstallDir est déjà dans le PATH système."
    }
} finally {
    if ($null -ne $envKey) { $envKey.Close() }
}

# 4. Création de la tâche planifiée (Démarrage + Evénement connexion réseau 10000 + fallback 5 min)
Write-Info "Configuration de la tâche planifiée '$TaskName'..."
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$taskArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$TargetScript`" -SilentLog"

$escapedPs   = [System.Security.SecurityElement]::Escape($psExe)
$escapedArgs = [System.Security.SecurityElement]::Escape($taskArgs)
$escapedDir  = [System.Security.SecurityElement]::Escape($InstallDir)
$startBound  = (Get-Date).AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ss')

$taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>AutoDNS - Applique automatiquement les serveurs DNS optimaux lors des changements réseau.</Description>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT15S</Delay>
    </BootTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Delay>PT3S</Delay>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[Provider[@Name='Microsoft-Windows-NetworkProfile'] and (EventID=10000)]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
    <TimeTrigger>
      <Repetition>
        <Interval>PT5M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>$startBound</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <ExecutionTimeLimit>PT2M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$escapedPs</Command>
      <Arguments>$escapedArgs</Arguments>
      <WorkingDirectory>$escapedDir</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -Force | Out-Null
Write-Ok "Tâche planifiée '$TaskName' créée et activée."

# 5. Exécution initiale
Write-Info 'Application initiale de la configuration DNS...'
& $TargetScript -Force

Write-Host '=================================================='
Write-Ok "Installation d'AutoDNS terminée avec succès !"
Write-Host '=================================================='
Write-Host 'Informations utiles :'
Write-Host "  - Configuration     : $TargetConfig"
Write-Host "  - Logs de sortie    : $LogOut"
Write-Host "  - Logs d'erreur     : $LogErr"
Write-Host '  - Commandes rapides : autodns status | autodns up | autodns down'
Write-Host '                        autodns config | autodns reload | autodns mode ads'
Write-Host '                        autodns logs -f | autodns test | autodns help'
Write-Host '  - Désinstaller      : autodns uninstall (ou double-clic sur uninstall.bat)'
Write-Host '=================================================='
