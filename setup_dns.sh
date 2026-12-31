#!/bin/bash

# ==============================================================================
# AutoDNS - Gestionnaire automatique de DNS (macOS & Linux)
# Pour Windows, utilisez setup_dns.ps1
# ==============================================================================

# Détection du système d'exploitation
OS_TYPE="$(uname -s)"
case "$OS_TYPE" in
    Darwin)
        PLATFORM="macos"
        ;;
    Linux)
        PLATFORM="linux"
        ;;
    *)
        echo "❌ Système non supporté par setup_dns.sh : $OS_TYPE"
        echo "ℹ️  Sur Windows, utilisez setup_dns.ps1 (ou install.ps1 / install.bat)."
        exit 1
        ;;
esac

# Valeurs par défaut (rétrocompatibilité si une clé est absente)
DEFAULT_SERVICE="auto"
DEFAULT_MODE="static"
DEFAULT_AUTO_MODE="perf"
DEFAULT_DNS_SERVERS="1.1.1.1 1.0.0.1 8.8.8.8"
DEFAULT_BENCHMARK_DOMAIN="example.com"
DEFAULT_BENCHMARK_SAMPLES="2"
DEFAULT_AUTO_SWITCH_MARGIN_MS="5"
DEFAULT_AUTO_COOLDOWN_SECONDS="10"

SERVICE="$DEFAULT_SERVICE"
MODE="$DEFAULT_MODE"
AUTO_MODE="$DEFAULT_AUTO_MODE"
DNS_SERVERS="$DEFAULT_DNS_SERVERS"
CUSTOM_DNS_SERVERS=""
BENCHMARK_DOMAIN="$DEFAULT_BENCHMARK_DOMAIN"
BENCHMARK_SAMPLES="$DEFAULT_BENCHMARK_SAMPLES"
AUTO_SWITCH_MARGIN_MS="$DEFAULT_AUTO_SWITCH_MARGIN_MS"
AUTO_COOLDOWN_SECONDS="$DEFAULT_AUTO_COOLDOWN_SECONDS"

# Emplacements système selon l'OS
if [ "$PLATFORM" = "macos" ]; then
    SYSTEM_CONFIG="/etc/autodns.conf"
    SYSTEM_CONFIG_ALT="/usr/local/etc/autodns.conf"
    RUNTIME_DIR="/var/run/autodns"
    DEFAULT_STATE_FILE="$RUNTIME_DIR/autodns.state"
    DEFAULT_LOCK_DIR="$RUNTIME_DIR/autodns.lock"
    DEFAULT_LOG_FILE="/var/log/autodns.log"
    DEFAULT_ERR_FILE="/var/log/autodns.err"
    ROOT_GROUP="wheel"
else
    SYSTEM_CONFIG="/etc/autodns.conf"
    SYSTEM_CONFIG_ALT="/usr/local/etc/autodns.conf"
    if [ -d "/run" ] && { [ -w "/run" ] || [ "$EUID" -ne 0 ]; }; then
        RUNTIME_DIR="/run/autodns"
    else
        RUNTIME_DIR="/var/lib/autodns"
    fi
    DEFAULT_STATE_FILE="$RUNTIME_DIR/autodns.state"
    DEFAULT_LOCK_DIR="$RUNTIME_DIR/autodns.lock"
    DEFAULT_LOG_FILE="/var/log/autodns.log"
    DEFAULT_ERR_FILE="/var/log/autodns.err"
    ROOT_GROUP="root"
fi

STATE_FILE="${AUTODNS_STATE_FILE:-$DEFAULT_STATE_FILE}"
LOCK_DIR="${AUTODNS_LOCK_DIR:-$DEFAULT_LOCK_DIR}"
LOCK_HELD=false

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_CONFIG="$SCRIPT_DIR/autodns.conf"

# Priorité : AUTODNS_CONFIG > config système principale > alternative > autodns.conf local
if [ -n "${AUTODNS_CONFIG:-}" ]; then
    CONFIG_FILE="$AUTODNS_CONFIG"
elif [ -f "$SYSTEM_CONFIG" ]; then
    CONFIG_FILE="$SYSTEM_CONFIG"
elif [ -f "$SYSTEM_CONFIG_ALT" ]; then
    CONFIG_FILE="$SYSTEM_CONFIG_ALT"
elif [ -f "$LOCAL_CONFIG" ]; then
    CONFIG_FILE="$LOCAL_CONFIG"
else
    CONFIG_FILE="$SYSTEM_CONFIG"
fi

# Variables d'état d'exécution
DRY_RUN=false
FORCE=false
ACTION="apply"
LINUX_BACKEND=""
TARGET_IFACE=""
TARGET_NM_CONN=""
TARGET_NM_DEV=""
RESOLV_BACKUP="/etc/resolv.conf.autodns.bak"

show_help() {
    cat <<'EOF'
Usage: setup_dns.sh [OPTIONS]

Options:
  --dry-run, -n          Teste les DNS et affiche la sélection sans modifier la configuration
  --force, -f            Force un nouveau benchmark (ignore le cooldown et la marge)
  --list-interfaces, -l  Liste les interfaces / connexions réseau détectées
  --status, -s           Affiche l'état actuel d'AutoDNS et du service
  --reset-dns, -r        Réinitialise les DNS de l'interface cible vers DHCP (automatique)
  --help, -h             Affiche cette aide
EOF
}

for arg in "$@"; do
    case "$arg" in
        --dry-run|-n)
            DRY_RUN=true
            ;;
        --force|-f)
            FORCE=true
            ;;
        --list-interfaces|-l)
            ACTION="list"
            ;;
        --status|-s)
            ACTION="status"
            ;;
        --reset-dns|-r)
            ACTION="reset"
            ;;
        --help|-h)
            show_help
            exit 0
            ;;
        *)
            echo "❌ Option inconnue : '$arg'"
            show_help
            exit 1
            ;;
    esac
done

# ==============================================================================
# Utilitaires portables (compatibles Bash 3.2 macOS et Bash Linux)
# ==============================================================================

trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

strip_quotes() {
    local value="$1"
    if [ "${#value}" -ge 2 ]; then
        if [[ "$value" == \"*\" ]] || [[ "$value" == \'*\' ]]; then
            value="${value:1:${#value}-2}"
        fi
    fi
    printf '%s' "$value"
}

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

normalize_spaces() {
    printf '%s' "$1" | tr '\r\n' '  ' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]]\{1,\}/ /g'
}

sanitize_log_text() {
    printf '%s' "$1" | tr '[:cntrl:]' '?'
}

