#!/usr/bin/env bats
# Tests für update-system.sh. Alle Systembefehle (sudo, dnf, rpm, flatpak, ...) werden
# durch protokollierende Attrappen ersetzt, es wird also nichts am System verändert.
# Voraussetzung: Fedora (das Skript prüft /etc/fedora-release) und ein normaler Benutzer.

SCRIPT="$BATS_TEST_DIRNAME/../update-system.sh"

setup_file() {
    if [[ ! -r /etc/fedora-release ]]; then
        echo "Die Tests müssen auf Fedora laufen (/etc/fedora-release fehlt)." >&2
        return 1
    fi
    if [[ $EUID -eq 0 ]]; then
        echo "Die Tests müssen als normaler Benutzer laufen, das Skript verweigert root." >&2
        return 1
    fi
}

setup() {
    MOCKBIN="$BATS_TEST_TMPDIR/bin"
    CALLS="$BATS_TEST_TMPDIR/calls.log"
    mkdir -p "$MOCKBIN"
    : > "$CALLS"

    # Nur diese echten Werkzeuge stehen im PATH, damit lokal installierte
    # flatpak/snap/fwupdmgr/notify-send die Ergebnisse nicht beeinflussen.
    local tool
    for tool in cat date env ls mktemp rm sleep sort tail tee touch uname; do
        ln -s "$(command -v "$tool")" "$MOCKBIN/$tool"
    done

    mock sudo '[[ "$1" == -v || "$1" == -n ]] && exit 0; exec "$@"'
    mock dnf 'if [[ "$1" == needs-restarting ]]; then echo "${MOCK_NEEDS_RESTARTING_OUTPUT:-}"; exit "${MOCK_NEEDS_RESTARTING_RC:-0}"; fi
if [[ "$1" == upgrade && " $* " == *" --assumeno "* ]]; then [[ -n "${MOCK_DNF_PREVIEW_OUTPUT:-}" ]] && cat "$MOCK_DNF_PREVIEW_OUTPUT"; exit "${MOCK_DNF_PREVIEW_RC:-0}"; fi
if [[ "$1" == upgrade ]]; then [[ -n "${MOCK_DNF_UPGRADE_OUTPUT:-}" ]] && cat "$MOCK_DNF_UPGRADE_OUTPUT"; exit "${MOCK_DNF_UPGRADE_RC:-0}"; fi
exit 0'
    mock rpm '[[ -n "${MOCK_KERNEL:-}" ]] || exit 1; [[ "$*" == *--queryformat* ]] && echo "$MOCK_KERNEL"; exit 0'

    # Eigenes, leeres /boot, damit das echte /boot die Ergebnisse nicht beeinflusst (ohne vmlinuz-* keine Prüfung)
    BOOT="$BATS_TEST_TMPDIR/boot"
    mkdir -p "$BOOT"
    export UPDATE_SYSTEM_BOOT_DIR="$BOOT"
}

# Richtet Kernel <ver> in $BOOT vollständig ein: boot_kernel <ver> [ohne vmlinuz|initramfs|entry]
boot_kernel() {
    local ver=$1 skip=${2:-}
    mkdir -p "$BOOT/loader/entries"
    [[ "$skip" == vmlinuz ]] || : > "$BOOT/vmlinuz-$ver"
    [[ "$skip" == initramfs ]] || : > "$BOOT/initramfs-$ver.img"
    [[ "$skip" == entry ]] || : > "$BOOT/loader/entries/0123456789abcdef-$ver.conf"
}

# Legt eine Attrappe an, die ihren Aufruf in $CALLS protokolliert und dann <body> ausführt.
mock() {
    local name=$1 body=${2:-exit 0}
    printf '#!/bin/bash\necho "%s $*" >> "%s"\n%s\n' "$name" "$CALLS" "$body" > "$MOCKBIN/$name"
    chmod +x "$MOCKBIN/$name"
}

run_script() {
    run env -u DBUS_SESSION_BUS_ADDRESS -u NO_COLOR -u XDG_DATA_DIRS PATH="$MOCKBIN" /bin/bash "$SCRIPT" "$@" 3>&-
}

called() {
    grep -qxF -- "$1" "$CALLS" || { echo "Erwarteter Aufruf fehlt: $1" >&2; cat "$CALLS" >&2; return 1; }
}

not_called() {
    if grep -q -- "$1" "$CALLS"; then
        echo "Unerwarteter Aufruf: $1" >&2
        cat "$CALLS" >&2
        return 1
    fi
}

# --- Parameter -------------------------------------------------------------

@test "--help zeigt die Verwendung und endet mit 0" {
    run_script --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Verwendung: update-system.sh"* ]]
    [[ "$output" == *"--firmware"* ]]
}

@test "unbekannter Parameter endet mit 1" {
    run_script --gibtsnicht
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unbekannter Parameter: --gibtsnicht"* ]]
}

@test "--log ohne Dateipfad endet mit 1" {
    run_script --log
    [ "$status" -eq 1 ]
    [[ "$output" == *"Fehlendes Argument für --log"* ]]
}

@test "--log in einen nicht vorhandenen Ordner endet mit 1" {
    run_script --log "$BATS_TEST_TMPDIR/fehlt/update.log"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Kann nicht in Logdatei schreiben"* ]]
}

@test "--log schreibt die Ausgabe in die Logdatei" {
    local logfile="$BATS_TEST_TMPDIR/update.log"
    run_script --dry-run --log "$logfile"
    [ "$status" -eq 0 ]
    grep -q "Dry-Run abgeschlossen" "$logfile"
}

@test "--log schreibt keine Farbcodes, auch wenn ein Terminal angeschlossen ist" {
    command -v script >/dev/null || skip "'script' (util-linux) ist nicht installiert"
    local logfile="$BATS_TEST_TMPDIR/update.log"

    # Gegenprobe: Ohne --log erscheinen am Terminal Farben
    run script -qec "env -u NO_COLOR PATH='$MOCKBIN' /bin/bash '$SCRIPT' --dry-run" /dev/null 3>&-
    [ "$status" -eq 0 ]
    [[ "$output" == *$'\033['* ]]

    run script -qec "env -u NO_COLOR PATH='$MOCKBIN' /bin/bash '$SCRIPT' --dry-run --log '$logfile'" /dev/null 3>&-
    [ "$status" -eq 0 ]
    grep -q "Dry-Run abgeschlossen" "$logfile"
    [ "$(grep -c $'\033' "$logfile" || true)" -eq 0 ]
}

# --- Dry-Run ---------------------------------------------------------------

@test "Dry-Run ruft sudo nie auf und meldet keinen Update-Erfolg" {
    mock flatpak
    mock notify-send
    run env -u NO_COLOR DBUS_SESSION_BUS_ADDRESS=unix:path=/dev/null PATH="$MOCKBIN" \
        /bin/bash "$SCRIPT" --dry-run --autoremove 3>&-
    [ "$status" -eq 0 ]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo env LC_ALL=C dnf upgrade --refresh --assumeno"* ]]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo dnf upgrade -y"* ]]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo dnf autoremove -y"* ]]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo env FLATPAK_FANCY_OUTPUT=0 FLATPAK_USER_DIR="*"flatpak update --system -y"* ]]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo env FLATPAK_FANCY_OUTPUT=0 FLATPAK_USER_DIR="*"flatpak uninstall --system --unused -y"* ]]
    [[ "$output" == *"Dry-Run abgeschlossen"* ]]
    [[ "$output" != *"ohne Fehler ausgeführt"* ]]
    not_called "^sudo"
    # Nur das lesende 'flatpak list' ist im Dry-Run erlaubt
    not_called "^flatpak update"
    not_called "^flatpak uninstall"
    not_called "^notify-send"
}

# --- Normaler Lauf ---------------------------------------------------------

