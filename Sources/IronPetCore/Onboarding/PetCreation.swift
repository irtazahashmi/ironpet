import Foundation

/// Draws a new pet from a sentence. The Mac one runs the `ironpet-pets` skill as a background job on the chosen agent and
/// returns the sheet the agent saved; tests script their own.
@MainActor
package protocol PetCreator: AnyObject {
    /// Returns the sheet that was drawn. Throws a `LocalizedError` whose text tells the user why it failed.
    func create(description: String) async throws -> URL
}

/// One request to draw a pet, from the moment the user continues until the new pet has taken over or the attempt failed.
/// Onboarding does not wait for it: the pet the user already has stays until `apply` has accepted the new sheet.
@MainActor
package final class PetCreation {
    package enum State: Equatable {
        case idle
        case creating(description: String)
        /// The new pet is in use. `name` is the sheet's display name.
        case ready(description: String, name: String)
        case failed(description: String, reason: String)

        package var isCreating: Bool {
            if case .creating = self { return true }
            return false
        }
    }

    package private(set) var state: State = .idle {
        didSet { if state != oldValue { onChange(state) } }
    }

    /// Runs on every state change, on the main actor.
    package var onChange: (State) -> Void = { _ in }

    private let creator: PetCreator
    private let apply: (URL) throws -> String
    private var task: Task<Void, Never>?

    /// `apply` makes the sheet the pet and returns its name, or throws when the sheet cannot be used, which leaves the
    /// current pet in place.
    package init(creator: PetCreator, apply: @escaping (URL) throws -> String) {
        self.creator = creator
        self.apply = apply
    }

    /// Starts drawing. Ignored for a blank description and while another request is still running.
    package func start(description: String) {
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, !state.isCreating else { return }
        state = .creating(description: description)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let sheet = try await creator.create(description: description)
                try Task.checkCancellation()
                state = .ready(description: description, name: try apply(sheet))
            } catch is CancellationError {
                state = .idle
            } catch {
                state = .failed(description: description, reason: Self.reason(error))
            }
        }
    }

    /// Stops waiting for the agent. The current pet stays.
    package func cancel() {
        task?.cancel()
        task = nil
        if state.isCreating { state = .idle }
    }

    /// Forgets a finished attempt once the user has seen it.
    package func acknowledge() {
        if !state.isCreating { state = .idle }
    }

    private static func reason(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return text.isEmpty ? "The agent could not draw the pet." : text
    }
}