rotate_log_if_needed() {
    local path="$1"
    local max_bytes=1048576
    local size=""
    if [ "$EUID" -ne 0 ] || [ ! -f "$path" ] || [ -L "$path" ]; then
        return 0
    fi
    if [ "$PLATFORM" = "macos" ]; then
        size="$(stat -f '%z' "$path" 2>/dev/null || printf '0')"
    else
        size="$(stat -c '%s' "$path" 2>/dev/null || printf '0')"
    fi
    if is_non_negative_int "$size" && [ "$size" -gt "$max_bytes" ]; then
        if [ -L "${path}.old" ]; then
            rm -f "${path}.old" 2>/dev/null || return 0
        fi
        cp -f "$path" "${path}.old" 2>/dev/null && : > "$path" 2>/dev/null || true
    fi
}

join_by_comma() {
    local first=true
    local item
    local out=""
    for item in "$@"; do
        if [ "$first" = true ]; then
            out="$item"
            first=false
        else
            out="${out},${item}"
        fi
    done
    printf '%s' "$out"
}

format_ms_x10() {
    local val="$1"
    local whole=$((val / 10))
    local frac=$((val % 10))
    if [ "$frac" -eq 0 ]; then
        printf '%d ms' "$whole"
    else
        printf '%d.%d ms' "$whole" "$frac"
    fi
}

is_non_negative_int() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

is_valid_domain() {
    local domain="$1"
    if [ -z "$domain" ] || [[ "$domain" == -* ]] || [[ "$domain" == *..* ]]; then
        return 1
    fi
    [[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]]
}

is_ipv4() {
    local ip="$1"
    local old_ifs="$IFS"
    local octets
    local octet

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
    return 1
}

is_ipv6() {
    local ip="$1"
    local rest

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

is_valid_ip() {
    is_ipv4 "$1" || is_ipv6 "$1"
}

run_privileged() {
    if [ "$EUID" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        echo "❌ Privilèges administrateur (root/sudo) requis pour exécuter : $*"
        return 1
    fi
}

ensure_runtime_dir() {
    local dir="$1"
    if [ -L "$dir" ]; then
        echo "❌ Erreur : le répertoire runtime '$dir' est un lien symbolique. Refus."
        return 1
    fi
    if [ "$EUID" -eq 0 ]; then
        if [ ! -d "$dir" ]; then
            mkdir -p "$dir" || return 1
        fi
        chown "root:$ROOT_GROUP" "$dir" 2>/dev/null || return 1
        chmod 755 "$dir" 2>/dev/null || return 1
        return 0
    fi
    if [ -d "$dir" ] && [ -w "$dir" ]; then
        return 0
    fi
    return 1
}

acquire_lock() {
    local existing_pid=""
    local lock_parent=""
    local effective_lock="$LOCK_DIR"

    lock_parent="$(dirname "$LOCK_DIR")"
    if ! ensure_runtime_dir "$lock_parent"; then
        if [ "$EUID" -eq 0 ]; then
            echo "❌ Erreur : impossible de sécuriser le répertoire runtime '$lock_parent'."
            return 1
        fi
        # Fallback non-root : répertoire privé par utilisateur (jamais /tmp/autodns.lock partagé)
        local user_runtime="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}/autodns-$(id -u)}"
        user_runtime="${user_runtime%/}"
        if [ -L "$user_runtime" ]; then
            return 1
        fi
        if [ ! -d "$user_runtime" ]; then
            mkdir -m 700 "$user_runtime" 2>/dev/null || return 1
        fi
        if [ -L "$user_runtime" ] || [ ! -O "$user_runtime" ]; then
            return 1
        fi
        chmod 700 "$user_runtime" 2>/dev/null || return 1
        effective_lock="$user_runtime/autodns.lock"
        LOCK_DIR="$effective_lock"
    fi

    if [ -L "$effective_lock" ]; then
        echo "❌ Erreur : le verrou '$effective_lock' est un lien symbolique. Refus."
        return 1
    fi

    if mkdir "$effective_lock" 2>/dev/null; then
        printf '%s\n' "$$" > "$effective_lock/pid" 2>/dev/null || true
        LOCK_HELD=true
        return 0
    fi

    if [ -f "$effective_lock/pid" ] && [ ! -L "$effective_lock/pid" ]; then
        existing_pid="$(cat "$effective_lock/pid" 2>/dev/null || true)"
        if is_non_negative_int "$existing_pid" && kill -0 "$existing_pid" 2>/dev/null; then
            echo "⏳ Une autre exécution d'AutoDNS (PID $existing_pid) est déjà en cours. Ignoré."
            return 1
        fi
    fi

    # Verrou obsolète (processus terminé) : nettoyage et réessai (refuser les symlinks)
    if [ -L "$effective_lock" ]; then
        return 1
    fi
    rm -rf "$effective_lock" 2>/dev/null || true
    if mkdir "$effective_lock" 2>/dev/null; then
        printf '%s\n' "$$" > "$effective_lock/pid" 2>/dev/null || true
        LOCK_HELD=true
        return 0
    fi

    return 1
}

release_lock() {
    if [ "$LOCK_HELD" = true ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        LOCK_HELD=false
    fi
}

trap release_lock EXIT

suggest_dig_install() {
    if [ "$PLATFORM" = "macos" ]; then
        echo "ℹ️  Installez 'dig' (ex: brew install bind) ou utilisez MODE=\"static\"."
        return
    fi

    if command -v apt-get >/dev/null 2>&1; then
        echo "ℹ️  Installez 'dig' avec : sudo apt-get update && sudo apt-get install -y dnsutils"
    elif command -v dnf >/dev/null 2>&1; then
        echo "ℹ️  Installez 'dig' avec : sudo dnf install -y bind-utils"
    elif command -v pacman >/dev/null 2>&1; then
        echo "ℹ️  Installez 'dig' avec : sudo pacman -S --needed bind"
    elif command -v zypper >/dev/null 2>&1; then
        echo "ℹ️  Installez 'dig' avec : sudo zypper install -y bind-utils"
    elif command -v apk >/dev/null 2>&1; then
        echo "ℹ️  Installez 'dig' avec : sudo apk add bind-tools"
    else
        echo "ℹ️  Installez le paquet contenant la commande 'dig' (dnsutils / bind-utils / bind)."
    fi
}

# ==============================================================================
# Lecture sécurisée de autodns.conf (aucun source/eval)
# ==============================================================================

load_config() {
    local file="$1"
    local line key value
    local line_num=0

    while IFS= read -r line || [ -n "$line" ]; do
        line_num=$((line_num + 1))
        line="${line%$'\r'}"
        line="$(trim "$line")"

        if [ -z "$line" ] || [[ "$line" == \#* ]]; then
            continue
        fi

        if [[ "$line" != *=* ]]; then
            echo "⚠️  Ligne ignorée ($file:$line_num) : format invalide '$line'"
            continue
        fi

        key="$(trim "${line%%=*}")"
        value="$(strip_quotes "$(trim "${line#*=}")")"

        case "$key" in
            SERVICE)
                SERVICE="$value"
                ;;
            MODE)
                MODE="$value"
                ;;
            AUTO_MODE)
                AUTO_MODE="$value"
                ;;
            DNS_SERVERS)
                DNS_SERVERS="$value"
                ;;
            CUSTOM_DNS_SERVERS)
                CUSTOM_DNS_SERVERS="$value"
                ;;
            BENCHMARK_DOMAIN)
                BENCHMARK_DOMAIN="$value"
                ;;
            BENCHMARK_SAMPLES)
                BENCHMARK_SAMPLES="$value"
                ;;
            AUTO_SWITCH_MARGIN_MS)
                AUTO_SWITCH_MARGIN_MS="$value"
                ;;
            AUTO_COOLDOWN_SECONDS)
                AUTO_COOLDOWN_SECONDS="$value"
                ;;
            *)
                echo "⚠️  Clé inconnue ignorée ($file:$line_num) : '$key'"
                ;;
        esac
    done < "$file"
}

