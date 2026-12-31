#!/bin/bash

# ==============================================================================
# Script d'installation pour AutoDNS (macOS & Linux)
# Pour Windows, utilisez install.ps1 ou double-cliquez install.bat
# ==============================================================================

set -e

# Couleurs pour l'affichage
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info() { echo -e "${BLUE}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}[OK]${NC} $1"; }
warn() { echo -e "${YELLOW}[ATTENTION]${NC} $1"; }
error() { echo -e "${RED}[ERREUR]${NC} $1"; }

# Détection de l'OS
OS_TYPE="$(uname -s)"
case "$OS_TYPE" in
    Darwin)
        PLATFORM="macos"
        ROOT_GROUP="wheel"
        TARGET_BIN_DIR="/usr/local/bin"
        TARGET_DAEMON_DIR="/Library/Application Support/AutoDNS"
        TARGET_CONFIG_DIR="/etc"
        RUNTIME_DIR="/var/run/autodns"
        LOG_OUT="/var/log/autodns.log"
        LOG_ERR="/var/log/autodns.err"
        ;;
    Linux)
        PLATFORM="linux"
        ROOT_GROUP="root"
        TARGET_BIN_DIR="/usr/local/bin"
        TARGET_DAEMON_DIR="/usr/local/bin"
        TARGET_CONFIG_DIR="/etc"
        RUNTIME_DIR="/run/autodns"
        LOG_OUT="/var/log/autodns.log"
        LOG_ERR="/var/log/autodns.err"
        ;;
    *)
        error "Système non supporté : $OS_TYPE"
        info "Sur Windows, utilisez install.ps1 ou double-cliquez install.bat."
        exit 1
        ;;
esac

TARGET_SCRIPT="$TARGET_DAEMON_DIR/setup_dns.sh"
TARGET_CLI="$TARGET_BIN_DIR/autodns"
TARGET_SHARE_DIR="/usr/local/share/autodns"
TARGET_CONFIG="$TARGET_CONFIG_DIR/autodns.conf"
if [ "$PLATFORM" = "macos" ]; then
    TARGET_SHARE_DIR="$TARGET_DAEMON_DIR"
fi

# Emplacements macOS
TARGET_PLIST_DIR="/Library/LaunchDaemons"
TARGET_PLIST="$TARGET_PLIST_DIR/com.autodns.watcher.plist"
PLIST_LABEL="com.autodns.watcher"

# Emplacements Linux
SYSTEMD_SERVICE="/etc/systemd/system/autodns.service"
SYSTEMD_TIMER="/etc/systemd/system/autodns.timer"
SYSTEMD_PATH="/etc/systemd/system/autodns.path"
NM_DISPATCHER="/etc/NetworkManager/dispatcher.d/99-autodns"
CRON_FILE="/etc/cron.d/autodns"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_SCRIPT="$SCRIPT_DIR/setup_dns.sh"
SOURCE_CLI="$SCRIPT_DIR/autodns"
SOURCE_UNINSTALL="$SCRIPT_DIR/uninstall.sh"
SOURCE_CONFIG="$SCRIPT_DIR/autodns.conf"
SOURCE_PLIST="$SCRIPT_DIR/com.autodns.watcher.plist"

DO_CONFIGURE=false
DO_UNINSTALL=false
PASS_ARGS=()

show_help() {
    cat <<'EOF'
Usage: ./install.sh [OPTIONS]

Options:
  --configure, -c    Lance l'assistant de configuration interactif avant installation
  --status, -s       Affiche le statut actuel d'AutoDNS
  --uninstall, -u    Désinstalle AutoDNS (redirection vers uninstall.sh)
  --help, -h         Affiche cette aide

Exemples:
  ./install.sh                Installe avec autodns.conf actuel
  ./install.sh --configure    Configure facilement interface/mode/DNS puis installe
  ./install.sh --uninstall    Désinstalle proprement AutoDNS
EOF
}

