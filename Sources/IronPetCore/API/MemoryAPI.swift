import IronPetKit
import Foundation

/// Ghost's memory: notes about the user, their projects and people, and search over past chats, meetings and the screen. The
/// `memory_*` tools reach it here, and so do Settings → Memory and the chat's Memory folder button. The app owner supplies the
/// services, which exist only once memory is set up.
@MainActor
package final class MemoryAPI {
    /// The running app's memory, for the views that show it. `IronPetAPI` sets it to its own.
    package static var live: MemoryAPI?

    private let services: () -> MemoryMCP.Services?
    private let pages: () -> EntityMemoryStore

    /// `pages` names the store the Settings pages read. It defaults to the app's shared one.
    package init(services: @escaping () -> MemoryMCP.Services?, pages: (() -> EntityMemoryStore)? = nil) {
        self.services = services
        self.pages = pages ?? { EntityMemoryStore.shared }
    }

    /// Gives the cleanup a model to place notes with. The app owner sets it; without one the cleanup offers only what its checks find.
    package var cleanupClassifier: (@MainActor () -> MemoryCleanup.Classifier?)?
    /// Why the last memory pass failed, nil after one that worked. The app owner sets it; Settings on the desktop app shows it.
    package var lastPassError: () -> String? = { nil }

    package func handles(_ name: String) -> Bool { MemoryMCP.names.contains(name) }

    /// Runs one `memory_*` tool. `caller` names a session that is not the user's chat, such as `automation:<id>`. `agent` is the agent
    /// that called.
    package func callTool(_ name: String, _ args: [String: Any], caller: String? = nil, agent: AgentID = .default) -> Result<Any, MemoryMCP.Failure> {
        guard let services = services() else {
            return .failure(MemoryMCP.Failure(message: PetName.memoryUnavailable))
        }
        return MemoryMCP.call(name, args, services: services, caller: caller, agent: agent)
    }

    /// `memory_search`, with the arguments checked on the main actor and the SQLite reads on a background thread, so a slow search does not hold
    /// the main thread or the calls queued behind it. The answer equals `callTool("memory_search", args)`.
    package func searchTool(_ args: [String: Any]) async -> Result<Any, MemoryMCP.Failure> {
        guard let services = services() else {
            return .failure(MemoryMCP.Failure(message: PetName.memoryUnavailable))
        }
        switch MemoryMCP.searchRequest(args, services: services) {
        case .failure(let failure): return .failure(failure)
        case .success(let request):
            // A detached task does not inherit cancellation, so a search that timed out still finishes and its result is dropped.
            return .success(await Task.detached(priority: .userInitiated) { MemoryMCP.run(request) }.value)
        }
    }

    // MARK: Pages, for Settings → Memory

    package func entities() -> [MemoryEntity] { pages().entities() }

    package func claims(of entity: String) -> [MemoryClaim] { pages().claims(of: entity) }

    /// The claims the page used to hold, newest first.
    package func history(of entity: String) -> [MemoryClaim] { pages().history(of: entity) }

    /// The change log, newest first.
    package func recentChanges(limit: Int = 20) -> [MemoryChange] { pages().recentChanges(limit: limit) }

    package func search(_ query: String, limit: Int = 20) -> [MemoryIndex.Hit] { pages().index.search(query, limit: limit) }

    /// Pins or unpins a claim. Returns false when the claim is no longer valid.
    package func setPinned(_ claim: Int64, _ pinned: Bool) -> Bool { pages().setPinned(claim, pinned) }

    // MARK: Pages, for the Memory section and the phone

    /// Every page that has a fact, newest update first.
    package func browseRows() -> [MemoryRow] { pages().browseRows() }

    /// The list for a filter and a search, with the same rule on the Mac and the phone.
    package func list(filter: MemoryFilter, query: String) -> MemoryList { MemoryBrowser.list(browseRows(), filter: filter, query: query) }

    /// The pages the inbox may link a name to. See `EntityMemoryStore.linkablePages`.
    package func linkablePages() -> [MemoryEntity] { pages().linkablePages() }

    /// One page in full, by id or `page_` ref.
    package func detail(_ page: String) -> MemoryDetail? { pages().detail(page) }

    /// The valid fact with this `claim_` ref.
    package func claim(ref: String) -> MemoryClaim? { pages().claim(ref: ref) }

    // MARK: Records, for `get`

    /// The page with this `page_` ref, as `memory_page` gives it.
    package func pageRecord(ref: String) -> [String: Any]? { pages().page(ref: ref).map(MemoryMCP.pageJSON) }

    /// The valid claim with this `claim_` ref, as `memory_page` lists it, with the ref of its page.
    package func claimRecord(ref: String) -> [String: Any]? {
        guard let claim = claim(ref: ref) else { return nil }
        var object = MemoryMCP.claimJSON(claim)
        object["page"] = entities().first { $0.id == claim.entity }?.ref
        return object
    }

    /// Forgets one fact. The change log keeps it, but no screen offers Undo.
    @discardableResult
    package func forgetClaim(_ id: Int64) -> Bool { pages().forgetClaim(id, source: MemoryNote.userSource) }

    /// Replaces one valid fact with edited text. Keeps the previous wording in the page's history and preserves its pinned state.
    package func editClaim(_ id: Int64, to text: String) -> Result<MemoryClaim, MemoryError> {
        pages().editClaim(id, to: text, source: MemoryNote.userSource)
    }

    /// Adds a new fact directly to a page (by id or `page_` ref).
    package func addClaim(_ text: String, to page: String) -> Result<MemoryClaim, MemoryError> {
        pages().addClaim(text, to: page, source: MemoryNote.userSource)
    }

    /// Renames a page, keeps its previous name as an alias, and replaces whole-word mentions in its facts.
    package func renamePage(_ page: String, to name: String) -> Result<MemoryEntity, MemoryError> {
        pages().renamePage(page, to: name, source: MemoryNote.userSource)
    }

    /// The user's name, aliases and email addresses from the About me page.
    package func userIdentity() -> UserIdentity { pages().userIdentity() }

    /// Sets the user's name on the About me page. An empty name clears it.
    package func setUserName(_ name: String) -> Result<UserIdentity, MemoryError> { pages().setUserName(name) }

    /// Removes a wrong alias or email address from the About me page, so the scan does not learn it again.
    @discardableResult
    package func removeFromUser(_ value: String) -> Bool { pages().removeFromUser(value) }

    /// Forgets every fact of a page and its links.
    @discardableResult
    package func forgetPage(_ page: String) -> Bool { pages().forgetPage(page, source: MemoryNote.userSource) }

    /// Merges pages of one type into `keep` (ids, `page_` refs or names). Moves their facts and links, keeps their names as aliases and
    /// deletes them. This cannot be undone.
    package func mergePages(_ others: [String], into keep: String) -> Result<EntityMemoryStore.PageMerge, MemoryError> {
        pages().mergePages(others, into: keep)
    }

    /// Saves the onboarding answers as facts on the "About me" page and returns where each landed. See `AboutYou.save`.
    @discardableResult
    package func saveAboutYou(_ answers: AboutYou, previous: [AboutYouQuestion: Int64] = [:]) -> [AboutYouQuestion: Int64] {
        answers.save(into: pages(), previous: previous)
    }

    // MARK: Cleanup

    /// What the last `proposeCleanup` found, so a client that only has the ids can approve or skip one.
    private var proposed: [MemoryCleanup.Proposal] = []

    /// Runs the cleanup and keeps its proposals for `approveCleanup(id:)` and `skipCleanup(id:)`.
    package func proposeCleanup() async -> MemoryCleanup.Run {
        let run = await cleanup()
        proposed = run.proposals
        return run
    }

    /// Applies one kept proposal. Nil when there is no proposal with that id, which is also the case once it was approved or skipped.
    package func approveCleanup(id: String) -> Result<String, MemoryError>? {
        guard let proposal = proposed.first(where: { $0.id == id }) else { return nil }
        proposed.removeAll { $0.id == id }
        return applyCleanup(proposal)
    }

    package func skipCleanup(id: String) -> Bool {
        guard let proposal = proposed.first(where: { $0.id == id }) else { return false }
        proposed.removeAll { $0.id == id }
        skipCleanup(proposal)
        return true
    }

    /// Runs the cleanup and returns what it proposes. Nothing changes until `applyCleanup`.
    package func cleanup() async -> MemoryCleanup.Run {
        await MemoryCleanup.propose(in: pages(), classify: cleanupClassifier?())
    }

    /// Does one proposal the user approved.
    package func applyCleanup(_ proposal: MemoryCleanup.Proposal) -> Result<String, MemoryError> { MemoryCleanup.apply(proposal, in: pages()) }

    /// Records that the user refused a proposal, so the next cleanup does not offer it again.
    package func skipCleanup(_ proposal: MemoryCleanup.Proposal) { MemoryCleanup.skip(proposal, in: pages()) }

    /// Puts a change back. Refuses when the page has changed since.
    package func undo(_ change: MemoryChange) -> Result<Void, MemoryError> { pages().undo(change) }

    /// Deletes every claim, the old note files and the Markdown copies. Chats and meetings stay searchable.
    package func forgetEverything() { pages().forgetEverything() }

    /// Writes the Markdown copy of every page, and returns the folder.
    package func exportMarkdown() -> Result<URL, MemoryError> { pages().exportMarkdown() }
}