# ==============================================================================
# Couche d'abstraction réseau (macOS + Linux)
# ==============================================================================

detect_linux_backend() {
    if [ -n "$LINUX_BACKEND" ]; then
        return 0
    fi

    if command -v nmcli >/dev/null 2>&1; then
        if nmcli -t -f RUNNING general 2>/dev/null | grep -qi '^running$'; then
            LINUX_BACKEND="nmcli"
            return 0
        fi
    fi

    if command -v resolvectl >/dev/null 2>&1 && resolvectl status >/dev/null 2>&1; then
        LINUX_BACKEND="resolvectl"
        return 0
    fi

    if command -v resolvconf >/dev/null 2>&1; then
        LINUX_BACKEND="resolvconf"
        return 0
    fi

    LINUX_BACKEND="resolv_file"
}

get_default_linux_device() {
    local dev=""
    if command -v ip >/dev/null 2>&1; then
        dev="$(ip route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}')"
        if [ -z "$dev" ]; then
            dev="$(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}')"
        fi
        if [ -z "$dev" ]; then
            dev="$(ip -o link show up 2>/dev/null | awk -F': ' '$2 != "lo" && $2 !~ /^(docker|br-|veth|virbr|tun|tap)/ { print $2; exit }')"
        fi
    fi

    if [ -z "$dev" ] && [ -r /proc/net/route ]; then
        dev="$(awk '$2 == "00000000" { print $1; exit }' /proc/net/route 2>/dev/null || true)"
    fi

    printf '%s' "$dev"
}

detect_macos_default_service() {
    local dev svc
    dev="$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }' || true)"

    if [ -n "$dev" ]; then
        svc="$(networksetup -listnetworkserviceorder 2>/dev/null | awk -v dev="$dev" '
            /^\([0-9]+\) / { s = $0; sub(/^\([0-9]+\) /, "", s) }
            /\(Hardware Port:/ && index($0, "Device: " dev ")") { print s; exit }
        ')"
        if [ -n "$svc" ]; then
            printf '%s' "$svc"
            return 0
        fi
    fi

    if networksetup -listallnetworkservices 2>/dev/null | grep -Fxq "Wi-Fi"; then
        printf '%s' "Wi-Fi"
        return 0
    fi

    svc="$(networksetup -listallnetworkservices 2>/dev/null | awk 'NR > 1 && $0 !~ /^\*/ { print; exit }')"
    printf '%s' "${svc:-Wi-Fi}"
}

resolve_target_interface() {
    local requested="$1"
    local req_lower
    local dev conn nm_dev

    req_lower="$(to_lower "$requested")"

    if [ "$PLATFORM" = "macos" ]; then
        if [ "$req_lower" = "auto" ]; then
            TARGET_IFACE="$(detect_macos_default_service)"
        else
            TARGET_IFACE="$requested"
        fi
        return 0
    fi

    detect_linux_backend

    case "$LINUX_BACKEND" in
        nmcli)
            if [ "$req_lower" = "auto" ]; then
                dev="$(get_default_linux_device)"
                if [ -n "$dev" ]; then
                    conn="$(nmcli -g GENERAL.CONNECTION device show "$dev" 2>/dev/null || true)"
                    if [ -n "$conn" ] && [ "$conn" != "--" ]; then
                        TARGET_NM_CONN="$conn"
                        TARGET_NM_DEV="$dev"
                        TARGET_IFACE="$conn ($dev)"
                        return 0
                    fi
                fi
                # Fallback : première connexion Wi-Fi ou Ethernet active
                conn="$(nmcli -t -f NAME,TYPE,STATE connection show --active 2>/dev/null | awk -F: '$3 == "activated" && ($2 == "802-11-wireless" || $2 == "802-3-ethernet") { print $1; exit }')"
                if [ -n "$conn" ]; then
                    nm_dev="$(nmcli -g GENERAL.DEVICES connection show "$conn" 2>/dev/null | head -n 1 || true)"
                    TARGET_NM_CONN="$conn"
                    TARGET_NM_DEV="$nm_dev"
                    if [ -n "$nm_dev" ]; then
                        TARGET_IFACE="$conn ($nm_dev)"
                    else
                        TARGET_IFACE="$conn"
                    fi
                    return 0
                fi
                echo "❌ Erreur : aucune connexion NetworkManager active détectée."
                return 1
            else
                # L'utilisateur peut avoir indiqué un nom de périphérique (ex: wlan0) OU un nom de connexion NM
                conn="$(nmcli -g GENERAL.CONNECTION device show "$requested" 2>/dev/null || true)"
                if [ -n "$conn" ] && [ "$conn" != "--" ]; then
                    TARGET_NM_CONN="$conn"
                    TARGET_NM_DEV="$requested"
                    TARGET_IFACE="$conn ($requested)"
                    return 0
                fi
                if nmcli connection show id "$requested" >/dev/null 2>&1; then
                    nm_dev="$(nmcli -g GENERAL.DEVICES connection show id "$requested" 2>/dev/null | head -n 1 || true)"
                    TARGET_NM_CONN="$requested"
                    TARGET_NM_DEV="$nm_dev"
                    if [ -n "$nm_dev" ]; then
                        TARGET_IFACE="$requested ($nm_dev)"
                    else
                        TARGET_IFACE="$requested"
                    fi
                    return 0
                fi
                echo "❌ Erreur : interface ou connexion NetworkManager '$requested' introuvable."
                echo "ℹ️  Utilisez './setup_dns.sh --list-interfaces' pour afficher les valeurs valides."
                return 1
            fi
            ;;
        resolvectl)
            if [ "$req_lower" = "auto" ]; then
                dev="$(get_default_linux_device)"
                if [ -z "$dev" ]; then
                    dev="$(resolvectl status 2>/dev/null | awk '/^Link [0-9]+ \(/ { sub(/.*\(/, ""); sub(/\).*/, ""); print; exit }')"
                fi
                if [ -z "$dev" ]; then
                    echo "❌ Erreur : aucune interface réseau active détectée pour systemd-resolved."
                    return 1
                fi
                TARGET_IFACE="$dev"
            else
                TARGET_IFACE="$requested"
            fi
            return 0
            ;;
        resolvconf|resolv_file)
            if [ "$req_lower" = "auto" ]; then
                dev="$(get_default_linux_device)"
                TARGET_IFACE="${dev:-default}"
            else
                TARGET_IFACE="$requested"
            fi
            return 0
            ;;
    esac
}

