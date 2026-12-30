# Bis zu drei Modellserver auf einem CUDA-Host

Voraussetzung ist eine bestehende funktionierende BorgVR-Installation mit Linux, NVIDIA, Docker Compose v2, .env, Zertifikat und Token. Nicht für WSL/ROCm. Es werden keine Firewall-Regeln geändert. Der Wechsel unterbricht aktive Aufträge. Der erste Build und die Downloads können lange dauern; vorab freien Plattenplatz, Host-RAM und GPU-Speicher prüfen.

## Beispiel ai2

Führe die Befehle im aktualisierten Verzeichnis `BorgVRAgentServer` **einzeln und nacheinander** aus. Die ersten beiden Schritte sind optional.

**1. Verfügbare Modellprofile anzeigen (optional)**

```
./switch-model.sh --list
```

**2. Port- und GPU-Belegung ohne Änderungen prüfen (optional)**

```
./switch-model.sh --dry-run --ai2
```

**3. Auf die drei Modelle umschalten**

```
sudo ./switch-model.sh --ai2
```

**4. Nach Abschluss des Wechsels den Status prüfen**

```
sudo ./setup.sh status
```

### Alternative zu Schritt 3

Der folgende Befehl entspricht `--ai2`. Wer Schritt 3 ausgeführt hat, muss ihn nicht erneut ausführen. **Ein Aufruf beschreibt immer die gesamte gewünschte Belegung**; Einträge aus früheren Aufrufen werden nicht ergänzt. Auch bei anderen Portnummern bleibt der interne Port 8000 privat.

```
sudo ./switch-model.sh \
  --serve qwen3-4b-instruct   8766 0 \
  --serve molmo3-8b           8767 1 \
  --serve orient-anything-v2 8768 1
```

| BorgVR-Rolle | Modell | HTTPS-Port | GPU |
|---|---|---:|---:|
| Allgemein | Qwen/Qwen3-4B-Instruct-2507, BF16, 32K Kontext | 8766 | 0 |
| Bilderkennung | allenai/Molmo3-8B, BF16 | 8767 | 1 |
| Orientierung | Orient Anything V2, BF16-Autocast | 8768 | 1 |

In BorgVR drei **vLLM**-Profile mit demselben Host, Zertifikat und Schlüssel, aber den jeweiligen Ports einrichten. Die Profile den drei Rollen zuordnen. Das allgemeine Modell ist hier **nur für Text**; für visuelle Aufgaben beide Spezialisten explizit auswählen. Ein Profilwechsel wird nicht automatisch in die App übertragen. Bei externem Zugriff nur die benötigten Ports für vertrauenswürdige Clients freigeben. Docker-Portfreigaben können Host-Firewallregeln umgehen. Die Bind-Adresse der bisherigen Installation gilt für alle Ports.

## Qwen4 statt Qwen3 auf ai2

