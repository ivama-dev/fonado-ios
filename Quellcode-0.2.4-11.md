# Fonado für iOS 0.2.4 (11)

Der [Quellstand zu Version 0.2.4 (11)](https://github.com/ivama-dev/fonado-ios/tree/release/ios-0.2.4-11-team) enthält die App, ihre Grafiken, das Xcode-Projekt und die Tests. Die App-Quellen stehen unter der [GNU AGPL v3 oder später](LICENSE). Weitere Angaben zu Urheberrechten und Drittanbietern findest du in [NOTICE.md](NOTICE.md) und [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Was ist neu?

Unter **Team → Endgeräte** stehen bei jedem gemeinsamen Telefon die interne Durchwahl und der Registrierungsstatus. Nach 20 Sekunden ohne aktuelle Rückmeldung wechselt die Anzeige für ein aktives Gerät auf „Status unbekannt“. Die Durchwahl bleibt sichtbar.

In der Kontoansicht siehst du die aktive Firma, deine Nebenstelle und die installierte Version. Für freigeschaltete Firmen unterstützt die App die Anmeldung mit einem verknüpften Microsoft-365-Konto.

## Bauen und prüfen

Das Xcode-Projekt verwendet `MARKETING_VERSION=0.2.4` und `CURRENT_PROJECT_VERSION=11`. Die App unterstützt iOS ab Version 17. Mit Xcode 27.2, dem iOS-SDK 27.2 und Python 3 kannst du im Stammordner die Tests ausführen, eine unsignierte Release-App bauen und die CarPlay-Konfiguration sowie das Datenschutzmanifest prüfen.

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

Für die Verteilung sind eine eigene Apple-Entwicklerkonfiguration und passende Signierprofile für Push, Siri und CarPlay erforderlich. Die Push-Prüfung mit `python3 ios/Checks/push-readiness.py` erwartet den Pfad zur signierten App als Argument. Weitere Hinweise enthält das [README](README.md).

## Telefonie-SDK

[Package.resolved](ios/FonadoAI.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) legt das Linphone SDK auf Version 5.5.23 fest. Das [Swift-Package-Manifest](https://github.com/BelledonneCommunications/linphone-sdk-swift-ios/blob/45d682b2a25a98f6bf588d91967b1f11d54fab59/Package.swift) enthält die XCFrameworks und ihre Prüfsummen. Die [SDK-Quellen](https://gitlab.linphone.org/BC/public/linphone-sdk/-/tree/5.5.23) mitsamt den referenzierten Submodulen erhältst du so.

```sh
git clone --branch 5.5.23 --recurse-submodules https://gitlab.linphone.org/BC/public/linphone-sdk.git
```