list_interfaces() {
    if [ "$PLATFORM" = "macos" ]; then
        echo "Système : macOS (networksetup)"
        echo "Interface par défaut détectée : $(detect_macos_default_service)"
        echo ""
        echo "Services réseau disponibles :"
        networksetup -listallnetworkservices 2>/dev/null | awk 'NR > 1 && $0 !~ /^\*/ { print "  - " $0 }'
        return 0
    fi

    detect_linux_backend
    echo "Système : Linux (backend : $LINUX_BACKEND)"
    echo "Interface par défaut détectée : $(get_default_linux_device)"
    echo ""

    case "$LINUX_BACKEND" in
        nmcli)
            echo "Connexions NetworkManager actives (DEVICE | CONNEXION) :"
            nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | awk -F: '$3 == "connected" && $2 != "loopback" { print "  - " $1 " | " $4 " (" $2 ")" }'
            echo ""
            echo "Toutes les connexions NetworkManager enregistrées :"
            nmcli -t -f NAME,TYPE connection show 2>/dev/null | awk -F: '$2 != "loopback" { print "  - " $1 " (" $2 ")" }'
            ;;
        resolvectl)
            echo "Interfaces gérées par systemd-resolved :"
            resolvectl status 2>/dev/null | awk '/^Link [0-9]+ \(/ { print "  - " $0 }'
            ;;
        *)
            echo "Interfaces réseau disponibles :"
            if command -v ip >/dev/null 2>&1; then
                ip -o link show 2>/dev/null | awk -F': ' '$2 != "lo" { print "  - " $2 }'
            else
                ls /sys/class/net 2>/dev/null | grep -v '^lo$' | sed 's/^/  - /'
            fi
            ;;
    esac
}

get_current_dns() {
    local raw="" v4="" v6="" v4_ign="" v6_ign=""

    if [ "$PLATFORM" = "macos" ]; then
        raw="$(networksetup -getdnsservers "$TARGET_IFACE" 2>&1)"
        normalize_spaces "$raw"
        return 0
    fi

    case "$LINUX_BACKEND" in
        nmcli)
            v4="$(nmcli -g ipv4.dns connection show id "$TARGET_NM_CONN" 2>/dev/null | tr ',|' '  ' || true)"
            v6="$(nmcli -g ipv6.dns connection show id "$TARGET_NM_CONN" 2>/dev/null | tr ',|' '  ' || true)"
            v4_ign="$(nmcli -g ipv4.ignore-auto-dns connection show id "$TARGET_NM_CONN" 2>/dev/null || true)"
            v6_ign="$(nmcli -g ipv6.ignore-auto-dns connection show id "$TARGET_NM_CONN" 2>/dev/null || true)"

            raw=""
            if [ -n "$(trim "$v4")" ] && [ "$v4_ign" = "yes" ]; then
                raw="$v4"
            fi
            if [ -n "$(trim "$v6")" ] && [ "$v6_ign" = "yes" ]; then
                raw="$raw $v6"
            fi
            raw="$(normalize_spaces "$raw")"
            if [ -z "$raw" ]; then
                # Afficher les DNS effectifs (DHCP) tout en précisant qu'ils ne sont pas statiques
                local eff=""
                if [ -n "$TARGET_NM_DEV" ]; then
                    eff="$(nmcli -g IP4.DNS,IP6.DNS device show "$TARGET_NM_DEV" 2>/dev/null | tr '|,' '  ' || true)"
                    eff="$(normalize_spaces "$eff")"
                fi
                if [ -n "$eff" ]; then
                    printf 'DHCP (%s)' "$eff"
                else
                    printf 'DHCP (aucun DNS statique)'
                fi
                return 0
            fi
            printf '%s' "$raw"
            ;;
        resolvectl)
            raw="$(resolvectl dns "$TARGET_IFACE" 2>/dev/null | sed -e 's/^[^:]*:[[:space:]]*//' || true)"
            raw="$(normalize_spaces "$raw")"
            printf '%s' "${raw:-DHCP (aucun DNS explicite)}"
            ;;
        resolvconf|resolv_file)
            if [ -r /etc/resolv.conf ]; then
                raw="$(awk '/^nameserver[[:space:]]+/ { print $2 }' /etc/resolv.conf 2>/dev/null || true)"
                raw="$(normalize_spaces "$raw")"
            fi
            printf '%s' "${raw:-aucun}"
            ;;
    esac
}

