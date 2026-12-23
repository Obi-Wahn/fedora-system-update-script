# Fedora System Update Script

Ein robustes und automatisiertes Bash-Skript, um Fedora Linux effizient auf dem neuesten Stand zu halten. Das Skript aktualisiert sowohl die regulären Systempakete (via DNF) als auch isolierte Anwendungen (via Flatpak und optional Snap) und auf Wunsch die Firmware (via fwupd) in einem einzigen, abgesicherten Durchlauf.

## 🚀 Funktionen

* **Umfassendes Update:** Aktualisiert DNF-Pakete, Flatpak- und (optional) Snap-Anwendungen nacheinander.
* **Flatpak mit Adminrechten:** Die systemweite Flatpak-Installation wird über `sudo` aktualisiert (kein polkit-Fehler „not allowed for user“ mehr), die Benutzerinstallation ohne `sudo` und nur, wenn dort etwas installiert ist. Statt der sich ständig neu zeichnenden Fortschrittstabelle zeigt das Skript pro Flatpak eine Fortschrittszeile, die im Terminal laufend überschrieben wird; erst beim nächsten Flatpak beginnt eine neue Zeile. Jede Fortschrittszeile nennt dabei, welches Flatpak gerade bearbeitet wird (z. B. `Aktualisiere 9/16 org.mozilla.firefox …`). In schmalen Terminals wird die Zeile gekürzt (erst die ID in der Mitte, dann der Balken), damit sie nicht umbricht. Ohne Terminal (Pipe, Cron, `--log`) erscheint jeder Fortschrittsschritt wie bisher als eigene Zeile, damit Logs keine Steuerzeichen enthalten.
* **Übersprungene DNF-Pakete:** Überspringt DNF Updates wegen Konflikten oder nicht auflösbarer Abhängigkeiten (dnf5 meldet dann trotzdem Erfolg), fasst das Skript am Ende zusammen, welche Updates fehlen und welche installierten Pakete das verursachen, samt ihrer Paketquelle (z. B. RPM Fusion oder ein Copr-Repo). Der Lauf gilt dann als „mit Teilfehlern“ abgeschlossen.
* **Rückfrage bei kritischen DNF-Befunden:** Vor dem eigentlichen Update spielt das Skript die DNF-Transaktion ohne Änderungen durch (`dnf upgrade --assumeno`). Würde DNF ein Kernpaket überspringen, aber den Rest einspielen (z. B. `libplasma` ohne den Rest von Plasma, weil ein Copr-Paket die alte Version braucht), Pakete entfernen oder herabstufen, oder meldet DNF einen Fehler, zeigt das Skript die Vorschau samt Ursache und fragt `Trotzdem mit dem DNF-Update fortfahren? [j/N]`. Ohne Terminal (z. B. per Cron) wird das DNF-Update in diesem Fall übersprungen, Flatpak & Co. laufen weiter. `--yes` beantwortet die Frage automatisch mit Ja.
* **Netzwerkstörungen statt Fehlalarm:** Sind die Paketquellen nicht erreichbar (kein Netz, DNS gestört), wiederholt das Skript die Vorabprüfung nach 10 und nach weiteren 30 Sekunden. Bleibt es dabei, meldet es das als Netzwerkproblem mit den betroffenen Servern, ohne die lange Liste der Curl-Fehler und ohne Rückfrage, und lässt nur das DNF-Update aus (auch mit `--yes`). Flatpak & Co. laufen weiter.
* **Verständliche Meldung bei fehlgeschlagenem DNF-Update:** Scheitert `dnf upgrade`, meldet das Skript das genau einmal, überspringt `dnf autoremove`, lässt Flatpak & Co. weiterlaufen und erklärt die Ursache am Ende. Dateikonflikte durch einen Multilib-Versatz (der Spiegelserver hat z. B. `pipewire` für i686 schon in der neuen Version, für x86_64 noch nicht) erkennt es und nennt einen Ausweg: später erneut starten oder die betroffenen Pakete mit `--exclude` vorerst auslassen. Pakete entfernt es dabei nie.
* **Hinweis auf veraltete Flatpak-Laufzeitumgebungen:** Meldet Flatpak Laufzeitumgebungen als „end-of-life“, die noch von installierten Apps genutzt werden, nennt das Skript am Ende die betroffenen Apps. Entfernt werden solche Laufzeitumgebungen nie.
* **Flexible Parameter:** Über Kommandozeilen-Parameter lassen sich optionale Schritte wie *dnf autoremove*, *Snap-Updates* und das *Logging* aktivieren.
* **Firmware-Updates (optional):** Spielt mit `--firmware` Firmware-Updates über fwupd ein. Ein dafür nötiger Neustart wird nur empfohlen, nie automatisch ausgelöst.
* **Testlauf (Dry-Run):** Zeigt an, welche Befehle ausgeführt würden, ohne Änderungen am System vorzunehmen und ohne Administratorrechte anzufordern.
* **Integrierte Hilfe:** `--help` listet alle Parameter und Exit-Codes auf.
* **Zentrales Logging:** Optionale Umleitung aller Ausgaben und Fehlermeldungen in eine Logdatei (ohne Farbcodes).
* **Strikte Fehlerbehandlung:** Nutzt `set -Eeuo pipefail` und einen ERR-Trap, um bei unerwarteten Problemen sofort und mit genauer Fehlerzeile abzubrechen. Erwartbare Fehler (DNF-Update, Flatpak, Snap, Firmware) werden stattdessen gezielt abgefangen und erklärt.
* **Sudo-Keepalive:** Verhindert das Ablaufen des Sudo-Tickets bei langen Updates, sodass keine zweite Passworteingabe während des Vorgangs nötig ist.
* **Defensive Programmierung:** Prüft automatisch auf das Vorhandensein optionaler Komponenten (Flatpak, Snap, fwupd, libnotify). Bei Snap wird zusätzlich geprüft, ob der Systemd-Dienst (snapd) aktiv ist. Fehlende Komponenten werden mit einem kurzen Hinweis übersprungen.
* **Neustart-Prüfung:** Ermittelt, ob nach dem Update ein Systemneustart empfohlen wird (z. B. nach einem Kernel-Update oder bei Kern-Bibliotheken). Ein Kernel-Neustart wird nur empfohlen, wenn ein neuerer als der laufende Kernel installiert ist; die Meldung nennt beide Versionen. Sonst nennt die Meldung die Pakete, die `needs-restarting` seit dem letzten Systemstart als aktualisiert meldet. Warnt explizit bei fehlendem DNF-Plugin.
* **Kernel-Einrichtung in /boot:** Prüft für jeden installierten `kernel-core`, ob `vmlinuz-<Version>`, `initramfs-<Version>.img` und ein Booteintrag (`/boot/loader/entries`, über `sudo` gelesen) vorhanden sind. Fehlt etwas, etwa nach einer abgebrochenen DNF-Transaktion, nennt das Skript den Reparaturbefehl, führt ihn aber nicht selbst aus. Ist der neueste Kernel betroffen, ersetzt ein Hinweis die Neustart-Empfehlung, denn ein Neustart würde ihn nicht starten. Im Dry-Run entfällt nur die Prüfung der Booteinträge. Vor dem DNF-Update weist das Skript darauf hin, es bis zum Ende von DNF nicht abzubrechen.
* **Desktop-Benachrichtigungen:** Sendet nach Abschluss eines echten Update-Durchlaufs eine native Systembenachrichtigung (ideal für KDE Plasma oder GNOME).

