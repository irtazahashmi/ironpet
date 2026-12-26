import XCTest
@testable import IronPetCore

extension Array where Element == (AgentEvent) -> Void {
    /// The delivery callback of the turn at `index`. A turn that has not started fails the calling test and returns a no-op,
    /// so one missing turn does not crash the whole XCTest run and hide every suite after it.
    func at(_ index: Int, file: StaticString = #filePath, line: UInt = #line) -> (AgentEvent) -> Void {
        guard indices.contains(index) else {
            XCTFail("turn \(index) had not started, only \(count) had", file: file, line: line)
            return { _ in }
        }
        return self[index]
    }
}

extension Array {
    /// The element at `index`, or nil when there is none, for an assertion that should fail rather than crash the run.
    func item(_ index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
