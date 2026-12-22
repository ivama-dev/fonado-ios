# Fonado für iOS

Native SwiftUI-App ab iOS 17 mit Liblinphone 5.5.23. Bundle-ID `ai.fonado.ios`; Xcode-Scheme **FonadoAI**. Dieses Repository enthält ausschließlich App-Quellen, App-Konfiguration, Assets, Lizenzen und isolierte Prüfungen. Der Telefonie-/Kontoserver wird separat im [Server-Repository](https://github.com/ivama-dev/fonado) verwaltet.

## Version 0.2.12 (20) · Odoo-Kontakte auf dem iPhone

Ab iOS 18 kann das aktive Telefoniekonto einen eigenen, schreibgeschützten [Kontaktanbieter](https://developer.apple.com/documentation/ContactProvider) bereitstellen. Für den internen Test muss der Server das Konto und die Firma gemeinsam freischalten. Die Odoo-Anbindung und ihre Rufnummernauflösung müssen aktiv sein. Die Übernahme ist anfangs ausgeschaltet.

1. Öffne in Fonado über das Zahnrad oben rechts die **Einstellungen**. Unter **Telefonie** wähle **Odoo-Kontakte**.
2. Prüfe den Firmennamen und aktiviere **Auf dem iPhone anzeigen**. Bestätige die Freigabe in iOS. Beim ersten Mal lädt Fonado den vollständigen Bestand, bevor die Freigabe erscheint.
3. Öffne **Kontakte → Listen** und prüfe die Liste von Fonado. In **Alle Kontakte** kann iOS mehrere Quellen gemeinsam darstellen. Auch Telefon, Mail und andere Apps mit entsprechendem Kontaktzugriff können die bereitgestellten Karten verwenden.
4. Zum Entfernen schalte **Auf dem iPhone anzeigen** aus und bestätige **Odoo-Liste entfernen**. Abmelden oder Wechseln des aktiven Telefoniekontos entfernt die Liste ebenfalls. Änderungen an den Originalen erfolgen in Odoo.

Die Erweiterung schreibt keine Karten in private Konten oder iCloud und lädt keine persönlichen Kontakte zu Odoo hoch. Sie erhält ausschließlich die Firmenkopie über die App-Gruppe. Sie verwendet weder das Anmeldetoken noch eine zusätzliche Leseberechtigung für das private Adressbuch. Der Bestand umfasst Name, Firma, Funktion, E-Mail und eindeutige internationale Rufnummern. Mehrfach belegte Nummern entfallen bei allen betroffenen Karten. Durchwahlen des internen Teams bleiben Teil der eigenen Fonado-Anruferkennung.

**Jetzt aktualisieren** holt den Bestand sofort. Bei aktiver App prüft Fonado den Abgleich regelmäßig, frühestens nach fünf Minuten. Bei einer Verbindungsstörung bleibt die letzte vollständige Kopie lokal lesbar. Ein Entzug auf dem Server greift auf dem Gerät erst mit der nächsten erfolgreichen Prüfung oder bei einer ausdrücklichen Ablehnung. Der angezeigte Zähler bestätigt die Übergabe an iOS. Die Indexierung durch Kontakte kann noch dauern.

Die Prüfungen laufen über `bash ios/Checks/run-odoo-provider.sh`, `python3 ios/Checks/odoo-controller-checks.py` und für das signierte iPhone-Paket über `python3 ios/Checks/verify-odoo-embedded.py /Pfad/FonadoAI.app --signed`. Der reguläre App-Build benötigt die App-Gruppe `group.ai.fonado.ios.odoo` für die App und `ai.fonado.ios.odoo` als Erweiterung. Eine Installation mit anderer Bundle-ID muss die Gruppe im Projekt, in den Entitlements und in `OdooContactSnapshot.swift` anpassen.

## Version 0.2.11 (19) · Anrufernamen in der Telefon-App

Auf dem iPhone meldet Fonado Anrufe über CallKit. Bei eindeutig zugeordneten internen Durchwahlen liefert die App den Teamnamen als Anrufernamen. Falls die Telefon-App im Verlauf die Adresse anzeigt, enthält auch diese den Namen, zum Beispiel „Mara Beispiel · DW 525“. Beim Rückruf prüft Fonado die Adresse gegen das Team des aktiven Anschlusses. Gewählt wird nur die Durchwahl. Lässt sich die Zuordnung nicht bestätigen, öffne das Team und prüfe die Durchwahl dort. Nummern aus früheren Versionen sind weiterhin wählbar.

Das geschützte Namensverzeichnis kann kurze Netzwerkausfälle bis zum bisherigen Ablauf nach 24 Stunden überbrücken. Falls ein Anruf vor der Bestätigung durch iOS endet, übermittelt Fonado einen zwischenzeitlich erkannten Namen noch vor dem Anrufende. In der lokalen Diagnose stehen die Art der Übergabe und die Reihenfolge der Meldungen ohne Namen oder Nummern.

Externe Kontakte behalten ihre Rufnummer. Bei entsprechender Freigabe kann die App die Anzeige im laufenden Anruf mit dem Namen eines eindeutigen Odoo-Treffers ergänzen. Ein Import ins persönliche Adressbuch erfolgt dabei nicht. Die Darstellung in Apples Telefon-App und das Verhalten bei einem echten Rückruf müssen auf dem Gerät geprüft werden. Historische Einträge in Apples Anrufliste bleiben unverändert.

## Version 0.2.10 (18) · Interner Test

Beim ersten Klingeln übergibt Fonado den Namen aus dem Team der aktiven Telefonanlage und die Durchwahl als Rückrufziel an iOS. Auch bei einer erst später eintreffenden Teamliste wird derselbe Anruf aktualisiert. Der VoIP-Push enthält weiterhin keinen Namen. Die Apple-Telefon-App entscheidet über die Darstellung im Verlauf. Bereits beendete Anrufe werden nicht umgeschrieben.

Nach dem Öffnen lädt Fonado das Team automatisch. Für einen Neustart im Hintergrund speichert die App die eindeutigen Durchwahlen und Namen für maximal 24 Stunden zur Anzeige im geschützten Cache. Der Abgleich ist an Firma, Konto, Gerätekennung und SIP-Endpunkt gebunden. Die App verwirft den Index beim Abmelden und beim Beginn einer neuen Anmeldung. Falls der Schlüsselbund beim Start gesperrt war, versucht Fonado den Zugriff beim Öffnen erneut.

## Version 0.2.9 (17)

[Buildanleitung und Quellverweise für 0.2.9 (17)](Quellcode-0.2.9-17.md)

Unter **Kontakte** findest du deine freigegebenen iPhone-Kontakte. Sobald du suchst, erscheinen auch Treffer aus dem Team. Ab zwei Zeichen geht der Suchtext nach einer kurzen Pause zusätzlich an das eingerichtete Firmenadressbuch. Die App zeigt diese Quelle als Odoo an. Eindeutige Übereinstimmungen von vollständigem Namen und externer Rufnummer erscheinen in einer gemeinsamen Zeile.

Ein Tipp auf den Namen öffnet die Kontaktkarte. Dort siehst du die verfügbaren Rufnummern, E-Mail-Adressen, Anschriften und Links. Bei Teammitgliedern siehst du auch die Durchwahl und den Telefonstatus. Der Hörer startet einen Anruf oder öffnet die Nummernauswahl. Der Stern verwaltet Favoriten je Rufnummer.

Das Wählfeld ist zentriert und passt sich der verfügbaren Höhe an. Die Anrufliste hat mehr Abstand zur Statuszeile, auch beim Scrollen.

## Version 0.2.8 (15)

In allen fünf Tabs steht der Titel oben links. Das Fonado-Logo siehst du bei der Anmeldung und im Konto. Durch den kompakteren Kopfbereich bleibt mehr Platz für die Listen.

In der Anrufliste hat der Synchronisierungshinweis einen eigenen Platz über der Tab-Leiste. Auch längere Meldungen verdecken keine Einträge. Am Ende der Liste findest du **Anrufliste löschen** mit der bisherigen Bestätigung.

## Version 0.2.7 (14)

In der **Anrufliste** erscheint bei einer eindeutig zugeordneten internen Durchwahl der aktuelle Name aus dem Team der aktiven Firma. Das gilt auch für ältere Anrufe, für Gruppen verpasster Anrufe und für die Anrufdetails. In den Details steht die Durchwahl unter dem Namen. Ein Rückruf wählt weiterhin genau diese Nummer.

Die Liste aktualisiert sich, sobald das Team geladen ist. Zum erneuten Laden die Anrufliste nach unten ziehen. Bei fehlender oder mehrdeutiger Zuordnung bleibt die Nummer sichtbar. Die Teamnamen werden nur zur Anzeige verwendet. Das optionale Firmenadressbuch und ein Zugriff auf iPhone-Kontakte sind dafür nicht erforderlich.

## Version 0.2.6 (13)

Die neue Watch-App unterstützt eingehende Gespräche über Mikrofon und Lautsprecher der Uhr. Die Anruferkennung nutzt das Firmenadressbuch der aktiven Firma, einschließlich Odoo. [Einrichtung und Testanruf](#eingehende-anrufe-auf-der-apple-watch)

## Version 0.2.5 (12)

Unter **Einstellungen → Telefonie → Apple Watch** kannst du Mitteilungen für eingehende Anrufe einschalten. Auf der gekoppelten Apple Watch kannst du Anrufe ablehnen oder am iPhone annehmen. Die Einrichtung und den Gerätetest beschreibt der Abschnitt [Eingehende Anrufe auf der Apple Watch](#eingehende-anrufe-auf-der-apple-watch).

## Version 0.2.4 (11)

Unter **Team → Endgeräte** siehst du die interne Durchwahl und den Telefonstatus gemeinsamer Geräte. Die App aktualisiert die Anzeige automatisch. Bleiben aktuelle Daten länger als 20 Sekunden aus, zeigt sie **Status unbekannt**. Die Durchwahl bleibt sichtbar.

## Version 0.2.3 (10)

In der Kontoübersicht findest du die aktive Firma und deine Nebenstelle. Version und Buildnummer stammen direkt aus der installierten App.

## Version 0.2.2 (9)

Du kannst dich mit deinem Microsoft 365-Firmenkonto anmelden, wenn deine Firma diese Option freigeschaltet hat. Melde dich dafür zuerst im [Fonado-Kundenportal](https://konto.fonado.ai/kunden/) an. Öffne rechts oben das Kontomenü und wähle unter **Microsoft 365** den Eintrag **Mein Firmenkonto verknüpfen**. Bestätige die Verknüpfung und wähle anschließend in der App **Mit Microsoft anmelden**.

Verlangt deine Firma die Microsoft-Anmeldung, öffnet die App nach einem Anmeldeversuch per E-Mail einmal das Microsoft-Fenster. Nach einem Abbruch kannst du den Vorgang selbst erneut starten. Eine unterbrochene Internetverbindung meldet dich nicht ab.

## Version 0.2.1 (8)

Beim Vermitteln kannst du dein Team nach Namen oder Durchwahl durchsuchen und den Telefonstatus prüfen. Du wählst zuerst das Ziel und entscheidest dann zwischen Rückfrage und direktem Vermitteln. Die App übernimmt die Audioauswahl schon beim Klingeln und berücksichtigt beim Abmelden das Gerät dieser Installation.

[Alle Änderungen, Buildanleitung und Quellverweise zu 0.2.1 (8)](Quellcode-0.2.1-8.md)

## Bauen und prüfen

Xcode 27 und Swift auf macOS verwenden. Das bestehende Entwicklungsteam ist im Projekt hinterlegt; eine andere Installation muss ihre eigene passende Signierung einrichten. Private Schlüssel, Provisionierungsprofile und lokale Kontodaten werden nicht übertragen.

```sh
bash ios/Checks/run-checks.sh
python3 ios/Checks/customer-provisioning-checks.py
xcodebuild -project ios/FonadoAI.xcodeproj -scheme FonadoAI \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /private/tmp/FonadoAI-ios-build \
  -clonedSourcePackagesDirPath build/SourcePackages build
```

Simulator-Builds regulär signieren: Ohne App-Identität kann der Schlüsselbund die Anmeldung verweigern. Der Simulator verwendet die eigene Anrufoberfläche; Push, native Anrufsteuerung, CarPlay und WLAN/LTE-Übergänge müssen auf einem echten iPhone geprüft werden.

## Eingehende Anrufe auf der Apple Watch

Die Watch-App benötigt watchOS 10 oder neuer und ein erreichbares, bei Fonado angemeldetes iPhone mit iOS 17 oder neuer. Das iPhone hält die Telefonverbindung. Die Uhr übernimmt auf Wunsch Mikrofon und Lautsprecher für einen eingehenden Anruf. In dieser Beta kannst du auf der Uhr keine Nummer wählen.

### Einrichtung

1. Aktualisiere Fonado in [TestFlight](https://testflight.apple.com/) auf dem iPhone. Falls die Watch-App fehlt, öffne in TestFlight die Details zu Fonado und installiere dort die Watch-App.
2. Öffne am iPhone in Fonado **Einstellungen → Telefonie → Apple Watch**. Aktiviere **Eingehende Anrufe** und anschließend **Auf der Watch sprechen**. Erlaube Mitteilungen und Mikrofonzugriff.
3. Schalte in der Watch-App am iPhone unter **Mitteilungen** die Spiegelung für Fonado ein. Öffne Fonado auf der Uhr und tippe auf **Mikrofon erlauben**.
4. Trage die entsperrte Uhr und sperre das iPhone. **Testmitteilung senden** prüft nach zehn Sekunden nur den Hinweis. Für Kundennamen und Ton ist ein eingehender Anruf nötig.

### Testanruf mit Odoo

Lass dich von einer externen Nummer anrufen, die in Odoo eindeutig einem Kontakt zugeordnet ist. Die aktive Firma muss die Odoo-Anbindung und die Anruferkennung für dein Konto freigeschaltet haben. Das iPhone fragt über das Fonado-Firmenadressbuch nach. Die Uhr erhält für den Anruf Name, Firma und Nummer, soweit verfügbar. Zugangsdaten und das gesamte Verzeichnis bleiben von der Uhr fern.

Die iPhone-Telefonie wartet nicht auf den Namen. Der zusätzliche Hinweis wartet höchstens rund 1,3 Sekunden. Kommt die Antwort später, kann die Watch-App die laufende Anzeige aktualisieren. Fehlt ein eindeutiger Treffer, bleibt der vorhandene Anrufname oder die Nummer sichtbar. Bei unterdrückten Rufnummern erscheint **Unbekannter Anrufer**. Für unterdrückte Nummern und kurze Durchwahlen unter sieben Ziffern startet die Watch-Funktion keine Firmenabfrage.

Öffne die Fonado-Mitteilung auf der Uhr und tippe auf **Auf Watch annehmen**. Falls der Hinweis fehlt, öffne während des Klingelns Fonado auf der Uhr. Tippe bei Bedarf auf **Anruf prüfen** und anschließend auf **Annehmen**. Prüfe, ob beide Seiten einander verstehen, auch mit gesenktem Arm. Beende das Gespräch über **Auflegen**. Bei Verlust der Verbindung zum iPhone endet das Watch-Gespräch.

Teste auch **Am iPhone annehmen**, **Ablehnen**, frühes Auflegen und einen zweiten Anruf. Ein alter Hinweis darf keinen späteren Anruf steuern. Die [Mitteilungsspiegelung](https://support.apple.com/de-at/108274) hängt von Sperrstatus, Fokus und Vorschau ab. CallKit und VoIP-Push laufen unabhängig vom zusätzlichen Hinweis.

### Technische Prüfung

Das Xcode-Scheme FonadoAI bettet FonadoWatch ein. Die App verwendet [WatchConnectivity](https://developer.apple.com/documentation/watchconnectivity/wcsession) für den Austausch mit dem gekoppelten iPhone. Liblinphone erhält für das einzelne Gespräch ein eigenes Audiogerät. Die [lokale Telefoniesimulation](ios/Checks/WatchCardSimulation.txt) prüft beide Tonrichtungen mit Testsignalen. Sprachqualität, Hintergrundbetrieb und der Abgleich mit echten Odoo-Daten sind am Gerät zu prüfen.

## Funktionen und Struktur

Favoriten unterstützen eigene Gruppen mit frei gewählter Reihenfolge. Unter **Favoriten → Bearbeiten** lassen sich Gruppen anlegen, umbenennen und am Griff nach oben oder unten verschieben. Im Bereich **Favoriten** desselben Editors werden Kontakte einer Gruppe zugeordnet und innerhalb ihrer Gruppe sortiert. Beim Löschen einer Gruppe werden ihre Favoriten nach **Allgemein** verschoben. Bestehende Favoriten werden einmalig für das bestätigte bisherige Konto übernommen; die alte Datei bleibt erhalten.

Favoriten und Gruppen werden nach der Anmeldung automatisch mit dem persönlichen Fonado-Konto synchronisiert. Gruppen anlegen, umbenennen, löschen und sortieren sowie Kontakte zuordnen oder sortieren gilt auf jedem Gerät. Die Gruppe **Allgemein** bleibt erhalten; beim Löschen einer eigenen Gruppe werden deren Favoriten dorthin verschoben. Nur ausgewählte Favoriten werden übertragen, nicht das gesamte Adressbuch. Es gibt keinen Schalter zum Starten oder Beenden der Synchronisierung.

Änderungen funktionieren offline und werden bei der nächsten Verbindung abgeglichen. Gleichzeitige Änderungen werden anhand des letzten bestätigten Kontostands zusammengeführt; bei konkurrierenden Änderungen desselben Feldes gewinnt die noch ausstehende lokale Änderung beim erneuten Speichern. Löschungen haben Vorrang vor veralteten Kopien. Der automatische Worker wiederholt Revisionskonflikte höchstens dreimal pro Durchlauf und prüft im Vordergrund alle fünf Sekunden. Abmelden leert die Anzeige und schützt vor verspäteten Antworten einer alten Sitzung. Andere Benutzer und Firmenadministratoren haben keinen Zugriff auf die persönlichen Favoriten.

Bestehende Favoriten werden einmalig dem bestätigten bisherigen Konto zugeordnet. Die alte Datei bleibt unverändert. Alte Favoriten ohne belegte Kontozuordnung erfordern weiterhin **Vorhandene Favoriten übernehmen**, damit die Favoriten einer anderen Person nicht versehentlich übertragen werden.

Die übernommene Telefoniebasis enthält die automatische Synchronisierung. Gemeinsame Swift-/Windows-Testdaten prüfen Gruppen, Felder, Zuordnung, Reihenfolge und Löschungen. Die Worker-Prüfungen decken Offline-Neustart, zwei Geräte, begrenzte Revisionswiederholungen, Änderungen während eines Uploads, verlorene Antworten, Kontowechsel und beschädigte Caches ab. API: `GET/POST /v1/cloud/favorites`, Schema 1, Revision pro Benutzer, verschlüsselte serverseitige Speicherung.

Echte Geräteabnahme zwischen iPhone, Mac und Windows bleibt erforderlich. Ein erfolgreicher Quellbuild bestätigt keine Veröffentlichung in TestFlight oder im Windows Store.

`ios/FonadoAI/` enthält Anmeldung und automatische Cloud-Nebenstelle, Geräteprofile, Team/Präsenz, Kontakte/Favoriten, synchronisierte Anrufhistorie, Weiterleitungen und Gesprächssteuerung. VoIP-Push, CallKit/LiveCommunicationKit, Siri und CarPlay bleiben erhalten. `SIPConnectionCoordinator` serialisiert Wiederverbindungen; `LinphoneSIPCore` kapselt die einzige Telefonie-Engine. Zertifikatsprüfung, Pflicht-SRTP und gerätegebundene Schlüsselbundablage bleiben aktiv.

Die [Mac-App](https://github.com/ivama-dev/fonado-macos) übernimmt einen kontrollierten Stand der gemeinsamen Dateien. Änderungen an Konto-, Verbindungs- und API-Modellen müssen auf beiden Plattformen abgestimmt werden.

## Eigenständige App

Fonado wird als eigene iOS-App mit Bundle-ID `ai.fonado.ios`, SKU `fonado-ai-ios` und eigener TestFlight-Verteilung aufgebaut. Der erste Build dieser App hat Version **0.1.0 (1)**. Die bisherige App kann parallel installiert bleiben; Fonado ist kein Update ihrer App-Store-Identität.

Lokale Einstellungen, Favoriten-/Verlaufscaches und Schlüsselbunddaten besitzen einen eigenen Namensraum (`fonado.*` bzw. `FonadoAI`). Das gemeinsame Firmenkonto kann nach erneuter Anmeldung dieselben persönlichen Cloud-Daten laden. Es findet kein Zugriff auf den lokalen Datencontainer der bisherigen App statt.

## Lizenz

Die Fonado-iOS-App steht wie der Windows-Client unter **GNU Affero General Public License v3 oder später** (`AGPL-3.0-or-later`). Siehe [LICENSE](LICENSE) und [NOTICE.md](NOTICE.md). Drittanbieter behalten ihre eigenen Lizenzen; [Hinweise und unveränderte Lizenzdateien](THIRD-PARTY-NOTICES.md). Automatische GitHub-Prüfungen verwenden synthetische Daten und benötigen keine Produktionszugänge.

## Markenname und technische Kompatibilität

Das Xcode-Projekt, Target, Scheme und der Quellordner heißen **FonadoAI**; sichtbarer App-Name ist **Fonado**. Die neue Bundle-ID und lokalen Speicherkennungen trennen diese App von ihrer Vorgängerin. Die bestehenden Backend-Adressen und gemeinsam verwendeten Push-/API-Protokolle bleiben für die gemeinsame Telefonieplattform kompatibel; sie sind keine sichtbaren Produktnamen.

## Markenstand Fonado

Die App und die Wortmarke heißen **Fonado**. Die Wortmarke verwendet die gelieferten Symbol- und Buchstabenkonturen ohne den bisherigen Namenszusatz. Das App-Icon bleibt unverändert. Die lokal mitgelieferten Manrope-Schriften skalieren mit Dynamic Type. Hell-/Dunkelmodus verwenden eine adaptive Palette; grüne Aktionsflächen haben anthrazitfarbenen Text. Die Schriftlizenz liegt unter `ios/FonadoAI/Fonts/OFL.txt`.

Build **0.1.0 (2)** enthält die Wortmarke **Fonado** ohne Namenszusatz. Die Domain `fonado.ai`, Bundle-ID und technischen Modulnamen bleiben erhalten.

## TestFlight-Vorbereitung 9. November 2026

Build **0.1.0 (3)** übernimmt die Verbesserungen bei Kontaktsuche und Kontaktladen. Datenschutzinformationen sind direkt in der App erreichbar. Unter dem angemeldeten Konto lässt sich die Kontolöschung nach ausdrücklicher Bestätigung anfordern. Nach Annahme meldet die App das Konto ab und entfernt dessen lokale SIP-Zugangsdaten und persönliche Favoritencaches. Die vollständige serverseitige Löschung wird manuell innerhalb von 30 Tagen bearbeitet; gesetzlich aufzubewahrende Daten bleiben ausgenommen. Die Bestätigung eines angenommenen Auftrags bleibt auch bei einem Fehler der lokalen Bereinigung sichtbar.

Das lokale Archiv und der App-Store-Export werden separat vorbereitet. Dieser Quellstand und ein lokaler Export bestätigen weder einen Upload zu TestFlight noch eine Freigabe im App Store. Die Löschfunktion setzt den passenden Kontolöschungs-Endpunkt auf dem Server voraus.