apply_dns_list() {
    local expected_dns="$1"
    shift
    local dns_list=("$@")
    local ipv4_list=()
    local ipv6_list=()
    local ip nm_args=() v4_method="" v6_method="" tmp_file=""

    if [ "$DRY_RUN" = true ]; then
        echo "ℹ️  Mode simulation (--dry-run) : mise à jour vers '$expected_dns' non appliquée."
        return 0
    fi

    echo "Mise à jour DNS vers : $expected_dns..."

    if [ "$PLATFORM" = "macos" ]; then
        if run_privileged networksetup -setdnsservers "$TARGET_IFACE" "${dns_list[@]}"; then
            echo "✅ Configuration DNS appliquée avec succès."
            return 0
        else
            echo "❌ Erreur lors de la configuration macOS."
            exit 1
        fi
    fi

    case "$LINUX_BACKEND" in
        nmcli)
            for ip in "${dns_list[@]}"; do
                if is_ipv4 "$ip"; then
                    ipv4_list+=("$ip")
                elif is_ipv6 "$ip"; then
                    ipv6_list+=("$ip")
                fi
            done

            v4_method="$(nmcli -g ipv4.method connection show id "$TARGET_NM_CONN" 2>/dev/null || true)"
            v6_method="$(nmcli -g ipv6.method connection show id "$TARGET_NM_CONN" 2>/dev/null || true)"

            if [ "${#ipv4_list[@]}" -gt 0 ]; then
                nm_args+=(ipv4.dns "$(join_by_comma "${ipv4_list[@]}")" ipv4.ignore-auto-dns yes)
            elif [ "$v4_method" != "disabled" ]; then
                nm_args+=(ipv4.dns "" ipv4.ignore-auto-dns no)
            fi

            if [ "${#ipv6_list[@]}" -gt 0 ]; then
                nm_args+=(ipv6.dns "$(join_by_comma "${ipv6_list[@]}")" ipv6.ignore-auto-dns yes)
            elif [ "$v6_method" != "disabled" ] && [ "$v6_method" != "ignore" ]; then
                nm_args+=(ipv6.dns "" ipv6.ignore-auto-dns no)
            fi

            if ! run_privileged nmcli connection modify id "$TARGET_NM_CONN" "${nm_args[@]}"; then
                echo "❌ Erreur lors de la modification de la connexion NetworkManager '$TARGET_NM_CONN'."
                exit 1
            fi

            if [ -n "$TARGET_NM_DEV" ]; then
                if ! run_privileged nmcli device reapply "$TARGET_NM_DEV" >/dev/null 2>&1; then
                    run_privileged nmcli connection up id "$TARGET_NM_CONN" >/dev/null 2>&1 || true
                fi
            else
                run_privileged nmcli connection up id "$TARGET_NM_CONN" >/dev/null 2>&1 || true
            fi

            if command -v resolvectl >/dev/null 2>&1; then
                run_privileged resolvectl flush-caches >/dev/null 2>&1 || true
            fi
            echo "✅ Configuration DNS appliquée avec succès (NetworkManager)."
            ;;
        resolvectl)
            if run_privileged resolvectl dns "$TARGET_IFACE" "${dns_list[@]}"; then
                run_privileged resolvectl flush-caches >/dev/null 2>&1 || true
                echo "✅ Configuration DNS appliquée avec succès (systemd-resolved)."
            else
                echo "❌ Erreur lors de la configuration via resolvectl."
                exit 1
            fi
            ;;
        resolvconf)
            if {
                echo "# Généré par AutoDNS"
                for ip in "${dns_list[@]}"; do
                    echo "nameserver $ip"
                done
            } | run_privileged resolvconf -a "${TARGET_IFACE}.autodns"; then
                echo "✅ Configuration DNS appliquée avec succès (resolvconf)."
            else
                echo "❌ Erreur lors de la configuration via resolvconf."
                exit 1
            fi
            ;;
        resolv_file)
            if [ -L /etc/resolv.conf ]; then
                echo "⚠️  /etc/resolv.conf est un lien symbolique ($(readlink -f /etc/resolv.conf 2>/dev/null || true)). Impossible d'écrire en toute sécurité."
                exit 1
            fi
            if [ -f /etc/resolv.conf ] && [ ! -f "$RESOLV_BACKUP" ]; then
                run_privileged cp -p /etc/resolv.conf "$RESOLV_BACKUP" 2>/dev/null || true
            fi
            tmp_file="$(run_privileged mktemp /etc/.resolv.conf.autodns.XXXXXX)"
            if {
                echo "# Généré par AutoDNS"
                for ip in "${dns_list[@]}"; do
                    echo "nameserver $ip"
                done
            } | run_privileged tee "$tmp_file" >/dev/null && run_privileged chmod 644 "$tmp_file" && run_privileged mv -f "$tmp_file" /etc/resolv.conf; then
                echo "✅ Configuration DNS appliquée avec succès (/etc/resolv.conf)."
            else
                run_privileged rm -f "$tmp_file" >/dev/null 2>&1 || true
                echo "❌ Erreur lors de la mise à jour de /etc/resolv.conf."
                exit 1
            fi
            ;;
    esac
}

reset_dns_to_dhcp() {
    local v4_method="" v6_method="" nm_args=()

    if [ "$PLATFORM" = "macos" ]; then
        if run_privileged networksetup -setdnsservers "$TARGET_IFACE" empty; then
            echo "✅ Serveurs DNS réinitialisés (DHCP) sur '$TARGET_IFACE'."
            return 0
        fi
        echo "❌ Impossible de réinitialiser les DNS pour '$TARGET_IFACE'."
        return 1
    fi

    case "$LINUX_BACKEND" in
        nmcli)
            v4_method="$(nmcli -g ipv4.method connection show id "$TARGET_NM_CONN" 2>/dev/null || true)"
            v6_method="$(nmcli -g ipv6.method connection show id "$TARGET_NM_CONN" 2>/dev/null || true)"
            if [ "$v4_method" != "disabled" ]; then
                nm_args+=(ipv4.dns "" ipv4.ignore-auto-dns no)
            fi
            if [ "$v6_method" != "disabled" ] && [ "$v6_method" != "ignore" ]; then
                nm_args+=(ipv6.dns "" ipv6.ignore-auto-dns no)
            fi
            if [ "${#nm_args[@]}" -gt 0 ] && run_privileged nmcli connection modify id "$TARGET_NM_CONN" "${nm_args[@]}"; then
                if [ -n "$TARGET_NM_DEV" ]; then
                    run_privileged nmcli device reapply "$TARGET_NM_DEV" >/dev/null 2>&1 || run_privileged nmcli connection up id "$TARGET_NM_CONN" >/dev/null 2>&1 || true
                fi
                echo "✅ Serveurs DNS réinitialisés (DHCP) sur '$TARGET_NM_CONN'."
                return 0
            fi
            echo "❌ Impossible de réinitialiser les DNS pour '$TARGET_NM_CONN'."
            return 1
            ;;
        resolvectl)
            if run_privileged resolvectl revert "$TARGET_IFACE"; then
                run_privileged resolvectl flush-caches >/dev/null 2>&1 || true
                echo "✅ Serveurs DNS réinitialisés (DHCP) sur '$TARGET_IFACE'."
                return 0
            fi
            echo "❌ Impossible de réinitialiser les DNS via resolvectl."
            return 1
            ;;
        resolvconf)
            if run_privileged resolvconf -d "${TARGET_IFACE}.autodns" 2>/dev/null; then
                echo "✅ Serveurs DNS réinitialisés (resolvconf)."
                return 0
            fi
            echo "⚠️  Aucune entrée AutoDNS trouvée dans resolvconf."
            return 0
            ;;
        resolv_file)
            if [ -f "$RESOLV_BACKUP" ]; then
                run_privileged cp -f "$RESOLV_BACKUP" /etc/resolv.conf && run_privileged rm -f "$RESOLV_BACKUP"
                echo "✅ /etc/resolv.conf restauré depuis la sauvegarde."
                return 0
            fi
            echo "ℹ️  Aucune sauvegarde $RESOLV_BACKUP à restaurer."
            return 0
            ;;
    esac
}