@test "normaler Lauf aktualisiert über sudo und meldet Erfolg" {
    run_script
    [ "$status" -eq 0 ]
    called "sudo -v"
    called "sudo env LC_ALL=C dnf upgrade --refresh --assumeno"
    called "sudo dnf upgrade -y"
    [[ "$output" == *"Vorabprüfung ohne kritische Befunde"* ]]
    not_called "autoremove"
    [[ "$output" == *"Alle vorgesehenen Update-Schritte wurden ohne Fehler ausgeführt"* ]]
    [[ "$output" == *"Kein Neustart erforderlich"* ]]
}

@test "Skript endet sofort, auch wenn die Ausgabe in eine Pipe geht" {
    local start=$SECONDS
    run_script
    [ "$status" -eq 0 ]
    [ $((SECONDS - start)) -lt 10 ]
}

@test "--autoremove führt dnf autoremove aus" {
    run_script --autoremove
    [ "$status" -eq 0 ]
    called "sudo dnf autoremove -y"
}

@test "Desktop-Benachrichtigung nur mit aktiver Session" {
    mock notify-send
    run_script
    not_called "^notify-send"

    run env DBUS_SESSION_BUS_ADDRESS=unix:path=/dev/null PATH="$MOCKBIN" /bin/bash "$SCRIPT" 3>&-
    [ "$status" -eq 0 ]
    grep -q "^notify-send System-Update abgeschlossen" "$CALLS"
}

# --- Flatpak & Snap --------------------------------------------------------

@test "fehlgeschlagenes Flatpak-Update ergibt Teilfehler und Exit-Code 1" {
    mock flatpak 'exit 1'
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (Flatpak)"* ]]
}

@test "Flatpak-Systeminstallation wird über sudo aktualisiert" {
    mock flatpak
    run_script
    [ "$status" -eq 0 ]
    grep -qx "sudo env FLATPAK_FANCY_OUTPUT=0 FLATPAK_USER_DIR=$HOME/.local/share/flatpak XDG_DATA_DIRS=/var/lib/flatpak/exports/share:/usr/local/share:/usr/share flatpak update --system -y" "$CALLS"
    called "flatpak update --system -y"
}

@test "Flatpak zeichnet keine Fortschrittstabelle (FLATPAK_FANCY_OUTPUT=0)" {
    mock flatpak 'echo "fancy $1=${FLATPAK_FANCY_OUTPUT:-}" >> "'"$CALLS"'"'
    run_script --autoremove
    [ "$status" -eq 0 ]
    called "fancy update=0"
    called "fancy uninstall=0"
}

@test "Flatpak-Benutzerinstallation wird nur aktualisiert, wenn dort etwas installiert ist" {
    mock flatpak
    run_script
    [ "$status" -eq 0 ]
    not_called "flatpak update --user"

    : > "$CALLS"
    mock flatpak '[[ "$1" == list && "$2" == --user ]] && echo app/org.example.App/x86_64/stable; exit 0'
    run_script --autoremove
    [ "$status" -eq 0 ]
    called "flatpak update --user -y"
    called "flatpak uninstall --user --unused -y"
    # Die Benutzerinstallation braucht keine Adminrechte
    not_called "^sudo .*--user"
}

@test "--autoremove entfernt ungenutzte Flatpak-Laufzeitumgebungen" {
    mock flatpak
    run_script --autoremove
    [ "$status" -eq 0 ]
    called "flatpak update --system -y"
    # FLATPAK_USER_DIR sorgt dafür, dass flatpak auch als root die Benutzer-Apps des Aufrufers berücksichtigt
    grep -qx "sudo env FLATPAK_FANCY_OUTPUT=0 FLATPAK_USER_DIR=$HOME/.local/share/flatpak XDG_DATA_DIRS=/var/lib/flatpak/exports/share:/usr/local/share:/usr/share flatpak uninstall --system --unused -y" "$CALLS"
}

@test "Flatpak-Aufräumen beachtet XDG_DATA_HOME für die Benutzerinstallation" {
    mock flatpak
    run env -u DBUS_SESSION_BUS_ADDRESS -u XDG_DATA_DIRS XDG_DATA_HOME="$BATS_TEST_TMPDIR/data" PATH="$MOCKBIN" /bin/bash "$SCRIPT" --autoremove 3>&-
    [ "$status" -eq 0 ]
    grep -q "^sudo env FLATPAK_FANCY_OUTPUT=0 FLATPAK_USER_DIR=$BATS_TEST_TMPDIR/data/flatpak XDG_DATA_DIRS=/var/lib/flatpak/exports/share:/usr/local/share:/usr/share flatpak uninstall" "$CALLS"
}

@test "genutzte EOL-Laufzeitumgebung wird nicht entfernt, nur erwähnt" {
    mock flatpak 'if [[ "$1" == update ]]; then
cat <<OUT
Info: runtime org.freedesktop.Platform branch 24.08 is end-of-life, with reason:
   org.freedesktop.Platform 24.08 is no longer receiving fixes and security updates.
Info: applications using this runtime:
   org.processing.pde

Info: runtime org.freedesktop.Platform.GL.default branch 24.08 is end-of-life, with reason:
   org.freedesktop.Platform 24.08 is no longer receiving fixes and security updates.
Info: applications using this extension:
   org.processing.pde
OUT
fi'
    run_script --autoremove
    [ "$status" -eq 0 ]
    [[ "$output" == *"Hinweis: Veraltete Flatpak-Laufzeitumgebungen (end-of-life) werden noch genutzt und bleiben daher installiert. Betroffene Apps: org.processing.pde."* ]]
    # Nur 'uninstall --unused', nie ein gezieltes Entfernen der EOL-Laufzeitumgebung
    not_called "^flatpak uninstall .*org.freedesktop"
    [ "$(grep -c '^flatpak uninstall' "$CALLS")" -eq 1 ]
}

@test "ohne EOL-Meldung von flatpak gibt es keinen EOL-Hinweis" {
    mock flatpak
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" != *"end-of-life"* ]]
}

@test "ohne --autoremove bleiben Flatpak-Laufzeitumgebungen unangetastet" {
    mock flatpak
    run_script
    [ "$status" -eq 0 ]
    not_called "^flatpak uninstall"
}

@test "Fehler beim Flatpak-Aufräumen ergibt Teilfehler und Exit-Code 1" {
    mock flatpak '[[ "$1" == uninstall ]] && exit 1; exit 0'
    run_script --autoremove
    [ "$status" -eq 1 ]
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (Flatpak-Aufräumen)"* ]]
}

@test "Flatpak-Fortschrittszeilen nennen die ID des gerade aktualisierten Eintrags" {
    mock flatpak 'if [[ "$1" == update ]]; then
cat <<OUT
Suche nach Aktualisierungen …


        ID                                  Zweig    Op   Entfernte Quelle   Herunterladen
 1.     org.freedesktop.Platform.GL.default 25.08    u    flathub            < 150,2 MB
 2.     org.mozilla.firefox                 stable   u    flathub            < 98,1 MB


Aktualisiere 1/2 …
Aktualisiere 1/2 …  ██████              30%  3,3 MB/s  00:12
Aktualisiere 2/2 …
Aktualisiere 2/2 …  ████████████████████ 100%  4,2 MB/s  00:00
Updating 2/2…
Aktualisiere 3/2 …
OUT
fi'
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Aktualisiere 1/2 org.freedesktop.Platform.GL.default …"$'\n'* ]]
    [[ "$output" == *"Aktualisiere 1/2 org.freedesktop.Platform.GL.default …  ██████              30%  3,3 MB/s  00:12"* ]]
    [[ "$output" == *"Aktualisiere 2/2 org.mozilla.firefox …  ████████████████████ 100%"* ]]
    # Englische Ausgabe (ohne Leerzeichen vor dem "…") wird ebenso ergänzt
    [[ "$output" == *"Updating 2/2 org.mozilla.firefox…"* ]]
    # Die Tabelle bleibt unverändert, unbekannte Nummern ebenso
    [[ "$output" == *" 2.     org.mozilla.firefox                 stable   u    flathub            < 98,1 MB"* ]]
    [[ "$output" == *"Aktualisiere 3/2 …"* ]]
    # Ohne Terminal keine überschriebenen Zeilen
    [[ "$output" != *$'\r'* ]]
}

