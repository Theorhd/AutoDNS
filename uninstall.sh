#!/bin/bash

# ==============================================================================
# Script de désinstallation pour AutoDNS (macOS & Linux)
# Pour Windows, utilisez uninstall.ps1 ou double-cliquez uninstall.bat
# ==============================================================================

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info() { echo -e "${BLUE}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[ATTENTION]${NC} $1"; }
error() { echo -e "${RED}[ERREUR]${NC} $1"; }

OS_TYPE="$(uname -s)"
case "$OS_TYPE" in
    Darwin)
        PLATFORM="macos"
        TARGET_CONFIG="/etc/autodns.conf"
        LEGACY_CONFIG="/usr/local/etc/autodns.conf"
        TARGET_SCRIPT="/Library/Application Support/AutoDNS/setup_dns.sh"
        LEGACY_SCRIPT="/usr/local/bin/setup_dns.sh"
        TARGET_SHARE_DIR="/Library/Application Support/AutoDNS"
        LOG_OUT="/var/log/autodns.log"
        LOG_ERR="/var/log/autodns.err"
        RUNTIME_DIR="/var/run/autodns"
        STATE_FILE="/var/run/autodns/autodns.state"
        LOCK_DIR="/var/run/autodns/autodns.lock"
        ;;
    Linux)
        PLATFORM="linux"
        TARGET_CONFIG="/etc/autodns.conf"
        LEGACY_CONFIG=""
        TARGET_SCRIPT="/usr/local/bin/setup_dns.sh"
        LEGACY_SCRIPT=""
        TARGET_SHARE_DIR="/usr/local/share/autodns"
        LOG_OUT="/var/log/autodns.log"
        LOG_ERR="/var/log/autodns.err"
        RUNTIME_DIR="/run/autodns"
        STATE_FILE="/run/autodns.state"
        LOCK_DIR="/run/autodns.lock"
        ;;
    *)
        error "Système non supporté : $OS_TYPE"
        info "Sur Windows, utilisez uninstall.ps1 ou double-cliquez uninstall.bat."
        exit 1
        ;;
esac

TARGET_CLI="/usr/local/bin/autodns"
TARGET_PLIST="/Library/LaunchDaemons/com.autodns.watcher.plist"
PLIST_LABEL="com.autodns.watcher"

SYSTEMD_SERVICE="/etc/systemd/system/autodns.service"
SYSTEMD_TIMER="/etc/systemd/system/autodns.timer"
SYSTEMD_PATH="/etc/systemd/system/autodns.path"
NM_DISPATCHER="/etc/NetworkManager/dispatcher.d/99-autodns"
CRON_FILE="/etc/cron.d/autodns"

check_root() {
    if [ "$EUID" -ne 0 ]; then
        warn "Ce script doit être exécuté avec des privilèges administrateur (sudo)."
        info "Relance automatique avec sudo..."
        exec sudo bash "$0" "$@"
    fi
}

for arg in "$@"; do
    case "$arg" in
        --help|-h)
            echo "Usage: ./uninstall.sh [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --reset-dns, -r    Réinitialise également les serveurs DNS vers DHCP (automatique)"
            echo "  --help, -h         Affiche cette aide"
            exit 0
            ;;
    esac
done

check_root "$@"

RESET_DNS=false
for arg in "$@"; do
    case "$arg" in
        --reset-dns|-r)
            RESET_DNS=true
            ;;
    esac
done

echo "=================================================="
if [ "$PLATFORM" = "macos" ]; then
    echo "    Désinstallation d'AutoDNS sur macOS           "
else
    echo "    Désinstallation d'AutoDNS sur Linux           "
fi
echo "=================================================="

# 1. Réinitialisation optionnelle des DNS avant suppression de setup_dns.sh / autodns.conf
if [ "$RESET_DNS" = true ]; then
    if [ -x "$TARGET_SCRIPT" ]; then
        info "Réinitialisation des serveurs DNS vers DHCP..."
        AUTODNS_CONFIG="$TARGET_CONFIG" "$TARGET_SCRIPT" --reset-dns || warn "Impossible de réinitialiser les DNS automatiquement."
    else
        SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        if [ -f "$SCRIPT_DIR/setup_dns.sh" ]; then
            info "Réinitialisation des serveurs DNS vers DHCP..."
            bash "$SCRIPT_DIR/setup_dns.sh" --reset-dns || warn "Impossible de réinitialiser les DNS automatiquement."
        else
            warn "setup_dns.sh introuvable : réinitialisation DNS ignorée."
        fi
    fi