show_status() {
    local current_dns=""
    echo "=================================================="
    echo "              Statut d'AutoDNS                    "
    echo "=================================================="
    echo "Système       : $PLATFORM ($OS_TYPE)"
    if [ "$PLATFORM" = "linux" ]; then
        detect_linux_backend
        echo "Backend DNS   : $LINUX_BACKEND"
    else
        echo "Backend DNS   : networksetup"
    fi
    echo "Configuration : $CONFIG_FILE"
    if [ -f "$CONFIG_FILE" ]; then
        load_config "$CONFIG_FILE"
    else
        echo "⚠️  Fichier introuvable (valeurs par défaut utilisées)."
    fi
    MODE="$(to_lower "$MODE")"
    AUTO_MODE="$(to_lower "$AUTO_MODE")"

    if resolve_target_interface "$SERVICE"; then
        current_dns="$(get_current_dns)"
        echo "Interface cfg : $(sanitize_log_text "$SERVICE")"
        echo "Interface act : $(sanitize_log_text "$TARGET_IFACE")"
        echo "Mode          : $MODE$( [ "$MODE" = "auto" ] && printf ' (%s)' "$AUTO_MODE" )"
        echo "DNS Actuels   : $(sanitize_log_text "$current_dns")"
    else
        echo "Interface cfg : $(sanitize_log_text "$SERVICE") (introuvable)"
    fi

    if [ -f "$STATE_FILE" ]; then
        local last_ts="" last_dns=""
        {
            IFS= read -r last_ts
            IFS= read -r last_dns
        } < "$STATE_FILE" 2>/dev/null || true
        if is_non_negative_int "$last_ts"; then
            local now age
            now="$(date +%s)"
            age=$((now - last_ts))
            echo "Dernier run   : il y a ${age}s ($last_dns)"
        fi
    fi

    echo "Logs          : $DEFAULT_LOG_FILE (err: $DEFAULT_ERR_FILE)"
    if [ "$PLATFORM" = "macos" ]; then
        if launchctl list 2>/dev/null | grep -q "com.autodns.watcher"; then
            echo "Service       : actif (launchd: com.autodns.watcher)"
        else
            echo "Service       : inactif ou non chargé (vérifiez avec sudo launchctl list)"
        fi
    else
        if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
            local timer_state="inactif"
            if systemctl is-active --quiet autodns.timer 2>/dev/null; then
                timer_state="actif"
            fi
            echo "Service       : systemd timer ($timer_state)"
        fi
        if [ -x /etc/NetworkManager/dispatcher.d/99-autodns ]; then
            echo "Dispatcher NM : installé (/etc/NetworkManager/dispatcher.d/99-autodns)"
        fi
        if [ -f /etc/cron.d/autodns ]; then
            echo "Cron          : installé (/etc/cron.d/autodns)"
        fi
    fi
    echo "=================================================="
}

# ==============================================================================
# Cooldown, candidats & benchmark DNS
# ==============================================================================

should_skip_cooldown() {
    local current_dns="$1"
    local state_sig="$2"
    local now last_ts last_dns last_service last_sig

    if [ "$FORCE" = true ] || [ "$DRY_RUN" = true ]; then
        return 1
    fi
    if [ "$AUTO_COOLDOWN_SECONDS" -eq 0 ]; then
        return 1
    fi
    if [ ! -f "$STATE_FILE" ] || [ -L "$STATE_FILE" ]; then
        return 1
    fi

    {
        IFS= read -r last_ts
        IFS= read -r last_dns
        IFS= read -r last_service
        IFS= read -r last_sig
    } < "$STATE_FILE" 2>/dev/null || return 1

    if ! is_non_negative_int "$last_ts"; then
        return 1
    fi

    now="$(date +%s)"
    if [ "$now" -ge "$last_ts" ] && [ $((now - last_ts)) -lt "$AUTO_COOLDOWN_SECONDS" ]; then
        if [ "$last_dns" = "$(sanitize_log_text "$current_dns")" ] && [ "$last_service" = "$(sanitize_log_text "$TARGET_IFACE")" ] && [ "$last_sig" = "$(sanitize_log_text "$state_sig")" ]; then
            echo "⏳ Cooldown actif ($((now - last_ts))s / ${AUTO_COOLDOWN_SECONDS}s) et DNS déjà appliqués. Aucune action."
            return 0
        fi
    fi

    return 1
}

write_state() {
    local applied_dns="$1"
    local state_sig="$2"
    local now state_parent tmp_state

    if [ "$DRY_RUN" = true ]; then
        return 0
    fi

    state_parent="$(dirname "$STATE_FILE")"
    if ! ensure_runtime_dir "$state_parent"; then
        return 0
    fi
    if [ -L "$STATE_FILE" ]; then
        return 0
    fi

    now="$(date +%s)"
    tmp_state="$(mktemp "$state_parent/.autodns.state.XXXXXX" 2>/dev/null)" || return 0
    if {
        printf '%s\n' "$now"
        printf '%s\n' "$(sanitize_log_text "$applied_dns")"
        printf '%s\n' "$(sanitize_log_text "$TARGET_IFACE")"
        printf '%s\n' "$(sanitize_log_text "$state_sig")"
    } > "$tmp_state" 2>/dev/null; then
        chmod 644 "$tmp_state" 2>/dev/null || true
        if [ "$EUID" -eq 0 ]; then
            chown "root:$ROOT_GROUP" "$tmp_state" 2>/dev/null || true
        fi
        mv -f "$tmp_state" "$STATE_FILE" 2>/dev/null || rm -f "$tmp_state" 2>/dev/null || true
    else
        rm -f "$tmp_state" 2>/dev/null || true
    fi
}

