import Foundation

/// Draws a pet through the chosen agent as a background job, so the user keeps going while it works. The job runs the
/// `ironpet-pets` skill, which saves the sheet in `~/.ironpet/pets`. The creator returns the first new sheet there once the
/// job is done.
@MainActor
package final class JobPetCreator: PetCreator {
    package struct Failure: LocalizedError {
        package let message: String
        package var errorDescription: String? { message }
    }

    private let jobs: () -> JobService?
    private let folder: URL
    /// How often the job's state is read.
    package var pollInterval: Duration = .seconds(1)

    package init(jobs: @escaping () -> JobService?, folder: URL = PetLibrary.folder) {
        self.jobs = jobs
        self.folder = folder
    }

    package func create(description: String) async throws -> URL {
        guard let service = jobs() else { throw Failure(message: "The agent is not running yet, so the pet could not be drawn.") }
        PetPrompt.ensureSkillInstalled()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Failure(message: "Could not create \(PetLibrary.tildePath(folder)): \(error.localizedDescription)")
        }
        let known = Set(PetLibrary.sheetFiles(in: folder).map(\.path))
        let job: Job
        do {
            job = try service.start(title: "Draw a new pet", prompt: PetPrompt.job(description: description), folder: folder)
        } catch {
            throw Failure(message: error.localizedDescription)
        }
        do {
            try await finish(job.id, in: service)
        } catch is CancellationError {
            _ = try? service.stop(job.id)
            throw CancellationError()
        }
        let new = PetLibrary.sheetFiles(in: folder).filter { !known.contains($0.path) }
        guard let sheet = new.max(by: { modified($0) < modified($1) }) else {
            throw Failure(message: "The agent finished but saved no pet sheet in \(PetLibrary.tildePath(folder)).")
        }
        return sheet
    }

    private func finish(_ id: String, in service: JobService) async throws {
        while true {
            try await Task.sleep(for: pollInterval)
            guard let job = service.job(id) else { throw Failure(message: "The drawing job is gone.") }
            switch job.state {
            case .done: return
            case .failed: throw Failure(message: job.error ?? "The agent failed while drawing the pet.")
            case .stopped: throw Failure(message: "The drawing job was stopped.")
            case .interrupted: throw Failure(message: "ironpet quit while the pet was being drawn.")
            case .queued, .running, .needsApproval: continue
            }
        }
    }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}