fi

# 2. Arrêt et suppression des services selon l'OS
if [ "$PLATFORM" = "macos" ]; then
    info "Vérification et déchargement du service launchd ($PLIST_LABEL)..."
    if launchctl list | grep -q "$PLIST_LABEL" 2>/dev/null || [ -f "$TARGET_PLIST" ]; then
        launchctl bootout "system/$PLIST_LABEL" 2>/dev/null || launchctl unload "$TARGET_PLIST" 2>/dev/null || true
        success "Service launchd déchargé."
    else
        info "Le service launchd n'était pas actif."
    fi

    if [ -f "$TARGET_PLIST" ]; then
        info "Suppression du fichier plist : $TARGET_PLIST"
        rm -f "$TARGET_PLIST"
        success "Fichier plist supprimé."
    fi
else
    if command -v systemctl >/dev/null 2>&1; then
        info "Désactivation des unités systemd AutoDNS..."
        systemctl disable --now autodns.timer 2>/dev/null || true
        systemctl disable --now autodns.path 2>/dev/null || true
        systemctl stop autodns.service 2>/dev/null || true
    fi

    for unit in "$SYSTEMD_SERVICE" "$SYSTEMD_TIMER" "$SYSTEMD_PATH"; do
        if [ -f "$unit" ]; then
            info "Suppression de $unit"
            rm -f "$unit"
        fi
    done

    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl daemon-reload 2>/dev/null || true
    fi

    if [ -f "$NM_DISPATCHER" ]; then
        info "Suppression du dispatcher NetworkManager : $NM_DISPATCHER"
        rm -f "$NM_DISPATCHER"
        success "Dispatcher NetworkManager supprimé."
    fi

    if [ -f "$CRON_FILE" ]; then
        info "Suppression de la tâche cron : $CRON_FILE"
        rm -f "$CRON_FILE"
        success "Tâche cron supprimée."
    fi
fi

# 3. Suppression du script exécutable et de la commande CLI
if [ -f "$TARGET_SCRIPT" ]; then
    info "Suppression du script : $TARGET_SCRIPT"
    rm -f "$TARGET_SCRIPT"
    success "Script supprimé."
else
    info "Script non présent ($TARGET_SCRIPT)."
fi

if [ -n "$LEGACY_SCRIPT" ] && [ -f "$LEGACY_SCRIPT" ]; then
    info "Suppression de l'ancien script : $LEGACY_SCRIPT"
    rm -f "$LEGACY_SCRIPT"
fi

if [ -f "$TARGET_CLI" ]; then
    info "Suppression de la commande CLI : $TARGET_CLI"
    rm -f "$TARGET_CLI"
    success "Commande CLI 'autodns' supprimée."
fi

if [ -d "$TARGET_SHARE_DIR" ]; then
    rm -rf "$TARGET_SHARE_DIR"
fi

# 4. Suppression du fichier de configuration
if [ -f "$TARGET_CONFIG" ]; then
    info "Suppression de la configuration : $TARGET_CONFIG"
    rm -f "$TARGET_CONFIG"
    success "Configuration supprimée."
else
    info "Configuration non présente ($TARGET_CONFIG)."
fi

if [ -n "$LEGACY_CONFIG" ] && [ -f "$LEGACY_CONFIG" ]; then
    info "Suppression de l'ancienne configuration : $LEGACY_CONFIG"
    rm -f "$LEGACY_CONFIG"
fi

# 5. Nettoyage des journaux et fichiers temporaires (ne jamais supprimer arbitrairement dans /tmp)
info "Nettoyage des fichiers temporaires..."
rm -rf "$LOG_OUT" "$LOG_ERR" "$STATE_FILE" "$LOCK_DIR" "$RUNTIME_DIR"
if [ "$PLATFORM" = "linux" ]; then
    rm -rf /var/lib/autodns
fi
success "Fichiers temporaires supprimés."

if [ "$RESET_DNS" = false ]; then
    info "Note : Les serveurs DNS actuellement configurés n'ont pas été modifiés."
    info "Pour rétablir les DNS automatiques (DHCP), relancez : ./uninstall.sh --reset-dns"
fi

echo "=================================================="
success "🎉 AutoDNS a été complètement désinstallé !"
echo "=================================================="
