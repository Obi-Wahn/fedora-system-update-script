#!/bin/bash
# Strikte Fehlerbehandlung:
# -E: Vererbt ERR-Traps an Subshells und Funktionen
# -e: Bricht bei Fehlern ab
# -u: Bricht bei undefinierten Variablen ab
# -o pipefail: Bricht ab, wenn ein Befehl innerhalb einer Pipeline fehlschlägt
set -Eeuo pipefail

# =========================================================
# KONFIGURATION
# =========================================================

RUN_AUTOREMOVE="false"
RUN_SNAP_UPDATE="false"
RUN_FIRMWARE_UPDATE="false"
DRY_RUN="false"
ASSUME_YES="false"
LOGFILE=""
DNF_EXCLUDE_OPTS=()

# Pakete, deren Teil-Update (DNF überspringt sie, aktualisiert aber den Rest) das System unbrauchbar machen kann,
# z.B. libplasma ohne den Rest von Plasma. Werden solche Pakete übersprungen, fragt das Skript vor dem Update nach.
# Muster wie bei Bash-Globs ('*' = beliebige Zeichen), verglichen mit dem Paketnamen.
CRITICAL_PACKAGES=(
    'kernel*' 'glibc*' 'systemd*' 'dnf*' 'libdnf*' 'rpm' 'rpm-*' 'grub2*' 'shim*' 'dracut*' 'linux-firmware*'
    'selinux-policy*' 'mesa-*' 'NetworkManager*' 'pipewire*' 'wireplumber*' 'xorg-x11-server*' 'xwayland*'
    'plasma-*' 'libplasma*' 'kf6-*' 'kwin*' 'sddm*' 'qt6-*' 'gnome-shell*' 'mutter*' 'gdm*' 'gtk4*' 'glib2*'
)

# =========================================================
# FUNKTIONEN & INITIALISIERUNG
# =========================================================

# Farben und NO_COLOR Unterstützung
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    GREEN=$'\033[1;32m'
    BLUE=$'\033[1;34m'
    YELLOW=$'\033[1;33m'
    RED=$'\033[1;31m'
    RESET=$'\033[0m'
else
    GREEN=""
    BLUE=""
    YELLOW=""
    RED=""
    RESET=""
fi

# Ausgabefunktionen für sauberen Code
info()    { printf '%b▶ %s%b\n' "$BLUE" "$*" "$RESET"; }
success() { printf '%b✔ %s%b\n' "$GREEN" "$*" "$RESET"; }
warning() { printf '%b⚠ %s%b\n' "$YELLOW" "$*" "$RESET"; }
error()   { printf '%b❌ %s%b\n' "$RED" "$*" "$RESET" >&2; }

# Führt einen Befehl aus, oder zeigt ihn im Dry-Run-Modus nur an
run_step() {
    if [[ "$DRY_RUN" == "true" ]]; then
        info "[DRY-RUN] Würde ausführen: $*"
        return 0
    fi
    "$@"
}

print_usage() {
    cat <<EOF
Verwendung: ${0##*/} [OPTIONEN]

Aktualisiert ein Fedora-System (DNF, Flatpak, optional Snap und Firmware)
in einem abgesicherten Durchlauf.

Optionen:
  --autoremove     Entfernt nicht mehr benötigte Pakete ('dnf autoremove')
                   und ungenutzte Flatpak-Laufzeitumgebungen.
  --snap           Aktiviert Snap-Updates (falls installiert und aktiv).
  --firmware       Spielt Firmware-Updates über fwupd ein (falls installiert).
                   Ein dafür nötiger Neustart erfolgt nicht automatisch.
  --yes            Beantwortet die Rückfrage bei kritischen Befunden der
                   DNF-Vorabprüfung (Teil-Update von Kernpaketen, Entfernen
                   oder Herabstufen von Paketen, Fehler) mit Ja. Ohne diese
                   Option wird das DNF-Update in solchen Fällen ohne Terminal
                   (z.B. per Cron) übersprungen.
  --exclude <Muster>
                   Lässt Pakete beim DNF-Update aus (an 'dnf --exclude'
                   weitergegeben, z.B. 'pipewire*,nss*'). Mehrfach nutzbar.
  --log <Datei>    Schreibt die komplette Ausgabe zusätzlich in <Datei>
                   (Farben werden dabei deaktiviert).
  --dry-run        Zeigt nur an, welche Befehle ausgeführt würden, ohne
                   Änderungen am System vorzunehmen. Es werden dabei keine
                   Administratorrechte angefordert; der detaillierte
                   Neustart-Check am Ende entfällt daher.
  -h, --help       Zeigt diese Hilfe an und beendet das Skript.

Exit-Codes:
  0                Alle Schritte erfolgreich (bzw. Dry-Run abgeschlossen).
  1                Ungültiger Aufruf, ungeeignete Umgebung (kein Fedora,
                   Start als root) oder Teilfehler (von DNF übersprungene
                   Pakete, fehlgeschlagenes oder nach kritischen Befunden
                   nicht ausgeführtes DNF-Update, nicht erreichbare
                   Paketquellen, Flatpak/Snap/Firmware,
                   installierter Kernel ohne Einrichtung in /boot).
  sonstige         Abbruch durch einen fehlgeschlagenen Befehl.
EOF
}

# =========================================================
# KOMMANDOZEILEN-PARAMETER
# =========================================================

while [[ "$#" -gt 0 ]]; do
    case $1 in
        --autoremove) RUN_AUTOREMOVE="true" ;;
        --snap) RUN_SNAP_UPDATE="true" ;;
        --firmware) RUN_FIRMWARE_UPDATE="true" ;;
        --dry-run) DRY_RUN="true" ;;
        --yes) ASSUME_YES="true" ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        --exclude)
            if [[ "$#" -lt 2 || -z "$2" ]]; then
                error "Fehlendes Argument für --exclude <Muster>"
                exit 1
            fi
            DNF_EXCLUDE_OPTS+=("--exclude=$2")
            shift
            ;;
        --log)
            if [[ "$#" -lt 2 ]]; then
                error "Fehlendes Argument für --log <Dateipfad>"
                exit 1
            fi
            LOGFILE="$2"
            shift
            ;;
        *)
            error "Unbekannter Parameter: $1 (Hilfe mit --help)"
            exit 1
            ;;
    esac
    shift
done

# Keine ANSI-Farbcodes in die Logdatei schreiben
if [[ -n "$LOGFILE" ]]; then
    GREEN="" BLUE="" YELLOW="" RED="" RESET=""
fi

# DNF färbt seine Ausgabe nur, wenn es direkt ins Terminal schreibt. Das Skript liest die Ausgabe aber mit
# (Pipe bzw. Datei), daher werden die Farben ausdrücklich angefordert, sofern das Skript selbst Farben nutzt
# (Terminal, kein NO_COLOR, kein --log). Die Auswertung entfernt die Farbcodes vorher (siehe strip_ansi).
DNF_COLOR_OPTS=()
[[ -n "$GREEN" ]] && DNF_COLOR_OPTS=(--color=always)

# =========================================================
# SYSTEMPRÜFUNGEN
# =========================================================

# Betriebssystem-Prüfung
if [[ ! -r /etc/fedora-release ]]; then
    error "Dieses Skript ist ausschließlich für Fedora vorgesehen."
    exit 1
fi

# Root-Check (vor dem Logging, damit keine root-eigene Logdatei entsteht)
if [[ "${EUID:-}" -eq 0 ]]; then
    error "Bitte das Skript NICHT als Root (mit sudo) starten! Das Skript fordert die Rechte selbst an."
    exit 1