## 📋 Systemanforderungen

* **Betriebssystem:** ausschließlich Fedora Linux (das Skript prüft `/etc/fedora-release` und bricht auf anderen Distributionen ab)
* **Abhängigkeiten:** `bash`, `sudo`, `dnf`, `rpm`, `uname`, `sort`, `date`, `tee`, `mktemp` und `rm` (auf Fedora standardmäßig vorhanden)
* **Optional:** `flatpak` (für App-Updates), `snapd` (für Snap-Updates), `fwupd` (für Firmware-Updates), `libnotify` (für Desktop-Benachrichtigungen via `notify-send`)

## 🛠️ Installation

1. Das Repository klonen oder das Skript herunterladen.
2. Das Skript ausführbar machen:

   ```bash
   chmod +x update-system.sh
   ```

3. **(Optional)** Das Skript in den lokalen Bin-Pfad verschieben, um es als Befehl `update-system` verfügbar zu machen:

   ```bash
   mkdir -p ~/.local/bin
   mv update-system.sh ~/.local/bin/update-system
   ```

   *Hinweis: Wurde `~/.local/bin` gerade erst angelegt, muss das Terminal danach eventuell neu gestartet werden, damit der Ordner im `PATH` landet.*

## ⚙️ Parameter

| Parameter | Beschreibung |
|---|---|
| `--autoremove` | Entfernt nach den Updates nicht mehr benötigte Pakete (`dnf autoremove`) und ungenutzte Flatpak-Laufzeitumgebungen (`flatpak uninstall --unused`, systemweit über `sudo`). Laufzeitumgebungen, die noch von einer App genutzt werden, bleiben erhalten, auch veraltete (end-of-life) und auch solche, die nur eine App der Benutzerinstallation braucht. |
| `--snap` | Aktiviert die Aktualisierung von Snap-Paketen (standardmäßig übersprungen, da Snap unter Fedora nicht vorinstalliert ist). |
| `--firmware` | Spielt Firmware-Updates über fwupd ein (`fwupdmgr refresh`, `get-updates` und `update`). Gibt es keine Updates, ist das kein Fehler, und es wird nichts installiert. Ein Neustart wird nur empfohlen, wenn tatsächlich Firmware eingespielt wurde (viele UEFI-Updates werden erst beim nächsten Neustart installiert), aber nie automatisch ausgelöst. |
| `--yes` | Beantwortet die Rückfrage bei kritischen Befunden der DNF-Vorabprüfung mit Ja und führt das Update trotzdem aus. Ohne diese Option und ohne Terminal wird das DNF-Update bei kritischen Befunden übersprungen (dann auch `dnf autoremove`). Die Befunde werden in jedem Fall angezeigt. |
| `--exclude <Muster>` | Lässt Pakete beim DNF-Update (und in der Vorabprüfung) aus, wird als `--exclude=<Muster>` an `dnf` weitergegeben. Mehrere Muster durch Komma trennen oder die Option wiederholen, z. B. `--exclude 'pipewire*,nss*'`. Muster in Anführungszeichen setzen, damit die Shell `*` nicht selbst auflöst. Gedacht für vorübergehende Probleme der Paketquelle; Flatpak, Snap und Firmware sind davon nicht betroffen. |
| `--log <Dateipfad>` | Speichert die gesamte Terminalausgabe (inkl. Fehler) zusätzlich in der angegebenen Logdatei. Farben werden dabei deaktiviert. |
| `--dry-run` | Zeigt nur an, welche Befehle ausgeführt würden (DNF-Upgrade, Autoremove, Flatpak, Snap), ohne Änderungen am System vorzunehmen. Es werden keine Administratorrechte angefordert; der detaillierte Neustart-Check entfällt daher (eine bereits erkennbare neue Kernel-Version wird weiterhin angezeigt). Es wird keine Desktop-Benachrichtigung gesendet. |
| `-h`, `--help` | Zeigt eine Übersicht aller Parameter an und beendet das Skript. |

