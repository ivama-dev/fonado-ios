import Foundation

private final class CancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var cancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}

@main
struct ContactsDirectoryChecks {
    @MainActor
    static func main() async {
        let contact = DeviceContact(id: "anna", name: "Anna", numbers: [
            DevicePhoneNumber(id: "mobile", label: "Mobil", value: "+436641234567")
        ])
        let directory = ContactsDirectory()
        await directory.refresh(currentAccess: { .allowed }) { [contact] }
        precondition(directory.contacts == [contact] && !directory.isLoading && directory.errorMessage == nil)

        // A cancelled current request must finish its loading state, even if its loader returns a result.
        var reply: CheckedContinuation<[DeviceContact], Error>?
        let cancelled = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withCheckedThrowingContinuation { reply = $0 }
            }
        }
        while reply == nil { await Task.yield() }
        precondition(directory.isLoading && directory.contacts.isEmpty)
        cancelled.cancel()
        reply?.resume(returning: [contact])
        await cancelled.value
        precondition(!directory.isLoading && directory.contacts.isEmpty && directory.errorMessage == nil)

        // Cancellation can also arrive through a loader throwing, without becoming a visible error.
        reply = nil
        let cancelledFailure = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withCheckedThrowingContinuation { reply = $0 }
            }
        }
        while reply == nil { await Task.yield() }
        cancelledFailure.cancel()
        reply?.resume(throwing: CancellationError())
        await cancelledFailure.value
        precondition(!directory.isLoading && directory.errorMessage == nil)

        // Finishing an older request must not dismiss the newest request's loading indicator.
        reply = nil
        let oldRequest = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withCheckedThrowingContinuation { reply = $0 }
            }
        }
        while reply == nil { await Task.yield() }
        var latestReply: CheckedContinuation<[DeviceContact], Error>?
        let latestRequest = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withCheckedThrowingContinuation { latestReply = $0 }
            }
        }
        while latestReply == nil { await Task.yield() }
        oldRequest.cancel()
        reply?.resume(returning: [contact])
        await oldRequest.value
        precondition(directory.isLoading && directory.contacts.isEmpty && directory.errorMessage == nil)
        latestReply?.resume(returning: [contact])
        await latestRequest.value
        precondition(!directory.isLoading && directory.contacts == [contact])

        // Clearing the directory invalidates a late response synchronously.
        reply = nil
        let clearedRequest = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withCheckedThrowingContinuation { reply = $0 }
            }
        }
        while reply == nil { await Task.yield() }
        directory.clear()
        precondition(!directory.isLoading && directory.contacts.isEmpty)
        reply?.resume(returning: [contact])
        await clearedRequest.value
        precondition(!directory.isLoading && directory.contacts.isEmpty)

        await directory.refresh(currentAccess: { .allowed }) { throw CocoaError(.fileReadUnknown) }
        precondition(!directory.isLoading && directory.contacts.isEmpty && directory.errorMessage != nil)
        await directory.refresh(currentAccess: { .denied }) { preconditionFailure("Denied contacts must not be read") }
        precondition(!directory.isLoading && directory.contacts.isEmpty && directory.errorMessage == nil)

        var permission = ContactsDirectory.Access.allowed
        await directory.refresh(currentAccess: { permission }) {
            permission = .denied
            return [contact]
        }
        precondition(directory.access == .denied && directory.contacts.isEmpty && !directory.isLoading)

        // A superseded read stops its real work, rather than merely hiding a late result.
        reply = nil
        let superseded = CancellationProbe()
        let supersededRequest = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { reply = $0 }
                } onCancel: { superseded.cancel() }
            }
        }
        while reply == nil { await Task.yield() }
        await directory.refresh(currentAccess: { .allowed }) { [contact] }
        precondition(superseded.cancelled && directory.contacts == [contact])
        reply?.resume(returning: [])
        await supersededRequest.value
        precondition(directory.contacts == [contact] && !directory.isLoading)

        // Leaving the screen must cancel an in-flight load and clear stale errors immediately.
        reply = nil
        let cleared = CancellationProbe()
        let workToClear = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { reply = $0 }
                } onCancel: { cleared.cancel() }
            }
        }
        while reply == nil { await Task.yield() }
        directory.clear()
        precondition(cleared.cancelled && directory.contacts.isEmpty && !directory.isLoading)
        reply?.resume(throwing: CancellationError())
        await workToClear.value
        precondition(directory.contacts.isEmpty && directory.errorMessage == nil)

        // Cancelling one caller must not cancel a newer read belonging to another caller.
        reply = nil
        latestReply = nil
        let old = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withCheckedThrowingContinuation { reply = $0 }
            }
        }
        while reply == nil { await Task.yield() }
        let current = CancellationProbe()
        let newest = Task { @MainActor in
            await directory.refresh(currentAccess: { .allowed }) {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { latestReply = $0 }
                } onCancel: { current.cancel() }
            }
        }
        while latestReply == nil { await Task.yield() }
        old.cancel()
        reply?.resume(returning: [])
        await old.value
        precondition(!current.cancelled && directory.isLoading)
        latestReply?.resume(returning: [contact])
        await newest.value
        precondition(directory.contacts == [contact] && !directory.isLoading)
        print("PASS: contact loading cancellation, superseded work cancellation, overlapping refreshes, clear, errors and permission changes without Contacts access")
    }
}
