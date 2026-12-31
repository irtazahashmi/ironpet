import Foundation
import IronPetKit

extension PhoneEdits {
    /// Edits over `database` with a queue file in `directory`, as the app makes them for a pairing named `pairing`.
    static func test(_ database: StandaloneDatabase, in directory: URL, pairing: String = "test") -> PhoneEdits {
        PhoneEdits(database: database, queue: PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: pairing))
    }
}