# flatpak-Attrappe mit zwei Einträgen und mehreren Fortschrittszeilen pro Eintrag
mock_flatpak_progress() {
    mock flatpak 'if [[ "$1" == update ]]; then
cat <<OUT
        ID                                  Zweig    Op   Entfernte Quelle   Herunterladen
 1.     org.freedesktop.Platform.GL.default 25.08    u    flathub            < 150,2 MB
 2.     org.mozilla.firefox                 stable   u    flathub            < 98,1 MB

Aktualisiere 1/2 …
Aktualisiere 1/2 …  ██████              30%  3,3 MB/s  00:12
Aktualisiere 1/2 …  ████████████████████ 100%  4,2 MB/s  00:00
Aktualisiere 2/2 …
Aktualisiere 2/2 …  ████████████████████ 100%  4,2 MB/s  00:00
Info: runtime org.example.Platform branch 1.0 is end-of-life, with reason:
OUT
fi'
}

# Gekürzte echte Ausgabe von dnf5 (Fedora 45): Der Spiegelserver hatte pipewire/nss für i686 schon in der neuen
# Version, für x86_64 noch nicht. RPM bricht die Transaktion wegen Dateikonflikten ab, dnf endet mit Code 1.
write_dnf_multilib_conflict_output() {
    export MOCK_DNF_UPGRADE_OUTPUT="$BATS_TEST_TMPDIR/dnf-upgrade.txt"
    export MOCK_DNF_UPGRADE_RC=1
    cat > "$MOCK_DNF_UPGRADE_OUTPUT" <<'EOF'
[22/22] Gesamt                          100% |   0.0   B/s |   0.0   B |  00m00s
Transaktion wird ausgeführt
Transaktion fehlgeschlagen: RPM-Transaktion fehlgeschlagen.
  - Datei /usr/share/man/man5/pipewire-client.conf.5.gz aus der Installation von pipewire-libs-1.6.12-1.fc45.i686 kollidiert mit der Datei aus dem Paket pipewire-libs-1.6.11-1.fc45.x86_64
  - Datei /usr/share/pipewire/client.conf aus der Installation von pipewire-libs-1.6.12-1.fc45.i686 kollidiert mit der Datei aus dem Paket pipewire-libs-1.6.11-1.fc45.x86_64
  - Datei /usr/share/man/man5/cert9.db.5.gz aus der Installation von nss-3.134.0-1.fc45.i686 kollidiert mit der Datei aus dem Paket nss-3.133.0-1.fc45.x86_64
  - Datei /usr/share/doc/pipewire/NEWS aus der Installation von pipewire-1.6.12-1.fc45.i686 kollidiert mit der Datei aus dem Paket pipewire-1.6.11-1.fc45.x86_64
EOF
}

@test "fehlgeschlagenes DNF-Update wird genau einmal gemeldet, die übrigen Schritte laufen weiter" {
    write_dnf_multilib_conflict_output
    mock flatpak
    run_script --autoremove
    [ "$status" -eq 1 ]
    # Kein (doppelter) Abbruch über den ERR-Trap
    [[ "$output" != *"Fehler in Zeile"* ]]
    [[ "$output" != *"Update abgebrochen"* ]]
    [ "$(grep -c "Das DNF-Update ist fehlgeschlagen (Code 1)" <<< "$output")" -eq 1 ]
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (DNF-Update fehlgeschlagen)"* ]]
    [[ "$output" == *"DNF 'autoremove' entfällt, weil das DNF-Update fehlgeschlagen ist."* ]]
    not_called "sudo dnf autoremove"
    called "flatpak update --system -y"
    # Die DNF-Ausgabe selbst bleibt sichtbar
    [[ "$output" == *"RPM-Transaktion fehlgeschlagen"* ]]
}

@test "Dateikonflikt durch Multilib-Versatz wird erklärt und nennt einen Ausweg mit --exclude" {
    write_dnf_multilib_conflict_output
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dateikonflikten zwischen 32- und 64-Bit-Paketen gescheitert: pipewire-libs, nss, pipewire. DNF hat deshalb nichts installiert."* ]]
    [[ "$output" == *"(z.B. pipewire-libs: neu 1.6.12-1.fc45.i686, installiert 1.6.11-1.fc45.x86_64)"* ]]
    [[ "$output" == *"vorübergehendes Problem der Paketquelle"* ]]
    [[ "$output" == *"update-system.sh --exclude 'pipewire*,nss*'"* ]]
    # Es wird nichts entfernt
    not_called "remove"
}

@test "englische Dateikonflikt-Meldung ohne Multilib-Bezug wird allgemein erklärt" {
    export MOCK_DNF_UPGRADE_OUTPUT="$BATS_TEST_TMPDIR/dnf-upgrade.txt"
    export MOCK_DNF_UPGRADE_RC=1
    cat > "$MOCK_DNF_UPGRADE_OUTPUT" <<'EOF'
Transaction failed: Rpm transaction failed.
  - file /usr/bin/foo from install of foo-tools-2.0-1.fc45.x86_64 conflicts with file from package bar-1.0-1.fc45.x86_64
EOF
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dateikonflikten zwischen Paketen gescheitert: foo-tools."* ]]
    [[ "$output" != *"32- und 64-Bit"* ]]
    [[ "$output" == *"--exclude 'foo*'"* ]]
}

@test "anderer DNF-Fehler verweist auf die DNF-Ausgabe" {
    export MOCK_DNF_UPGRADE_OUTPUT="$BATS_TEST_TMPDIR/dnf-upgrade.txt"
    export MOCK_DNF_UPGRADE_RC=1
    echo "Error: Something went wrong" > "$MOCK_DNF_UPGRADE_OUTPUT"
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" != *"Fehler in Zeile"* ]]
    [[ "$output" == *"Details stehen oben in der DNF-Ausgabe."* ]]
    [[ "$output" != *"Dateikonflikt"* ]]
}

@test "--exclude wird an Vorabprüfung und DNF-Update weitergegeben" {
    run_script --exclude 'pipewire*,nss*' --exclude foo
    [ "$status" -eq 0 ]
    called "sudo env LC_ALL=C dnf upgrade --refresh --assumeno --exclude=pipewire*,nss* --exclude=foo"
    called "sudo dnf upgrade -y --exclude=pipewire*,nss* --exclude=foo"
    [[ "$output" == *"Ausgelassen (--exclude): pipewire*,nss*, foo"* ]]
}

@test "--exclude ohne Muster endet mit 1" {
    run_script --exclude
    [ "$status" -eq 1 ]
    [[ "$output" == *"Fehlendes Argument für --exclude"* ]]
}

# Startet das Skript in einem Pseudo-Terminal mit der angegebenen Spaltenzahl.
run_script_in_terminal() {
    local cols=$1
    ln -sf "$(command -v stty)" "$MOCKBIN/stty"
    run bash -c "script -qec \"stty cols $cols; env -u DBUS_SESSION_BUS_ADDRESS LANG=C.UTF-8 PATH='$MOCKBIN' /bin/bash '$SCRIPT'\" /dev/null </dev/null" 3>&-
}