build_candidates() {
    local mode="$1"
    local group_idx=0
    local raw_group cleaned_group
    local ip
    local group_ips=()
    local custom_ips=()
    local i=0
    local next_i=0

    CANDIDATE_NAMES=()
    CANDIDATE_GROUPS=()

    case "$mode" in
        perf)
            CANDIDATE_NAMES=("Cloudflare" "Google" "Quad9" "Control D" "DNS4EU" "OpenDNS" "AdGuard DNS")
            CANDIDATE_GROUPS=(
                "1.1.1.1 1.0.0.1"
                "8.8.8.8 8.8.4.4"
                "9.9.9.9 149.112.112.112"
                "76.76.2.0 76.76.10.0"
                "86.54.11.100 86.54.11.200"
                "208.67.222.222 208.67.220.220"
                "94.140.14.14 94.140.15.15"
            )
            ;;
        ads)
            CANDIDATE_NAMES=("AdGuard DNS" "Control D Ads" "DNS4EU Ads" "Alternate DNS")
            CANDIDATE_GROUPS=(
                "94.140.14.14 94.140.15.15"
                "76.76.2.2 76.76.10.2"
                "86.54.11.13 86.54.11.213"
                "76.76.19.19 76.223.122.150"
            )
            ;;
        sec)
            CANDIDATE_NAMES=("Cloudflare Security" "Quad9" "DNS4EU Protective" "Control D Malware" "CleanBrowsing Security" "OpenDNS")
            CANDIDATE_GROUPS=(
                "1.1.1.2 1.0.0.2"
                "9.9.9.9 149.112.112.112"
                "86.54.11.1 86.54.11.201"
                "76.76.2.1 76.76.10.1"
                "185.228.168.9 185.228.169.9"
                "208.67.222.222 208.67.220.220"
            )
            ;;
        custom)
            if [ -z "$(trim "$CUSTOM_DNS_SERVERS")" ]; then
                echo "❌ Erreur : CUSTOM_DNS_SERVERS est vide pour AUTO_MODE=\"custom\" dans $CONFIG_FILE."
                exit 1
            fi

            if [[ "$CUSTOM_DNS_SERVERS" == *";"* ]] || [[ "$CUSTOM_DNS_SERVERS" == *"|"* ]]; then
                while IFS= read -r raw_group; do
                    cleaned_group="$(trim "$raw_group")"
                    if [ -z "$cleaned_group" ]; then
                        continue
                    fi
                    read -r -a group_ips <<< "$cleaned_group"
                    for ip in "${group_ips[@]}"; do
                        if ! is_valid_ip "$ip"; then
                            echo "❌ Erreur : adresse DNS invalide '$ip' dans CUSTOM_DNS_SERVERS ($CONFIG_FILE)."
                            exit 1
                        fi
                    done
                    group_idx=$((group_idx + 1))
                    CANDIDATE_NAMES+=("Custom #$group_idx")
                    CANDIDATE_GROUPS+=("${group_ips[*]}")
                done < <(printf '%s\n' "$CUSTOM_DNS_SERVERS" | tr ';|' '\n\n')
            else
                read -r -a custom_ips <<< "$CUSTOM_DNS_SERVERS"
                for ip in "${custom_ips[@]}"; do
                    if ! is_valid_ip "$ip"; then
                        echo "❌ Erreur : adresse DNS invalide '$ip' dans CUSTOM_DNS_SERVERS ($CONFIG_FILE)."
                        exit 1
                    fi
                done
                while [ "$i" -lt "${#custom_ips[@]}" ]; do
                    next_i=$((i + 1))
                    group_idx=$((group_idx + 1))
                    CANDIDATE_NAMES+=("Custom #$group_idx")
                    if [ "$next_i" -lt "${#custom_ips[@]}" ]; then
                        CANDIDATE_GROUPS+=("${custom_ips[$i]} ${custom_ips[$next_i]}")
                    else
                        CANDIDATE_GROUPS+=("${custom_ips[$i]}")
                    fi
                    i=$((i + 2))
                done
            fi

            if [ "${#CANDIDATE_GROUPS[@]}" -eq 0 ]; then
                echo "❌ Erreur : aucun groupe DNS valide dans CUSTOM_DNS_SERVERS ($CONFIG_FILE)."
                exit 1
            fi
            ;;
        *)
            echo "❌ Erreur : AUTO_MODE invalide '$mode' (valeurs acceptées : perf, ads, sec, custom)."
            exit 1
            ;;
    esac
}

measure_ip_latency_x10() {
    local ip="$1"
    local total=0
    local ok_count=0
    local s=0
    local output qt

    while [ "$s" -lt "$BENCHMARK_SAMPLES" ]; do
        output="$(dig +tries=1 +time=1 +noall +answer +comments +stats "@$ip" "$BENCHMARK_DOMAIN" 2>/dev/null || true)"
        qt="$(printf '%s\n' "$output" | awk '/status: NOERROR/ { ok = 1 } /;; Query time:/ { t = $4 } END { if (ok && t ~ /^[0-9]+$/) print t }')"
        if [ -n "$qt" ]; then
            total=$((total + qt))
            ok_count=$((ok_count + 1))
        fi
        s=$((s + 1))
    done

    if [ "$ok_count" -eq 0 ]; then
        return 1
    fi

    printf '%d' $(((total * 10) / ok_count))
    return 0
}

select_best_auto_dns() {
    local auto_mode="$1"
    local current_dns="$2"
    local margin_x10=$((AUTO_SWITCH_MARGIN_MS * 10))
    local idx=0
    local name orig_group
    local group_ips=()
    local ip lat_x10
    local ip_scores=()
    local ok_ips=()
    local fail_ips=()
    local group_score_x10=""
    local applied_group=""
    local status_note=""
    local best_idx=-1
    local best_name=""
    local best_score_x10=""
    local best_applied_group=""
    local current_score_x10=""
    local current_matched=false
    local j

    build_candidates "$auto_mode"

    echo "Mode auto   : $auto_mode (${#CANDIDATE_GROUPS[@]} candidat(s), domaine: $BENCHMARK_DOMAIN, essais: $BENCHMARK_SAMPLES)"
    echo "Benchmark DNS en cours..."

    while [ "$idx" -lt "${#CANDIDATE_GROUPS[@]}" ]; do
        name="${CANDIDATE_NAMES[$idx]}"
        orig_group="${CANDIDATE_GROUPS[$idx]}"
        read -r -a group_ips <<< "$orig_group"

        ip_scores=()
        ok_ips=()
        fail_ips=()
        group_score_x10=""
        status_note=""

        j=0
        while [ "$j" -lt "${#group_ips[@]}" ]; do
            ip="${group_ips[$j]}"
            if lat_x10="$(measure_ip_latency_x10 "$ip")"; then
                ip_scores[$j]="$lat_x10"
                ok_ips+=("$ip")
            else
                ip_scores[$j]=""
                fail_ips+=("$ip")
            fi
            j=$((j + 1))
        done

        if [ "${#ok_ips[@]}" -eq 0 ]; then
            echo "  - $name ($orig_group) : ❌ injoignable"
            idx=$((idx + 1))
            continue
        fi

        if [ -n "${ip_scores[0]}" ]; then
            group_score_x10="${ip_scores[0]}"
            applied_group="$orig_group"
            if [ "${#fail_ips[@]}" -gt 0 ]; then
                status_note=" (partiel : secondaire KO)"
            fi
        else
            j=0
            while [ "$j" -lt "${#group_ips[@]}" ]; do
                if [ -n "${ip_scores[$j]}" ]; then
                    group_score_x10="${ip_scores[$j]}"
                    break
                fi
                j=$((j + 1))
            done
            applied_group="${ok_ips[*]} ${fail_ips[*]}"
            status_note=" (fallback : primaire KO)"
        fi

        echo "  - $name ($orig_group) : $(format_ms_x10 "$group_score_x10")$status_note"

        if [ "$current_dns" = "$orig_group" ] || [ "$current_dns" = "$applied_group" ]; then
            current_matched=true
            current_score_x10="$group_score_x10"
        fi

        if [ -z "$best_score_x10" ] || [ "$group_score_x10" -lt "$best_score_x10" ]; then
            best_idx="$idx"
            best_name="$name"
            best_score_x10="$group_score_x10"
            best_applied_group="$applied_group"
        fi

        idx=$((idx + 1))
    done

    if [ "$best_idx" -eq -1 ]; then
        echo "⚠️  Aucun serveur DNS candidat n'a répondu. Configuration actuelle conservée."
        return 2
    fi

    echo "Meilleur    : $best_name ($best_applied_group) — $(format_ms_x10 "$best_score_x10")"

    if [ "$FORCE" = false ] && [ "$current_matched" = true ] && [ "$current_dns" != "$best_applied_group" ]; then
        if [ $((best_score_x10 + margin_x10)) -gt "$current_score_x10" ]; then
            echo "✅ Gain inférieur à la marge (${AUTO_SWITCH_MARGIN_MS} ms : actuel $(format_ms_x10 "$current_score_x10") vs meilleur $(format_ms_x10 "$best_score_x10")). Conservation des DNS actuels."
            SELECTED_DNS="$current_dns"
            return 0
        fi
    fi

    SELECTED_DNS="$best_applied_group"
    return 0
}