`--ai2-qwen4` ersetzt das allgemeine Modell durch [RedHatAI/Qwen4-35B-A3B-NVFP4](https://huggingface.co/RedHatAI/Qwen4-35B-A3B-NVFP4). Es läuft auf GPU 0 und Port 8766 mit 16.384 Token Kontext und ohne Bildencoder. Molmo3 und Orient Anything V2 behalten ihre Belegung. Wenn die ai2-Belegung bereits läuft, werden die beiden Bilddienste nicht neu gestartet. Die BorgVR-Profile bleiben gleich.

**Belegung prüfen (optional):**

```
./switch-model.sh --dry-run --ai2-qwen4
```

**Qwen4 aktivieren:**

```
sudo ./switch-model.sh --ai2-qwen4
```

Der erste Start lädt die Modellgewichte. Bei einem Fehler versucht das Skript, den bisherigen Endpunkt wiederherzustellen. Die GPU-Speicherreserve muss auf ai2 beim Start geprüft werden.

**Nur für den Rückwechsel** zu Qwen3 mit denselben Bilddiensten:

```
sudo ./switch-model.sh --ai2
```

Die [stabile Blockauswahl](README.de.md#stabile-blockauswahl-qwen4-fp8) ist eine separate Option für das bildfähige Profil `qwen4-35b-fp8`. Sie benötigt keinen Layoutwechsel. Das oben beschriebene Textprofil `--ai2-qwen4` unterstützt sie nicht.

## Andere Belegungen und Betrieb

Eine vLLM-Instanz auf zwei GPUs testen, ohne umzuschalten:

```
./switch-model.sh --dry-run --serve qwen4-35b-fp8 8766 0,1
```

GPU-Auswahl und Compose-Konfiguration prüfen:

```
sudo ./setup.sh doctor
```

Alle aktiven Endpunkte testen:

```
sudo ./setup.sh test
```

Protokolle anzeigen:

```
sudo ./setup.sh logs
```

**Nur für den Rückwechsel:** Ursprüngliches Einzelmodell samt bisheriger GPU- und Portauswahl reaktivieren:

```
sudo ./switch-model.sh --single
```

- --serve akzeptiert ein bis drei Tripel aus Profil, eindeutigem Port (1024–65535) und GPU-Indizes ohne Leerzeichen. Bei vLLM ist die Zahl der GPUs der Tensorparallelismus; das Modell muss die Aufteilung unterstützen. Jeder Spezialist nutzt genau eine GPU. Bei gemeinsamen GPUs muss die Summe aus Gewichten, Laufzeit und Cache passen. Die Speicheraufteilung ist nicht garantiert; vLLM-Profile reservieren standardmäßig einen Großteil einer GPU.
- Der Wechsel prüft die Compose-Konfiguration und lädt die Container-Images vor dem Stoppen. Gewichte werden beim ersten Start in den gemeinsamen Cache geladen. Nach dem Start werden alle Ports über HTTPS getestet. Bei Fehlern versucht das Skript die vorherige Belegung wiederherzustellen. Unterbrochene Aufträge werden nicht fortgesetzt.
- Die Belegung liegt in runtime/models.json; .env bleibt die Basis für --single. Je Port läuft ein isoliertes Compose-Projekt mit eigenem Gateway. Im Mehrmodellbetrieb gelten setup.sh start, stop, restart, status, logs (letzte 100 Zeilen), doctor, test und update für alle. Vor Installation, Einzelmodellwechsel, Änderungen an .env oder Deinstallation zuerst --single verwenden.
- Die Spezialisten implementieren nur die BorgVR-Bildanfragen und den Verbindungscheck, keinen beliebigen Chat. Für den Verbindungscheck erzeugt der Adapter ein Testbild (rotes Dreieck), lässt es vom Modell verarbeiten und meldet erst bei einer nicht leeren Antwort „ready“. Das ist keine Qualitätsprüfung. Die Erkennung und Orientierung an echten Volumendaten separat prüfen.

## Modelladapter

[Molmo3](https://huggingface.co/allenai/Molmo3-8B) beschreibt die Vorschauen in Reihenfolge. Bei einem aktuellen Bild werden Beschreibung und Sichtbarkeit getrennt abgefragt. Für ein sichtbares Ziel wird ein einzelner eindeutiger Bildpunkt auf 0–1000 normiert. Bei mehreren Punkten gibt es kein erfundenes Zentrum.

Die Molmo-Antwort enthält unter `borgvr_trace` die Modellrevision und alle tatsächlichen Einzelaufrufe der Anfrage. Pro Aufruf: Text vor der Tokenisierung, Bildnummern ab 1, Generierungseinstellungen, dekodierte Antwort, Tokenzahlen, Status und Dauer in Sekunden. Das schließt Wiederholungen nach ungültigen Gruppenantworten ein. Der Adapter schreibt diese Daten nicht auf Platte. Im BorgVR-ZIP stehen sie bei der zugehörigen Anfrage unter `exchanges/NNN.json` und in `communication.txt`. Ohne empfangene Antwort, etwa nach einem Verbindungsabbruch, ist kein serverseitiges Protokoll verfügbar.

[Orient Anything V2](https://github.com/SpatialVision/Orient-Anything-V2) liefert Objektwinkel und eine Symmetrieschätzung, keine anatomische Klassifikation oder Drehbefehle. Beleuchtungsvarianten derselben Pose werden unabhängig ausgewertet. Das allgemeine Modell beurteilt den Befund und entscheidet über Transformationen. Die Achsenkonvention und Modellgüte an bekannten Ansichten überprüfen, bevor man sich auf die Schätzung verlässt.