@test "Flatpak-Fortschritt bleibt im Terminal pro Eintrag in einer Zeile" {
    command -v script >/dev/null || skip "'script' (util-linux) ist nicht installiert"
    mock_flatpak_progress
    run_script_in_terminal 200
    [ "$status" -eq 0 ]
    local el=$'\033[K' cr=$'\r'
    # Jede Fortschrittszeile überschreibt die vorige desselben Eintrags (kein Zeilenumbruch dazwischen)
    [[ "$output" == *"${cr}Aktualisiere 1/2 org.freedesktop.Platform.GL.default …${el}${cr}Aktualisiere 1/2 org.freedesktop.Platform.GL.default …  ██████              30%  3,3 MB/s  00:12${el}${cr}Aktualisiere 1/2 org.freedesktop.Platform.GL.default …  ████████████████████ 100%"* ]]
    # Erst beim nächsten Eintrag folgt ein Zeilenumbruch
    [[ "$output" == *"100%  4,2 MB/s  00:00${el}"$'\r\n\r'"Aktualisiere 2/2 org.mozilla.firefox …${el}${cr}Aktualisiere 2/2 org.mozilla.firefox …  ████"* ]]
    # Andere Meldungen beginnen in einer eigenen Zeile und werden weiter ausgewertet (EOL-Hinweis)
    [[ "$output" == *"00:00${el}"$'\r\n'"Info: runtime org.example.Platform branch 1.0 is end-of-life"* ]]
    [[ "$output" == *"Veraltete Flatpak-Laufzeitumgebungen"* ]]
}

@test "Flatpak-Fortschritt wird im schmalen Terminal gekürzt, zuerst in der ID" {
    command -v script >/dev/null || skip "'script' (util-linux) ist nicht installiert"
    mock_flatpak_progress
    local el=$'\033[K' cr=$'\r'
    # 80 Spalten: die ID wird in der Mitte gekürzt, der Balken bleibt
    run_script_in_terminal 80
    [ "$status" -eq 0 ]
    [[ "$output" == *"${cr}Aktualisiere 1/2 org.freed….default …  ██████              30%  3,3 MB/s  00:12${el}"* ]]
    # 60 Spalten: zusätzlich entfällt der Balken, Prozent und Rate bleiben sichtbar
    run_script_in_terminal 60
    [ "$status" -eq 0 ]
    [[ "$output" == *"${cr}Aktualisiere 1/2 org.freed….default …  30%  3,3 MB/s  00:12${el}"* ]]
    [[ "$output" == *"${cr}Aktualisiere 2/2 org.mozi….firefox …  100%  4,2 MB/s  00:00${el}"* ]]
    # Zeilen, die passen, bleiben vollständig
    [[ "$output" == *"${cr}Aktualisiere 2/2 org.mozilla.firefox …${el}"* ]]
}

@test "XDG_DATA_DIRS des Aufrufers wird an flatpak über sudo weitergegeben" {
    mock flatpak
    # Bereits enthalten: unverändert weitergeben
    run env -u DBUS_SESSION_BUS_ADDRESS XDG_DATA_DIRS=/home/x/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/share \
        PATH="$MOCKBIN" /bin/bash "$SCRIPT" 3>&-
    [ "$status" -eq 0 ]
    grep -q "^sudo env .* XDG_DATA_DIRS=/home/x/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/share flatpak update --system -y$" "$CALLS"

    # Fehlt das Exportverzeichnis, wird es vorangestellt
    : > "$CALLS"
    run env -u DBUS_SESSION_BUS_ADDRESS XDG_DATA_DIRS=/usr/share PATH="$MOCKBIN" /bin/bash "$SCRIPT" 3>&-
    [ "$status" -eq 0 ]
    grep -q "^sudo env .* XDG_DATA_DIRS=/var/lib/flatpak/exports/share:/usr/share flatpak update --system -y$" "$CALLS"
}

@test "fehlendes Flatpak ist nur ein Hinweis" {
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Flatpak ist nicht installiert. Übersprungen."* ]]
}

@test "Snap wird bei inaktivem snapd übersprungen" {
    mock snap
    mock systemctl 'exit 3'
    run_script --snap
    [ "$status" -eq 0 ]
    [[ "$output" == *"snapd-Dienst ist nicht aktiv"* ]]
    not_called "^snap refresh"
}

@test "Snap wird bei aktivem snapd aktualisiert" {
    mock snap
    mock systemctl
    run_script --snap
    [ "$status" -eq 0 ]
    called "sudo snap refresh"
}

# --- Firmware --------------------------------------------------------------

# fwupdmgr-Attrappe, Exit-Codes je Unterbefehl über Umgebungsvariablen steuerbar.
# 'get-updates' liefert beim ersten Aufruf MOCK_FW_GET_UPDATES_RC (Standard 0 = Updates verfügbar),
# bei jedem weiteren Aufruf MOCK_FW_AFTER_RC (Standard 2 = alles eingespielt).
mock_fwupd() {
    mock fwupdmgr 'case "$1" in
    refresh) exit "${MOCK_FW_REFRESH_RC:-0}" ;;
    get-updates)
        if [[ -e "$0.state" ]]; then exit "${MOCK_FW_AFTER_RC:-2}"; fi
        touch "$0.state"
        exit "${MOCK_FW_GET_UPDATES_RC:-0}" ;;
    update) exit "${MOCK_FW_UPDATE_RC:-0}" ;;
esac'
}

@test "Firmware wird ohne --firmware nicht angefasst" {
    mock_fwupd
    run_script
    [ "$status" -eq 0 ]
    not_called "^fwupdmgr"
}

@test "Firmware-Update startet den Rechner nie selbst neu" {
    mock_fwupd
    run_script --firmware
    [ "$status" -eq 0 ]
    called "sudo fwupdmgr refresh"
    called "sudo fwupdmgr get-updates --no-unreported-check"
    called "sudo fwupdmgr update -y --no-reboot-check --no-unreported-check"
    [[ "$output" == *"Neustart empfohlen (Firmware aktualisiert"* ]]
}

@test "Firmware: ohne verfügbare Updates wird nichts installiert und kein Neustart empfohlen" {
    export MOCK_FW_GET_UPDATES_RC=2
    mock_fwupd
    run_script --firmware
    [ "$status" -eq 0 ]
    not_called "^fwupdmgr update"
    [[ "$output" == *"Keine Firmware-Updates verfügbar"* ]]
    [[ "$output" == *"Kein Neustart erforderlich"* ]]
}

@test "Firmware: bereits aktuelle Metadaten (refresh mit Code 2) sind kein Fehler" {
    export MOCK_FW_REFRESH_RC=2
    mock_fwupd
    run_script --firmware
    [ "$status" -eq 0 ]
    called "sudo fwupdmgr update -y --no-reboot-check --no-unreported-check"
}

@test "Firmware: nicht eingespielte Updates (z.B. ohne Netzteil) ergeben eine Warnung statt Neustart-Empfehlung" {
    export MOCK_FW_AFTER_RC=0
    mock_fwupd
    run_script --firmware
    [ "$status" -eq 1 ]
    [[ "$output" == *"Nicht alle Firmware-Updates wurden eingespielt"* ]]
    [[ "$output" != *"Firmware aktualisiert"* ]]
}

@test "Firmware: Fehler beim Einspielen ergibt Teilfehler und Exit-Code 1" {
    export MOCK_FW_UPDATE_RC=1
    mock_fwupd
    run_script --firmware
    [ "$status" -eq 1 ]
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (Firmware)"* ]]
}

@test "Firmware: Fehler beim Aktualisieren der Metadaten überspringt das Update" {
    export MOCK_FW_REFRESH_RC=1
    mock_fwupd
    run_script --firmware
    [ "$status" -eq 1 ]
    not_called "^fwupdmgr get-updates"
    not_called "^fwupdmgr update"
}

@test "Firmware: fehlendes fwupd ist nur ein Hinweis" {
    run_script --firmware
    [ "$status" -eq 0 ]
    [[ "$output" == *"fwupd ist nicht installiert"* ]]
}

@test "Firmware: Dry-Run zeigt die Befehle nur an" {
    mock_fwupd
    run_script --firmware --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo fwupdmgr get-updates --no-unreported-check"* ]]
    [[ "$output" == *"[DRY-RUN] Würde ausführen: sudo fwupdmgr update -y --no-reboot-check"* ]]
    not_called "^fwupdmgr"
}

