# 🌐 AutoDNS — Changement Automatique de DNS (macOS / Linux / Windows)

[![CI](https://github.com/Theorhd/AutoDNS/actions/workflows/ci.yml/badge.svg)](https://github.com/Theorhd/AutoDNS/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/Theorhd/AutoDNS)](https://github.com/Theorhd/AutoDNS/releases/latest)

AutoDNS est un outil léger et multiplateforme qui surveille les changements réseau (connexion Wi-Fi, Ethernet, reconnexion DHCP, démarrage) et applique automatiquement soit des serveurs DNS fixes, soit les serveurs DNS **les plus rapides** selon le profil choisi (`perf`, `ads`, `sec` ou `custom`).

---

## ✨ Points forts

- **Multiplateforme complet** : macOS (`launchd` + `networksetup`), Linux (`NetworkManager`/`systemd-resolved`/`resolvconf`/`/etc/resolv.conf` + dispatcher `NM` / `systemd` / `cron`) et Windows 10/11 (PowerShell natif + tâche planifiée sur événement réseau, **sans outil externe ni `dig`**).
- **CLI simple et unifiée (`autodns`)** : `autodns up`, `autodns down`, `autodns reload`, `autodns config`, `autodns mode ads`, `autodns status`, `autodns logs -f`, `autodns test`…
- **Détection automatique d'interface** : `SERVICE="auto"` fonctionne immédiatement sur les trois OS.
- **Configuration unique (`autodns.conf`)** : même format INI sécurisé (aucun `eval`/`source`) partout, ou assistant interactif intégré.
- **Anti-oscillation & anti-concurrence** : marge minimale configurée, cooldown, verrou mutex/lock, fallback automatique sur le DNS secondaire, et préservation de la config hors-ligne.

---

## 📁 Structure du projet

| Fichier | Rôle |
|---------|------|
| `autodns.conf` | Fichier de configuration unique (macOS, Linux & Windows) |
| `autodns` / `autodns.ps1` / `autodns.cmd` | Commande CLI unifiée (`up`, `down`, `reload`, `config`, `status`, etc.) |
| `setup_dns.sh` | Moteur macOS & Linux |
| `setup_dns.ps1` | Moteur Windows (benchmark DNS UDP natif RFC 1035, zéro dépendance) |
| `install.sh` / `uninstall.sh` | Installeur / désinstalleur macOS & Linux |
| `install.ps1` / `uninstall.ps1` | Installeur / désinstalleur Windows (élévation UAC automatique) |
| `install.bat` / `uninstall.bat` | Lanceurs double-clic pour Windows |
| `com.autodns.watcher.plist` | Service `LaunchDaemon` macOS |

---

## 🚀 Installation rapide depuis GitHub

### macOS & Linux (1 commande, avec vérification SHA-256)

```bash
tmp="$(mktemp -d)" && curl -fsSL https://github.com/Theorhd/AutoDNS/releases/latest/download/AutoDNS-unix.tar.gz -o "$tmp/AutoDNS-unix.tar.gz" && curl -fsSL https://github.com/Theorhd/AutoDNS/releases/latest/download/SHA256SUMS.txt -o "$tmp/SHA256SUMS.txt" && (cd "$tmp" && grep ' AutoDNS-unix\.tar\.gz$' SHA256SUMS.txt | (if command -v sha256sum >/dev/null 2>&1; then sha256sum -c -; else shasum -a 256 -c -; fi)) && tar -xzf "$tmp/AutoDNS-unix.tar.gz" -C "$tmp" && sudo bash "$tmp/AutoDNS/install.sh" --configure && rm -rf "$tmp"
```

> Retirez `--configure` à la fin de la commande pour installer directement avec la configuration par défaut (`MODE="auto"`, `AUTO_MODE="perf"`).

### Windows 10 / 11 (PowerShell, 1 commande, avec vérification SHA-256)

```powershell
$t = Join-Path $env:TEMP ("AutoDNS-" + [guid]::NewGuid()); New-Item -ItemType Directory -Path $t -Force | Out-Null; $b = "https://github.com/Theorhd/AutoDNS/releases/latest/download"; Invoke-WebRequest "$b/AutoDNS-windows.zip" -OutFile "$t\AutoDNS-windows.zip" -UseBasicParsing; Invoke-WebRequest "$b/SHA256SUMS.txt" -OutFile "$t\SHA256SUMS.txt" -UseBasicParsing; $e = ((Select-String -Path "$t\SHA256SUMS.txt" -Pattern '\sAutoDNS-windows\.zip$').Line -split '\s+')[0]; if ((Get-FileHash "$t\AutoDNS-windows.zip" -Algorithm SHA256).Hash -ine $e) { throw "SHA-256 invalide" }; Expand-Archive "$t\AutoDNS-windows.zip" -DestinationPath $t -Force; & "$t\AutoDNS\install.ps1" -Configure
```

> Retirez `-Configure` pour installer directement avec la configuration par défaut. Tous les binaires/archives sont également téléchargeables manuellement sur la page [Releases](https://github.com/Theorhd/AutoDNS/releases).

---

## 🔧 Installation manuelle (depuis les sources)

### macOS & Linux

```bash
# Installation simple (utilise autodns.conf actuel)
./install.sh

# OU installation avec assistant interactif (interface, mode, DNS)
./install.sh --configure
```

> **Sur Linux**, le script détecte automatiquement votre environnement :
> - **Backend DNS** : `nmcli` (NetworkManager) → `resolvectl` (systemd-resolved) → `resolvconf` → `/etc/resolv.conf`.
> - **Surveillance** : dispatcher NetworkManager (`/etc/NetworkManager/dispatcher.d/99-autodns`) + `systemd` (`autodns.timer` / `autodns.path`), ou `cron` en fallback.
> - **Dépendance `dig`** : requise uniquement pour `MODE="auto"` ; `install.sh` propose de l'installer automatiquement (`dnsutils`, `bind-utils`, `bind`, `bind-tools`).

### Windows 10 / 11

- **Double-clic** sur `install.bat` (l'élévation Administrateur UAC est demandée automatiquement).
- **OU en PowerShell** :

```powershell
# Installation simple
.\install.ps1

# OU installation avec assistant interactif
.\install.ps1 -Configure
```

> **Sur Windows** :
> - Installé dans `C:\ProgramData\AutoDNS` avec permissions durcies (Administrateurs/SYSTEM uniquement en écriture, SID indépendants de la langue).
> - Ajoute `C:\ProgramData\AutoDNS` au `PATH` système pour utiliser `autodns` dans CMD, PowerShell et Windows Terminal (rouvrez le terminal après l'installation).
> - Crée la tâche planifiée cachée **`AutoDNS Watcher`** déclenchée au démarrage, à chaque reconnexion réseau (`Microsoft-Windows-NetworkProfile`, Event ID `10000`) et toutes les 5 minutes en filet de sécurité.

---

## ⚡ Commandes CLI (`autodns`)

Les mêmes commandes fonctionnent sur **macOS, Linux et Windows** :

| Commande | Effet |
|----------|-------|
| `autodns up` | Active/démarre la surveillance automatique et applique les DNS |
| `autodns down` | Met en pause la surveillance automatique (sans désinstaller) |
| `autodns reload` | Recharge la config, redémarre le service et force un benchmark (`restart`) |
| `autodns apply` | Applique immédiatement les DNS configurés (`--dry-run` pour simuler) |
| `autodns config` | Lance l'assistant interactif de configuration (`--edit` pour ouvrir l'éditeur) |
| `autodns mode <nom>` | Change rapidement de mode (`perf`, `ads`, `sec`, `custom`, `static`) et applique |
| `autodns status` | Affiche OS, backend, interface active, mode, DNS actuels et état du service |
| `autodns test` | Teste les latences DNS sans modifier la configuration (`dry-run`) |
| `autodns logs` | Affiche les 50 dernières lignes de log (`-f` temps réel, `--err` erreurs) |
| `autodns interfaces` | Liste les interfaces / connexions réseau détectées (`ls`) |
| `autodns reset` | Réinitialise les serveurs DNS vers DHCP (automatique) |
| `autodns uninstall` | Désinstalle AutoDNS (`--reset-dns` / `-ResetDns` pour rétablir DHCP) |
| `autodns help` | Affiche l'aide |

### Exemples quotidiens

```bash
autodns status          # Vérifier l'état complet
autodns mode ads        # Passer en anti-publicités immédiatement
autodns mode perf       # Revenir au mode performance maximale
autodns config          # Reconfigurer de manière guidée
autodns config --edit   # Éditer autodns.conf directement (nano/vi/Notepad)
autodns down            # Mettre temporairement en pause
autodns up              # Réactiver et réappliquer
autodns reload          # Recharger après modification manuelle
autodns logs -f         # Suivre l'activité en direct
autodns test            # Simuler un benchmark
```

---

## 📍 Emplacements des fichiers installés

| OS | Exécutable / CLI | Configuration | Logs |
|----|------------------|---------------|------|
| **macOS** | `/Library/Application Support/AutoDNS/setup_dns.sh`, `/usr/local/bin/autodns` | `/etc/autodns.conf` | `/var/log/autodns.log`, `/var/log/autodns.err` |
| **Linux** | `/usr/local/bin/setup_dns.sh`, `/usr/local/bin/autodns` | `/etc/autodns.conf` | `/var/log/autodns.log`, `/var/log/autodns.err` |
| **Windows** | `C:\ProgramData\AutoDNS\setup_dns.ps1`, `autodns.cmd` | `C:\ProgramData\AutoDNS\autodns.conf` | `C:\ProgramData\AutoDNS\autodns.log`, `autodns.err` |

---

## ⚙️ Modes et personnalisation (`autodns.conf`)

### Mode automatique (`MODE="auto"`)

```ini
SERVICE="auto"
MODE="auto"
AUTO_MODE="perf"   # perf | ads | sec | custom
```

| Sous-mode | Description | Fournisseurs testés |
|-----------|-------------|---------------------|
| `perf` | Les plus rapides, tous DNS confondus | Cloudflare (`1.1.1.1`/`1.0.0.1`), Google (`8.8.8.8`/`8.8.4.4`), Quad9 (`9.9.9.9`/`149.112.112.112`), Control D Unfiltered (`76.76.2.0`/`76.76.10.0`), DNS4EU Unfiltered (`86.54.11.100`/`86.54.11.200`), OpenDNS (`208.67.222.222`/`208.67.220.220`), AdGuard DNS (`94.140.14.14`/`94.140.15.15`) |
| `ads` | Les plus rapides anti-publicités & trackers | AdGuard DNS (`94.140.14.14`/`94.140.15.15`), Control D Ads (`76.76.2.2`/`76.76.10.2`), DNS4EU Ads (`86.54.11.13`/`86.54.11.213`), Alternate DNS (`76.76.19.19`/`76.223.122.150`) |
| `sec` | Les plus rapides sécurisés / anti-malware | Cloudflare Security (`1.1.1.2`/`1.0.0.2`), Quad9 (`9.9.9.9`/`149.112.112.112`), DNS4EU Protective (`86.54.11.1`/`86.54.11.201`), Control D Malware (`76.76.2.1`/`76.76.10.1`), CleanBrowsing Security (`185.228.168.9`/`185.228.169.9`), OpenDNS (`208.67.222.222`/`208.67.220.220`) |
| `custom` | Votre propre liste de DNS à tester | Défini via `CUSTOM_DNS_SERVERS` |

#### Format de `CUSTOM_DNS_SERVERS`

```ini
# Liste simple (regroupée automatiquement par paires)
CUSTOM_DNS_SERVERS="1.1.1.1 1.0.0.1 9.9.9.9 149.112.112.112"

# OU groupes explicites séparés par ";" ou "|"
CUSTOM_DNS_SERVERS="94.140.14.14 94.140.15.15; 76.76.2.2 76.76.10.2"
```

#### Options avancées (optionnelles)

| Clé | Défaut | Rôle |
|-----|--------|------|
| `BENCHMARK_DOMAIN` | `example.com` | Domaine interrogé lors du benchmark |
| `BENCHMARK_SAMPLES` | `2` | Nombre de requêtes par serveur (moyenne calculée) |
| `AUTO_SWITCH_MARGIN_MS` | `5` | Gain minimal (ms) requis pour basculer depuis un DNS actuel valide (anti-oscillation) |
| `AUTO_COOLDOWN_SECONDS` | `10` | Délai minimal (s) entre deux benchmarks identiques |

### Mode statique (`MODE="static"`)

```ini
SERVICE="auto"
MODE="static"
DNS_SERVERS="1.1.1.2 1.0.0.2"
```

Pour cibler une interface précise au lieu de `"auto"`, utilisez `autodns interfaces` pour afficher les noms exacts.

---

## 🧹 Désinstallation

```bash
# macOS / Linux
autodns uninstall              # ou ./uninstall.sh
autodns uninstall --reset-dns  # rétablit également les DNS automatiques (DHCP)
```

```powershell
# Windows (ou double-clic sur uninstall.bat)
autodns uninstall              # ou .\uninstall.ps1
autodns uninstall -ResetDns    # rétablit également les DNS automatiques (DHCP)
```
