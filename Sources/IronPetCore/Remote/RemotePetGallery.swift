import Foundation
import IronPetKit

/// The pet gallery routes: the list, choosing a sheet, Reset, adding a sheet from a file and the text "Build a new pet" sends.
/// Every route takes an optional `agent`. Agent 1 (or none) keeps its sheet in `pet.sprite`, every other pet keeps it in its record.
extension RemotePhoneSettings {
    /// The sheet formats this host reads. `Atlas.load` decodes PNG and WebP where CoreGraphics exists and reads only PNG headers elsewhere.
    package static var petFormats: [String] {
        #if canImport(CoreGraphics)
        ["PNG", "WebP"]
        #else
        ["PNG"]
        #endif
    }

    private static let layoutHint = "A sheet is 1536 px wide, 8 columns of 192×208 cells."

    private func isFirst(_ agent: String?) -> Bool { agent.map { $0.isEmpty || AgentRegistry.isAgentOne($0) } ?? true }

    /// The sheet the pet shows: `pet.sprite` for the first pet, the record's `pet` for another. Nil is the default image.
    private func sprite(of agent: String?) throws -> String? {
        if isFirst(agent) { return api.settings.config.pet.sprite }
        guard let records = api.agentRecords else { throw RemoteFailure(status: 404, code: "not_found", message: "no pet with id \"\(agent ?? "")\"") }
        return try records.get(agent ?? "").pet
    }

    /// The gallery for one pet. A pet's id is a hash of its sheet's path, so the server's folder names stay on the server. `sha256` is the
    /// hash of the file, the key of `GET /v1/assets/:sha256`. `formats` is what an upload may be.
    package func pets(agent: String?) async throws -> [String: Any] {
        let sprite = try sprite(of: agent)
        let items = await api.pet.gallery(sprite: sprite)
        var list = RemoteWire.array(items.map { RemotePetChoice(id: Self.opaque($0.info.id), name: $0.info.name, builtIn: $0.info.builtIn, selected: $0.info.selected) })
        for index in list.indices where index < items.count { list[index]["sha256"] = items[index].sha256 }
        return ["pets": list, "formats": Self.petFormats, "has_image": sprite?.isEmpty == false]
    }

    /// `{"id"}` picks a sheet, `{"reset": true}` goes back to the default image. `agent` names the pet, none or agent 1 is the first.
    package func selectPet(_ args: [String: Any]) async throws -> [String: Any] {
        let agent = args["agent"] as? String
        if args["reset"] as? Bool == true {
            if isFirst(agent) {
                api.pet.resetSprite()
            } else {
                _ = try sprite(of: agent)
                try setSprite("", agent: agent)
            }
            return ["reset": true]
        }
        guard let id = args["id"] as? String, !id.isEmpty else { throw RemoteFailure.invalid("id is missing") }
        let sprite = try sprite(of: agent)
        guard let match = await api.pet.gallery(sprite: sprite).first(where: { Self.opaque($0.info.id) == id }) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "no pet with id \"\(id)\"")
        }
        if isFirst(agent) {
            try await api.pet.selectPet(SelectPetRequest(id: match.info.id))
        } else {
            try setSprite(PetLibrary.tildePath(match.url), agent: agent)
        }
        return ["selected": id]
    }

    private func setSprite(_ path: String, agent: String?) throws {
        guard let records = api.agentRecords, let agent else { throw RemoteFailure(status: 404, code: "not_found", message: "no such pet") }
        let before = try records.get(agent).pet
        try records.update(UpdateAgentRequest(id: agent, pet: path))
        if (before ?? "") != path { api.events.publish(.assetsChanged) }
    }

    /// Adds a sheet from the bytes of a file and makes it the pet's image. The file's kind comes from its first bytes, not its name.
    package func uploadPet(_ data: Data, fileName: String, agent: String?) async throws -> [String: Any] {
        guard !data.isEmpty else { throw RemoteFailure.invalid("the file is empty") }
        guard data.count <= RemoteUploads.maxBytes else {
            throw RemoteFailure(status: 413, code: "too_large", message: "the file is larger than \(RemoteUploads.maxBytes) bytes")
        }
        let formats = Self.petFormats
        guard let ext = Self.sheetExtension(of: data), formats.contains(ext == "png" ? "PNG" : "WebP") else {
            throw RemoteFailure(status: 415, code: "unsupported_type", message: "a pet sheet must be a \(formats.joined(separator: " or ")) image")
        }
        _ = try sprite(of: agent)
        let stem = Self.sheetStem(fileName)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-pet-\(UUID().uuidString)")
        let file = folder.appendingPathComponent("\(stem).\(ext)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch {
            throw RemoteFailure(status: 500, code: "failed", message: "the server could not store the file")
        }
        guard Atlas.load(file) != nil else {
            throw RemoteFailure(status: 422, code: "invalid_sheet", message: "\(fileName.isEmpty ? "The file" : fileName) isn't a sprite sheet in the expected layout. \(Self.layoutHint)")
        }
        let entry: PetEntry
        if isFirst(agent) {
            entry = try api.pet.importPet(file)
        } else {
            entry = try api.pet.importSheet(file)
            try setSprite(PetLibrary.tildePath(entry.url), agent: agent)
        }
        return ["selected": Self.opaque(entry.id), "name": entry.name]
    }

    /// The message "Build a new pet" sends to the chat. It installs the skill that draws the pet where it is missing.
    package func buildPrompt(_ args: [String: Any]) throws -> [String: Any] {
        let description = (args["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty else { throw RemoteFailure.invalid("describe the pet to draw") }
        PetPrompt.ensureSkillInstalled()
        return ["prompt": PetPrompt.build(description: description)]
    }

    /// `png` or `webp` from the first bytes, nil for anything else.
    package static func sheetExtension(of data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        if head.count >= 8, head[0..<8].elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if head.count >= 12, String(decoding: head[0..<4], as: UTF8.self) == "RIFF", String(decoding: head[8..<12], as: UTF8.self) == "WEBP" { return "webp" }
        return nil
    }

    /// The copy's name: the file's own name without its extension, cut to letters, digits, `-` and `_`.
    private static func sheetStem(_ fileName: String) -> String {
        let base = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(base.map { allowed.contains($0) ? $0 : "-" }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "pet" : String(cleaned.prefix(60))
    }
}