## 💻 Nutzung

Standard-Aufruf (nur DNF & Flatpak, ohne Logging):

```bash
./update-system.sh
```

Aufruf mit allen Optionen (Autoremove, Snap- und Firmware-Updates, Logging):

```bash
./update-system.sh --autoremove --snap --firmware --log mein-update.log
```

Testlauf ohne Änderungen am System:

```bash
./update-system.sh --dry-run
```

Wenn das Skript nach `~/.local/bin` verschoben wurde, genügt:

```bash
update-system --autoremove
```

Das Skript darf **nicht** mit `sudo` gestartet werden. Bei einem normalen Durchlauf wird zu Beginn einmalig das Sudo-Passwort abgefragt, danach läuft das Skript vollautomatisch durch. Im Dry-Run entfällt die Passwortabfrage.

## 🔢 Exit-Codes

| Code | Bedeutung |
|---|---|
| `0` | Alle Schritte erfolgreich bzw. Dry-Run abgeschlossen |
| `1` | Ungültiger Aufruf, ungeeignete Umgebung (kein Fedora, Start als root) oder Update mit Teilfehlern (von DNF übersprungene Pakete, fehlgeschlagenes oder wegen kritischer Befunde bzw. nicht erreichbarer Paketquellen nicht ausgeführtes DNF-Update, Flatpak/Snap/Firmware, installierter Kernel ohne Einrichtung in /boot) |
| sonstige | Abbruch durch einen unerwartet fehlgeschlagenen Befehl; die Fehlerzeile wird ausgegeben |

Ein empfohlener Neustart ändert den Exit-Code nicht, sondern wird nur in der Ausgabe gemeldet.

## 🩺 Fehlerbehebung

