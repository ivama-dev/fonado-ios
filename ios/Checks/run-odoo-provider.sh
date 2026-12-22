#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/fonado-odoo-check.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
snapshot=OdooContacts/OdooContactSnapshot.swift
provider=OdooContacts/OdooContactsProvider.swift
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$work/modules" -sdk "$sdk" \
    -target arm64-apple-ios17.0 -typecheck "$snapshot"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$work/modules" -sdk "$sdk" \
    -target arm64-apple-ios18.0 -application-extension -typecheck "$snapshot" "$provider"
echo 'PASS: shared iOS 17 store and iOS 18 ContactProvider extension typecheck'
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$work/modules" \
    "$snapshot" "$provider" Checks/OdooProviderChecks.swift -o "$work/checks"
"$work/checks"