# ==============================================================================
# Exécution principale
# ==============================================================================

if [ "$ACTION" = "list" ]; then
    list_interfaces
    exit 0
fi

if [ "$ACTION" = "status" ]; then
    show_status
    exit 0
fi

if [ "$ACTION" = "reset" ]; then
    if [ -f "$CONFIG_FILE" ]; then
        load_config "$CONFIG_FILE"
    fi
    resolve_target_interface "$SERVICE" || exit 1
    if [ "$DRY_RUN" = true ]; then
        echo "ℹ️  Mode simulation (--dry-run) : réinitialisation DNS vers DHCP sur '$(sanitize_log_text "$TARGET_IFACE")' non appliquée."
        exit 0
    fi
    reset_dns_to_dhcp
    exit $?
fi

if [ "$DRY_RUN" = false ]; then
    acquire_lock || exit 0
    rotate_log_if_needed "$DEFAULT_LOG_FILE"
    rotate_log_if_needed "$DEFAULT_ERR_FILE"
fi

echo "----------------------------------------"
echo "[$(date)] Vérification DNS ($PLATFORM)"

if [ -f "$CONFIG_FILE" ]; then
    echo "Configuration : $CONFIG_FILE"
    load_config "$CONFIG_FILE"
else
    echo "⚠️  Fichier de configuration introuvable ($CONFIG_FILE). Utilisation des valeurs par défaut."
fi

if [ -z "$SERVICE" ]; then
    echo "❌ Erreur : SERVICE est vide dans $CONFIG_FILE."
    exit 1
fi

MODE="$(to_lower "$MODE")"
AUTO_MODE="$(to_lower "$AUTO_MODE")"

if [ "$MODE" != "static" ] && [ "$MODE" != "auto" ]; then
    echo "❌ Erreur : MODE invalide '$MODE' (valeurs acceptées : static, auto)."
    exit 1
fi

resolve_target_interface "$SERVICE" || exit 1
CURRENT_DNS="$(get_current_dns)"

if [ "$PLATFORM" = "linux" ]; then
    echo "Backend     : $LINUX_BACKEND"
fi
echo "Interface   : '$(sanitize_log_text "$TARGET_IFACE")'"
echo "Mode        : $MODE"
echo "DNS Actuels : $(sanitize_log_text "$CURRENT_DNS")"

if [ "$MODE" = "static" ]; then
    read -r -a DNS_LIST <<< "$DNS_SERVERS"

    if [ "${#DNS_LIST[@]}" -eq 0 ]; then
        echo "❌ Erreur : DNS_SERVERS est vide dans $CONFIG_FILE."
        exit 1
    fi

    for dns in "${DNS_LIST[@]}"; do
        if ! is_valid_ip "$dns"; then
            echo "❌ Erreur : adresse DNS invalide '$dns' dans $CONFIG_FILE."
            exit 1
        fi
    done

    EXPECTED_DNS="${DNS_LIST[*]}"
    echo "DNS Attendus: $EXPECTED_DNS"

    if [ "$CURRENT_DNS" != "$EXPECTED_DNS" ]; then
        apply_dns_list "$EXPECTED_DNS" "${DNS_LIST[@]}"
    else
        echo "✅ Configuration déjà correcte. Aucune action."
    fi
    exit 0
fi

# Validation des paramètres du mode auto
if ! is_valid_domain "$BENCHMARK_DOMAIN"; then
    echo "❌ Erreur : BENCHMARK_DOMAIN invalide '$BENCHMARK_DOMAIN'."
    exit 1
fi

if ! is_non_negative_int "$BENCHMARK_SAMPLES" || [ "$BENCHMARK_SAMPLES" -lt 1 ]; then
    echo "❌ Erreur : BENCHMARK_SAMPLES doit être un entier >= 1 (reçu : '$BENCHMARK_SAMPLES')."
    exit 1
fi

if ! is_non_negative_int "$AUTO_SWITCH_MARGIN_MS"; then
    echo "❌ Erreur : AUTO_SWITCH_MARGIN_MS doit être un entier >= 0 (reçu : '$AUTO_SWITCH_MARGIN_MS')."
    exit 1
fi

if ! is_non_negative_int "$AUTO_COOLDOWN_SECONDS"; then
    echo "❌ Erreur : AUTO_COOLDOWN_SECONDS doit être un entier >= 0 (reçu : '$AUTO_COOLDOWN_SECONDS')."
    exit 1
fi

if ! command -v dig >/dev/null 2>&1; then
    echo "❌ Erreur : la commande 'dig' est introuvable (requise pour le mode auto)."
    suggest_dig_install
    exit 1
fi

STATE_SIG="${MODE}|${AUTO_MODE}|${CUSTOM_DNS_SERVERS}"
if should_skip_cooldown "$CURRENT_DNS" "$STATE_SIG"; then
    exit 0
fi

SELECTED_DNS=""
if select_best_auto_dns "$AUTO_MODE" "$CURRENT_DNS"; then
    echo "DNS Attendus: $SELECTED_DNS"
    if [ "$CURRENT_DNS" != "$SELECTED_DNS" ]; then
        read -r -a DNS_LIST <<< "$SELECTED_DNS"
        apply_dns_list "$SELECTED_DNS" "${DNS_LIST[@]}"
    else
        echo "✅ Configuration déjà optimale. Aucune action."
    fi
    write_state "$SELECTED_DNS" "$STATE_SIG"
else
    exit 0
fi