# --- Von DNF übersprungene Pakete -----------------------------------------

# Gekürzte echte Ausgabe von dnf5 (Fedora 44) mit zwei Konflikten aus Fremdquellen
write_dnf_conflict_output() {
    export MOCK_DNF_UPGRADE_OUTPUT="$BATS_TEST_TMPDIR/dnf-upgrade.txt"
    cat > "$MOCK_DNF_UPGRADE_OUTPUT" <<'EOF'
Paketquellen geladen.
Problem 1: installiertes Paket libheif-freeworld-1.23.6-1.fc44.x86_64 benötigt libheif(x86-64) = 1.23.6, aber keiner der Anbieter kann installiert werden
  - libheif-1.23.7-1.fc44.x86_64 kann aus updates und libheif-1.23.6-1.fc44.x86_64 aus @System nicht zusammen installiert werden
Problem 2: installiertes Paket plasma-applet-appgrid-1.9.6-1.fc44.x86_64 benötigt libPlasma.so.7()(64bit), aber keiner der Anbieter kann installiert werden
  - libplasma-6.8.2-1.fc44.x86_64 kann aus updates und libplasma-6.7.5-1.fc44.x86_64 aus @System nicht zusammen installiert werden
Problem 3: Problem mit installiertem Paket
  - installiertes Paket plasma-applet-appgrid-1.9.6-1.fc44.x86_64 benötigt libPlasma.so.7()(64bit), aber keiner der Anbieter kann installiert werden
  - Paket plasma-applet-appgrid-1.9.6-1.fc44.x86_64 aus copr:copr.fedorainfracloud.org:scujas:plasma-applet-appgrid benötigt libPlasma.so.7()(64bit), aber keiner der Anbieter kann installiert werden
  - Paket bluedevil-6.8.2-1.fc44.x86_64 aus updates benötigt libPlasma.so.8()(64bit), aber keiner der Anbieter kann installiert werden
Problem 4: Problem mit installiertem Paket
  - installiertes Paket libheif-freeworld-1.23.6-1.fc44.x86_64 benötigt libheif(x86-64) = 1.23.6, aber keiner der Anbieter kann installiert werden
  - Paket libheif-freeworld-1.23.6-1.fc44.x86_64 aus rpmfusion-free-updates benötigt libheif(x86-64) = 1.23.6, aber keiner der Anbieter kann installiert werden
  - Paket libheif-freeworld-1.21.2-3.fc44.x86_64 aus rpmfusion-free benötigt libheif(x86-64) = 1.21.2, aber keiner der Anbieter kann installiert werden

Paket                                                   Architektur Version                                                 Paketquelle                                                Größe
Pakete mit Konflikten werden übersprungen:
 libheif                                                x86_64      1.23.7-1.fc44                                           updates                                                  2.4 MiB
 libheif-ffmpeg                                         x86_64      1.23.7-1.fc44                                           updates                                                 32.0 KiB
 libplasma                                              x86_64      6.8.2-1.fc44                                            updates                                                  6.8 MiB
 libheif                                                x86_64      1.21.2-1.fc44                                           fedora                                                   1.8 MiB
Pakete mit nicht auflösbaren Abhängigkeiten werden übersprungen:
 bluedevil                                              x86_64      6.8.2-1.fc44                                            updates                                                  2.7 MiB
 libheif-freeworld                                      x86_64      1.21.2-3.fc44                                           rpmfusion-free                                         185.7 KiB
 plasma-applet-appgrid                                  x86_64      1.7.10-1.fc44                                           copr:copr.fedorainfracloud.org:scujas:plasma-applet-ap   1.3 MiB

Nichts zu tun.
EOF
}

@test "von DNF übersprungene Pakete ergeben Warnung samt Verursacher und Exit-Code 1" {
    write_dnf_conflict_output
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" != *"ohne Fehler ausgeführt"* ]]
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (DNF-Konflikte)"* ]]
    [[ "$output" == *"DNF hat Updates wegen Abhängigkeitskonflikten übersprungen: libheif, libheif-ffmpeg, libplasma, bluedevil."* ]]
    [[ "$output" == *"Ursache: Diese installierten Pakete setzen noch die alten Versionen voraus: libheif-freeworld (rpmfusion-free-updates), plasma-applet-appgrid (copr:copr.fedorainfracloud.org:scujas:plasma-applet-appgrid)."* ]]
    # Die DNF-Ausgabe selbst bleibt sichtbar
    [[ "$output" == *"Nichts zu tun."* ]]
}

@test "englische DNF-Ausgabe (dnf4) wird ebenfalls erkannt" {
    export MOCK_DNF_UPGRADE_OUTPUT="$BATS_TEST_TMPDIR/dnf-upgrade.txt"
    cat > "$MOCK_DNF_UPGRADE_OUTPUT" <<'EOF'
 Problem: installed package foo-ext-1.0-1.fc44.x86_64 requires foo = 1.0, but none of the providers can be installed
  - package foo-ext-1.0-1.fc44.x86_64 from thirdparty requires foo = 1.0, but none of the providers can be installed
================================================================================
 Package          Arch          Version             Repository          Size
================================================================================
Skipping packages with conflicts:
(add '--best --allowerasing' to command line to force their upgrade):
 foo              x86_64        2.0-1.fc44          updates             1.0 M

Nothing to do.
EOF
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"übersprungen: foo."* ]]
    [[ "$output" == *"voraus: foo-ext (thirdparty)."* ]]
}

@test "ohne übersprungene Pakete gibt es keine DNF-Warnung" {
    export MOCK_DNF_UPGRADE_OUTPUT="$BATS_TEST_TMPDIR/dnf-upgrade.txt"
    printf 'Paketquellen geladen.\nNichts zu tun.\n' > "$MOCK_DNF_UPGRADE_OUTPUT"
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" != *"übersprungen:"* ]]
    [[ "$output" == *"ohne Fehler ausgeführt"* ]]
}

@test "farbige DNF-Ausgabe (--color=always) wird ebenfalls ausgewertet" {
    write_dnf_conflict_output
    # Überschriften fett, Paketnamen farbig, wie libsmartcols sie bei --color=always ausgibt
    sed -i -e 's/^\(Pakete mit .*:\)$/\x1b[1m\1\x1b[0m/' \
        -e 's/^ \(lib[a-z-]*\|bluedevil\|plasma-applet-appgrid\)\( \+\)/ \x1b[1;32m\1\x1b[0m\2/' "$MOCK_DNF_UPGRADE_OUTPUT"
    grep -q $'\e\\[1m' "$MOCK_DNF_UPGRADE_OUTPUT"
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"DNF hat Updates wegen Abhängigkeitskonflikten übersprungen: libheif, libheif-ffmpeg, libplasma, bluedevil."* ]]
    [[ "$output" == *"libheif-freeworld (rpmfusion-free-updates)"* ]]
}

@test "farbige Vorschau: entfernte Pakete und Abbruch durch --assumeno werden erkannt" {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    export MOCK_DNF_PREVIEW_RC=1
    printf '\e[1mRemoving:\e[0m\n \e[31mfoo\e[0m   x86_64   1.0-1.fc44   @System   1.0 MiB\n\e[1mOperation aborted by the user.\e[0m\n' > "$MOCK_DNF_PREVIEW_OUTPUT"
    run_script
    [[ "$output" == *"DNF würde Pakete entfernen: foo."* ]]
    [[ "$output" != *"Vorabprüfung von DNF ist fehlgeschlagen"* ]]
}

