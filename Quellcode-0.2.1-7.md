# Fonado für iOS 0.2.1 (7)

Im [Quellstand zu Version 0.2.1 (7)](https://github.com/ivama-dev/fonado-ios/tree/release/ios-0.2.1-7-transfer) findest du App-Code, Assets, Build-Konfiguration und Prüfungen. Die App-Quellen stehen unter GNU AGPL v3 oder später. Lizenztexte und Hinweise zu den Komponenten stehen in [LICENSE](LICENSE), [NOTICE.md](NOTICE.md) und [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Änderungen

- Der Vermittlungsdialog listet Personen der aktiven Firma mit Durchwahl und Telefonstatus auf. Suche nach Name oder Durchwahl, Favoriten und die manuelle Nummerneingabe stehen zur Verfügung. Die Auswahl und die beiden Aktionen für Rückfrage oder direktes Vermitteln sind getrennt.
- Bei einer fehlgeschlagenen Rückfrage oder ausbleibender Vermittlungsbestätigung kannst du zum ursprünglichen Gespräch zurückkehren. Die Anzeige der verbundenen Gegenstelle berücksichtigt Identitätsaktualisierungen der Telefonanlage und unterdrückte Rufnummern.
- Du kannst die Audioausgabe schon beim Klingeln auswählen. Beim Abmelden sendet Fonado die Gerätekennung dieser Installation an den Kontodienst. Ist das Gerätelimit erreicht, kannst du die Einrichtung unter **Konto → Erreichbarkeit** erneut versuchen.

## Bauen und prüfen

Das Projekt verwendet Xcode 27.2 mit iOS-SDK 27.2 und unterstützt iOS ab Version 17. Im Target `FonadoAI` sind `MARKETING_VERSION=0.2.1` und `CURRENT_PROJECT_VERSION=7` gesetzt. Führe diese Befehle im Stammordner des Repositorys aus.

```sh
bash ios/Checks/run-checks.sh
python3 ios/Checks/customer-provisioning-checks.py
xcodebuild -project ios/FonadoAI.xcodeproj -scheme FonadoAI \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build
app=build/DerivedData/Build/Products/Release-iphoneos/FonadoAI.app
python3 ios/Checks/carplay-readiness.py "$app"
python3 ios/Checks/privacy-manifest-checks.py "$app"
```

Dieser Build bleibt unsigniert. Für die Verteilung sind eine eigene Apple-Entwicklerkonfiguration, passende Signierung und Berechtigungen für Push, Siri und CarPlay erforderlich. Die Profilprüfung mit `python3 ios/Checks/push-readiness.py` erwartet den Pfad zur signierten App als Argument. Weitere Hinweise zu Einrichtung und Geräteprüfungen stehen im [README](README.md).

## Telefonie-SDK

Die App verwendet das unveränderte Linphone SDK 5.5.23. [Package.resolved](ios/FonadoAI.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) und das [Swift-Package-Manifest](https://github.com/BelledonneCommunications/linphone-sdk-swift-ios/blob/45d682b2a25a98f6bf588d91967b1f11d54fab59/Package.swift) legen die XCFrameworks und ihre Prüfsummen fest. Der [Quellcode von Linphone SDK 5.5.23](https://gitlab.linphone.org/BC/public/linphone-sdk/-/tree/5.5.23) enthält die Buildanleitungen und referenzierten Abhängigkeiten. Mit folgendem Befehl erhältst du den Quellbaum samt Submodulen.

```sh
git clone --branch 5.5.23 --recurse-submodules https://gitlab.linphone.org/BC/public/linphone-sdk.git
```
