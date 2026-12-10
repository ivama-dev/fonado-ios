# Fonado für iOS 0.1.2 (5)

Das Quellarchiv enthält die App-Quellen, Assets, Build-Konfiguration und Prüfungen dieser Version. Die Originalquellen stehen unter GNU AGPL v3 oder später. Hinweise zu Drittanbieterkomponenten stehen in LICENSE, NOTICE.md und THIRD-PARTY-NOTICES.md.

Zum Bauen ist Xcode 27.2 mit dem iOS-SDK erforderlich. Das Projekt ist `ios/FonadoAI.xcodeproj`, das Scheme `FonadoAI`. Für diesen Release wurden `MARKETING_VERSION=0.1.2` und `CURRENT_PROJECT_VERSION=5` gesetzt. Für die Verteilung mit einer eigenen App-ID wird die passende Apple-Entwicklerkonfiguration benötigt. Weitere Build- und Testschritte stehen im README.

Die native Telefonie verwendet den unveränderten Linphone SDK 5.5.23. Package.resolved und das [Swift-Package-Manifest](https://github.com/BelledonneCommunications/linphone-sdk-swift-ios/blob/45d682b2a25a98f6bf588d91967b1f11d54fab59/Package.swift) legen die XCFrameworks und ihre Prüfsummen fest. Der [Linphone-SDK-Quellcode für 5.5.23](https://gitlab.linphone.org/BC/public/linphone-sdk/-/tree/5.5.23) enthält die Buildanleitungen und referenzierten Abhängigkeiten. Den vollständigen Quellbaum samt Submodulen erhältst du mit:

```sh
git clone --branch 5.5.23 --recurse-submodules https://gitlab.linphone.org/BC/public/linphone-sdk.git
```