fi

# Abhängigkeiten prüfen
required_commands=(sudo dnf rpm uname sort date tee mktemp rm sleep)
for cmd in "${required_commands[@]}"; do
    if ! command -v "$cmd" &>/dev/null; then
        error "Erforderlicher Befehl fehlt: $cmd"
        exit 127
    fi
done

# Logging einrichten, falls Parameter übergeben wurde
if [[ -n "$LOGFILE" ]]; then
    if ! touch "$LOGFILE" 2>/dev/null; then
        error "Kann nicht in Logdatei schreiben: $LOGFILE"
        exit 1
    fi
    # Leitet stdout und stderr in die Logdatei UND auf das Terminal um
    exec > >(tee -a "$LOGFILE") 2>&1
fi

# Traps für Fehler und sauberes Beenden
# shellcheck disable=SC2154  # err_code wird im Trap-String selbst gesetzt
trap 'err_code=$?; error "Fehler in Zeile $LINENO (Code $err_code): $BASH_COMMAND"; error "Update abgebrochen."; exit $err_code' ERR

# shellcheck disable=SC2317,SC2329  # wird indirekt über 'trap cleanup EXIT' aufgerufen
cleanup() {
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ -n "${FLATPAK_OUTPUT_FILE:-}" ]]; then
        rm -f "$FLATPAK_OUTPUT_FILE"
    fi
    if [[ -n "${DNF_OUTPUT_FILE:-}" ]]; then
        rm -f "$DNF_OUTPUT_FILE"
    fi
    if [[ -n "${DNF_PREVIEW_FILE:-}" ]]; then
        rm -f "$DNF_PREVIEW_FILE"
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------
# HAUPTSKRIPT
# ---------------------------------------------------------

UPDATE_WARNINGS=()

info "Start: $(date '+%d.%m.%Y %H:%M:%S')"
[[ -n "$LOGFILE" ]] && info "Logging in Datei aktiv: $LOGFILE"
[[ "$DRY_RUN" == "true" ]] && warning "Dry-Run-Modus aktiv: Es werden keine Änderungen am System vorgenommen."

if [[ "$DRY_RUN" == "true" ]]; then
    info "Fordere keine Administratorrechte an (Dry-Run-Modus)."
else
    info "Fordere Administratorrechte an..."
    sudo -v

    # Sudo-Ticket im Hintergrund alle 50s erneuern. Die Umleitung nach /dev/null verhindert,
    # dass ein noch laufendes 'sleep' nach Skriptende eine Ausgabe-Pipe (z.B. '| tee') offen hält.
    ( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null || true; sleep 50; done ) </dev/null >/dev/null 2>&1 &
    SUDO_KEEPALIVE_PID=$!
fi

# Wertet die Ausgabe von 'dnf upgrade' aus: Welche Updates hat DNF wegen Konflikten oder nicht auflösbarer
# Abhängigkeiten übersprungen, und welche installierten Pakete verursachen das? dnf5 meldet so etwas nur als
# Tabelle ("Pakete mit Konflikten werden übersprungen:") und endet trotzdem mit Code 0.
# Erkannt werden die deutschen und englischen Texte von dnf5 (bzw. dnf4: "Skipping packages ...").
# - DNF_SKIPPED: Namen der übersprungenen Pakete (ohne die Verursacher selbst)
# - DNF_BLOCKERS: installierte Pakete, die eine alte Version voraussetzen ("installiertes Paket X benötigt ..."),
#   jeweils mit der Paketquelle, aus der sie stammen (falls DNF sie nennt), z.B. "foo (copr:...)"
# Aufruf: collect_dnf_skipped <Datei mit der DNF-Ausgabe>
# Entfernt ANSI-Steuersequenzen (Farben, Fett) aus einer Zeile: strip_ansi <Variablenname>
strip_ansi() {
    local -n _strip_line=$1
    local ansi_re=$'\e''\[[0-9;]*[A-Za-z]'
    while [[ "$_strip_line" =~ $ansi_re ]]; do
        _strip_line=${_strip_line/"${BASH_REMATCH[0]}"/}
    done
}

# Paketname aus "name-version-release.arch" (die Architektur hängt am Release)
pkg_name() { local n=${1%-*}; printf '%s' "${n%-*}"; }