| Meldung | Ursache und Lösung |
|---|---|
| `Bitte das Skript NICHT als Root (mit sudo) starten!` | Das Skript ohne `sudo` starten; es fordert die Rechte selbst an. |
| `Erforderlicher Befehl fehlt: …` | Das genannte Werkzeug fehlt. Auf einem normalen Fedora-System ist das ungewöhnlich; das passende Paket nachinstallieren. |
| `Kann nicht in Logdatei schreiben: …` | Der Ordner existiert nicht oder ist nicht beschreibbar. Einen Pfad im eigenen Home-Verzeichnis wählen, z. B. `~/update.log`. |
| `Neustartstatus unklar (…)` | Das `needs-restarting`-Plugin fehlt: `sudo dnf install dnf5-plugins` (unter dnf4: `python3-dnf-plugins-core`). |
| `Snap ist zwar installiert, aber der snapd-Dienst ist nicht aktiv.` | Snap-Dienst aktivieren: `sudo systemctl enable --now snapd.socket` |
| `Flatpak-Update (system/user) meldete einen Fehler` | `sudo flatpak update --system` bzw. `flatpak update --user` von Hand ausführen, um die genaue Fehlermeldung zu sehen; mit `flatpak remotes` prüfen, ob die Quellen (z. B. Flathub) eingerichtet sind. |
| `System-Neustart empfohlen (neuerer Kernel … installiert, es läuft noch …)` | Ein neuerer Kernel ist installiert, aber noch nicht gestartet, auch wenn DNF in diesem Lauf „Nichts zu tun“ meldete (z. B. aus einem früheren Update). Bleibt die Meldung nach einem Neustart, startet der Bootloader einen älteren Kernel: `sudo grubby --default-kernel` zeigt, welcher voreingestellt ist. |
| `Kernel … ist installiert, aber nicht vollständig in /boot eingerichtet (fehlt: …)` | Das Kernel-Paket ist installiert, aber das Einrichten in /boot (Posttrans-Skript `kernel-install add`) lief nicht, meist weil eine DNF-Transaktion mittendrin abgebrochen wurde. Ein Neustart startet weiter den alten Kernel. Abhilfe: `sudo kernel-install add <Version> /lib/modules/<Version>/vmlinuz`, beim neuesten Kernel danach `sudo grubby --set-default /boot/vmlinuz-<Version>` und neu starten. Die genauen Befehle nennt die Meldung. Mit `sudo grubby --default-kernel` lässt sich prüfen, welcher Kernel voreingestellt ist. |
| `System-Neustart empfohlen (seit dem letzten Systemstart aktualisiert: …)` | `dnf needs-restarting` vergleicht mit dem Zeitpunkt des Systemstarts, nicht mit diesem Lauf. Die genannten Pakete können also auch bei einem früheren Update eingespielt worden sein, nach dem noch nicht neu gestartet wurde; die Meldung erscheint deshalb auch, wenn DNF diesmal „Nichts zu tun“ meldete. Nach einem Neustart verschwindet sie. |
| `DNF hat Updates wegen Abhängigkeitskonflikten übersprungen: …` | Ein installiertes Paket aus einer Fremdquelle (unter „Ursache“ genannt, z. B. `libheif-freeworld` aus RPM Fusion oder ein Copr-Paket) verlangt noch die alte Version eines Fedora-Pakets. Meist liefert die Fremdquelle nach einigen Tagen ein passendes Update; bis dahin genügt Abwarten. Mit `dnf repoquery --whatrequires <Paket>` lässt sich prüfen, wer ein Paket braucht. Wird das verursachende Paket nicht mehr gepflegt, kann es mit `sudo dnf remove <Paket>` entfernt werden, danach läuft das Update wieder durch. `--allowerasing` sollte man hier nur bewusst einsetzen, weil DNF dann selbst Pakete entfernt. |
| `Die Vorabprüfung von DNF hat kritische Punkte gefunden.` | Das Update würde das System in einen riskanten Zustand bringen. „Teil-Update von Kernpaketen“: das unter „Ursache“ genannte Paket (meist aus einem Copr-Repo oder RPM Fusion) blockiert ein Kernpaket. Am sichersten ist, mit `n` abzubrechen, das Paket mit `sudo dnf remove <Paket>` zu entfernen und das Skript neu zu starten, oder auf ein Update der Fremdquelle zu warten. „DNF würde Pakete entfernen/herabstufen“: die genannten Pakete prüfen, bevor man mit `j` bestätigt. Welche Pakete als Kernpakete gelten, steht in `CRITICAL_PACKAGES` am Anfang des Skripts. |
| `Das DNF-Update ist an Dateikonflikten zwischen 32- und 64-Bit-Paketen gescheitert: …` | Der Spiegelserver ist gerade nur halb aktualisiert: Er bietet die genannten Pakete für eine Architektur (meist i686) schon in einer neueren Version an als für die andere (x86_64). Beide müssen dieselbe Version haben, sonst kollidieren gemeinsame Dateien (Manpages, Konfiguration) und RPM bricht die ganze Transaktion ab, es wird also nichts installiert. Das System ist in Ordnung. Meist genügt es, nach einigen Stunden erneut zu starten. Wer den Rest sofort einspielen will, lässt die betroffenen Pakete mit dem vorgeschlagenen `--exclude` aus (z. B. `update-system.sh --exclude 'pipewire*,nss*'`) und aktualisiert sie später. |
| `Das DNF-Update ist fehlgeschlagen (Code …)` | Die Ursache steht in der DNF-Ausgabe darüber. Flatpak & Co. wurden trotzdem aktualisiert, `dnf autoremove` entfällt. Nach Behebung das Skript erneut starten. |
| `Die Paketquellen waren nicht erreichbar, die Namensauflösung (DNS) ist fehlgeschlagen für: …` (bzw. `keine Verbindung zu: …`) | Kein Problem des Systems: DNF konnte die Paketquellen nicht laden, auch nicht nach zwei weiteren Versuchen innerhalb von 40 Sekunden. Es wurde nichts verändert. Verbindung prüfen, z. B. mit `getent hosts mirrors.fedoraproject.org` (gibt bei funktionierendem DNS eine IP-Adresse aus), und das Skript erneut starten. Betrifft die Meldung nur einen einzelnen Fremdserver, ist meist dieser gerade gestört. |
| `Das DNF-Update wurde wegen kritischer Befunde der Vorabprüfung nicht ausgeführt.` | Die Rückfrage wurde verneint oder war nicht möglich (kein Terminal). Ursache wie oben beheben oder bewusst mit `--yes` aktualisieren. |
| `Hinweis: Veraltete Flatpak-Laufzeitumgebungen (end-of-life) werden noch genutzt …` | Nur ein Hinweis, kein Fehler. Die genannten Apps brauchen eine neuere Laufzeitumgebung, die nur ihre Entwickler liefern können. Die alte Laufzeitumgebung bleibt installiert, damit die Apps weiter starten. |
| `Nicht alle Firmware-Updates wurden eingespielt` | fwupd hat ein Update übersprungen, meist weil es eine Benutzeraktion braucht (z. B. Netzteil anschließen, Akku laden). Die Ausgabe von fwupd nennt den Grund; danach das Skript erneut mit `--firmware` starten. |
| `Firmware-Update meldete einen Fehler` | `fwupdmgr update` von Hand ausführen, um die genaue Fehlermeldung zu sehen; `fwupdmgr get-devices` zeigt, welche Geräte fwupd unterstützt. |

