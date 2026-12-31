<#
.SYNOPSIS
    Désinstalleur AutoDNS pour Windows.
#>

[CmdletBinding()]
param(
    [Alias('r')]
    [switch]$ResetDns,

    [Alias('h')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

$InstallDir   = Join-Path $env:ProgramData 'AutoDNS'
$TargetScript = Join-Path $InstallDir 'setup_dns.ps1'
$TargetConfig = Join-Path $InstallDir 'autodns.conf'
$LocalScript  = Join-Path $PSScriptRoot 'setup_dns.ps1'
$TaskName     = 'AutoDNS Watcher'

function Write-Info    { param([string]$m) Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Write-Ok      { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Write-WarnMsg { param([string]$m) Write-Host "[ATTENTION] $m" -ForegroundColor Yellow }

if ($Help) {
    @'
Usage: .\uninstall.ps1 [OPTIONS]

Options:
  -ResetDns, -r    Réinitialise également les serveurs DNS vers DHCP (automatique)
  -Help, -h        Affiche cette aide
'@ | Write-Host
    exit 0
}

function Test-IsAdmin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($ResetDns) { $argList += '-ResetDns' }
    Write-WarnMsg "Privilèges Administrateur requis. Demande d'élévation (UAC)..."
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $proc = Start-Process -FilePath $psExe -ArgumentList $argList -WorkingDirectory $env:SystemRoot -Verb RunAs -Wait -PassThru
    exit $proc.ExitCode
}

Write-Host '=================================================='
Write-Host "    Désinstallation d'AutoDNS sur Windows         "
Write-Host '=================================================='

# 1. Réinitialisation optionnelle des DNS avant suppression
if ($ResetDns) {
    $scriptToRun = if (Test-Path -LiteralPath $TargetScript) { $TargetScript } elseif (Test-Path -LiteralPath $LocalScript) { $LocalScript } else { $null }
    if ($scriptToRun) {
        Write-Info 'Réinitialisation des serveurs DNS vers DHCP...'
        try {
            if (Test-Path -LiteralPath $TargetConfig) {
                & $scriptToRun -ConfigPath $TargetConfig -ResetDns
            } else {
                & $scriptToRun -ResetDns
            }
        } catch {
            Write-WarnMsg "Impossible de réinitialiser les DNS : $($_.Exception.Message)"
        }
    } else {
        Write-WarnMsg 'setup_dns.ps1 introuvable : réinitialisation DNS ignorée.'
    }
}

# 2. Suppression de la tâche planifiée
Write-Info "Suppression de la tâche planifiée '$TaskName'..."
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Out-Null
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Ok 'Tâche planifiée supprimée.'
} else {
    Write-Info 'La tâche planifiée n''était pas installée.'
}

# 3. Retrait de C:\ProgramData\AutoDNS du PATH système (en préservant REG_EXPAND_SZ)
$envKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
try {
    $rawMachinePath = $envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if (-not [string]::IsNullOrWhiteSpace($rawMachinePath)) {
        $pathKind = try { $envKey.GetValueKind('Path') } catch { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        $normInstall = $InstallDir.TrimEnd('\')
        $filtered = @($rawMachinePath -split ';' | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and ($_.TrimEnd('\') -ine $normInstall)
        })
        $newPath = $filtered -join ';'
        if ($newPath -ne $rawMachinePath) {
            Write-Info "Retrait de $InstallDir du PATH système..."
            $envKey.SetValue('Path', $newPath, $pathKind)
            Write-Ok 'PATH système nettoyé.'
        }
    }
} finally {
    if ($null -ne $envKey) { $envKey.Close() }
}

# 4. Suppression du dossier d'installation (si différent du dossier source courant)
if (Test-Path -LiteralPath $InstallDir) {
    $resolvedInstall = (Resolve-Path -LiteralPath $InstallDir).Path.TrimEnd('\')
    $resolvedScript  = (Resolve-Path -LiteralPath $PSScriptRoot).Path.TrimEnd('\')
    if ($resolvedInstall -ieq $resolvedScript) {
        # L'utilisateur lance uninstall.ps1 depuis C:\ProgramData\AutoDNS : supprimer les autres fichiers
        Write-Info "Nettoyage de $InstallDir..."
        Get-ChildItem -LiteralPath $InstallDir -Force | Where-Object {
            $_.Name -notin @('uninstall.ps1', 'uninstall.bat')
        } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        Write-WarnMsg "Dossier $InstallDir presque vide (supprimez uninstall.ps1/uninstall.bat manuellement après fermeture)."
    } else {
        Write-Info "Suppression de $InstallDir..."
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Ok 'Dossier AutoDNS supprimé.'
    }
} else {
    Write-Info "Dossier non présent ($InstallDir)."
}

if (-not $ResetDns) {
    Write-Info 'Note : Les serveurs DNS actuellement configurés n''ont pas été modifiés.'
    Write-Info 'Pour rétablir les DNS automatiques (DHCP), relancez : .\uninstall.ps1 -ResetDns'
}

Write-Host '=================================================='
Write-Ok "AutoDNS a été complètement désinstallé !"
Write-Host '=================================================='
