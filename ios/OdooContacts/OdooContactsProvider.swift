import Contacts
import Foundation

// Build only the in-memory objects handed to the system provider. This code
// never fetches a personal contact or saves into the user's address book.
extension OdooProviderContact {
    func contactCard() -> CNMutableContact {
        let card = CNMutableContact()
        func clean(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        if id.hasPrefix("team:") {
            // The validated team snapshot supplies one literal PBX extension.
            card.givenName = name
            card.organizationName = company
            if let phone = phones.first {
                card.phoneNumbers = [CNLabeledValue(label: "Fonado intern", value: CNPhoneNumber(stringValue: phone.value))]
            }
            return card
        }
        card.givenName = clean(first_name)
        card.familyName = clean(last_name)
        card.organizationName = clean(company)
        card.jobTitle = clean(position)
        if card.givenName.isEmpty && card.familyName.isEmpty {
            var title = clean(name)
            let organization = card.organizationName
            if !organization.isEmpty {
                if let prefix = title.range(of: organization + ",", options: [.anchored, .caseInsensitive]) {
                    title = clean(String(title[prefix.upperBound...]))
                }
                if title.isEmpty || title.caseInsensitiveCompare(organization) == .orderedSame {
                    card.contactType = .organization
                }
            }
            if card.contactType != .organization { card.givenName = title }
        }
        let address = clean(email)
        if !address.isEmpty {
            card.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: address as NSString)]
        }
        var seen = Set<String>()
        card.phoneNumbers = phones.compactMap { phone in
            let value = clean(phone.value)
            guard !value.isEmpty, seen.insert(value).inserted else { return nil }
            let label: String
            switch clean(phone.label).lowercased() {
            case "mobile", "mobilephone", "handy", "mobil": label = CNLabelPhoneNumberMobile
            case "homephone", "home", "privat": label = CNLabelHome
            case "fax", "facsimiletelephonenumber": label = CNLabelPhoneNumberWorkFax
            case "phone", "telephonenumber", "work", "festnetz": label = CNLabelWork
            default: label = CNLabelOther
            }
            return CNLabeledValue(label: label, value: CNPhoneNumber(stringValue: value))
        }
        return card
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
import ContactProvider
import ExtensionFoundation

@main
final class OdooContactsProvider: ContactProviderExtension {
    private let session = ProviderSession()

    func configure(for domain: any ContactProviderDomain) {
        session.setActive(domain.identifier == DefaultContactProviderDomain.identifier)
    }

    func enumerator(for collection: ContactItem.Identifier) -> any ContactItemEnumerator {
        OdooEnumerator(session: session, isRoot: collection == .rootContainer)
    }

    func invalidate() async throws { session.setActive(false) }
}

private final class ProviderSession {
    private let lock = NSLock()
    private var active = false
    var isActive: Bool { lock.withLock { active } }
    func setActive(_ value: Bool) { lock.withLock { active = value } }
}

private final class OdooEnumerator: ContactItemEnumerator {
    private let session: ProviderSession
    private let isRoot: Bool
    private let lock = NSLock()
    private var invalidated = false
    private var cache: OdooProviderState?

    init(session: ProviderSession, isRoot: Bool) {
        self.session = session
        self.isRoot = isRoot
    }

    func invalidate() async {
        lock.withLock { invalidated = true; cache = nil }
    }

    private func current() throws -> OdooProviderState {
        try lock.withLock {
            guard isRoot else { throw ContactProviderError.cannotEnumerate }
            guard !Task.isCancelled, !invalidated, session.isActive else {
                cache = nil
                throw ContactProviderError.extensionInvalidated
            }
            let state = try OdooProviderState(data: OdooContactStore.sharedFile().data(), cached: cache)
            cache = state
            return state
        }
    }

    func enumerateContent(in page: ContactItemPage, for observer: any ContactItemContentObserver) async {
        do {
            let state = try current()
            let portion = try state.page(marker: page == .initialPage ? nil : page.generationMarker,
                                         offset: page.offset, limit: observer.suggestedPageSize)
            let items = state.items(at: portion.indexes)
            // A replacement or sign-out during card construction invalidates
            // the entire enumeration. Never report success for a partial list.
            guard try current().marker == state.marker else { throw OdooSnapshotError.expiredPage }
            if !items.isEmpty { observer.didEnumerate(items) }
            if let next = portion.next {
                observer.didFinishEnumeratingPage(upTo: ContactItemPage(generationMarker: state.marker, offset: next))
            } else {
                observer.didFinishEnumeratingContent(upTo: state.marker)
            }
        } catch OdooSnapshotError.expiredPage {
            observer.didFinishEnumeratingContentWithError(ContactProviderError.pageExpired)
        } catch {
            observer.didFinishEnumeratingContentWithError(error as? ContactProviderError ?? .cannotEnumerate)
        }
    }

    func enumerateChanges(startingAt anchor: ContactItemSyncAnchor, for observer: any ContactItemChangeObserver) async {
        do {
            let state = try current()
            let batch = try state.batch(marker: anchor.generationMarker, offset: anchor.offset,
                                        limit: observer.suggestedBatchSize)
            let updates = state.items(at: batch.updated)
            let removals = batch.deleted.map { ContactItem.Identifier($0) }
            guard try current().marker == state.marker else { throw OdooSnapshotError.expiredAnchor }
            if !removals.isEmpty { observer.didDelete(removals) }
            if !updates.isEmpty { observer.didUpdate(updates) }
            let next = ContactItemSyncAnchor(generationMarker: batch.marker, offset: batch.offset)
            observer.didFinishEnumeratingChanges(upTo: next, moreComing: batch.moreComing)
        } catch OdooSnapshotError.expiredAnchor {
            // The one-generation journal cannot bridge missed replacements,
            // a new scope, or logout. Ask Contacts for a new full enumeration.
            // https://developer.apple.com/documentation/contactprovider/contactprovidererror/changeanchorexpired
            observer.didFinishEnumeratingChangesWithError(ContactProviderError.changeAnchorExpired)
        } catch {
            observer.didFinishEnumeratingChangesWithError(error as? ContactProviderError ?? .cannotEnumerate)
        }
    }
}

private extension OdooProviderState {
    func items(at indexes: some Sequence<Int>) -> [ContactItem] {
        guard let snapshot else { return [] }
        return indexes.map { index in
            let source = snapshot.contacts[index]
            return .contact(source.contactCard(), ContactItem.Identifier(snapshot.identifier(source)))
        }
    }
}
#endif
