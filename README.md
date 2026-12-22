# Fonado für iOS

Native SwiftUI-App ab iOS 17 mit Liblinphone 5.5.23. Bundle-ID `ai.fonado.ios`; Xcode-Scheme **FonadoAI**. Dieses Repository enthält ausschließlich App-Quellen, App-Konfiguration, Assets, Lizenzen und isolierte Prüfungen. Der Telefonie-/Kontoserver wird separat im [Server-Repository](https://github.com/ivama-dev/fonado) verwaltet.

## Entwicklungsstand · Rufteams

Unter **Konto → Telefonie** haben **Anrufprofile** und **Rufteams** getrennte Einträge. Die Anrufprofile bestimmen weiterhin, auf welchen eigenen Geräten Anrufe klingeln. Unter **Rufteams** sehen Mitglieder ihre Teilnahme und können sie für eine Stunde pausieren oder eine Pause beenden, sofern das Rufteam dies erlaubt.

Firmenadmins vergeben im Kundenbereich unter **Rufteam bearbeiten → Klingelziele → Besetzung ändern** die Berechtigung für einzelne Rufteams. Berechtigte können die Besetzung auch ohne eigene Teilnahme ändern. Im gewünschten Rufteam die Personen ein- oder ausschalten, die Vorschau prüfen und einmal auf **Besetzung speichern** tippen. Die Schalter zeigen die Einteilung. Ob jemand gerade Anrufe erhalten kann, steht unter dem Namen.

Wäre kein Ziel erreichbar, fragt die App vor dem Speichern nach und nennt das Ausweichziel. Wenn eine weitere Person die Besetzung inzwischen geändert hat, lädt die App den aktuellen Stand. Die bisherige eigene Pause funktioniert auch mit älteren Servern, die das neue Recht noch nicht anbieten.

Dieser Entwicklungszweig erweitert Build 22. Die gemeinsame Besetzungsverwaltung benötigt die passende Servererweiterung.

## Version 0.2.14 (22) · Täglicher Kontaktabgleich im Hintergrund

[Buildanleitung und Quellverweise für 0.2.14 (22)](Quellcode-0.2.14-22.md)

Öffne Fonado nach dem Update einmal. Die bereits gewählten Quellen bleiben aktiv. Ab iOS 18 zeigt **Zahnrad → Telefonie → iPhone-Kontakte → Letzter Vollabgleich** den letzten erfolgreichen Abgleich aller gewählten Quellen an. Ein einzelnes Team-Update verändert den Zeitpunkt bei gleichzeitig aktivierten Odoo-Kontakten nicht. Auf älteren Installationen ohne diesen Zeitstempel wird der erste Abgleich sofort fällig.

- Die App plant die nächste Hintergrundverarbeitung mit Netzverbindung frühestens 24 Stunden nach dem letzten Vollabgleich. Eine zweite Startmöglichkeit über die App-Aktualisierung ist ab 26 Stunden vorgesehen. Ein erfolgreicher Abgleich ersetzt beide Termine. Beim Abschalten der letzten Quelle und beim Abmelden entfallen beide.
- Falls die Verarbeitung ausläuft, das Netz fehlt, ein Gespräch läuft oder der gesperrte Schlüsselbund den Zugriff verhindert, bleibt ein neuer Versuch ab zwei Stunden nach dem Start eingeplant. Die Anmeldung verbleibt im Schlüsselbund der App. Kontowechsel, Widerrufe und Serverberechtigungen werden geprüft, bevor Kontakte übernommen werden.
- Unter **Einstellungen → Allgemein → Hintergrundaktualisierung** muss die [Hintergrundaktualisierung](https://support.apple.com/de-at/118408) für Fonado erlaubt sein. [iOS legt den Startzeitpunkt fest](https://developer.apple.com/forums/thread/685525). Nach dem Wegwischen im App-Umschalter Fonado wieder öffnen. Die automatische Aktualisierung im Vordergrund und die manuelle Aktualisierung bleiben verfügbar.

Die Prüfungen in [daily-scheduler-checks.py](ios/Checks/daily-scheduler-checks.py), [daily-account-checks.py](ios/Checks/daily-account-checks.py) und [odoo-controller-checks.py](ios/Checks/odoo-controller-checks.py) verwenden lokale Testdaten. Ein echter, von iOS gestarteter Lauf muss auf einem iPhone beobachtet werden.

## Version 0.2.13 (21) · Interne Durchwahlen und Odoo-Kontakte auf dem iPhone

Ab iOS 18 kannst du über das **Zahnrad oben rechts → Telefonie → iPhone-Kontakte** zwei Quellen einzeln einschalten. **Interne Durchwahlen** ist neu und anfangs ausgeschaltet. Deine Wahl für **Odoo-Kontakte** bleibt beim Update erhalten. Beide Schalter nutzen denselben schreibgeschützten [iOS-Kontaktanbieter](https://developer.apple.com/documentation/ContactProvider) und dieselbe Fonado-Liste. Voraussetzung ist die Freigabe des aktiven Telefoniekontos auf dem Server.

1. Prüfe den Firmennamen und schalte **Interne Durchwahlen** ein. Bestätige die Freigabe in iOS, wenn sie erscheint. Für einen reinen Teamtest kann Odoo ausgeschaltet bleiben.
2. Öffne in der Apple-App **Kontakte** die Ansicht **Listen** und wähle Fonado. Suche eine bekannte Durchwahl. Die Beschriftung der Telefonnummer lautet **Fonado intern**.
3. Lass dich von dieser Nebenstelle anrufen. Prüfe den Sperrbildschirm und anschließend den neuesten Eintrag in **Telefon → Anrufliste**. iOS entscheidet, ob es die kurze Nummer zuordnet. Frühere Einträge werden von Fonado nicht bearbeitet.
4. Zum Entfernen schalte die betreffende Quelle aus und bestätige. Die jeweils andere Auswahl bleibt bestehen. Abmeldung oder Wechsel des aktiven Telefoniekontos entfernt die gesamte Fonado-Liste.

**Zum Anrufen von Durchwahlen verwende Fonado.** Beim Tippen auf eine Nummer in Apples Kontakte-App kann das iPhone sie über Mobilfunk wählen. Wenn iOS einen Rückruf für eine Durchwahl von 500 bis 599 an Fonado übergibt, prüft die App die aktuelle Teamzuordnung. Ohne Bestätigung oder bei widersprüchlichem Namen startet sie den Anruf nicht.

Aus dem aktiven Team werden nur Name, Firma und eine eindeutige dreistellige Durchwahl von 500 bis 599 übernommen. Ausgenommen sind die eigene Nebenstelle, doppelte Nummern und Einträge ohne geeigneten Namen. Die Teamkarten enthalten keine E-Mail-Adressen, Mobilnummern, Bilder oder Gerätedaten. Die Odoo-Quelle liefert wie bisher Name, Firma, Funktion, E-Mail und eindeutige internationale Nummern.

Die Erweiterung schreibt keine Karten in private Konten oder iCloud und lädt keine persönlichen Kontakte zu Odoo hoch. In **Alle Kontakte** kann iOS mehrere Quellen gemeinsam darstellen. Telefon, Mail und andere Apps mit entsprechendem Kontaktzugriff können die bereitgestellten Karten verwenden. **Jetzt aktualisieren** holt den Bestand sofort. Bei aktiver App erfolgt der regelmäßige Abgleich frühestens nach fünf Minuten. Bei einer Verbindungsstörung bleibt die letzte vollständige Kopie lokal lesbar. Ein Entzug auf dem Server greift auf dem Gerät erst mit der nächsten bestätigten Prüfung oder bei einer ausdrücklichen Ablehnung. Der angezeigte Zähler bestätigt die Übergabe an iOS. Die Indexierung durch Kontakte kann noch dauern.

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
