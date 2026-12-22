# Fonado für iOS 0.2.14 (22)

Der [Quellstand zu Version 0.2.14 (22)](https://github.com/ivama-dev/fonado-ios/tree/release/ios-0.2.14-22-contacts) enthält die App, ihre Grafiken, das Xcode-Projekt und die Tests. Die App-Quellen stehen unter der [GNU AGPL v3 oder später](LICENSE). Weitere Angaben zu Urheberrechten und Drittanbietern findest du in [NOTICE.md](NOTICE.md) und [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Was ist neu?

Ab iOS 18 kann Fonado ausgewählte Odoo-Kontakte und interne Durchwahlen in einer schreibgeschützten Liste bereitstellen. Die App plant die Aktualisierung im Hintergrund. Die gewählten Quellen, der letzte vollständige Abgleich und die manuelle Aktualisierung sind unter **Telefonie → iPhone-Kontakte** erreichbar. iOS entscheidet, wann die Hintergrundaufgabe läuft.

## Bauen und prüfen

Das Xcode-Projekt verwendet `MARKETING_VERSION=0.2.14` und `CURRENT_PROJECT_VERSION=22`. Die App unterstützt iOS ab Version 17 und watchOS ab Version 10. Mit Xcode 27.2, den SDKs für iOS und watchOS 27.2 und Python 3 kannst du im Stammordner die Tests ausführen, eine unsignierte Release-App bauen und die CarPlay-Konfiguration sowie das Datenschutzmanifest prüfen.

```sh
bash ios/Checks/run-checks.sh
python3 ios/Checks/customer-provisioning-checks.py
bash ios/Checks/run-odoo-provider.sh
python3 ios/Checks/odoo-controller-checks.py
python3 ios/Checks/phone-team-provider-checks.py
python3 ios/Checks/daily-account-checks.py
python3 ios/Checks/daily-scheduler-checks.py
xcodebuild -project ios/FonadoAI.xcodeproj -scheme FonadoAI \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build
bash ios/Checks/WatchCardChecks.sh build/SourcePackages/artifacts/linphone-sdk-swift-ios
app=build/DerivedData/Build/Products/Release-iphoneos/FonadoAI.app
python3 ios/Checks/verify-odoo-embedded.py "$app"
python3 ios/Checks/carplay-readiness.py "$app"
python3 ios/Checks/privacy-manifest-checks.py "$app"
```

App und Kontaktanbieter verwenden eine gemeinsame App-Gruppe. Zum Signieren mit einem eigenen Team müssen die App-IDs, Entitlements und die Gruppenkennung in App und Erweiterung übereinstimmen. Für die Verteilung sind eine eigene Apple-Entwicklerkonfiguration und passende Signierprofile für iPhone, Watch, Push, Siri und CarPlay erforderlich. Die Push-Prüfung mit `python3 ios/Checks/push-readiness.py` erwartet den Pfad zur signierten App als Argument. Weitere Hinweise enthält das [README](README.md).

## Telefonie-SDK

[Package.resolved](ios/FonadoAI.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) legt das Linphone SDK auf Version 5.5.23 fest. Das [Swift-Package-Manifest](https://github.com/BelledonneCommunications/linphone-sdk-swift-ios/blob/45d682b2a25a98f6bf588d91967b1f11d54fab59/Package.swift) enthält die XCFrameworks und ihre Prüfsummen. Die [SDK-Quellen](https://gitlab.linphone.org/BC/public/linphone-sdk/-/tree/5.5.23) mitsamt den referenzierten Submodulen erhältst du so.

```sh
git clone --branch 5.5.23 --recurse-submodules https://gitlab.linphone.org/BC/public/linphone-sdk.git
```