for arg in "$@"; do
    case "$arg" in
        --configure|-c)
            DO_CONFIGURE=true
            ;;
        --uninstall|-u)
            DO_UNINSTALL=true
            ;;
        --status|-s)
            exec bash "$SOURCE_SCRIPT" --status
            ;;
        --help|-h)
            show_help
            exit 0
            ;;
        *)
            PASS_ARGS+=("$arg")
            ;;
    esac
done

check_root() {
    if [ "$EUID" -ne 0 ]; then
        warn "Ce script doit être exécuté avec des privilèges administrateur (sudo)."
        info "Relance automatique avec sudo..."
        exec sudo bash "$0" "$@"
    fi
}

get_path_owner_uid() {
    local p="$1"
    if [ "$PLATFORM" = "macos" ]; then
        stat -f '%u' "$p" 2>/dev/null
    else
        stat -c '%u' "$p" 2>/dev/null
    fi
}

get_path_perm_oct() {
    local p="$1"
    if [ "$PLATFORM" = "macos" ]; then
        stat -f '%Lp' "$p" 2>/dev/null
    else
        stat -c '%a' "$p" 2>/dev/null
    fi
}

verify_source_integrity() {
    local allowed_uid="${SUDO_UID:-$(id -u)}"
    local dir_uid dir_perm f f_uid

    if [ ! -d "$SCRIPT_DIR" ] || [ -L "$SCRIPT_DIR" ]; then
        error "Refus d'installer : le dossier source '$SCRIPT_DIR' n'est pas un répertoire valide ou est un lien symbolique."
        exit 1
    fi
    dir_uid="$(get_path_owner_uid "$SCRIPT_DIR")"
    if [ "$dir_uid" != "0" ] && [ "$dir_uid" != "$allowed_uid" ]; then
        error "Refus d'installer : '$SCRIPT_DIR' appartient à un utilisateur non fiable (UID $dir_uid)."
        exit 1
    fi
    dir_perm="$(get_path_perm_oct "$SCRIPT_DIR")"
    if [ -n "$dir_perm" ] && [ $(( (8#$dir_perm) & 2 )) -ne 0 ]; then
        error "Refus d'installer : '$SCRIPT_DIR' est modifiable par tous (mode $dir_perm)."
        exit 1
    fi

    for f in "$SOURCE_SCRIPT" "$SOURCE_CONFIG" "$SOURCE_CLI" "$SOURCE_UNINSTALL" "$SOURCE_PLIST"; do
        if [ ! -e "$f" ] && [ ! -L "$f" ]; then
            continue
        fi
        if [ -L "$f" ] || [ ! -f "$f" ]; then
            error "Refus d'installer : '$f' est un lien symbolique ou n'est pas un fichier régulier."
            exit 1
        fi
        f_uid="$(get_path_owner_uid "$f")"
        if [ "$f_uid" != "0" ] && [ "$f_uid" != "$allowed_uid" ]; then
            error "Refus d'installer : '$f' appartient à un utilisateur non fiable (UID $f_uid)."
            exit 1
        fi
    done
}

is_valid_ip_simple() {
    local ip="$1"
    local old_ifs="$IFS" octets octet rest
    if [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        IFS='.'
        octets=($ip)
        IFS="$old_ifs"
        for octet in "${octets[@]}"; do
            if [ "$((10#$octet))" -gt 255 ]; then
                return 1
            fi
        done
        return 0
    fi
    if [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] && [[ "$ip" == *:* ]] && [[ "$ip" != "::" ]] && [[ "$ip" != ":" ]] && [[ "$ip" != *:::* ]]; then
        if [[ "$ip" == :[^:]* ]] || [[ "$ip" == *[^:]: ]]; then
            return 1
        fi
        if [[ "$ip" == *::* ]]; then
            rest="${ip#*::}"
            if [[ "$rest" == *::* ]]; then
                return 1
            fi
        fi
        return 0
    fi
    return 1
}

run_config_wizard() {
    local iface_choice="auto" mode_choice="1" sub_choice="1" preset_choice="1"
    local chosen_service="auto" chosen_mode="auto" chosen_auto_mode="perf"
    local chosen_dns="1.1.1.1 1.0.0.1" chosen_custom=""
    local ip valid_ips

    echo ""
    echo "=================================================="
    echo "     Assistant de configuration AutoDNS           "
    echo "=================================================="
    echo ""

    # 1. Interface réseau
    if [ -f "$SOURCE_SCRIPT" ]; then
        echo "Interfaces détectées :"
        bash "$SOURCE_SCRIPT" --list-interfaces 2>/dev/null | sed 's/^/  /' || true
        echo ""
    fi
    read -r -p "Interface réseau cible [auto] : " iface_choice
    chosen_service="${iface_choice:-auto}"

    # 2. Mode
    echo ""
    echo "Choisissez le mode :"
    echo "  1) auto   - benchmark automatique des DNS les plus rapides (recommandé)"
    echo "  2) static - serveurs DNS fixes"
    read -r -p "Votre choix [1] : " mode_choice
    mode_choice="${mode_choice:-1}"

    if [ "$mode_choice" = "2" ] || [ "$mode_choice" = "static" ]; then
        chosen_mode="static"
        echo ""
        echo "Choisissez un fournisseur DNS :"
        echo "  1) Cloudflare          (1.1.1.1 1.0.0.1)"
        echo "  2) Cloudflare Security (1.1.1.2 1.0.0.2 - anti-malware)"
        echo "  3) Google              (8.8.8.8 8.8.4.4)"
        echo "  4) Quad9               (9.9.9.9 149.112.112.112 - sécurité)"
        echo "  5) AdGuard DNS         (94.140.14.14 94.140.15.15 - anti-pubs)"
        echo "  6) Personnalisé"
        read -r -p "Votre choix [1] : " preset_choice
        preset_choice="${preset_choice:-1}"
        case "$preset_choice" in
            1) chosen_dns="1.1.1.1 1.0.0.1" ;;
            2) chosen_dns="1.1.1.2 1.0.0.2" ;;
            3) chosen_dns="8.8.8.8 8.8.4.4" ;;
            4) chosen_dns="9.9.9.9 149.112.112.112" ;;
            5) chosen_dns="94.140.14.14 94.140.15.15" ;;
            6)
                while true; do
                    read -r -p "Entrez les IP DNS séparées par des espaces : " chosen_dns
                    valid_ips=true
                    read -r -a tmp_ips <<< "$chosen_dns"
                    if [ "${#tmp_ips[@]}" -eq 0 ]; then
                        valid_ips=false
                    else
                        for ip in "${tmp_ips[@]}"; do
                            if ! is_valid_ip_simple "$ip"; then
                                warn "Adresse IP invalide : $ip"
                                valid_ips=false
                            fi
                        done
                    fi
                    if [ "$valid_ips" = true ]; then
                        chosen_dns="${tmp_ips[*]}"
                        break
                    fi
                done
                ;;
            *) chosen_dns="1.1.1.1 1.0.0.1" ;;
        esac
    else
        chosen_mode="auto"
        echo ""
        echo "Choisissez le profil automatique :"
        echo "  1) perf   - les plus rapides (tous DNS confondus)"
        echo "  2) ads    - les plus rapides anti-publicités & trackers"
        echo "  3) sec    - les plus rapides orientés sécurité / anti-malware"
        echo "  4) custom - votre propre liste de serveurs DNS"
        read -r -p "Votre choix [1] : " sub_choice
        sub_choice="${sub_choice:-1}"
        case "$sub_choice" in
            1|perf) chosen_auto_mode="perf" ;;
            2|ads) chosen_auto_mode="ads" ;;
            3|sec) chosen_auto_mode="sec" ;;
            4|custom)
                chosen_auto_mode="custom"
                while true; do
                    read -r -p "Entrez vos DNS (séparés par des espaces, ou groupes séparés par ';') : " chosen_custom
                    if [ -n "$chosen_custom" ]; then
                        break
                    fi
                    warn "La liste ne peut pas être vide."
                done
                ;;
            *) chosen_auto_mode="perf" ;;
        esac
    fi

    if [ -L "$SOURCE_CONFIG" ]; then
        error "Refus d'écrire : '$SOURCE_CONFIG' est un lien symbolique."
        exit 1
    fi

    # Validation basique pour éviter l'injection de lignes/guillemets dans autodns.conf
    if [[ "$chosen_service" == *$'\n'* ]] || [[ "$chosen_service" == *$'\r'* ]] || [[ "$chosen_service" == *\"* ]] || [[ "$chosen_service" == *\\* ]]; then
        error "Nom d'interface invalide : '$chosen_service'."
        exit 1
    fi
    if [[ "$chosen_custom" == *$'\n'* ]] || [[ "$chosen_custom" == *$'\r'* ]] || [[ "$chosen_custom" == *\"* ]] || [[ "$chosen_custom" == *\\* ]]; then
        error "Liste CUSTOM_DNS_SERVERS invalide."
        exit 1
    fi

    local tmp_dir tmp_config
    tmp_dir="$(mktemp -d)"
    tmp_config="$tmp_dir/autodns.conf"

    cat > "$tmp_config" <<EOF
# ==============================================================================
# Configuration AutoDNS (générée par l'assistant interactif)
# ==============================================================================
# Relancez ./install.sh --configure (ou .\install.ps1 -Configure) pour modifier.
# ==============================================================================

SERVICE="$chosen_service"
MODE="$chosen_mode"
AUTO_MODE="$chosen_auto_mode"
EOF

    if [ "$chosen_mode" = "auto" ] && [ "$chosen_auto_mode" = "custom" ]; then
        printf 'CUSTOM_DNS_SERVERS="%s"\n' "$chosen_custom" >> "$tmp_config"
    else
        printf '# CUSTOM_DNS_SERVERS=""\n' >> "$tmp_config"
    fi

    cat >> "$tmp_config" <<EOF

# Options avancées du mode auto (optionnelles) :
# BENCHMARK_DOMAIN="example.com"
# BENCHMARK_SAMPLES="2"
# AUTO_SWITCH_MARGIN_MS="5"
# AUTO_COOLDOWN_SECONDS="10"

# Serveurs utilisés lorsque MODE="static" :
DNS_SERVERS="$chosen_dns"
EOF

    if [ -L "$SOURCE_CONFIG" ]; then
        rm -rf "$tmp_dir"
        error "Refus d'écrire : '$SOURCE_CONFIG' est un lien symbolique."
        exit 1
    fi
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        install -m 644 -o "$SUDO_USER" "$tmp_config" "$SOURCE_CONFIG"
    else
        install -m 644 "$tmp_config" "$SOURCE_CONFIG"
    fi
    rm -rf "$tmp_dir"
    success "Configuration enregistrée dans $SOURCE_CONFIG"
    echo ""
}

install_dig_if_missing_linux() {
    if [ "$PLATFORM" != "linux" ]; then
        return 0
    fi
    if ! grep -Eq '^[[:space:]]*MODE="?auto"?' "$SOURCE_CONFIG" 2>/dev/null; then
        return 0
    fi
    if command -v dig >/dev/null 2>&1; then
        return 0
    fi

    warn "La commande 'dig' est requise pour le mode auto mais n'est pas installée."
    local install_cmd=""
    if command -v apt-get >/dev/null 2>&1; then
        install_cmd="apt-get update && apt-get install -y dnsutils"
    elif command -v dnf >/dev/null 2>&1; then
        install_cmd="dnf install -y bind-utils"
    elif command -v pacman >/dev/null 2>&1; then
        install_cmd="pacman -S --needed --noconfirm bind"
    elif command -v zypper >/dev/null 2>&1; then
        install_cmd="zypper install -y bind-utils"
    elif command -v apk >/dev/null 2>&1; then
        install_cmd="apk add bind-tools"
    fi

    if [ -n "$install_cmd" ]; then
        if [ -t 0 ]; then
            read -r -p "Voulez-vous installer 'dig' automatiquement maintenant ? [O/n] " ans
            ans="${ans:-O}"
            if [[ "$ans" =~ ^[OoYy] ]]; then
                info "Installation de dig ($install_cmd)..."
                if sh -c "$install_cmd"; then
                    success "'dig' installé avec succès."
                    return 0
                fi
                warn "Échec de l'installation automatique de 'dig'."
            fi
        else
            info "Installez 'dig' avec : sudo $install_cmd"
        fi
    else
        info "Installez le paquet contenant 'dig' (dnsutils / bind-utils / bind)."
    fi
}

install_linux_watchers() {
    local has_systemd=false
    local has_nm_dispatcher=false

    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        has_systemd=true
    fi
    if [ -d /etc/NetworkManager/dispatcher.d ]; then
        has_nm_dispatcher=true
    fi

    # 1. Dispatcher NetworkManager (déclenchement instantané sur changement réseau)
    if [ "$has_nm_dispatcher" = true ]; then
        info "Installation du dispatcher NetworkManager ($NM_DISPATCHER)..."
        cat > "$NM_DISPATCHER" <<EOF
#!/bin/sh
# AutoDNS - Déclenché automatiquement lors des changements réseau NetworkManager
IFACE="\$1"
ACTION="\$2"

case "\$ACTION" in
    up|dhcp4-change|dhcp6-change|connectivity-change)
        ( sleep 1; AUTODNS_CONFIG="$TARGET_CONFIG" "$TARGET_SCRIPT" >> "$LOG_OUT" 2>> "$LOG_ERR" ) &
        ;;
esac
exit 0
EOF
        chown root:root "$NM_DISPATCHER"
        chmod 755 "$NM_DISPATCHER"
        success "Dispatcher NetworkManager installé."
    fi

    # 2. Unités systemd (démarrage + vérification périodique + surveillance resolv.conf si pas de NM dispatcher)
    if [ "$has_systemd" = true ]; then
        info "Installation du service systemd ($SYSTEMD_SERVICE)..."
        cat > "$SYSTEMD_SERVICE" <<EOF
[Unit]
Description=AutoDNS - Application automatique des serveurs DNS optimaux
After=network-online.target NetworkManager.service systemd-resolved.service
Wants=network-online.target

[Service]
Type=oneshot
Environment=AUTODNS_CONFIG=$TARGET_CONFIG
ExecStart=$TARGET_SCRIPT
StandardOutput=append:$LOG_OUT
StandardError=append:$LOG_ERR
EOF
        chmod 644 "$SYSTEMD_SERVICE"

        cat > "$SYSTEMD_TIMER" <<EOF
[Unit]
Description=AutoDNS - Vérification périodique des serveurs DNS

[Timer]
OnBootSec=15s
OnUnitActiveSec=5min
Unit=autodns.service

[Install]
WantedBy=timers.target
EOF
        chmod 644 "$SYSTEMD_TIMER"

        # Si pas de NetworkManager dispatcher, surveiller les changements de resolv.conf via systemd.path
        if [ "$has_nm_dispatcher" = false ]; then
            cat > "$SYSTEMD_PATH" <<EOF
[Unit]
Description=AutoDNS - Surveillance des changements réseau (resolv.conf)

[Path]
PathChanged=/etc/resolv.conf
PathChanged=/run/systemd/resolve/resolv.conf
Unit=autodns.service

[Install]
WantedBy=multi-user.target
EOF
            chmod 644 "$SYSTEMD_PATH"
        elif [ -f "$SYSTEMD_PATH" ]; then
            systemctl disable --now autodns.path 2>/dev/null || true
            rm -f "$SYSTEMD_PATH"
        fi

        systemctl daemon-reload
        systemctl enable --now autodns.timer
        if [ "$has_nm_dispatcher" = false ] && [ -f "$SYSTEMD_PATH" ]; then
            systemctl enable --now autodns.path
            success "Service systemd, timer et surveillance path activés."
        else
            success "Service systemd et timer activés."
        fi
        return 0
    fi

    # 3. Fallback sans systemd : cron (si disponible)
    if [ -d /etc/cron.d ]; then
        info "systemd non détecté : installation d'une tâche cron ($CRON_FILE)..."
        cat > "$CRON_FILE" <<EOF
# AutoDNS - Application au démarrage et vérification toutes les 5 minutes
@reboot root AUTODNS_CONFIG=$TARGET_CONFIG $TARGET_SCRIPT >> $LOG_OUT 2>> $LOG_ERR
*/5 * * * * root AUTODNS_CONFIG=$TARGET_CONFIG $TARGET_SCRIPT >> $LOG_OUT 2>> $LOG_ERR
EOF
        chown root:root "$CRON_FILE"
        chmod 644 "$CRON_FILE"
        success "Tâche cron installée."
    elif [ "$has_nm_dispatcher" = false ]; then
        warn "Aucun gestionnaire de service détecté (systemd / NetworkManager / cron)."
        info "Vous pouvez planifier '$TARGET_SCRIPT' manuellement dans votre gestionnaire d'init."
    fi
}

# ==============================================================================
# Traitement de --uninstall
# ==============================================================================

if [ "$DO_UNINSTALL" = true ]; then
    check_root "$@"
    verify_source_integrity
    if [ -f "$SCRIPT_DIR/uninstall.sh" ]; then
        exec bash "$SCRIPT_DIR/uninstall.sh" "${PASS_ARGS[@]}"
    fi
    error "uninstall.sh est introuvable dans $SCRIPT_DIR."
    exit 1
fi

# ==============================================================================
# Processus d'installation
# ==============================================================================

check_root "$@"
verify_source_integrity

if [ "$DO_CONFIGURE" = true ]; then
    run_config_wizard
elif [ ! -f "$SOURCE_CONFIG" ]; then
    if [ -t 0 ]; then
        warn "Fichier $SOURCE_CONFIG introuvable : lancement de l'assistant de configuration."
        run_config_wizard
    else
        error "Le fichier de configuration source $SOURCE_CONFIG est introuvable."
        exit 1
    fi
fi

echo "=================================================="
if [ "$PLATFORM" = "macos" ]; then
    echo "      Installation d'AutoDNS sur macOS            "
else
    echo "      Installation d'AutoDNS sur Linux            "
fi
echo "=================================================="

# 1. Vérification des fichiers sources
info "Vérification des fichiers sources..."
if [ ! -f "$SOURCE_SCRIPT" ] || [ -L "$SOURCE_SCRIPT" ]; then
    error "Le fichier source $SOURCE_SCRIPT est introuvable ou est un lien symbolique."
    exit 1
fi
if [ ! -f "$SOURCE_CONFIG" ] || [ -L "$SOURCE_CONFIG" ]; then
    error "Le fichier de configuration source $SOURCE_CONFIG est introuvable ou est un lien symbolique."
    exit 1
fi
if [ "$PLATFORM" = "macos" ] && { [ ! -f "$SOURCE_PLIST" ] || [ -L "$SOURCE_PLIST" ]; }; then
    error "Le fichier source $SOURCE_PLIST est introuvable ou est un lien symbolique."
    exit 1
fi
success "Fichiers sources validés."

# 2. Vérification de 'dig' sur Linux en mode auto
install_dig_if_missing_linux

# 3. Création des dossiers cibles (root-owned)
mkdir -p "$TARGET_BIN_DIR" "$TARGET_DAEMON_DIR" "$TARGET_CONFIG_DIR" "$TARGET_SHARE_DIR" "$RUNTIME_DIR"
chown "root:$ROOT_GROUP" "$TARGET_DAEMON_DIR" "$RUNTIME_DIR"
chmod 755 "$TARGET_DAEMON_DIR" "$RUNTIME_DIR"

# Création sécurisée des fichiers de log (refuser les liens symboliques)
for log_path in "$LOG_OUT" "$LOG_ERR"; do
    if [ -L "$log_path" ]; then
        error "Refus d'utiliser le journal '$log_path' : c'est un lien symbolique."
        exit 1
    fi
    if [ ! -e "$log_path" ]; then
        install -m 644 -o root -g "$ROOT_GROUP" /dev/null "$log_path"
    else
        chown "root:$ROOT_GROUP" "$log_path"
        chmod 644 "$log_path"
    fi
done

# 4. Copie du script et de la configuration (install remplace proprement les symlinks)
info "Installation du script dans $TARGET_SCRIPT..."
install -m 755 -o root -g "$ROOT_GROUP" "$SOURCE_SCRIPT" "$TARGET_SCRIPT"
success "Script installé."

if [ -f "$SOURCE_CLI" ] && [ ! -L "$SOURCE_CLI" ]; then
    info "Installation de la commande CLI 'autodns' dans $TARGET_CLI..."
    install -m 755 -o root -g "$ROOT_GROUP" "$SOURCE_CLI" "$TARGET_CLI"
    success "Commande CLI 'autodns' installée."
fi

if [ -f "$SOURCE_UNINSTALL" ] && [ ! -L "$SOURCE_UNINSTALL" ]; then
    install -m 755 -o root -g "$ROOT_GROUP" "$SOURCE_UNINSTALL" "$TARGET_SHARE_DIR/uninstall.sh"
fi

if [ -f "$TARGET_CONFIG" ] && ! cmp -s "$SOURCE_CONFIG" "$TARGET_CONFIG"; then
    info "Mise à jour de la configuration existante dans $TARGET_CONFIG..."
else
    info "Installation de la configuration dans $TARGET_CONFIG..."
fi
install -m 644 -o root -g "$ROOT_GROUP" "$SOURCE_CONFIG" "$TARGET_CONFIG"
success "Configuration installée."

# 5. Mise en place du service de surveillance selon l'OS
if [ "$PLATFORM" = "macos" ]; then
    # Nettoyage de l'ancien emplacement /usr/local/bin/setup_dns.sh s'il existe
    if [ -f "/usr/local/bin/setup_dns.sh" ] && [ "$SOURCE_SCRIPT" != "/usr/local/bin/setup_dns.sh" ]; then
        rm -f "/usr/local/bin/setup_dns.sh"
    fi

    if launchctl list | grep -q "$PLIST_LABEL" 2>/dev/null || [ -f "$TARGET_PLIST" ]; then
        info "Déchargement de l'ancienne configuration du daemon..."
        launchctl bootout "system/$PLIST_LABEL" 2>/dev/null || launchctl unload "$TARGET_PLIST" 2>/dev/null || true
    fi

    info "Installation du LaunchDaemon dans $TARGET_PLIST..."
    install -m 644 -o root -g wheel "$SOURCE_PLIST" "$TARGET_PLIST"
    success "LaunchDaemon installé."

    info "Chargement du service dans launchd..."
    if launchctl bootstrap system "$TARGET_PLIST" 2>/dev/null; then
        success "Service activé via launchctl (bootstrap)."
    elif launchctl load -w "$TARGET_PLIST" 2>/dev/null; then
        success "Service activé via launchctl (load)."
    else
        warn "Impossible de charger automatiquement avec launchctl. Tentative de démarrage forcé..."
        launchctl load "$TARGET_PLIST" || true
    fi
else
    install_linux_watchers
fi

# 6. Application initiale
info "Application initiale de la configuration DNS..."
AUTODNS_CONFIG="$TARGET_CONFIG" "$TARGET_SCRIPT" --force

echo "=================================================="
success "🎉 Installation d'AutoDNS terminée avec succès !"
echo "=================================================="
echo -e "Informations utiles :"
echo -e "  - Configuration     : ${YELLOW}$TARGET_CONFIG${NC}"
echo -e "  - Logs de sortie    : ${YELLOW}$LOG_OUT${NC}"
echo -e "  - Logs d'erreur     : ${YELLOW}$LOG_ERR${NC}"
echo -e "  - Commandes rapides : ${YELLOW}autodns status${NC} | ${YELLOW}autodns up${NC} | ${YELLOW}autodns down${NC}"
echo -e "                        ${YELLOW}autodns config${NC} | ${YELLOW}autodns reload${NC} | ${YELLOW}autodns mode ads${NC}"
echo -e "                        ${YELLOW}autodns logs -f${NC} | ${YELLOW}autodns test${NC} | ${YELLOW}autodns help${NC}"
echo -e "  - Désinstaller      : ${YELLOW}autodns uninstall${NC} (ou ${YELLOW}./uninstall.sh${NC})"
echo "=================================================="