# Startet das Skript in einem Pseudo-Terminal (über 'script' aus util-linux): run_script_tty [env-Zuweisungen] -- [Skript-Argumente]
run_script_tty() {
    local script_bin args="" arg
    script_bin=$(command -v script) || skip "script (util-linux) fehlt"
    local -a envs=()
    while [[ $# -gt 0 && "$1" != -- ]]; do envs+=("$1"); shift; done
    [[ "${1:-}" == -- ]] && shift
    for arg in "$@"; do args+=" $(printf '%q' "$arg")"; done
    run env -u DBUS_SESSION_BUS_ADDRESS -u NO_COLOR -u XDG_DATA_DIRS "${envs[@]}" PATH="$MOCKBIN" \
        "$script_bin" -qec "/bin/bash $(printf '%q' "$SCRIPT")$args" /dev/null 3>&-
}

@test "im Terminal fordert das Skript DNF-Farben an, ohne Terminal nicht" {
    run_script
    called "sudo dnf upgrade -y"
    called "sudo env LC_ALL=C dnf upgrade --refresh --assumeno"
    : > "$CALLS"
    run_script_tty
    called "sudo dnf upgrade -y --color=always"
    called "sudo env LC_ALL=C dnf upgrade --refresh --assumeno --color=always"
}

@test "NO_COLOR und --log verhindern DNF-Farben auch im Terminal" {
    run_script_tty NO_COLOR=1
    called "sudo dnf upgrade -y"
    : > "$CALLS"
    run_script_tty -- --log "$BATS_TEST_TMPDIR/log.txt"
    called "sudo dnf upgrade -y"
}

# --- Vorabprüfung und Rückfrage bei kritischen DNF-Befunden ---------------

# Vorschau (LC_ALL=C, --assumeno) wie im Fall von libplasma: Plasma würde nur teilweise aktualisiert
write_dnf_preview_partial_plasma() {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    export MOCK_DNF_PREVIEW_RC=1
    cat > "$MOCK_DNF_PREVIEW_OUTPUT" <<'EOF'
Repositories loaded.
Problem: installed package plasma-applet-appgrid-1.9.6-1.fc44.x86_64 requires libPlasma.so.7()(64bit), but none of the providers can be installed
  - package plasma-applet-appgrid-1.9.6-1.fc44.x86_64 from copr:copr.fedorainfracloud.org:scujas:plasma-applet-appgrid requires libPlasma.so.7()(64bit), but none of the providers can be installed
Package                  Arch    Version         Repository      Size
Upgrading:
 plasma-workspace        x86_64  6.8.2-1.fc44    updates     12.0 MiB
   replacing plasma-workspace x86_64 6.7.5-1.fc44 updates    11.9 MiB
Skipping packages with conflicts:
 libplasma               x86_64  6.8.2-1.fc44    updates      6.8 MiB

Transaction Summary:
 Upgrading:          1 package
 Replacing:          1 package
 Skipping:           1 package

Total size of inbound packages is 12 MiB. Need to download 12 MiB.
After this operation, 100 KiB extra will be used (install 12 MiB, remove 11.9 MiB).
Operation aborted by the user.
EOF
}

@test "Vorabprüfung: übersprungenes Kernpaket ohne Terminal bricht das DNF-Update sicher ab" {
    write_dnf_preview_partial_plasma
    mock flatpak
    run_script --autoremove
    [ "$status" -eq 1 ]
    [[ "$output" == *"kritische Punkte gefunden"* ]]
    [[ "$output" == *"Teil-Update von Kernpaketen: DNF würde diese Updates überspringen, den Rest aber einspielen: libplasma."* ]]
    [[ "$output" == *"Ursache: plasma-applet-appgrid (copr:copr.fedorainfracloud.org:scujas:plasma-applet-appgrid)"* ]]
    [[ "$output" == *"Keine Rückfrage möglich"* ]]
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (DNF-Update nicht ausgeführt)"* ]]
    [[ "$output" == *"Das DNF-Update wurde wegen kritischer Befunde der Vorabprüfung nicht ausgeführt"* ]]
    # Die Vorschau von DNF wird angezeigt
    [[ "$output" == *"Skipping packages with conflicts:"* ]]
    not_called "sudo dnf upgrade -y"
    not_called "autoremove"
    # Die übrigen Schritte laufen weiter
    called "flatpak update --system -y"
}

@test "Vorabprüfung: --yes führt das DNF-Update trotz kritischer Befunde aus" {
    write_dnf_preview_partial_plasma
    run_script --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"kritische Punkte gefunden"* ]]
    [[ "$output" == *"Fahre trotzdem fort (--yes)"* ]]
    called "sudo dnf upgrade -y"
}

@test "Vorabprüfung: Rückfrage im Terminal, 'n' überspringt und 'j' führt das DNF-Update aus" {
    command -v script >/dev/null || skip "'script' (util-linux) ist nicht installiert"
    write_dnf_preview_partial_plasma

    run bash -c "printf 'n\n' | script -qec \"env -u DBUS_SESSION_BUS_ADDRESS PATH='$MOCKBIN' /bin/bash '$SCRIPT'\" /dev/null" 3>&-
    [ "$status" -eq 1 ]
    [[ "$output" == *"Trotzdem mit dem DNF-Update fortfahren? [j/N]"* ]]
    [[ "$output" == *"DNF-Update auf Wunsch übersprungen"* ]]
    not_called "sudo dnf upgrade -y"

    run bash -c "printf 'j\n' | script -qec \"env -u DBUS_SESSION_BUS_ADDRESS PATH='$MOCKBIN' /bin/bash '$SCRIPT'\" /dev/null" 3>&-
    [ "$status" -eq 0 ]
    [[ "$output" == *"Trotzdem mit dem DNF-Update fortfahren? [j/N]"* ]]
    # Im Terminal fordert das Skript DNF-Farben an
    called "sudo dnf upgrade -y --color=always"
}

@test "Vorabprüfung: übersprungene Pakete außerhalb der Kernpakete lösen keine Rückfrage aus" {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    cat > "$MOCK_DNF_PREVIEW_OUTPUT" <<'EOF'
Problem: installed package libheif-freeworld-1.23.6-1.fc44.x86_64 requires libheif(x86-64) = 1.23.6, but none of the providers can be installed
Package                  Arch    Version         Repository      Size
Skipping packages with conflicts:
 libheif                 x86_64  1.23.7-1.fc44   updates      2.4 MiB

Nothing to do.
EOF
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" != *"kritische Punkte"* ]]
    [[ "$output" == *"Vorabprüfung ohne kritische Befunde"* ]]
    called "sudo dnf upgrade -y"
}

@test "Vorabprüfung: Entfernen und Herabstufen von Paketen gelten als kritisch" {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    export MOCK_DNF_PREVIEW_RC=1
    cat > "$MOCK_DNF_PREVIEW_OUTPUT" <<'EOF'
Package                  Arch    Version         Repository      Size
Upgrading:
 foo                     x86_64  2.0-1.fc44      updates      1.0 MiB
   replacing foo         x86_64  1.0-1.fc44      updates      1.0 MiB
Removing:
 old-tool                x86_64  1.0-1.fc44      @System      1.0 MiB
Removing dependent packages:
 old-plugin              x86_64  1.0-1.fc44      @System      1.0 MiB
Downgrading:
 bar                     x86_64  0.9-1.fc44      updates      1.0 MiB
   replacing bar         x86_64  1.0-1.fc44      updates      1.0 MiB

Transaction Summary:
 Upgrading:          1 package
 Removing:           2 packages
 Downgrading:        1 package
Operation aborted by the user.
EOF
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"DNF würde Pakete entfernen: old-tool, old-plugin."* ]]
    [[ "$output" == *"DNF würde Pakete auf eine ältere Version herabstufen: bar."* ]]
    [[ "$output" != *"Teil-Update von Kernpaketen"* ]]
    not_called "sudo dnf upgrade -y"
}