DNF_SKIPPED=()
DNF_BLOCKERS=()
collect_dnf_skipped() {
    local file=$1 line name in_table="false"
    local -a skipped=() blockers=()
    local -A seen=() blocker_seen=() blocker_repo=()
    local blocker_re='(installiertes Paket|installed package) ([^[:space:]]+) (benötigt|requires) '
    local repo_re='(Paket|package) ([^[:space:]]+) (aus|from) ([^[:space:]]+) (benötigt|requires) '
    local header_re='(übersprungen|[Ss]kipping[^:]*):[[:space:]]*$'
    local row_re='^[[:space:]]+([^[:space:]]+)[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+'

    while IFS= read -r line || [[ -n "$line" ]]; do
        strip_ansi line
        if [[ "$line" =~ $blocker_re ]]; then
            name=$(pkg_name "${BASH_REMATCH[2]}")
            [[ -n "${blocker_seen[$name]:-}" ]] || { blocker_seen[$name]=1; blockers+=("$name"); }
        fi
        if [[ "$line" =~ $repo_re && "${BASH_REMATCH[4]}" != @* ]]; then
            name=$(pkg_name "${BASH_REMATCH[2]}")
            [[ -n "${blocker_repo[$name]:-}" ]] || blocker_repo[$name]=${BASH_REMATCH[4]}
        fi
        if [[ "$line" =~ $header_re ]]; then
            in_table="true"
        elif [[ "$in_table" == "true" && "$line" =~ ^[[:space:]]*\( ]]; then
            # dnf4 schreibt unter die Überschrift noch "(add '--best --allowerasing' ...)"
            continue
        elif [[ "$in_table" == "true" && "$line" =~ $row_re ]]; then
            name=${BASH_REMATCH[1]}
            [[ -n "${seen[$name]:-}" ]] || { seen[$name]=1; skipped+=("$name"); }
        else
            in_table="false"
        fi
    done < "$file"

    DNF_SKIPPED=()
    DNF_BLOCKERS=()
    for name in "${skipped[@]}"; do
        [[ -n "${blocker_seen[$name]:-}" ]] || DNF_SKIPPED+=("$name")
    done
    for name in "${blockers[@]}"; do
        if [[ -n "${blocker_repo[$name]:-}" ]]; then
            DNF_BLOCKERS+=("$name (${blocker_repo[$name]})")
        else
            DNF_BLOCKERS+=("$name")
        fi
    done
    # Falls nur Verursacher in der Tabelle standen, sind sie selbst das übersprungene Update
    if [[ ${#DNF_SKIPPED[@]} -eq 0 && ${#skipped[@]} -gt 0 ]]; then
        DNF_SKIPPED=("${skipped[@]}")
    fi
}

# Verbindet die Argumente zu "a, b, c"
join_list() {
    local out
    out=$(IFS=$'\x1f'; printf '%s' "$*")
    printf '%s' "${out//$'\x1f'/, }"
}

# Liest die Sektionen "Removing:", "Removing dependent packages:" und "Downgrading:" aus der (englischen)
# Transaktionsübersicht von dnf5/dnf4. Aufruf: collect_dnf_section_packages <Datei> <remove|downgrade>
collect_dnf_section_packages() {
    local file=$1 kind=$2 line in_section="false"
    local -A seen=()
    local remove_re='^(Removing|Removing dependent packages):[[:space:]]*$'
    local downgrade_re='^Downgrading:[[:space:]]*$'
    local row_re='^[[:space:]]+([^[:space:]]+)[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+'
    local header_re
    if [[ "$kind" == "remove" ]]; then header_re=$remove_re; else header_re=$downgrade_re; fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        strip_ansi line
        if [[ "$line" =~ $header_re ]]; then
            in_section="true"
        elif [[ "$in_section" == "true" && "$line" =~ $row_re ]]; then
            # Unterzeilen wie "   replacing foo ..." gehören zum Paket darüber
            [[ "${BASH_REMATCH[1]}" == "replacing" ]] && continue
            [[ -n "${seen[${BASH_REMATCH[1]}]:-}" ]] || { seen[${BASH_REMATCH[1]}]=1; printf '%s\n' "${BASH_REMATCH[1]}"; }
        else
            in_section="false"
        fi
    done < "$file"
}

# Erklärt ein fehlgeschlagenes 'dnf upgrade' anhand seiner Ausgabe. Erkannt werden Dateikonflikte der RPM-Transaktion
# (dnf5 deutsch/englisch: "Datei X aus der Installation von A kollidiert mit der Datei aus dem Paket B" bzw.
# "file X from install of A conflicts with file from package B"; dnf4 englisch ebenso). Haben A und B denselben Namen,
# aber verschiedene Architektur und Version, liegt ein Multilib-Versatz vor: Der Spiegelserver bietet z.B. die
# i686-Pakete schon neuer an als die x86_64-Pakete; beide Architekturen müssen aber dieselbe Version haben.
# Entfernt wird dabei nichts, das Skript nennt nur einen Ausweg. Aufruf: explain_dnf_failure <Datei> <Exit-Code>
explain_dnf_failure() {
    local file=$1 rc=$2 line new old new_name old_name new_arch old_arch pattern example=""
    local multilib="true"
    local -a names=() patterns=()
    local -A seen=() pattern_seen=()
    local conflict_re='(aus der Installation von|from install of) ([^[:space:]]+) (kollidiert mit der Datei aus dem Paket|conflicts with file from package) ([^[:space:]]+)'
    while IFS= read -r line || [[ -n "$line" ]]; do
        strip_ansi line
        [[ "$line" =~ $conflict_re ]] || continue
        new=${BASH_REMATCH[2]} old=${BASH_REMATCH[4]}
        new_name=$(pkg_name "$new") old_name=$(pkg_name "$old")
        new_arch=${new##*.} old_arch=${old##*.}
        if [[ "$new_name" != "$old_name" || "$new_arch" == "$old_arch" || "${new%.*}" == "${old%.*}" ]]; then
            multilib="false"
        fi
        if [[ -z "${seen[$new_name]:-}" ]]; then
            seen[$new_name]=1
            names+=("$new_name")
            [[ -n "$example" ]] || example="$new_name: neu ${new#"$new_name"-}, installiert ${old#"$old_name"-}"
        fi
        # Muster für --exclude: der Namensanfang, damit alle Unterpakete derselben Quelle mitgenommen werden
        pattern="${new_name%%-*}*"
        [[ -n "${pattern_seen[$pattern]:-}" ]] || { pattern_seen[$pattern]=1; patterns+=("$pattern"); }
    done < "$file"

    if [[ ${#names[@]} -eq 0 ]]; then
        warning "Das DNF-Update ist fehlgeschlagen (Code $rc). Details stehen oben in der DNF-Ausgabe."
        return 0
    fi
    local exclude
    exclude=$(IFS=,; printf '%s' "${patterns[*]}")
    if [[ "$multilib" == "true" ]]; then
        warning "Das DNF-Update ist an Dateikonflikten zwischen 32- und 64-Bit-Paketen gescheitert: $(join_list "${names[@]}"). DNF hat deshalb nichts installiert."
        printf '%b  Ursache: Der Spiegelserver bietet diese Pakete für eine Architektur schon in einer neueren Version an als für die andere (z.B. %s). Beide Architekturen müssen dieselbe Version haben; das ist ein vorübergehendes Problem der Paketquelle, nicht des Systems.%b\n' \
            "$YELLOW" "$example" "$RESET"
    else
        warning "Das DNF-Update ist an Dateikonflikten zwischen Paketen gescheitert: $(join_list "${names[@]}"). DNF hat deshalb nichts installiert."
        printf '%b  Ursache: Zwei Pakete enthalten dieselben Dateien, meist ein Fehler der Paketquelle (oft einer Fremdquelle). Details stehen oben in der DNF-Ausgabe.%b\n' "$YELLOW" "$RESET"
    fi
    printf '%b  Abhilfe: in einigen Stunden erneut starten (die Vorabprüfung lädt die Paketquellen neu), oder die betroffenen Pakete vorerst auslassen: %s --exclude '"'"'%s'"'"'%b\n' \
        "$YELLOW" "${0##*/}" "$exclude" "$RESET"
}

# Prüft, ob ein Paketname zu einem Muster aus CRITICAL_PACKAGES passt
is_critical_package() {
    local pattern
    for pattern in "${CRITICAL_PACKAGES[@]}"; do
        # shellcheck disable=SC2053  # das Muster soll als Glob wirken
        [[ "$1" == $pattern ]] && return 0
    done
    return 1
}

# Erkennt in der Ausgabe eines fehlgeschlagenen DNF-Laufs, dass Paketquellen nicht erreichbar waren (kein Netz, DNS
# gestört, Server antwortet nicht). DNF meldet das über die Fehler von libcurl ("Curl error (6): Could not resolve
# hostname for https://...", dnf4: "Couldn't resolve host name"). Ergebnis: DNF_NET_HOSTS (betroffene Server) und
# DNF_NET_KIND ("dns", wenn nur die Namensauflösung scheiterte, sonst "connect"). Rückgabe 0 = Netzwerkfehler gefunden.
# Aufruf: detect_dnf_network_failure <Datei mit der DNF-Ausgabe>
DNF_NET_HOSTS=()
DNF_NET_KIND=""
detect_dnf_network_failure() {
    local file=$1 line host only_dns="true"
    local -A seen=()
    local curl_re='Curl error \(([0-9]+)\)'
    local host_re='https?://([^/:?[:space:]]+)'
    DNF_NET_HOSTS=()
    DNF_NET_KIND=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *"Curl error ("* ]] || continue
        strip_ansi line
        [[ "$line" =~ $curl_re ]] || continue
        # Code 6: Name nicht auflösbar; 5: Name des Proxys nicht auflösbar
        [[ "${BASH_REMATCH[1]}" == 6 || "${BASH_REMATCH[1]}" == 5 ]] || only_dns="false"
        if [[ "$line" =~ $host_re ]]; then
            host=${BASH_REMATCH[1]}
            [[ -n "${seen[$host]:-}" ]] || { seen[$host]=1; DNF_NET_HOSTS+=("$host"); }
        fi
    done < "$file"
    [[ ${#seen[@]} -gt 0 ]] || return 1
    if [[ "$only_dns" == "true" ]]; then DNF_NET_KIND="dns"; else DNF_NET_KIND="connect"; fi
    return 0
}

# Beschreibt einen Netzwerkfehler aus detect_dnf_network_failure in einem Satz (ohne Punkt am Ende)
describe_dnf_network_failure() {
    local hosts
    if (( ${#DNF_NET_HOSTS[@]} > 4 )); then
        hosts="$(join_list "${DNF_NET_HOSTS[@]:0:4}") und $(( ${#DNF_NET_HOSTS[@]} - 4 )) weitere"
    else
        hosts=$(join_list "${DNF_NET_HOSTS[@]}")
    fi
    if [[ "$DNF_NET_KIND" == "dns" ]]; then
        printf 'Die Paketquellen waren nicht erreichbar, die Namensauflösung (DNS) ist fehlgeschlagen für: %s' "$hosts"
    else
        printf 'Die Paketquellen waren nicht erreichbar (keine Verbindung zu: %s)' "$hosts"
    fi
}

# Wartezeiten in Sekunden vor erneuten Versuchen der Vorabprüfung, wenn die Paketquellen nicht erreichbar sind.
# Kurze Störungen (z.B. DNS direkt nach dem Aufwachen oder einem WLAN-Wechsel) sind so oft schon vorbei.
DNF_NET_RETRY_DELAYS=(10 30)

# Vorabprüfung: Spielt die Transaktion mit '--assumeno' durch (DNF löst alles auf, ändert aber nichts) und
# sammelt kritische Befunde in DNF_CRITICAL. Die Ausgabe wird auf Englisch erzeugt (LC_ALL=C), damit die
# Auswertung nicht von der Sprache abhängt.
# Scheitert sie, weil Paketquellen nicht erreichbar sind, wird sie nach kurzem Warten wiederholt (DNF_NET_RETRY_DELAYS).
# Bleibt es dabei, ist das kein kritischer Befund (es gäbe ohnehin nichts zu installieren), sondern
# DNF_NETWORK_FAILED=true: Das DNF-Update entfällt ohne Rückfrage.
DNF_CRITICAL=()
DNF_PREVIEW_FILE=""
DNF_NETWORK_FAILED="false"
dnf_preflight() {
    local rc=0 name preview attempt=0 kind_text
    local -a critical_skipped=() removed=() downgraded=()
    DNF_PREVIEW_FILE=$(mktemp)
    while true; do
        rc=0
        run_step sudo env LC_ALL=C dnf upgrade --refresh --assumeno "${DNF_EXCLUDE_OPTS[@]}" "${DNF_COLOR_OPTS[@]}" > "$DNF_PREVIEW_FILE" 2>&1 || rc=$?
        preview=$(<"$DNF_PREVIEW_FILE")
        strip_ansi preview
        # '--assumeno' bricht eine anstehende Transaktion mit Code 1 ab ("Operation aborted"); das ist kein Fehler
        if (( rc == 0 )) || [[ "${preview,,}" == *"operation aborted"* ]] || ! detect_dnf_network_failure "$DNF_PREVIEW_FILE"; then
            break
        fi
        if (( attempt >= ${#DNF_NET_RETRY_DELAYS[@]} )); then
            DNF_NETWORK_FAILED="true"
            return 0
        fi
        if [[ "$DNF_NET_KIND" == "dns" ]]; then kind_text="Namensauflösung fehlgeschlagen"; else kind_text="keine Verbindung"; fi
        warning "Paketquellen nicht erreichbar ($kind_text). Neuer Versuch in ${DNF_NET_RETRY_DELAYS[$attempt]} s (Versuch $(( attempt + 2 )) von $(( ${#DNF_NET_RETRY_DELAYS[@]} + 1 )))..."
        sleep "${DNF_NET_RETRY_DELAYS[$attempt]}"
        attempt=$(( attempt + 1 ))
    done
    [[ "$DRY_RUN" == "true" ]] && cat "$DNF_PREVIEW_FILE"
    (( attempt == 0 )) || success "Paketquellen beim $(( attempt + 1 )). Versuch erreicht."

    collect_dnf_skipped "$DNF_PREVIEW_FILE"
    for name in "${DNF_SKIPPED[@]}"; do
        is_critical_package "$name" && critical_skipped+=("$name")
    done
    mapfile -t removed < <(collect_dnf_section_packages "$DNF_PREVIEW_FILE" remove)
    mapfile -t downgraded < <(collect_dnf_section_packages "$DNF_PREVIEW_FILE" downgrade)

    if [[ ${#critical_skipped[@]} -gt 0 ]]; then
        local msg
        msg="Teil-Update von Kernpaketen: DNF würde diese Updates überspringen, den Rest aber einspielen: $(join_list "${critical_skipped[@]}")."
        if [[ ${#DNF_BLOCKERS[@]} -gt 0 ]]; then
            msg+=" Ursache: $(join_list "${DNF_BLOCKERS[@]}"). Abhilfe: dieses Paket entfernen ('sudo dnf remove <Paket>') und das Skript erneut starten, oder auf ein passendes Update warten."
        fi
        DNF_CRITICAL+=("$msg")
    fi
    if [[ ${#removed[@]} -gt 0 ]]; then
        DNF_CRITICAL+=("DNF würde Pakete entfernen: $(join_list "${removed[@]}").")
    fi
    if [[ ${#downgraded[@]} -gt 0 ]]; then
        DNF_CRITICAL+=("DNF würde Pakete auf eine ältere Version herabstufen: $(join_list "${downgraded[@]}").")
    fi
    if (( rc != 0 )) && [[ "${preview,,}" != *"operation aborted"* ]]; then
        DNF_CRITICAL+=("Die Vorabprüfung von DNF ist fehlgeschlagen (Code $rc), siehe Ausgabe oben.")
    fi
}

# Fragt nach, ob trotz kritischer Befunde aktualisiert werden soll. Rückgabe 0 = fortfahren.
confirm_dnf_upgrade() {
    local finding answer
    printf '\n'
    warning "Die Vorabprüfung von DNF hat kritische Punkte gefunden. Ein Update in diesem Zustand kann das System beschädigen (z.B. Desktop startet nicht mehr)."
    for finding in "${DNF_CRITICAL[@]}"; do
        printf '%b  • %s%b\n' "$YELLOW" "$finding" "$RESET"
    done
    if [[ "$ASSUME_YES" == "true" ]]; then
        warning "Fahre trotzdem fort (--yes)."
        return 0
    fi
    if [[ ! -t 0 ]]; then
        error "Keine Rückfrage möglich (keine interaktive Eingabe). Das DNF-Update wird übersprungen; mit --yes würde es trotzdem ausgeführt."
        return 1
    fi
    read -r -p "Trotzdem mit dem DNF-Update fortfahren? [j/N] " answer || answer=""
    case "${answer,,}" in
        j|ja|y|yes) return 0 ;;
    esac
    warning "DNF-Update auf Wunsch übersprungen."
    return 1
}

printf '\n'
info "Prüfe die anstehende DNF-Transaktion (Vorabprüfung ohne Änderungen, lädt ggf. Paketquellen neu)..."
dnf_preflight
DNF_UPGRADE_SKIPPED="false"
DNF_UPGRADE_RC=0
if [[ "$DNF_NETWORK_FAILED" == "true" ]]; then
    # Kein Risiko für das System, nur keine Verbindung: keine Rückfrage, auch --yes ändert daran nichts
    # (ohne Paketquellen gibt es nichts zu installieren). Die lange Liste der Curl-Fehler bleibt ausgeblendet.
    warning "$(describe_dnf_network_failure). Das DNF-Update entfällt, am System wurde nichts verändert."
    DNF_UPGRADE_SKIPPED="true"
    UPDATE_WARNINGS+=("DNF-Paketquellen nicht erreichbar")
elif [[ ${#DNF_CRITICAL[@]} -gt 0 ]]; then
    # Die Vorschau von DNF zeigen, damit die Befunde nachvollziehbar sind
    cat "$DNF_PREVIEW_FILE"
    if ! confirm_dnf_upgrade; then
        DNF_UPGRADE_SKIPPED="true"
        UPDATE_WARNINGS+=("DNF-Update nicht ausgeführt")
    fi
else
    success "Vorabprüfung ohne kritische Befunde."
fi
DNF_SKIPPED=()
DNF_BLOCKERS=()

if [[ "$DNF_UPGRADE_SKIPPED" != "true" ]]; then
    printf '\n'
    info "Starte System-Updates via DNF..."
    # Ein Abbruch mitten in der RPM-Transaktion kann z.B. einen Kernel ohne Booteintrag hinterlassen
    [[ "$DRY_RUN" == "true" ]] || info "Bitte das Skript jetzt nicht abbrechen (Strg+C), bis DNF fertig ist."
    [[ ${#DNF_EXCLUDE_OPTS[@]} -eq 0 ]] || info "Ausgelassen (--exclude): $(join_list "${DNF_EXCLUDE_OPTS[@]#--exclude=}")"
    DNF_OUTPUT_FILE=$(mktemp)
    # Die Ausgabe wird zusätzlich gesammelt, um übersprungene Pakete am Ende zusammenzufassen.
    # '--refresh' entfällt, die Paketquellen hat die Vorabprüfung gerade geladen.
    # Das '||' fängt einen Fehler von DNF ab: Ohne es meldete der ERR-Trap ihn doppelt (einmal aus der Pipeline-
    # Subshell, einmal für die ganze Pipeline) und das Skript bräche ohne Erklärung ab. Stattdessen wird die
    # Ursache am Ende erklärt (siehe explain_dnf_failure), und Flatpak & Co. laufen weiter.
    DNF_UPGRADE_RC=0
    run_step sudo dnf upgrade -y "${DNF_EXCLUDE_OPTS[@]}" "${DNF_COLOR_OPTS[@]}" 2>&1 | tee "$DNF_OUTPUT_FILE" || DNF_UPGRADE_RC=$?
    collect_dnf_skipped "$DNF_OUTPUT_FILE"
    if (( DNF_UPGRADE_RC != 0 )); then
        error "Das DNF-Update ist fehlgeschlagen (Code $DNF_UPGRADE_RC). Die übrigen Schritte laufen weiter, die Erklärung folgt am Ende."
        UPDATE_WARNINGS+=("DNF-Update fehlgeschlagen")
    elif [[ ${#DNF_SKIPPED[@]} -gt 0 ]]; then
        UPDATE_WARNINGS+=("DNF-Konflikte")
    fi
fi

if [[ "$DNF_UPGRADE_SKIPPED" == "true" ]]; then
    info "DNF 'autoremove' entfällt, weil das DNF-Update nicht ausgeführt wurde."
elif (( DNF_UPGRADE_RC != 0 )); then
    info "DNF 'autoremove' entfällt, weil das DNF-Update fehlgeschlagen ist."
elif [[ "$RUN_AUTOREMOVE" == "true" ]]; then
    printf '\n'
    info "Führe DNF Autoremove aus..."
    run_step sudo dnf autoremove -y
else
    info "DNF 'autoremove' ist nicht aktiviert (nutze --autoremove). Übersprungen."
fi

# Ergänzt die Fortschrittszeilen von flatpak ("Aktualisiere 9/16 …") um die ID des gerade bearbeiteten Eintrags.
# flatpak gibt vor dem Start eine nummerierte Tabelle aus (" 9.     org.example.App  stable  u  flathub  < 12 MB");
# die Nummer in der Fortschrittszeile verweist auf diese Tabellenzeile. Alle übrigen Zeilen bleiben unverändert.
# Das Muster hängt nur an "<Nummer>/<Anzahl> …", nicht am (übersetzten) Text davor.
# Aufruf: flatpak_annotate [breite]
# Mit einer Terminalbreite > 0 bleibt der Fortschritt eines Eintrags in einer Zeile: jede neue Fortschrittszeile
# überschreibt die vorige (\r, Rest der Zeile löschen), erst beim nächsten Eintrag oder einer anderen Meldung folgt
# ein Zeilenumbruch. Damit die Zeile nicht umbricht (dann wirkt \r nur auf die letzte Bildschirmzeile), wird sie bei
# Bedarf auf die Breite gekürzt: zuerst die ID in der Mitte, bei sehr schmalem Terminal entfällt auch der Balken. Ohne Breite (keine Ausgabe auf ein Terminal, z. B. Pipe
# oder --log) erscheint jede Fortschrittszeile wie bisher einzeln.
flatpak_annotate() {
    local width=${1:-0}
    local line key="" open="" id prefix dots rest suffix max keep
    local -A ids=()
    local row_re='^[[:space:]]*([0-9]+)\.[[:space:]]+([^[:space:]]+)'
    local progress_re='^(.*[^0-9])([0-9]+)/([0-9]+)( ?…)(.*)$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        line=${line%$'\r'}
        line=${line##*$'\r'}
        if [[ "$line" =~ $row_re ]]; then
            ids[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
        elif [[ "$line" =~ $progress_re ]]; then
            key="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
            id=${ids[${BASH_REMATCH[2]}]:-}
            prefix="${BASH_REMATCH[1]}$key"
            dots=${BASH_REMATCH[4]}
            rest=${BASH_REMATCH[5]}
            suffix="$dots$rest"
            if (( width <= 0 )); then
                if [[ -n "$id" ]]; then line="$prefix $id$suffix"; fi
                printf '%s\n' "$line"
                continue
            fi
            max=$(( width - 1 ))
            # Zu lang: erst die ID kürzen, reicht das nicht, auch den Balken weglassen (Prozent bleibt sichtbar)
            if [[ -n "$id" ]] && (( ${#prefix} + 1 + ${#id} + ${#suffix} > max )); then
                if (( ${#prefix} + 1 + 12 + ${#suffix} > max )) && [[ "$rest" =~ [[:space:]]([0-9]+%.*)$ ]]; then
                    suffix="$dots  ${BASH_REMATCH[1]}"
                fi
                keep=$(( max - ${#prefix} - 1 - ${#suffix} - 1 ))
                (( keep >= 8 )) || keep=8
                if (( keep + 1 < ${#id} )); then
                    id="${id:0:$(( (keep + 1) / 2 ))}…${id:${#id}-$(( keep / 2 ))}"
                fi
            fi
            if [[ -n "$id" ]]; then
                line="$prefix $id$suffix"
            fi
            line=${line:0:max}
            [[ -z "$open" || "$open" == "$key" ]] || printf '\n'
            printf '\r%s\033[K' "$line"
            open=$key
            continue
        fi
        if [[ -n "$open" ]]; then
            printf '\n'
            open=""
        fi
        printf '%s\n' "$line"
    done
    if [[ -n "$open" ]]; then
        printf '\n'
    fi
}

# Gibt die Breite des Terminals aus, auf das Dateideskriptor 3 zeigt (80, falls sie sich nicht ermitteln lässt).
# Aufruf: { width=$(terminal_width); } 3>&1 (innerhalb von $(…) ist die Standardausgabe eine Pipe).
terminal_width() {
    local size cols
    size=$(stty size <&3 2>/dev/null) || size=""
    cols=${size##* }
    if [[ "$cols" =~ ^[0-9]+$ ]] && (( cols > 0 )); then
        printf '%s' "$cols"
    else
        printf '80'
    fi
}

# Führt einen flatpak-Befehl für eine Installation ('system' oder 'user') aus: flatpak_step <scope> <befehl> [args...]
# Die Ausgabe erscheint wie gewohnt (Fortschrittszeilen ergänzt um die Flatpak-ID, im Terminal pro Eintrag in einer
# Zeile, siehe flatpak_annotate). Die unveränderte Ausgabe wird zusätzlich in FLATPAK_OUTPUT_FILE gesammelt (für den
# EOL-Hinweis).
# - FLATPAK_FANCY_OUTPUT=0 schaltet die sich ständig neu zeichnende Fortschrittstabelle ab, die bei vielen
#   Updates oder schmalem Terminal zu unlesbaren Zeilen führt.
# - Die systemweite Installation läuft über sudo. Ohne Rechte entscheidet polkit, und das verweigert z.B.
#   ohne aktive lokale Sitzung "Deploy"/"GetRevokefsFd" ("not allowed for user").
# - FLATPAK_USER_DIR zeigt dabei auf die Benutzerinstallation des Aufrufers. flatpak berücksichtigt so beim
#   Aufräumen weiterhin Benutzer-Apps, die Laufzeitumgebungen der Systeminstallation nutzen (sonst sähe es nur
#   die Benutzerinstallation von root).
# - XDG_DATA_DIRS geht über sudo sonst verloren. Dann meldet update-mime-database (von flatpak nach dem Update
#   aufgerufen), '/var/lib/flatpak/exports/share' liege nicht im Suchpfad. Daher wird der Wert des Aufrufers
#   weitergegeben, bei Bedarf um dieses Verzeichnis ergänzt.
flatpak_step() {
    local scope=$1 cmd=$2 width
    shift 2
    width=0
    if [[ -t 1 ]]; then
        { width=$(terminal_width); } 3>&1
    fi
    if [[ "$scope" == "system" ]]; then
        run_step sudo env FLATPAK_FANCY_OUTPUT=0 FLATPAK_USER_DIR="$FLATPAK_USER_DIR" XDG_DATA_DIRS="$FLATPAK_XDG_DATA_DIRS" \
            flatpak "$cmd" --system "$@" 2>&1 | tee -a "$FLATPAK_OUTPUT_FILE" | flatpak_annotate "$width"
    else
        run_step env FLATPAK_FANCY_OUTPUT=0 flatpak "$cmd" --user "$@" 2>&1 | tee -a "$FLATPAK_OUTPUT_FILE" | flatpak_annotate "$width"
    fi
}

# Sammelt aus der flatpak-Ausgabe veraltete (end-of-life) Laufzeitumgebungen und die Apps, die sie noch nutzen.
# Diese werden bewusst nicht entfernt; das Skript weist am Ende nur darauf hin.
FLATPAK_EOL_RUNTIMES=()
FLATPAK_EOL_APPS=()
collect_flatpak_eol() {
    local line entry in_apps="false"
    local -A seen=()
    while IFS= read -r line; do
        if [[ "$line" =~ runtime\ ([^[:space:]]+)\ branch\ ([^[:space:]]+)\ is\ end-of-life ]]; then
            entry="${BASH_REMATCH[1]}//${BASH_REMATCH[2]}"
            [[ -n "${seen[$entry]:-}" ]] || { seen[$entry]=1; FLATPAK_EOL_RUNTIMES+=("$entry"); }
            in_apps="false"
        elif [[ "$line" == *"using this runtime:"* || "$line" == *"using this extension:"* ]]; then
            in_apps="true"
        elif [[ "$in_apps" == "true" && "$line" =~ ^[[:space:]]+([^[:space:]]+)[[:space:]]*$ ]]; then
            entry="${BASH_REMATCH[1]}"
            [[ -n "${seen[$entry]:-}" ]] || { seen[$entry]=1; FLATPAK_EOL_APPS+=("$entry"); }
        else
            in_apps="false"
        fi
    done < "$FLATPAK_OUTPUT_FILE"
}

printf '\n'
info "Starte Flatpak-Updates..."
if command -v flatpak &>/dev/null; then
    FLATPAK_USER_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/flatpak"
    FLATPAK_XDG_DATA_DIRS="${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
    if [[ ":$FLATPAK_XDG_DATA_DIRS:" != *":/var/lib/flatpak/exports/share:"* \
        && ":$FLATPAK_XDG_DATA_DIRS:" != *":/var/lib/flatpak/exports/share/:"* ]]; then
        FLATPAK_XDG_DATA_DIRS="/var/lib/flatpak/exports/share:$FLATPAK_XDG_DATA_DIRS"
    fi
    FLATPAK_OUTPUT_FILE=$(mktemp)
    # Die Benutzerinstallation nur anfassen, wenn dort etwas installiert ist
    FLATPAK_SCOPES=(system)
    if [[ -n "$(flatpak list --user --columns=ref 2>/dev/null || true)" ]]; then
        FLATPAK_SCOPES+=(user)
    fi

    # Das '||' verhindert, dass set -e das Skript bei temporären Flatpak-Fehlern beendet
    for scope in "${FLATPAK_SCOPES[@]}"; do
        flatpak_step "$scope" update -y || {
            warning "Flatpak-Update ($scope) meldete einen Fehler (z.B. Repo unerreichbar)."
            [[ " ${UPDATE_WARNINGS[*]} " == *" Flatpak "* ]] || UPDATE_WARNINGS+=("Flatpak")
        }
    done
    if [[ "$RUN_AUTOREMOVE" == "true" ]]; then
        info "Entferne ungenutzte Flatpak-Laufzeitumgebungen..."
        # 'uninstall --unused' entfernt nur, was keine installierte App mehr braucht (auch keine EOL-Laufzeitumgebungen in Benutzung)
        for scope in "${FLATPAK_SCOPES[@]}"; do
            flatpak_step "$scope" uninstall --unused -y || {
                warning "Entfernen ungenutzter Flatpak-Laufzeitumgebungen ($scope) meldete einen Fehler."
                [[ " ${UPDATE_WARNINGS[*]} " == *" Flatpak-Aufräumen "* ]] || UPDATE_WARNINGS+=("Flatpak-Aufräumen")
            }
        done
    fi
    collect_flatpak_eol
else
    info "Flatpak ist nicht installiert. Übersprungen."
fi

printf '\n'
if [[ "$RUN_SNAP_UPDATE" == "true" ]]; then
    info "Starte Snap-Updates..."
    if command -v snap &>/dev/null; then
        if systemctl is-active --quiet snapd.service || systemctl is-active --quiet snapd.socket; then
            run_step sudo snap refresh || {
                warning "Snap-Update meldete einen Fehler."
                UPDATE_WARNINGS+=("Snap")
            }
        else
            warning "Snap ist zwar installiert, aber der snapd-Dienst ist nicht aktiv. Übersprungen."
        fi
    else
        info "Snap ist nicht installiert. Übersprungen."
    fi
else
    info "Snap-Updates sind nicht aktiviert (nutze --snap). Übersprungen."
fi

printf '\n'
FIRMWARE_UPDATED="false"
if [[ "$RUN_FIRMWARE_UPDATE" == "true" ]]; then
    info "Starte Firmware-Updates via fwupd..."
    if command -v fwupdmgr &>/dev/null; then
        # fwupdmgr meldet Exit-Code 2, wenn es nichts zu tun gibt
        fw_rc=0
        run_step sudo fwupdmgr refresh || fw_rc=$?
        if (( fw_rc == 0 || fw_rc == 2 )); then
            fw_rc=0
            # 'update' endet auch mit 0, wenn nichts installiert wurde. Daher vorher fragen, ob Updates anstehen.
            run_step sudo fwupdmgr get-updates --no-unreported-check || fw_rc=$?
        fi
        if (( fw_rc == 0 )); then
            # --no-reboot-check: sonst startet '-y' den Rechner sofort neu, falls ein Update das verlangt
            run_step sudo fwupdmgr update -y --no-reboot-check --no-unreported-check || fw_rc=$?
        fi
        if (( fw_rc == 2 )); then
            info "Keine Firmware-Updates verfügbar."
        elif (( fw_rc != 0 )); then
            warning "Firmware-Update meldete einen Fehler (Code $fw_rc)."
            UPDATE_WARNINGS+=("Firmware")
        elif [[ "$DRY_RUN" != "true" ]]; then
            # Eingespielte Updates, auch solche, die auf einen Neustart warten, listet 'get-updates' nicht mehr.
            # Geräte, die eine Benutzeraktion brauchen (z.B. Netzteil anschließen), stehen dagegen noch drin.
            if sudo fwupdmgr get-updates --no-unreported-check >/dev/null 2>&1; then
                warning "Nicht alle Firmware-Updates wurden eingespielt (z.B. weil ein Netzteil angeschlossen sein muss). Details stehen oben in der Ausgabe von fwupd."
                UPDATE_WARNINGS+=("Firmware")
            else
                FIRMWARE_UPDATED="true"
            fi
        fi
    else
        info "fwupd ist nicht installiert. Übersprungen."
    fi
else
    info "Firmware-Updates sind nicht aktiviert (nutze --firmware). Übersprungen."
fi

printf '\n'
info "Prüfe Systemstatus..."

# Sichere Kernel-Prüfung
CURRENT_KERNEL=$(uname -r)
LATEST_KERNEL=""
INSTALLED_KERNELS=()
if rpm -q kernel-core &>/dev/null; then
    mapfile -t INSTALLED_KERNELS < <(LC_ALL=C rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -V || true)
    if [[ ${#INSTALLED_KERNELS[@]} -gt 0 ]]; then
        LATEST_KERNEL=${INSTALLED_KERNELS[-1]}
    fi
fi

# Prüft, ob jeder installierte kernel-core auch in /boot eingerichtet ist (vmlinuz-<ver>, initramfs-<ver>.img und ein
# BLS-Booteintrag in loader/entries). Das erledigt das Posttrans-Skript des Kernels ('kernel-install add'). Wird eine
# DNF-Transaktion mittendrin abgebrochen, kann das fehlen: Das Paket gilt dann als installiert, der Bootloader kennt
# den Kernel aber nicht, und ein Neustart startet weiter den alten. Das Skript repariert nichts selbst, sondern nennt
# den Befehl dafür. Ergebnis in KERNEL_BOOT_BROKEN ("<ver>|<fehlende Teile>").
# - Liegt in /boot gar kein vmlinuz-*, nutzt das System eine andere Aufteilung (z.B. Unified Kernel Images auf der
#   EFI-Partition); dann entfällt die Prüfung.
# - loader/entries ist unter Fedora nur für root lesbar, daher wird es über sudo gelesen. Im Dry-Run (ohne Rechte)
#   oder wenn das Verzeichnis fehlt, entfällt nur die Prüfung der Booteinträge.
# UPDATE_SYSTEM_BOOT_DIR ersetzt /boot (für die Tests).
BOOT_DIR=${UPDATE_SYSTEM_BOOT_DIR:-/boot}
KERNEL_BOOT_BROKEN=()
check_kernel_boot_setup() {
    local ver entry listing have_bls="false" bls_found
    local -a missing=() entries=() vmlinuz=("$BOOT_DIR"/vmlinuz-*)
    [[ -e "${vmlinuz[0]}" ]] || return 0
    if [[ "$DRY_RUN" != "true" && -d "$BOOT_DIR/loader/entries" ]] \
        && listing=$(sudo ls -1 -- "$BOOT_DIR/loader/entries" 2>/dev/null); then
        have_bls="true"
        mapfile -t entries <<< "$listing"
    fi
    for ver in "${INSTALLED_KERNELS[@]}"; do
        missing=()
        [[ -e "$BOOT_DIR/vmlinuz-$ver" ]] || missing+=("vmlinuz-$ver")
        [[ -e "$BOOT_DIR/initramfs-$ver.img" ]] || missing+=("initramfs-$ver.img")
        if [[ "$have_bls" == "true" ]]; then
            bls_found="false"
            for entry in "${entries[@]}"; do
                if [[ "$entry" == "$ver.conf" || "$entry" == *"-$ver.conf" ]]; then
                    bls_found="true"
                    break
                fi
            done
            [[ "$bls_found" == "true" ]] || missing+=("Booteintrag")
        fi
        [[ ${#missing[@]} -eq 0 ]] || KERNEL_BOOT_BROKEN+=("$ver|$(join_list "${missing[@]}")")
    done
}
check_kernel_boot_setup
LATEST_KERNEL_BROKEN="false"
for broken in "${KERNEL_BOOT_BROKEN[@]}"; do
    if [[ "${broken%%|*}" == "$LATEST_KERNEL" ]]; then LATEST_KERNEL_BROKEN="true"; fi
done
[[ ${#KERNEL_BOOT_BROKEN[@]} -eq 0 ]] || UPDATE_WARNINGS+=("Kernel-Einrichtung")

# Nur ein installierter Kernel, der NEUER als der laufende ist, erfordert einen Neustart. Ein älterer
# (z.B. weil ein selbst gebauter oder Test-Kernel läuft) ist kein Grund dafür.
KERNEL_PENDING="false"
if [[ -n "$LATEST_KERNEL" && "$CURRENT_KERNEL" != "$LATEST_KERNEL" ]] \
    && [[ "$(printf '%s\n' "$CURRENT_KERNEL" "$LATEST_KERNEL" | sort -V | tail -n 1)" == "$LATEST_KERNEL" ]]; then
    KERNEL_PENDING="true"
fi

# Neustart-Logik mit exakter Return-Code-Auswertung
if [[ "$LATEST_KERNEL_BROKEN" == "true" ]]; then
    # Ein Neustart würde den neuesten Kernel nicht starten, der Bootloader kennt ihn ja nicht
    REBOOT_MSG="Neustart hilft noch nicht: Kernel $LATEST_KERNEL ist nicht vollständig in /boot eingerichtet. Erst die Einrichtung nachholen (Befehl siehe unten), dann neu starten."
    REBOOT_COLOR="$YELLOW"
    REBOOT_ICON="⚠"
elif [[ "$KERNEL_PENDING" == "true" ]]; then
    # Der neuere Kernel kann auch aus einem früheren Update stammen, nach dem noch nicht neu gestartet wurde
    REBOOT_MSG="System-Neustart empfohlen (neuerer Kernel $LATEST_KERNEL installiert, es läuft noch $CURRENT_KERNEL)."
    REBOOT_COLOR="$YELLOW"
    REBOOT_ICON="⚠"
elif [[ "$DRY_RUN" == "true" ]]; then
    REBOOT_MSG="Genauer Neustart-Status im Dry-Run nicht geprüft (erfordert Root-Rechte)."
    REBOOT_COLOR="$BLUE"
    REBOOT_ICON="ℹ"
elif [[ "$FIRMWARE_UPDATED" == "true" ]]; then
    REBOOT_MSG="System-Neustart empfohlen (Firmware aktualisiert; manche Updates werden erst beim Neustart eingespielt)."
    REBOOT_COLOR="$YELLOW"
    REBOOT_ICON="⚠"
elif NEEDS_RESTART_OUTPUT=$(sudo env LC_ALL=C dnf needs-restarting -r 2>&1); then
    REBOOT_MSG="Kein Neustart erforderlich."
    REBOOT_COLOR="$GREEN"
    REBOOT_ICON="✔"
else
    NEEDS_RESTART_RC=$?
    # Code 1 bedeutet "Neustart nötig", aber auch allgemeine Fehler (z.B. fehlendes Plugin unter dnf4)
    # enden mit 1. Daher zusätzlich den Ausgabetext prüfen; LC_ALL=C sorgt für englische Ausgabe.
    # Groß-/Kleinschreibung wird ignoriert, damit eine geänderte Schreibweise in dnf5 nicht stört.
    if (( NEEDS_RESTART_RC == 1 )) && [[ "${NEEDS_RESTART_OUTPUT,,}" == *"reboot is required"* ]]; then
        # needs-restarting vergleicht mit dem Systemstart, nicht mit diesem Lauf: Die Komponenten können auch
        # bei einem früheren Update aktualisiert worden sein. Die aufgelisteten Pakete ("  * kernel") nennen.
        restart_pkgs=()
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*\*[[:space:]]+([^[:space:]]+) ]] && restart_pkgs+=("${BASH_REMATCH[1]}")
        done <<< "$NEEDS_RESTART_OUTPUT"
        if [[ ${#restart_pkgs[@]} -gt 0 ]]; then
            REBOOT_MSG="System-Neustart empfohlen (seit dem letzten Systemstart aktualisiert: $(join_list "${restart_pkgs[@]}"))."
        else
            REBOOT_MSG="System-Neustart empfohlen (Systemkomponenten wurden seit dem letzten Systemstart aktualisiert)."
        fi
        REBOOT_COLOR="$YELLOW"
        REBOOT_ICON="⚠"
    else
        REBOOT_MSG="Neustartstatus unklar (fehlt evtl. das needs-restarting-Plugin: 'dnf5-plugins' bzw. bei dnf4 'python3-dnf-plugins-core'?)"
        REBOOT_COLOR="$RED"
        REBOOT_ICON="❓"
        warning "DNF-Prüfung fehlgeschlagen (Code $NEEDS_RESTART_RC): $NEEDS_RESTART_OUTPUT"
    fi
fi

# Finale Ausgabe im Terminal
printf '\n'
EXIT_CODE=0
if [[ "$DRY_RUN" == "true" ]]; then
    success "Dry-Run abgeschlossen. Es wurden keine Änderungen am System vorgenommen. ($(date '+%H:%M:%S'))"
elif [[ ${#UPDATE_WARNINGS[@]} -eq 0 ]]; then
    success "Alle vorgesehenen Update-Schritte wurden ohne Fehler ausgeführt. ($(date '+%H:%M:%S'))"
    NOTIFY_MSG="Alle vorgesehenen Update-Schritte wurden ohne Fehler ausgeführt."
else
    warning "Update mit Teilfehlern abgeschlossen (${UPDATE_WARNINGS[*]}). Bitte Terminalausgabe prüfen. ($(date '+%H:%M:%S'))"
    NOTIFY_MSG="Update abgeschlossen, aber mit Warnungen bei: ${UPDATE_WARNINGS[*]}. Bitte Terminal prüfen."
    EXIT_CODE=1
fi

printf '%b%s %s%b\n' "$REBOOT_COLOR" "$REBOOT_ICON" "$REBOOT_MSG" "$RESET"

for broken in "${KERNEL_BOOT_BROKEN[@]}"; do
    ver=${broken%%|*}
    warning "Kernel $ver ist installiert, aber nicht vollständig in /boot eingerichtet (fehlt: ${broken#*|}). Ein Neustart startet ihn nicht."
    printf '%b  Ursache: meist eine abgebrochene DNF-Transaktion, bei der das Einrichten des Kernels nicht mehr lief. Abhilfe: sudo kernel-install add %s /lib/modules/%s/vmlinuz%b\n' \
        "$YELLOW" "$ver" "$ver" "$RESET"
    if [[ "$ver" == "$LATEST_KERNEL" ]]; then
        printf '%b  Danach als Standard-Kernel festlegen und neu starten: sudo grubby --set-default /boot/vmlinuz-%s%b\n' \
            "$YELLOW" "$ver" "$RESET"
    fi
done

if [[ "$DNF_NETWORK_FAILED" == "true" ]]; then
    warning "Das DNF-Update wurde nicht ausgeführt: $(describe_dnf_network_failure)."
    printf '%b  Ursache: Netzwerk- bzw. DNS-Störung, auch nach %s weiteren Versuchen (kein Befund am System). Abhilfe: Verbindung prüfen, z.B. mit getent hosts %s, und das Skript erneut starten.%b\n' \
        "$YELLOW" "${#DNF_NET_RETRY_DELAYS[@]}" "${DNF_NET_HOSTS[0]}" "$RESET"
elif [[ "$DNF_UPGRADE_SKIPPED" == "true" ]]; then
    warning "Das DNF-Update wurde wegen kritischer Befunde der Vorabprüfung nicht ausgeführt. Details stehen oben."
fi

if (( DNF_UPGRADE_RC != 0 )); then
    explain_dnf_failure "$DNF_OUTPUT_FILE" "$DNF_UPGRADE_RC"
elif [[ ${#DNF_SKIPPED[@]} -gt 0 ]]; then
    warning "DNF hat Updates wegen Abhängigkeitskonflikten übersprungen: $(join_list "${DNF_SKIPPED[@]}")."
    if [[ ${#DNF_BLOCKERS[@]} -gt 0 ]]; then
        printf '%b  Ursache: Diese installierten Pakete setzen noch die alten Versionen voraus: %s. Abhilfe: auf ein passendes Update dieser Pakete warten oder sie entfernen. Details stehen oben in der DNF-Ausgabe.%b\n' \
            "$YELLOW" "$(join_list "${DNF_BLOCKERS[@]}")" "$RESET"
    else
        printf '%b  Details stehen oben in der DNF-Ausgabe.%b\n' "$YELLOW" "$RESET"
    fi
fi

if [[ ${#FLATPAK_EOL_RUNTIMES[@]} -gt 0 ]]; then
    eol_apps="unbekannt"
    if [[ ${#FLATPAK_EOL_APPS[@]} -gt 0 ]]; then
        eol_apps=$(IFS=,; printf '%s' "${FLATPAK_EOL_APPS[*]}")
        eol_apps=${eol_apps//,/, }
    fi
    printf '%bℹ Hinweis: Veraltete Flatpak-Laufzeitumgebungen (end-of-life) werden noch genutzt und bleiben daher installiert. Betroffene Apps: %s. Abhilfe schafft nur ein Update der App durch ihre Entwickler.%b\n' \
        "$BLUE" "$eol_apps" "$RESET"
fi

# Desktop-Benachrichtigung senden (nicht im Dry-Run und nur mit aktiver Desktop-Session, z.B. nicht über SSH)
if [[ "$DRY_RUN" != "true" ]] && command -v notify-send &>/dev/null && [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    notify-send "System-Update abgeschlossen" "$(printf "%s\n%s" "$NOTIFY_MSG" "$REBOOT_MSG")" -i system-software-update || true
fi

exit "$EXIT_CODE"