**Unbeaufsichtigte Updates (Cron, Timer):** Das Skript ist für den interaktiven Einsatz gedacht, weil es zu Beginn das Sudo-Passwort abfragt. Für automatische Updates ist auf Fedora `dnf-automatic` das passende Werkzeug (ab Fedora 41: Paket `dnf5-plugin-automatic`, Timer `dnf5-automatic.timer`).

## ⚠️ Bekannte Einschränkungen

* **dnf5 (Fedora 41+):** Seit Fedora 41 ist `dnf` ein Alias für `dnf5`. Die Neustart-Prüfung (`dnf needs-restarting -r`) benötigt dort das Paket `dnf5-plugins` (unter dnf4: `python3-dnf-plugins-core`). Unter dnf5 5.4 (Fedora 44) wird `-r` nur noch aus Kompatibilitätsgründen akzeptiert und hat keine eigene Wirkung, der Aufruf funktioniert also. Einen nötigen Neustart meldet `needs-restarting` mit Exit-Code 1; weil auch Fehler (z. B. ein fehlendes Plugin) mit 1 enden, prüft das Skript zusätzlich den Ausgabetext „Reboot is required“ (ohne Beachtung der Groß-/Kleinschreibung). Das Verhalten ist dem dnf5-Quelltext entnommen. Auf einem echten Fedora-44-System bestätigt ist bisher der Fall ohne nötigen Neustart; der Fall „Neustart nötig“ wurde dort noch nicht beobachtet.
* **Flatpak:** Die systemweite Installation wird mit `sudo flatpak … --system` bearbeitet, die Benutzerinstallation mit `flatpak … --user`. Damit flatpak beim Aufräumen als root trotzdem die Apps der eigenen Benutzerinstallation berücksichtigt, setzt das Skript `FLATPAK_USER_DIR` auf deren Pfad (`${XDG_DATA_HOME:-~/.local/share}/flatpak`). Die Fortschrittstabelle ist über `FLATPAK_FANCY_OUTPUT=0` abgeschaltet. Die Flatpak-ID in den Fortschrittszeilen entnimmt das Skript der nummerierten Übersicht, die flatpak vor dem Start ausgibt. Ob die Fortschrittszeile überschrieben wird, hängt davon ab, ob die Standardausgabe ein Terminal ist; die Breite liest das Skript einmal pro Flatpak-Aufruf mit `stty size`. Da `sudo` die Variable `XDG_DATA_DIRS` verwirft, reicht das Skript sie an flatpak weiter und ergänzt bei Bedarf `/var/lib/flatpak/exports/share`; sonst meldet `update-mime-database` nach dem Update, dieses Verzeichnis liege nicht im Suchpfad. Den EOL-Hinweis erkennt das Skript am Meldungstext von flatpak („is end-of-life“); übersetzt flatpak diesen Text künftig, entfällt nur der Hinweis.
* **DNF-Vorabprüfung:** Die Vorschau läuft mit `LC_ALL=C` (englische Meldungen), damit die Auswertung nicht von der Systemsprache abhängt; angezeigt wird sie nur bei kritischen Befunden. Sie lädt die Paketquellen neu (`--refresh`), das eigentliche Update nutzt danach diese Daten. Den Abbruch durch `--assumeno` erkennt das Skript am Text „Operation aborted“ (dnf5 und dnf4). Kritische Kernpakete erkennt es nur über die Namensliste `CRITICAL_PACKAGES`. Nicht erreichbare Paketquellen erkennt es an den Meldungen `Curl error (N)` in einer fehlgeschlagenen Vorschau (Code 6 = Name nicht auflösbar, sonst Verbindungsfehler wie Zeitüberschreitung); die Wartezeiten stehen in `DNF_NET_RETRY_DELAYS`.
* **DNF-Ausgabe:** Um übersprungene Pakete zu erkennen, liest das Skript die Ausgabe von `dnf upgrade` mit (über `tee`). Weil DNF dann nicht direkt ins Terminal schreibt, würde es von sich aus auf Farben verzichten; das Skript fordert sie deshalb mit `--color=always` an (gilt für dnf5 und dnf4), sodass z. B. neu installierte, aktualisierte, ersetzte und übersprungene Pakete wieder farbig unterschieden werden. Das geschieht nur, wenn das Skript selbst farbig ausgibt, also im Terminal, ohne `NO_COLOR` und ohne `--log`; für die Auswertung werden die Farbcodes entfernt. Sich neu zeichnende Fortschrittsbalken gibt es weiterhin nicht, die Downloads erscheinen als einzelne Zeilen. Erkannt werden die deutschen und englischen Meldungstexte von DNF; in anderen Sprachen entfällt nur die Zusammenfassung am Ende.
* **Desktop-Benachrichtigungen:** `notify-send` wird nur aufgerufen, wenn eine aktive Desktop-Session erkannt wird (`DBUS_SESSION_BUS_ADDRESS` gesetzt). Bei einer reinen SSH-Sitzung wird die Benachrichtigung übersprungen.

## 🧪 Entwicklung & Tests

Bei jedem Push auf `main` und bei jedem Pull Request prüft GitHub Actions das Skript mit `shellcheck` und führt die Tests in einem Fedora-Container aus.

Die Tests liegen in `tests/` und nutzen [bats](https://github.com/bats-core/bats-core). Alle Systembefehle (`sudo`, `dnf`, `rpm`, `flatpak`, `fwupdmgr`, …) werden dabei durch Attrappen ersetzt, am System wird also nichts verändert. Lokal laufen sie auf Fedora als normaler Benutzer:

```bash
sudo dnf install bats ShellCheck
shellcheck update-system.sh
bats tests/
```

## 🤖 Hinweis zur Erstellung

Dieses Skript sowie die vorliegende Dokumentation wurden mit Unterstützung von Künstlicher Intelligenz (KI) erstellt und optimiert.

## 📄 Lizenz

Dieses Projekt ist Open Source und steht unter der MIT-Lizenz. Der Quellcode kann frei verwendet, angepasst und weitergegeben werden.