@test "Vorabprüfung: Fehler von DNF gilt als kritisch" {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    export MOCK_DNF_PREVIEW_RC=1
    echo "Failed to download metadata for repo 'updates'" > "$MOCK_DNF_PREVIEW_OUTPUT"
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Die Vorabprüfung von DNF ist fehlgeschlagen (Code 1)"* ]]
    [[ "$output" == *"Failed to download metadata"* ]]
    not_called "sudo dnf upgrade -y"
}

# Vorschau, bei der keine Paketquelle erreichbar ist (DNS gestört), gekürzt aus einer echten dnf5-Ausgabe
write_dnf_preview_dns_failure() {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    export MOCK_DNF_PREVIEW_RC=1
    cat > "$MOCK_DNF_PREVIEW_OUTPUT" <<'EOF'
Updating and loading repositories:
 Fedora 45 - x86_64 - Updates           ???% |   0.0   B/s |  -1.0   B |  ?
>>> Curl error (6): Could not resolve hostname for https://mirrors.fedoraproject.org/metalink?repo=updates-released-f45&arch=x86_64 [Could not resolve host: mirrors.fedoraproject.org] - https://mirrors.fedoraproject.org/metalink?repo=updates-released-f45&arch=x86_64
>>> Download failed: Curl error (6): Could not resolve hostname for https://mirrors.fedoraproject.org/metalink?repo=updates-released-f45&arch=x86_64 [Could not resolve host: mirrors.fedoraproject.org],Cannot prepare internal mirrorlist: Parse error at line: 1 (Document is empty
)
 RPM Fusion for Fedora 45 - Free        ???% |   0.0   B/s |  -1.0   B |  ?
>>> Curl error (6): Could not resolve hostname for https://mirrors.rpmfusion.org/metalink?repo=free-fedora-45&arch=x86_64 [Could not resolve host: mirrors.rpmfusion.org] - https://mirrors.rpmfusion.org/metalink?repo=free-fedora-45&arch=x86_64
 google-chrome                          ???% |   0.0   B/s |  -1.0   B |  ?
>>> Curl error (6): Could not resolve hostname for https://dl.google.com/linux/chrome/rpm/stable/x86_64/repodata/repomd.xml [Could not resolve host: dl.google.com] - https://dl.google.com/linux/chrome/rpm/stable/x86_64/repodata/repomd.xml
>>> Usable URL not found
 Brave Browser                          ???% |   0.0   B/s |  -1.0   B |  ?
>>> Curl error (6): Could not resolve hostname for https://brave-browser-rpm-release.s3.brave.com/x86_64/repodata/repomd.xml [Could not resolve host: brave-browser-rpm-release.s3.brave.com] - https://brave-browser-rpm-release.s3.brave.com/x86_64/repodata/repomd.xml
 Docker CE Stable - x86_64              ???% |   0.0   B/s |  -1.0   B |  ?
>>> Curl error (6): Could not resolve hostname for https://download.docker.com/linux/fedora/45/x86_64/stable/repodata/repomd.xml [Could not resolve host: download.docker.com] - https://download.docker.com/linux/fedora/45/x86_64/stable/repodata/repomd.xml
Failed to download metadata (metalink: "https://mirrors.fedoraproject.org/metalink?repo=updates-released-f45&arch=x86_64") for repository "updates": Download failed: Curl error (6): Could not resolve hostname for https://mirrors.fedoraproject.org/metalink?repo=updates-released-f45&arch=x86_64 [Could not resolve host: mirrors.fedoraproject.org]
EOF
}

# Ersetzt 'sleep' für die Wartezeiten der Vorabprüfung: protokolliert den Aufruf und führt <body> aus. Das 'sleep 50'
# des sudo-Keepalive läuft weiter echt, sonst liefe dessen Schleife ohne Pause.
mock_sleep() {
    rm -f "$MOCKBIN/sleep"
    mock sleep "[[ \"\$1\" == 50 ]] && exec '$(command -v sleep)' \"\$@\"
${1:-exit 0}"
}

@test "Vorabprüfung: nicht erreichbare Paketquellen sind kein kritischer Befund und werden verständlich gemeldet" {
    write_dnf_preview_dns_failure
    mock_sleep
    mock flatpak
    run_script --autoremove
    [ "$status" -eq 1 ]
    # Zwei weitere Versuche nach kurzer Wartezeit
    called "sleep 10"
    called "sleep 30"
    [ "$(grep -c -- '^dnf upgrade .*--assumeno' "$CALLS")" -eq 3 ]
    [[ "$output" == *"Paketquellen nicht erreichbar (Namensauflösung fehlgeschlagen). Neuer Versuch in 10 s (Versuch 2 von 3)"* ]]
    # Keine Rückfrage und keine Warnung vor Systemschäden, die Curl-Fehler werden nicht ausgegeben
    [[ "$output" != *"kritische Punkte"* ]]
    [[ "$output" != *"Trotzdem mit dem DNF-Update fortfahren"* ]]
    [[ "$output" != *"Keine Rückfrage möglich"* ]]
    [[ "$output" != *"Curl error"* ]]
    [[ "$output" == *"Die Paketquellen waren nicht erreichbar, die Namensauflösung (DNS) ist fehlgeschlagen für: mirrors.fedoraproject.org, mirrors.rpmfusion.org, dl.google.com, brave-browser-rpm-release.s3.brave.com und 1 weitere. Das DNF-Update entfällt, am System wurde nichts verändert."* ]]
    # Abschlussmeldung nennt die Ursache statt kritischer Befunde
    [[ "$output" == *"Update mit Teilfehlern abgeschlossen (DNF-Paketquellen nicht erreichbar)"* ]]
    [[ "$output" == *"Das DNF-Update wurde nicht ausgeführt: Die Paketquellen waren nicht erreichbar"* ]]
    [[ "$output" == *"getent hosts mirrors.fedoraproject.org"* ]]
    [[ "$output" != *"wegen kritischer Befunde"* ]]
    not_called "sudo dnf upgrade -y"
    not_called "autoremove -y"
    called "flatpak update --system -y"
}

@test "Vorabprüfung: --yes führt bei nicht erreichbaren Paketquellen kein DNF-Update aus" {
    write_dnf_preview_dns_failure
    mock_sleep
    run_script --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Das DNF-Update entfällt"* ]]
    not_called "sudo dnf upgrade -y"
}

@test "Vorabprüfung: Paketquellen beim erneuten Versuch erreichbar, das Update läuft normal" {
    write_dnf_preview_dns_failure
    # Während der Wartezeit kommt die Verbindung zurück
    mock_sleep "printf 'Upgrading:\\n foo x86_64 2.0-1.fc45 updates 1.0 MiB\\nOperation aborted.\\n' > '$MOCK_DNF_PREVIEW_OUTPUT'"
    run_script
    [ "$status" -eq 0 ]
    called "sleep 10"
    not_called "sleep 30"
    [[ "$output" == *"Paketquellen beim 2. Versuch erreicht."* ]]
    [[ "$output" == *"Vorabprüfung ohne kritische Befunde"* ]]
    called "sudo dnf upgrade -y"
}

@test "Vorabprüfung: Verbindungsfehler ohne DNS-Bezug werden als fehlende Verbindung gemeldet" {
    write_dnf_preview_dns_failure
    printf '%s\n' '>>> Curl error (28): Timeout was reached for https://download.copr.fedorainfracloud.org/results/x/y/repodata/repomd.xml [Connection timed out after 30000 milliseconds]' \
        >> "$MOCK_DNF_PREVIEW_OUTPUT"
    mock_sleep
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Paketquellen nicht erreichbar (keine Verbindung)"* ]]
    [[ "$output" == *"Die Paketquellen waren nicht erreichbar (keine Verbindung zu: mirrors.fedoraproject.org"* ]]
}

@test "Vorabprüfung: Abbruch durch --assumeno ohne Befunde ist kein Fehler" {
    export MOCK_DNF_PREVIEW_OUTPUT="$BATS_TEST_TMPDIR/dnf-preview.txt"
    export MOCK_DNF_PREVIEW_RC=1
    printf 'Upgrading:\n foo x86_64 2.0-1.fc44 updates 1.0 MiB\nOperation aborted.\n' > "$MOCK_DNF_PREVIEW_OUTPUT"
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Vorabprüfung ohne kritische Befunde"* ]]
    called "sudo dnf upgrade -y"
}

# --- Neustart-Prüfung ------------------------------------------------------

@test "neuerer installierter Kernel führt zur Neustart-Empfehlung mit beiden Versionen" {
    export MOCK_KERNEL="999.0.1-1.fc99.x86_64"
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Neustart empfohlen (neuerer Kernel 999.0.1-1.fc99.x86_64 installiert, es läuft noch $(uname -r))"* ]]
    not_called "needs-restarting"
}

@test "älterer installierter Kernel ist kein Grund für einen Neustart" {
    export MOCK_KERNEL="0.0.1-1.fc99.x86_64"
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" != *"neuerer Kernel"* ]]
    called "sudo env LC_ALL=C dnf needs-restarting -r"
    [[ "$output" == *"Kein Neustart erforderlich"* ]]
}

@test "laufender Kernel ist aktuell, needs-restarting entscheidet" {
    MOCK_KERNEL="$(uname -r)"
    export MOCK_KERNEL
    run_script
    [ "$status" -eq 0 ]
    called "sudo env LC_ALL=C dnf needs-restarting -r"
    [[ "$output" == *"Kein Neustart erforderlich"* ]]
}

@test "needs-restarting meldet nötigen Neustart (Code 1 mit Hinweistext)" {
    export MOCK_NEEDS_RESTARTING_RC=1
    export MOCK_NEEDS_RESTARTING_OUTPUT="Reboot is required to fully utilize these updates."
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Neustart empfohlen (Systemkomponenten wurden seit dem letzten Systemstart aktualisiert)"* ]]
}

@test "needs-restarting-Hinweistext wird unabhängig von Groß-/Kleinschreibung erkannt" {
    export MOCK_NEEDS_RESTARTING_RC=1
    export MOCK_NEEDS_RESTARTING_OUTPUT="REBOOT IS REQUIRED to fully utilize these updates."
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Neustart empfohlen (Systemkomponenten wurden seit dem letzten Systemstart aktualisiert)"* ]]
}

@test "needs-restarting mit Code 1, aber Fehlermeldung, gilt als unklar" {
    export MOCK_NEEDS_RESTARTING_RC=1
    export MOCK_NEEDS_RESTARTING_OUTPUT="No such command: needs-restarting."
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Neustartstatus unklar"* ]]
    [[ "$output" == *"No such command"* ]]
}

@test "needs-restarting mit anderem Code meldet unklaren Status" {
    export MOCK_NEEDS_RESTARTING_RC=2
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Neustartstatus unklar"* ]]
}

@test "needs-restarting: aufgelistete Pakete werden in der Neustart-Empfehlung genannt" {
    export MOCK_NEEDS_RESTARTING_RC=1
    export MOCK_NEEDS_RESTARTING_OUTPUT=$'Core libraries or services have been updated since boot-up:\n  * glibc\n  * systemd\n\nReboot is required to fully utilize these updates.'
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"Neustart empfohlen (seit dem letzten Systemstart aktualisiert: glibc, systemd)"* ]]
}

# --- Kernel-Einrichtung in /boot -------------------------------------------

@test "vollständig eingerichtete Kernel ergeben keine Warnung" {
    export MOCK_KERNEL=$'999.0.1-1.fc99.x86_64\n999.0.2-1.fc99.x86_64'
    boot_kernel 999.0.1-1.fc99.x86_64
    boot_kernel 999.0.2-1.fc99.x86_64
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" != *"nicht vollständig in /boot"* ]]
    [[ "$output" == *"Neustart empfohlen (neuerer Kernel 999.0.2-1.fc99.x86_64 installiert"* ]]
    called "sudo ls -1 -- $BOOT/loader/entries"
}

@test "neuester Kernel ohne Einrichtung in /boot: Reparaturbefehl statt Neustart-Empfehlung" {
    export MOCK_KERNEL=$'999.0.1-1.fc99.x86_64\n999.0.2-1.fc99.x86_64'
    boot_kernel 999.0.1-1.fc99.x86_64
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Kernel 999.0.2-1.fc99.x86_64 ist installiert, aber nicht vollständig in /boot eingerichtet (fehlt: vmlinuz-999.0.2-1.fc99.x86_64, initramfs-999.0.2-1.fc99.x86_64.img, Booteintrag)"* ]]
    [[ "$output" == *"sudo kernel-install add 999.0.2-1.fc99.x86_64 /lib/modules/999.0.2-1.fc99.x86_64/vmlinuz"* ]]
    [[ "$output" == *"sudo grubby --set-default /boot/vmlinuz-999.0.2-1.fc99.x86_64"* ]]
    [[ "$output" == *"Neustart hilft noch nicht: Kernel 999.0.2-1.fc99.x86_64"* ]]
    [[ "$output" != *"Neustart empfohlen"* ]]
    [[ "$output" == *"Teilfehlern abgeschlossen (Kernel-Einrichtung)"* ]]
    # Repariert wird nichts automatisch
    not_called "kernel-install"
    not_called "grubby"
}

@test "fehlender Booteintrag allein wird erkannt" {
    export MOCK_KERNEL="999.0.1-1.fc99.x86_64"
    boot_kernel 999.0.1-1.fc99.x86_64 entry
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"(fehlt: Booteintrag)"* ]]
}

@test "älterer Kernel ohne Einrichtung: Warnung, aber Neustart-Empfehlung bleibt" {
    export MOCK_KERNEL=$'999.0.1-1.fc99.x86_64\n999.0.2-1.fc99.x86_64'
    boot_kernel 999.0.1-1.fc99.x86_64 initramfs
    boot_kernel 999.0.2-1.fc99.x86_64
    run_script
    [ "$status" -eq 1 ]
    [[ "$output" == *"Kernel 999.0.1-1.fc99.x86_64 ist installiert, aber nicht vollständig in /boot eingerichtet (fehlt: initramfs-999.0.1-1.fc99.x86_64.img)"* ]]
    [[ "$output" == *"sudo kernel-install add 999.0.1-1.fc99.x86_64"* ]]
    [[ "$output" != *"grubby --set-default"* ]]
    [[ "$output" == *"Neustart empfohlen (neuerer Kernel 999.0.2-1.fc99.x86_64 installiert"* ]]
}

@test "ohne vmlinuz-* in /boot (andere Boot-Aufteilung) entfällt die Prüfung" {
    export MOCK_KERNEL="999.0.1-1.fc99.x86_64"
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" != *"nicht vollständig in /boot"* ]]
    not_called "sudo ls"
}

@test "Dry-Run prüft vmlinuz und initramfs ohne sudo, Booteinträge entfallen" {
    boot_kernel 999.0.1-1.fc99.x86_64
    boot_kernel 999.0.2-1.fc99.x86_64 entry
    : > "$BOOT/vmlinuz-999.0.3-1.fc99.x86_64"
    export MOCK_KERNEL=$'999.0.1-1.fc99.x86_64\n999.0.2-1.fc99.x86_64\n999.0.3-1.fc99.x86_64'
    run_script --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" != *"Kernel 999.0.2-1.fc99.x86_64 ist installiert"* ]]
    [[ "$output" == *"Kernel 999.0.3-1.fc99.x86_64 ist installiert, aber nicht vollständig in /boot eingerichtet (fehlt: initramfs-999.0.3-1.fc99.x86_64.img)"* ]]
    not_called "^sudo"
}

@test "vor der DNF-Transaktion wird vom Abbrechen abgeraten" {
    run_script
    [ "$status" -eq 0 ]
    [[ "$output" == *"jetzt nicht abbrechen (Strg+C), bis DNF fertig ist"* ]]
}
