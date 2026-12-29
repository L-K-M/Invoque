import Combine
import XCTest
@testable import Invoque

final class PanelModelTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var commandDirectory: URL!
    private var savedFileDebounce: UInt64!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "invoque-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        savedFileDebounce = PanelModel.fileSearchDebounceNanoseconds
        commandDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("invoque-panel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: commandDirectory,
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        PanelModel.fileSearchDebounceNanoseconds = savedFileDebounce
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try? FileManager.default.removeItem(at: commandDirectory)
        commandDirectory = nil
        try super.tearDownWithError()
    }

    private func makeModel(items: [Item]) -> PanelModel {
        let model = PanelModel()
        model.searchModel = SearchModel(
            sources: [StubSource(stubbed: items)],
            frecency: Frecency(defaults: defaults))
        return model
    }

    private static func appItem(id: String, title: String,
                                matchText: String? = nil) -> Item {
        Item(id: id, title: title, subtitle: "", icon: .symbol("app"),
             action: .openApp(URL(fileURLWithPath: "/Applications/\(title).app")),
             matchText: matchText ?? title)
    }

    // MARK: Query → results

    @MainActor
    func testCalculatorPublishesPinnedAnswerAndSubmitCopiesIt() async {
        let calculator = CalculatorSource(evaluator: { _ in "2000 m" })
        let model = PanelModel()
        model.calculatorSource = calculator
        calculator.onReload = { [weak model] in model?.refreshResults() }
        model.searchModel = SearchModel(sources: [calculator, WebSource()],
                                        frecency: Frecency(defaults: defaults))
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.query = "2 km -> m"
        XCTAssertTrue(model.calculationIsPending)
        model.submit()
        XCTAssertNil(submitted, "Return must not web-search a calculation still being evaluated")
        await awaitResults(model) { $0.first?.title == "= 2000 m" }
        XCTAssertFalse(model.calculationIsPending)
        XCTAssertEqual(model.results.last?.sourceType, .web)
        model.submit()
        XCTAssertEqual(submitted?.action, .copyText("2000 m"))
    }

    @MainActor
    func testHideAndModeSwitchCancelCalculatorAndKeptQueryResumes() async {
        let calculator = CalculatorSource(evaluator: { _ in "4" })
        let model = PanelModel()
        model.calculatorSource = calculator
        calculator.onReload = { [weak model] in model?.refreshResults() }
        model.searchModel = SearchModel(sources: [calculator], frecency: Frecency(defaults: defaults))
        model.webSearchItem = { WebSource().item(for: $0) }
        model.query = "2+2"
        XCTAssertTrue(calculator.isPending)
        model.panelDidHide()
        XCTAssertFalse(calculator.isPending)
        model.reset(clearQuery: false)
        await awaitResults(model) { $0.first?.title == "= 4" }

        model.query = "3+3"
        XCTAssertTrue(calculator.isPending)
        model.query = "web numbat"
        XCTAssertFalse(calculator.isPending)
        XCTAssertFalse(model.calculationIsPending)
        XCTAssertTrue(model.results.allSatisfy { $0.sourceType == .web })
    }

    func testQueryChangePopulatesResults() {
        let model = makeModel(items: [Self.appItem(id: "app:safari", title: "Safari")])
        model.query = "safari"
        XCTAssertEqual(model.results.map(\.title), ["Safari"])
    }

    func testEmptyQueryYieldsNoResults() {
        let model = makeModel(items: [Self.appItem(id: "app:safari", title: "Safari")])
        model.query = "safari"
        XCTAssertFalse(model.results.isEmpty)
        model.query = ""
        XCTAssertTrue(model.results.isEmpty)
    }

    func testNewResultSetResetsSelectionToTop() {
        let model = makeModel(items: [
            Self.appItem(id: "app:one", title: "Alpha"),
            Self.appItem(id: "app:two", title: "Amber"),
        ])
        model.query = "a"
        // Same length, same match — the tie breaks by title: Alpha first.
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selectedRow?.id, "app:two")

        // A new query replaces the list — the index must not carry over
        // onto an unrelated row. "alph" still matches one app (Alpha), so
        // the reset is exercised against a non-empty result set.
        model.query = "alph"
        XCTAssertEqual(model.results.map(\.id), ["app:one"])
        XCTAssertEqual(model.selection, 0)
    }

    func testRefreshResultsRerunsOpenQuery() {
        let source = StubSource(stubbed: [Self.appItem(id: "app:safari", title: "Safari")])
        let model = PanelModel()
        model.searchModel = SearchModel(sources: [source],
                                        frecency: Frecency(defaults: defaults))
        model.query = "safari"
        source.stubbed = []
        // AppSource.onReload lands here: a scan finishing after the panel
        // opened must refill the visible list without a keystroke.
        model.refreshResults()
        XCTAssertTrue(model.results.isEmpty)
    }

    func testRefreshResultsWithUnchangedDataKeepsSelection() {
        // A background rescan returning identical rows must not reset the
        // selection the user already moved off the top row.
        let source = StubSource(stubbed: [
            Self.appItem(id: "app:one", title: "Alpha"),
            Self.appItem(id: "app:two", title: "Amber"),
        ])
        let model = PanelModel()
        model.searchModel = SearchModel(sources: [source],
                                        frecency: Frecency(defaults: defaults))
        model.query = "a"
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selectedRow?.id, "app:two")
        model.refreshResults()
        XCTAssertEqual(model.selectedRow?.id, "app:two")
    }

    /// `matchText` is search metadata, not display state: a rescan that
    /// changes only it must not count as "changed rows" and reset the
    /// cursor. The `==` on `ResultRow` deliberately excludes it.
    func testRefreshWithMatchTextOnlyChangeKeepsSelection() {
        let source = StubSource(stubbed: [
            Self.appItem(id: "app:one", title: "Alpha",
                         matchText: "Alpha one"),
            Self.appItem(id: "app:two", title: "Amber",
                         matchText: "Amber two"),
        ])
        let model = PanelModel()
        model.searchModel = SearchModel(sources: [source],
                                        frecency: Frecency(defaults: defaults))
        model.query = "a"
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selectedRow?.id, "app:two")
        source.stubbed = [
            Self.appItem(id: "app:one", title: "Alpha",
                         matchText: "Alpha xxx"),
            Self.appItem(id: "app:two", title: "Amber",
                         matchText: "Amber yyy"),
        ]
        model.refreshResults()
        XCTAssertEqual(model.selectedRow?.id, "app:two")
    }

    // MARK: Submit

    func testSubmitHandsSelectedRowToCallback() {
        let model = makeModel(items: [Self.appItem(id: "app:safari", title: "Safari")])
        model.query = "safari"
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.submit()
        XCTAssertEqual(submitted?.id, "app:safari")
        guard case .openApp? = submitted?.action else {
            return XCTFail("expected openApp action, got \(String(describing: submitted?.action))")
        }
    }

    func testSubmitWithNoResultsPassesNil() {
        let model = makeModel(items: [])
        model.query = "nothing matches"
        var called = false
        model.onSubmit = { called = true; XCTAssertNil($0) }
        model.submit()
        XCTAssertTrue(called)
    }

    // MARK: Permission requests

    private func makePermissionRequest(grants: CommandPermissionGrants,
                                       permissions: [String] = ["shell"],
                                       args: [String] = ["a"]) throws -> CommandPermissionRequest {
        // JSONSerialization, not interpolation — a permission string needing
        // escaping must not corrupt the fixture.
        let payload: [String: Any] = ["schemaVersion": 1, "name": "risky-demo",
                                      "title": "Risky", "runtime": "js",
                                      "entry": "main.js", "mode": "action",
                                      "permissions": permissions]
        let manifest = try JSONDecoder().decode(
            CommandManifest.self,
            from: try JSONSerialization.data(withJSONObject: payload))
        let command = try Command(manifest: manifest,
                                    directory: URL(fileURLWithPath: "/tmp/risky-demo"))
        // The request comes from the production derivation — if "risky"
        // ever changes, the fixture can't drift into requests the run
        // path would never build.
        return try XCTUnwrap(grants.consentRequest(for: command, args: args),
                             "fixture permissions must include a risky one")
    }

    /// An isolated grants store on a fresh suite, with teardown cleanup
    /// registered — one place so future tests can't leak a persistent domain.
    private func makeFreshGrants() -> CommandPermissionGrants {
        let suiteName = "PanelModelTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("Unable to create UserDefaults suite \(suiteName)")
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return CommandPermissionGrants(defaults: defaults)
    }

    /// A manifest-level command fixture — no files need to exist; tests
    /// that wire `commandLookup` only need the directory URL it resolves.
    private func makeCommand(name: String,
                             mode: String = "action") throws -> Command {
        let payload: [String: Any] = ["schemaVersion": 1, "name": name,
                                      "title": name, "runtime": "js",
                                      "entry": "main.js", "mode": mode]
        let manifest = try JSONDecoder().decode(
            CommandManifest.self,
            from: try JSONSerialization.data(withJSONObject: payload))
        return try Command(manifest: manifest,
                           directory: commandDirectory
                               .appendingPathComponent(name))
    }

    /// Plain ⏎ is neutral while the consent card is up — a permanent grant
    /// must take ⌘⏎ or a click, never a habitual double-⏎.
    func testPlainSubmitIsNeutralOnPendingPermissionRequest() throws {
        let grants = makeFreshGrants()
        let model = makeModel(items: [])
        model.permissionRequest = try makePermissionRequest(grants: grants)

        var confirmed = false
        model.onPermissionConfirmed = { _ in confirmed = true }
        var submitted = false
        model.onSubmit = { _ in submitted = true }
        model.submit()

        XCTAssertFalse(confirmed)
        XCTAssertFalse(submitted, "⏎ must not reach the row underneath the card")
        XCTAssertNotNil(model.permissionRequest)
    }

    /// ⌘⏎ while a consent card is up means Allow — the paused run is handed
    /// back to the controller (which records the grant before resuming).
    func testCommandSubmitConfirmsPendingPermissionRequest() throws {
        let grants = makeFreshGrants()
        let model = makeModel(items: [])
        model.permissionRequest = try makePermissionRequest(grants: grants)

        var confirmed: CommandPermissionRequest?
        model.onPermissionConfirmed = { confirmed = $0 }
        var submitted = false
        model.onSubmit = { _ in submitted = true }
        model.submit(commandModifier: true)

        XCTAssertFalse(submitted)
        XCTAssertEqual(confirmed?.command.name, "risky-demo")
        XCTAssertEqual(confirmed?.args, ["a"])
        XCTAssertNil(model.permissionRequest)
    }

    func testDismissPermissionRequestClearsWithoutGrant() throws {
        let grants = makeFreshGrants()
        let model = makeModel(items: [])
        let request = try makePermissionRequest(grants: grants)
        model.permissionRequest = request

        model.dismissPermissionRequest()
        XCTAssertNil(model.permissionRequest)
        // PanelModel holds no grants store by design — the controller owns
        // grant recording — so "dismiss doesn't grant" is a structural
        // guarantee this assertion pins on the store a grant *would* use.
        XCTAssertEqual(grants.ungranted(for: request.command), [.shell])
    }

    /// A pending consent prompt belongs to the summon that produced it —
    /// the next summon starts clean.
    func testResetClearsPermissionRequest() throws {
        let grants = makeFreshGrants()
        let model = makeModel(items: [])
        model.permissionRequest = try makePermissionRequest(grants: grants)
        model.reset(clearQuery: false)
        XCTAssertNil(model.permissionRequest)
    }

    // MARK: Filter mode

    /// A real filter-mode command on disk — `CommandRunner` runs the file.
    /// Each command gets its own subdirectory so multiple commands coexist.
    private func writeFilterCommand(keyword: String, source: String,
                                    name: String = "test-filter") throws -> Command {
        let directory = commandDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "schemaVersion": 1, "name": name, "title": name,
            "runtime": "js", "entry": "main.js", "mode": "filter",
            "keywords": [keyword],
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest)
        try data.write(to: directory.appendingPathComponent("command.json"),
                       options: .atomic)
        try source.write(to: directory.appendingPathComponent("main.js"),
                         atomically: true, encoding: .utf8)
        return try Command(directory: directory)
    }

    /// Polls until `model.results` satisfies `predicate` or ~2 s pass —
    /// filter results arrive asynchronously past the 80 ms debounce.
    /// Times out with a real failure rather than a downstream mismatch.
    private func awaitResults(_ model: PanelModel,
                              _ predicate: ([ResultRow]) -> Bool,
                              file: StaticString = #filePath,
                              line: UInt = #line) async {
        for _ in 0..<100 where !predicate(model.results) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(predicate(model.results),
                      "Timed out waiting for results", file: file, line: line)
    }

    /// Polls `predicate` until it holds or ~7 s pass — for conditions that
    /// aren't `model.results` (published sequences, session flags).
    private func awaitCondition(
        _ predicate: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(7)
        while !predicate(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(predicate(), "Timed out waiting for the model",
                      file: file, line: line)
    }

    /// Polls `filterRunCompletions` until `atLeast` filter runs have reached
    /// their completion point — the deterministic way to await debounced
    /// runs whose rows may be dropped (stale) or deduplicated (identical).
    private func awaitCompletions(_ model: PanelModel, atLeast count: Int,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(7)
        while model.filterRunCompletions < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(model.filterRunCompletions, count,
                                    "filter run never completed",
                                    file: file, line: line)
    }

    /// Polls `filterRunsStarted` until `atLeast` debounced runs have been
    /// submitted to the runner — i.e. the run is genuinely in flight, not
    /// merely scheduled behind the debounce timer.
    private func awaitStarts(_ model: PanelModel, atLeast count: Int,
                             file: StaticString = #filePath,
                             line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(7)
        while model.filterRunsStarted < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(model.filterRunsStarted, count,
                                    "filter run never started",
                                    file: file, line: line)
    }

    func testEnterFilterActionExpandsQuery() throws {
        let item = Item(id: "cmd:json", title: "JSON Tools", subtitle: "",
                        icon: .symbol("terminal"),
                        action: .enterFilter(keyword: "jf", commandName: "json"),
                        matchText: "JSON Tools")
        let model = makeModel(items: [item])
        model.query = "json"
        model.submit()
        XCTAssertEqual(model.query, "jf ")
    }

    /// The `.enterFilter` pick is consumed inside the model — `onSubmit`
    /// never fires — so the model itself must train frecency, or the most
    /// used filter keyword never rises in the ranked list.
    func testEnterFilterPickTrainsFrecency() {
        let item = Item(id: "cmd:json", title: "JSON Tools", subtitle: "",
                        icon: .symbol("terminal"),
                        action: .enterFilter(keyword: "jf", commandName: "json"),
                        matchText: "JSON Tools")
        let frecency = Frecency(defaults: defaults)
        let model = PanelModel()
        model.searchModel = SearchModel(
            sources: [StubSource(stubbed: [item])], frecency: frecency)
        model.query = "json"
        let scoreBefore = frecency.score("cmd:json")
        model.submit()
        XCTAssertEqual(model.query, "jf ")
        XCTAssertGreaterThan(frecency.score("cmd:json"), scoreBefore)
    }

    func testEnterFilterPinsPickedCommandPastKeywordCollision() async throws {
        // Two filter commands claim the same trigger "jf". Picking B's row
        // must run B — the pin routes by identity, not by first match.
        let commandA = try writeFilterCommand(keyword: "jf",
            source: "async function run() { return { items: [{ title: 'from A' }] }; }",
            name: "a-filter")
        let commandB = try writeFilterCommand(keyword: "jf",
            source: "async function run() { return { items: [{ title: 'from B' }] }; }",
            name: "b-filter")
        let rowB = ResultRow(id: "cmd:b-filter", title: "B", subtitle: "",
                             icon: .symbol("terminal"),
                             action: .enterFilter(keyword: "jf", commandName: "b-filter"))
        let model = makeModel(items: [])
        // Plain keyword routing resolves to A — the collision loser.
        model.filterLookup = { $0 == "jf" ? commandA : nil }
        model.commandLookup = { $0 == "b-filter" ? commandB : nil }
        model.commandRunner = CommandRunner()

        model.query = "jf q"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertEqual(model.results.map(\.title), ["from A"])

        // Picking B's row pins the session — same expanded query, but the
        // pin routes it to B instead of the collision's first-match A.
        model.showCommandResults([rowB])
        model.submit()

        XCTAssertEqual(model.query, "jf ")
        await awaitResults(model) { $0.map(\.title) == ["from B"] }
    }

    func testFilterKeywordRunsCommandAndMapsRows() async throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run(args) {
                return { items: [
                    { title: "got " + args[0], arg: "https://example.com/" + args[0] },
                    { title: "copy " + args[0], arg: "text:" + args[0] },
                ] };
            }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf abc"

        await awaitResults(model) { $0.count == 2 }
        XCTAssertEqual(model.results.map(\.title), ["got abc", "copy abc"])
        XCTAssertEqual(model.results.first?.id, "filter:test-filter:0")
        // An http(s) arg opens; anything else copies.
        XCTAssertEqual(model.results[0].action,
                       .openURL(URL(string: "https://example.com/abc")!))
        XCTAssertEqual(model.results[1].action, .copyText("text:abc"))
    }

    func testBareKeywordDoesNotEnterFilterMode() async throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { return { items: [{ title: "x" }] }; }
            """)
        let model = makeModel(items: [Self.appItem(id: "app:jfutil", title: "JF Utility")])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf"
        // No trailing space → normal search, not the filter list.
        XCTAssertEqual(model.results.map(\.id), ["app:jfutil"])
    }

    func testStaleFilterResultIsDropped() async throws {
        // The "a" run must actually start (past the debounce) and be slow,
        // so its completion arrives after the "ab" run's. Without the
        // generation guard, the stale "got a" would overwrite the list.
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run(args) {
                if (args[0] === "a") {
                    const t = Date.now();
                    while (Date.now() - t < 300) {}
                }
                return { items: [{ title: "got " + args[0] }] };
            }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf a"
        // Wait until the debounced "a" run is actually in flight — a fixed
        // sleep can lose to a delayed debounce, leaving only one run and a
        // completion target of two that never arrives.
        await awaitStarts(model, atLeast: 1)
        model.query = "jf ab"

        // Both completions must land — the stale "a" is dropped by the
        // generation guard, the fresh "ab" populates the list.
        await awaitCompletions(model, atLeast: 2)
        XCTAssertEqual(model.results.map(\.title), ["got ab"])
    }

    func testIdenticalFilterRowsKeepSelection() async throws {
        // A re-run returning identical rows must not reset the selection —
        // same guard the synchronous search path applies to rescans.
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() {
                return { items: [{ title: "one" }, { title: "two" }] };
            }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"
        await awaitResults(model) { $0.count == 2 }

        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 1)
        // A rescan firing while a filter session is active re-runs the
        // command — identical output must not yank the selection. The
        // count predicate is already satisfied by the first run's rows,
        // so wait on the completion counter instead.
        model.refreshResults()
        await awaitCompletions(model, atLeast: 2)
        XCTAssertEqual(model.selection, 1)
    }

    func testFilterRowWithoutArgCopiesTitle() async throws {
        // PLAN §4.1: a row with nothing to do still does something harmless.
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { return { items: [{ title: "bare" }] }; }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertEqual(model.results.first?.action, .copyText("bare"))
    }

    func testLeavingFilterModeDropsInFlightResult() async throws {
        // Exit filter mode while the slow run is in flight — its late
        // completion must not overwrite the restored search results.
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run(args) {
                const t = Date.now();
                while (Date.now() - t < 300) {}
                return { items: [{ title: "stale" }] };
            }
            """)
        let model = makeModel(items: [Self.appItem(id: "app:jf", title: "JF App")])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf a"
        // The run must be in flight — not merely scheduled — before the
        // exit, or the stale landing this test waits for never happens.
        await awaitStarts(model, atLeast: 1)

        // Snapshot before exiting filter mode — the in-flight run can land
        // at any point after the query change, which would inflate the
        // baseline read below and make the target unreachable.
        let completionsBeforeExit = model.filterRunCompletions
        model.query = "jf" // back to bare keyword → normal search
        XCTAssertEqual(model.results.map(\.id), ["app:jf"])
        // The counter is cumulative — wait for one *new* completion: the
        // in-flight run's landing, which the generation bump must drop.
        await awaitCompletions(model, atLeast: completionsBeforeExit + 1)
        XCTAssertEqual(model.results.map(\.id), ["app:jf"])
    }

    func testFilterFailureShowsErrorRow() async throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { throw new Error("nope"); }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"

        await awaitResults(model) { !$0.isEmpty }
        XCTAssertEqual(model.results.first?.title, "Command failed")
        XCTAssertEqual(model.results.first?.subtitle, "nope")
    }

    // MARK: Web-search mode

    /// `web <q>` bypasses ranking entirely: a query that also matches an
    /// app still reaches the web row — the fallback's only dedicated route.
    func testWebKeywordForcesWebSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:webster", title: "Webster")])
        model.webSearchItem = { WebSource(engine: { .duckDuckGo }).item(for: $0) }
        model.query = "web elephant"
        XCTAssertEqual(model.results.map(\.id), ["web:elephant"])
        XCTAssertTrue(model.webSearchIsActive)
        guard case .openURL(let url) = model.results.first?.action else {
            return XCTFail("expected an openURL action")
        }
        XCTAssertEqual(url.absoluteString, "https://duckduckgo.com/?q=elephant")
    }

    func testWebSearchSelectsItsRowAfterNonzeroSelection() {
        let model = makeModel(items: [
            Self.appItem(id: "app:one", title: "Alpha"),
            Self.appItem(id: "app:two", title: "Amber"),
        ])
        model.webSearchItem = { WebSource(engine: { .duckDuckGo }).item(for: $0) }
        model.query = "a"
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 1)

        model.query = "web elephant"

        XCTAssertEqual(model.selection, 0)
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.submit()
        XCTAssertEqual(submitted?.id, "web:elephant")
    }

    func testBlankWebSearchResetsNonzeroSelection() {
        let model = makeModel(items: [
            Self.appItem(id: "app:one", title: "Alpha"),
            Self.appItem(id: "app:two", title: "Amber"),
        ])
        model.webSearchItem = { WebSource(engine: { .duckDuckGo }).item(for: $0) }
        model.query = "a"
        model.moveSelection(by: 1)

        model.query = "web "

        XCTAssertTrue(model.results.isEmpty)
        XCTAssertEqual(model.selection, 0)
        model.query = "web elephant"
        XCTAssertEqual(model.selectedRow?.id, "web:elephant")
    }

    /// Bare `web` (no space) stays a normal search — the same convention
    /// the other keyword modes follow.
    func testBareWebKeywordStaysNormalSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:webster", title: "Webster")])
        model.webSearchItem = { WebSource(engine: { .duckDuckGo }).item(for: $0) }
        model.query = "web"
        XCTAssertEqual(model.results.map(\.id), ["app:webster"])
    }

    /// `web ` with a blank rest owns an empty list, like `find ` — the
    /// view reads `webSearchTextIsBlank` for its input hint.
    func testBlankWebTextOwnsEmptyList() {
        let model = makeModel(items: [Self.appItem(id: "app:webster", title: "Webster")])
        model.webSearchItem = { WebSource(engine: { .duckDuckGo }).item(for: $0) }
        model.query = "web "
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertTrue(model.webSearchTextIsBlank)
    }

    /// Unwired, `web x` is just a query — the "unwired stays normal"
    /// convention the other routed modes follow.
    func testUnwiredWebSearchLeavesQueryAsSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:webx",
                                                  title: "Web X Utility")])
        model.query = "web x"
        XCTAssertEqual(model.results.map(\.id), ["app:webx"])
    }

    /// The keyword list is a contract — dropping "web" silently reroutes
    /// those queries back to normal search.
    func testWebSearchKeywords() {
        XCTAssertEqual(PanelModel.webSearchKeywords, ["web"])
    }

    /// Switching from `find x` straight into `web x` cancels the pending
    /// scan — a late batch must not clobber the single web row.
    func testWebKeywordCancelsPendingFileSearch() async throws {
        let model = makeModel(items: [])
        model.webSearchItem = { WebSource(engine: { .duckDuckGo }).item(for: $0) }
        // Gate, not a sleep: the stale emit provably lands after the
        // switch to web mode — `onStart` posts before the searcher runs,
        // so blocking the scan can't block `awaitFileStarts`.
        let releaseStaleScan = DispatchSemaphore(value: 0)
        model.fileSearcher = { _, _, emit in
            // Bounded: an unreleased gate must fail the test, not hang
            // the suite — that would mean the onStart-before-searcher
            // ordering regressed.
            if releaseStaleScan.wait(timeout: .now() + 10) == .timedOut {
                XCTFail("stale file scan was never released")
                return // don't let a timed-out gate emit outside the test window
            }
            emit([Self.fileItem("stale.txt")])
        }
        model.query = "find elephant"
        await awaitFileStarts(model, atLeast: 1)
        model.query = "web elephant"
        XCTAssertEqual(model.results.map(\.id), ["web:elephant"])
        XCTAssertFalse(model.fileSearchIsActive)
        releaseStaleScan.signal()
        // The cancelled scan still completes on its own thread — its
        // landing is what must not overwrite the web row.
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.id), ["web:elephant"])
    }

    // MARK: File-search mode

    /// Polls `fileRunCompletions` until `atLeast` scans have reached their
    /// completion point — the `awaitCompletions` twin for `find`/`f` runs.
    private func awaitFileCompletions(_ model: PanelModel, atLeast count: Int,
                                      file: StaticString = #filePath,
                                      line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(7)
        while model.fileRunCompletions < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(model.fileRunCompletions, count,
                                    "file search never completed",
                                    file: file, line: line)
    }

    /// Shrinks the file-search debounce so "past the debounce" sleeps are
    /// short and stay decoupled from the production constant — a debounce
    /// bump can't silently turn a no-scan assertion vacuous. Restored in
    /// tearDown.
    private func withShortFileDebounce() {
        PanelModel.fileSearchDebounceNanoseconds = 10_000_000
    }

    /// The `awaitStarts` twin for file scans.
    private func awaitFileStarts(_ model: PanelModel, atLeast count: Int,
                                 file: StaticString = #filePath,
                                 line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(7)
        while model.fileRunsStarted < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(model.fileRunsStarted, count,
                                    "file search never started",
                                    file: file, line: line)
    }

    private static func fileItem(_ name: String) -> Item {
        let url = URL(fileURLWithPath: "/tmp/\(name)")
        return Item(id: Item.fileIDPrefix + url.path, title: name,
                    subtitle: "/tmp", icon: .fileURL(url),
                    action: .openFile(url), matchText: name)
    }

    func testFindKeywordRunsFileSearch() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "find notes"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertEqual(model.results.first?.title, "notes.txt")
        XCTAssertEqual(model.results.first?.action,
                       .openFile(URL(fileURLWithPath: "/tmp/notes.txt")))
    }

    func testFAliasRunsFileSearch() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "f notes"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertEqual(model.results.first?.title, "notes.txt")
        XCTAssertEqual(model.results.first?.action,
                       .openFile(URL(fileURLWithPath: "/tmp/notes.txt")))
    }

    func testSearchKeywordRunsFileSearch() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "search notes"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertEqual(model.results.first?.title, "notes.txt")
        XCTAssertEqual(model.results.first?.action,
                       .openFile(URL(fileURLWithPath: "/tmp/notes.txt")))
    }

    /// The keyword list is a contract — dropping one silently reroutes
    /// those queries back to normal search.
    func testFileSearchKeywords() {
        XCTAssertEqual(Set(PanelModel.fileSearchKeywords),
                       ["find", "f", "search"])
    }

    func testBareFindKeywordStaysNormalSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:finder", title: "Finder")])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "find"
        XCTAssertEqual(model.results.map(\.id), ["app:finder"])
    }

    /// The `f` alias follows the same bare-keyword rule as `find`.
    func testBareFAliasStaysNormalSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:finder", title: "Finder")])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "f"
        XCTAssertEqual(model.results.map(\.id), ["app:finder"])
    }

    /// Bare `search` must not route into file mode either — keyword
    /// parsing is uniform across the list. (The fixture's title must
    /// match the query text for the normal search to surface it.)
    func testBareSearchKeywordStaysNormalSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:searcher",
                                                  title: "Searcher")])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "search"
        XCTAssertEqual(model.results.map(\.id), ["app:searcher"])
    }

    /// Unwired, "find x" is just a query — the same convention as
    /// `filterLookup`/`maker`. The fixture's title must contain the whole
    /// query text for the normal search to surface it.
    func testUnwiredFileSearcherLeavesQueryAsSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:finder",
                                                 title: "Find X Utility")])
        model.query = "find x"
        XCTAssertEqual(model.results.map(\.id), ["app:finder"])
    }

    /// Unwired `f x` degrades to a normal query, mirroring `find x`.
    func testUnwiredFAliasLeavesQueryAsSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:finder",
                                                 title: "F X Utility")])
        model.query = "f x"
        XCTAssertEqual(model.results.map(\.id), ["app:finder"])
    }

    /// A double space after the keyword must not leak whitespace into the
    /// scanned query — `activeFileSearch` trims before the searcher sees it.
    func testFileSearchTrimsExtraSpaces() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { text, _, emit in emit([Self.fileItem("\(text).txt")]) }
        model.query = "f  alpha"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["alpha.txt"])
    }

    /// A whitespace-plus-newline rest is blank — the model's trim matches
    /// `FileSearch.scan`'s `.whitespacesAndNewlines`, so no doomed scan
    /// is dispatched.
    func testNewlineOnlyFileTextIsBlank() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("x")]) }
        model.query = "find \n"
        XCTAssertTrue(model.fileSearchTextIsBlank)
        try await Task.sleep(nanoseconds: 100_000_000) // past the debounce
        XCTAssertEqual(model.fileRunsStarted, 0)
    }

    /// Between scheduling and rows landing the scan is pending — the view
    /// reads this to show progress rather than "No matching files".
    func testFileScanIsPendingDuringScan() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in
            Thread.sleep(forTimeInterval: 0.2)
            emit([Self.fileItem("x.txt")])
        }
        model.query = "find x"
        XCTAssertTrue(model.fileScanIsPending) // debouncing already counts
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertFalse(model.fileScanIsPending)
    }

    /// "find " with nothing after it owns an empty list — the mode is
    /// active but no scan runs.
    func testEmptyFileTextOwnsEmptyList() async throws {
        let model = makeModel(items: [Self.appItem(id: "app:finder", title: "Finder")])
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("x")]) }
        model.query = "finder"
        XCTAssertEqual(model.results.map(\.id), ["app:finder"])
        model.query = "find "
        try await Task.sleep(nanoseconds: 100_000_000) // past the debounce
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertEqual(model.fileRunsStarted, 0)
    }

    /// Backspacing to "find " mid-session must clear the previous scan's
    /// rows — a stale row left on screen is still selectable.
    func testBlankingFileTextClearsRows() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "find a"
        await awaitResults(model) { $0.count == 1 }
        model.query = "find "
        XCTAssertTrue(model.results.isEmpty)
    }

    /// A rescan-driven `refreshResults` on an unchanged `find` session must
    /// not restart a full disk walk for rows already on screen.
    func testIdenticalFileQuerySkipsRescan() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "find a"
        await awaitFileCompletions(model, atLeast: 1)
        model.refreshResults()
        try await Task.sleep(nanoseconds: 100_000_000) // past the debounce
        XCTAssertEqual(model.fileRunsStarted, 1)
        XCTAssertEqual(model.results.map(\.title), ["notes.txt"])
    }

    @MainActor
    func testScopeChangeRestartsCompletedFileSearch() async throws {
        withShortFileDebounce()
        let preferences = Preferences(defaults: defaults)
        preferences.fileSearchScopes = [.home]
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in
            let name = preferences.fileSearchScopeSnapshot == [.home]
                ? "home.txt" : "system.txt"
            emit([Self.fileItem(name)])
        }
        preferences.fileSearchScopesChanged = { [weak model] in
            model?.fileSearchScopesDidChange()
        }
        model.query = "find notes"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["home.txt"])

        preferences.fileSearchScopes = [.system]

        XCTAssertTrue(model.results.isEmpty, "old-scope rows must retire immediately")
        await awaitFileCompletions(model, atLeast: 2)
        XCTAssertEqual(model.query, "find notes")
        XCTAssertEqual(model.results.map(\.title), ["system.txt"])
    }

    @MainActor
    func testScopeChangeDropsLateBatchFromPreviousScope() async throws {
        withShortFileDebounce()
        let preferences = Preferences(defaults: defaults)
        preferences.fileSearchScopes = [.home]
        let model = makeModel(items: [])
        let releaseOldScan = DispatchSemaphore(value: 0)
        defer { releaseOldScan.signal() }
        let staleBatchDrained = DrainFlag()
        model.fileSearcher = { _, _, emit in
            if preferences.fileSearchScopeSnapshot == [.home] {
                emit([Self.fileItem("home.txt")])
                guard releaseOldScan.wait(timeout: .now() + 10) == .success else {
                    return XCTFail("old-scope scan was never released")
                }
                emit([Self.fileItem("stale.txt")])
                DispatchQueue.main.async { staleBatchDrained.raise() }
            } else {
                emit([Self.fileItem("system.txt")])
            }
        }
        preferences.fileSearchScopesChanged = { [weak model] in
            model?.fileSearchScopesDidChange()
        }
        model.query = "find notes"
        await awaitResults(model) { $0.first?.title == "home.txt" }
        XCTAssertTrue(model.fileScanIsPending)

        preferences.fileSearchScopes = [.system]

        XCTAssertTrue(model.results.isEmpty)
        await awaitResults(model) { $0.first?.title == "system.txt" }
        releaseOldScan.signal()
        await awaitCondition { staleBatchDrained.raised }
        XCTAssertEqual(model.results.map(\.title), ["system.txt"])
    }

    /// A slow earlier scan must not stamp rows over a newer keystroke's
    /// results — the session-identity check drops it.
    func testStaleFileResultIsDropped() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { text, _, emit in
            if text == "a" { Thread.sleep(forTimeInterval: 1.0) }
            emit([Self.fileItem("\(text).txt")])
        }
        model.query = "find a"
        // The "a" scan must be in flight — not merely scheduled — before
        // the query moves on, or there's nothing stale to drop.
        await awaitFileStarts(model, atLeast: 1)
        model.query = "find ab"
        await awaitFileCompletions(model, atLeast: 2)
        XCTAssertEqual(model.results.map(\.title), ["ab.txt"])
    }

    /// Leaving file mode restores normal results, and the in-flight scan's
    /// late completion is discarded rather than stamped over them.
    func testLeavingFileSearchDropsInFlightResult() async throws {
        let model = makeModel(items: [Self.appItem(id: "app:safari", title: "Safari")])
        model.fileSearcher = { _, _, emit in
            Thread.sleep(forTimeInterval: 1.0)
            emit([Self.fileItem("stale.txt")])
        }
        model.query = "find a"
        await awaitFileStarts(model, atLeast: 1)
        model.query = "safari"
        XCTAssertEqual(model.results.map(\.id), ["app:safari"])
        // This is the model's first file run, so `atLeast: 1` means "the
        // in-flight scan's landing" — a snapshot baseline could already
        // include it if the scan finished between the start-poll and the
        // capture, and would then wait for a second run that never comes.
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.id), ["app:safari"])
    }

    /// Batches land progressively: the list shows the first snapshot while
    /// the walk is still running instead of waiting for the whole scan.
    /// The gate holds the searcher between emissions so the mid-scan state
    /// is observable rather than a race.
    func testFileSearchStreamsBatches() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("first.txt")])
            gate.wait()
            emit([Self.fileItem("first.txt"), Self.fileItem("second.txt")])
        }
        model.query = "find x"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertTrue(model.fileScanIsPending)
        XCTAssertEqual(model.results.map(\.title), ["first.txt"])
        gate.signal()
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["first.txt", "second.txt"])
        XCTAssertFalse(model.fileScanIsPending)
    }

    /// A batch merging above the picked row must not snap the selection
    /// back to the top — the update tracks it by row id.
    func testFileStreamKeepsSelectionOnRow() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("bbb.txt")])
            gate.wait()
            emit([Self.fileItem("aaa.txt"), Self.fileItem("bbb.txt")])
        }
        model.query = "find x"
        await awaitResults(model) { $0.count == 1 }
        XCTAssertEqual(model.selectedRow?.title, "bbb.txt")
        gate.signal()
        await awaitResults(model) { $0.count == 2 }
        XCTAssertEqual(model.selectedRow?.title, "bbb.txt")
    }

    /// The tracked-selection write pair must never publish a transient
    /// `0` between the `results` commit and the re-point — a scroll hook
    /// reading `$selection` would jump to the top and back per batch.
    func testFileStreamNeverPublishesTransientTopSelection() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("bbb.txt")])
            // Bounded: a wedged pipeline must fail the test, not hang CI.
            _ = gate.wait(timeout: .now() + 5)
            emit([Self.fileItem("aaa.txt"), Self.fileItem("bbb.txt")])
        }
        // `$selection` sinks fire on the publishing thread — the log's
        // lock makes the assertions a synchronized read.
        let published = IntLog()
        let cancellable = model.$selection.sink { published.append($0) }
        defer { cancellable.cancel() }
        model.query = "find x"
        await awaitResults(model) { $0.count == 1 }
        gate.signal()
        await awaitResults(model) { $0.count == 2 }
        // Subscribe-emit baseline `0`, then the single re-point — a
        // reset between the writes would land `0` again mid-pair.
        await awaitCondition { published.snapshot.count >= 2 }
        XCTAssertEqual(published.snapshot, [0, 1])
    }

    /// When the tracked row drops out of a streamed merge entirely
    /// (blocked, or pushed past the cap), the selection resets to the
    /// top — one `0` publish, no stale index left behind. The middle emit
    /// keeps the row while inserting above it: that's the negative control
    /// proving the reset fires on *vanish*, not on every emit, and it
    /// covers the index-shift re-point at the same time.
    func testFileStreamResetsSelectionWhenRowVanishes() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        let gate2 = DispatchSemaphore(value: 0)
        defer { gate.signal(); gate2.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("aaa.txt"), Self.fileItem("bbb.txt")])
            _ = gate.wait(timeout: .now() + 5)
            emit([Self.fileItem("ccc.txt"), Self.fileItem("aaa.txt"),
                  Self.fileItem("bbb.txt")])
            _ = gate2.wait(timeout: .now() + 5)
            emit([Self.fileItem("aaa.txt")])
        }
        let published = IntLog()
        let cancellable = model.$selection.sink { published.append($0) }
        defer { cancellable.cancel() }
        model.query = "find x"
        await awaitResults(model) { $0.count == 2 }
        model.selection = 1 // bbb.txt
        gate.signal()
        await awaitResults(model) { $0.count == 3 }
        // bbb.txt survived at a shifted index — the re-point publishes 2.
        await awaitCondition { published.snapshot.count >= 3 }
        XCTAssertEqual(published.snapshot, [0, 1, 2])
        XCTAssertEqual(model.selectedRow?.title, "bbb.txt")
        gate2.signal()
        await awaitResults(model) { $0.count == 1 }
        await awaitCondition { published.snapshot.count >= 4 }
        XCTAssertEqual(published.snapshot, [0, 1, 2, 0])
        XCTAssertEqual(model.selectedRow?.title, "aaa.txt")
    }

    /// ⏎ while a scan is in flight hands the session to the detach hook —
    /// the panel releases its list, and the same walk keeps streaming for
    /// the new subscriber rather than restarting or dying with the panel.
    func testReturnDuringPendingScanDetachesSession() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        let gate2 = DispatchSemaphore(value: 0)
        // `DispatchSemaphore.wait` is unavailable in async contexts, so the
        // drain signal uses a lock-guarded flag the poll below can check.
        let strayDrained = DrainFlag()
        defer { gate.signal(); gate2.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("first.txt")])
            gate.wait()
            emit([Self.fileItem("first.txt"), Self.fileItem("second.txt")])
            gate2.wait()
            emit([Self.fileItem("first.txt"), Self.fileItem("second.txt"),
                  Self.fileItem("third.txt")])
            // Queued behind the stray emit's main-queue hop — firing it
            // proves the absorb/drop decision already ran.
            DispatchQueue.main.async { strayDrained.raise() }
        }
        var detached: FileSearchSession?
        model.onDetachFileSearch = { detached = $0 }
        var submitCalled = false
        model.onSubmit = { _ in submitCalled = true }
        model.query = "find x"
        await awaitResults(model) { $0.count == 1 }

        model.submit()

        let session = try XCTUnwrap(detached)
        XCTAssertFalse(submitCalled, "a detach is not a row submit")
        XCTAssertTrue(session.isPending)
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertFalse(model.fileScanIsPending)

        // The released session is the window's problem now — it keeps
        // accumulating after the panel drops it.
        gate.signal()
        let deadline = Date().addingTimeInterval(7)
        while session.items.count < 2, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(session.items.map(\.title), ["first.txt", "second.txt"])

        // Closing the window retires the scan: post-cancel emissions
        // drop on `absorb`'s isPending guard, and the searcher itself
        // unwedges via Task.isCancelled.
        session.cancel()
        gate2.signal()
        // Poll rather than sleep a fixed window — the stray emit's hop
        // has to drain before the drop is provable.
        var drained = false
        let strayDeadline = Date().addingTimeInterval(5)
        while !drained, Date() < strayDeadline {
            drained = strayDrained.raised
            if !drained {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        // Without this, a drained-never-fires timeout would let the
        // items assertion pass before the stray was even delivered.
        XCTAssertTrue(drained, "stray emission never reached the main queue")
        XCTAssertEqual(session.items.map(\.title), ["first.txt", "second.txt"])
        XCTAssertFalse(session.isPending)
    }

    /// ⌘⏎ is an explicit reveal of the selected hit, even while more
    /// matches are arriving. Only plain ⏎ hands the scan to a window.
    func testCommandReturnDuringPendingScanRevealsSelectedFile() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("first.txt"), Self.fileItem("second.txt")])
            gate.wait()
        }
        var detached: FileSearchSession?
        model.onDetachFileSearch = { detached = $0 }
        defer { detached?.cancel() }
        var submitted: [ResultRow] = []
        model.onSubmit = { if let row = $0 { submitted.append(row) } }
        model.query = "find x"
        await awaitResults(model) { $0.count == 2 }
        model.selection = 1
        let selected = try XCTUnwrap(model.selectedRow)
        XCTAssertEqual(selected.title, "second.txt")
        XCTAssertTrue(model.fileScanIsPending)

        model.submit(commandModifier: true)

        XCTAssertNil(detached)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.first?.id, selected.id)
        XCTAssertEqual(submitted.first?.action,
                       .revealInFinder(URL(fileURLWithPath: "/tmp/second.txt")))
        gate.signal()
        await awaitCondition { !model.fileScanIsPending && detached?.isPending != true }
    }

    /// Leaving file mode after a detach must not kill the handed-off
    /// session — the window owns it now.
    func testModeSwitchAfterDetachKeepsSessionAlive() async throws {
        let model = makeModel(items: [Self.appItem(id: "app:safari", title: "Safari")])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            gate.wait()
            emit([Self.fileItem("late.txt")])
        }
        var detached: FileSearchSession?
        model.onDetachFileSearch = { detached = $0 }
        model.query = "find x"
        await awaitFileStarts(model, atLeast: 1)

        model.submit()
        let session = try XCTUnwrap(detached)
        // Normal search resumes — the in-flight session is untouched.
        model.query = "safari"
        XCTAssertEqual(model.results.map(\.id), ["app:safari"])

        gate.signal()
        let deadline = Date().addingTimeInterval(7)
        while session.isPending, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(session.isPending)
        XCTAssertEqual(session.items.map(\.title), ["late.txt"])
    }

    /// With no detach handler wired, ⏎ mid-scan is the normal submit —
    /// the same "unwired stays normal" convention as the other seams.
    func testPendingSubmitWithoutDetachHandlerFallsThrough() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in
            Thread.sleep(forTimeInterval: 0.3)
            emit([Self.fileItem("x.txt")])
        }
        var submitted = false
        model.onSubmit = { _ in submitted = true }
        model.query = "find x"
        await awaitFileStarts(model, atLeast: 1)
        XCTAssertTrue(model.fileScanIsPending)
        model.submit()
        XCTAssertTrue(submitted)
        await awaitFileCompletions(model, atLeast: 1)
    }

    /// A tap mid-scan is an explicit pick of *that* row — it performs the
    /// row's action rather than detaching the session (the
    /// `detachesPendingScan` flag).
    func testTapSubmitDoesNotDetach() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("first.txt")])
            gate.wait()
        }
        var detached = false
        model.onDetachFileSearch = { _ in detached = true }
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.query = "find x"
        await awaitResults(model) { $0.count == 1 }

        model.submit(detachesPendingScan: false)

        XCTAssertFalse(detached)
        XCTAssertEqual(submitted?.title, "first.txt")
        gate.signal()
        await awaitFileCompletions(model, atLeast: 1)
    }

    /// Dismissing the panel mid-scan retires the walk — otherwise a
    /// whole-disk `find` keeps running for a list nobody can see.
    func testPanelDidHideCancelsFileScan() async throws {
        let model = makeModel(items: [])
        let sawCancel = DrainFlag()
        model.fileSearcher = { _, isCancelled, _ in
            while !isCancelled() { Thread.sleep(forTimeInterval: 0.005) }
            sawCancel.raise()
        }
        model.query = "find x"
        await awaitFileStarts(model, atLeast: 1)
        XCTAssertTrue(model.fileScanIsPending)

        model.panelDidHide()

        XCTAssertFalse(model.fileScanIsPending)
        await awaitFileCompletions(model, atLeast: 1)
        // The walk itself observed the cancellation probe, not just the
        // session flag flipping on the model.
        let deadline = Date().addingTimeInterval(5)
        while !sawCancel.raised, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(sawCancel.raised, "walk never observed cancellation")
    }

    @MainActor
    func testHideDuringFileDebounceCancelsAndResumesOnce() async throws {
        let model = makeModel(items: [])
        let searcherCalls = IntLog()
        model.fileSearcher = { _, _, emit in
            searcherCalls.append(1)
            emit([Self.fileItem("resumed.txt")])
        }
        model.query = "find x"
        XCTAssertTrue(model.fileScanIsPending)
        XCTAssertEqual(model.fileRunsStarted, 0)

        model.panelDidHide()

        XCTAssertFalse(model.fileScanIsPending)
        try await Task.sleep(nanoseconds: PanelModel.fileSearchDebounceNanoseconds * 2)
        XCTAssertEqual(model.fileRunsStarted, 0)
        XCTAssertTrue(searcherCalls.snapshot.isEmpty, "the canceled walk must not execute")

        model.reset(clearQuery: false)

        // Cancellation settles the first session; the resumed scan adds
        // the second completion without duplicating the backend call.
        await awaitFileCompletions(model, atLeast: 2)
        XCTAssertEqual(model.fileRunsStarted, 1)
        XCTAssertEqual(searcherCalls.snapshot, [1])
        XCTAssertEqual(model.results.map(\.title), ["resumed.txt"])
    }

    /// A debounced filter run is work for the visible list — dismissal
    /// cancels it before it ever reaches the runner.
    func testPanelDidHideCancelsPendingFilterRun() async throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { return { items: [{ title: "x" }] }; }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"

        // Still inside the debounce — the run is scheduled, not started.
        XCTAssertTrue(model.filterRunIsPending)
        XCTAssertEqual(model.filterRunsStarted, 0)
        model.panelDidHide()
        XCTAssertFalse(model.filterRunIsPending)

        // Derived from the production debounce so a tuning change can't
        // silently shrink this back inside the window.
        try await Task.sleep(nanoseconds: PanelModel.filterDebounceNanoseconds * 2)
        XCTAssertEqual(model.filterRunsStarted, 0)
    }

    @MainActor
    func testReshowWithKeptQueryRestartsCanceledFilter() async throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { return { items: [{ title: "resumed" }] }; }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"
        model.panelDidHide()
        XCTAssertEqual(model.filterRunsStarted, 0)
        // A repeated dismissal must not forget the earlier cancellation.
        model.panelDidHide()

        model.reset(clearQuery: false)

        await awaitResults(model) { $0.first?.title == "resumed" }
        XCTAssertEqual(model.query, "jf x")
        XCTAssertEqual(model.filterRunsStarted, 1)
    }

    @MainActor
    func testReshowWithKeptQueryRetainsCompletedFilterResults() async throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { return { items: [{ title: "finished" }] }; }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"
        await awaitCompletions(model, atLeast: 1)
        XCTAssertFalse(model.filterRunIsPending)
        let finishedRows = model.results

        model.panelDidHide()
        model.reset(clearQuery: false)

        XCTAssertEqual(model.results, finishedRows, "completed rows must not flash empty")
        XCTAssertFalse(model.filterRunIsPending)
        try await Task.sleep(nanoseconds: PanelModel.filterDebounceNanoseconds * 2)
        XCTAssertEqual(model.filterRunsStarted, 1)
        XCTAssertEqual(model.results, finishedRows)
    }

    @MainActor
    func testReshowWithKeptQueryRetainsCompletedFileResults() async throws {
        withShortFileDebounce()
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("finished.txt")]) }
        model.query = "find notes"
        await awaitFileCompletions(model, atLeast: 1)
        let finishedRows = model.results

        model.panelDidHide()
        model.reset(clearQuery: false)

        XCTAssertEqual(model.results, finishedRows, "completed rows must not flash empty")
        XCTAssertFalse(model.fileScanIsPending)
        model.entryRulesDidChange()
        XCTAssertEqual(model.results, finishedRows, "the raw snapshot must survive hiding")
        // A catalog refresh after reopening still isn't a reason to walk
        // the identical completed file query again.
        model.refreshResults()
        try await Task.sleep(nanoseconds: PanelModel.fileSearchDebounceNanoseconds * 2)
        XCTAssertEqual(model.fileRunsStarted, 1)
        XCTAssertEqual(model.results, finishedRows)
    }

    @MainActor
    func testReshowWithKeptQueryRestartsFileScanAndDropsOldBatch() async throws {
        withShortFileDebounce()
        let model = makeModel(items: [])
        let firstStarted = DrainFlag()
        let staleBatchDrained = DrainFlag()
        let releaseOldScan = DispatchSemaphore(value: 0)
        defer { releaseOldScan.signal() }
        model.fileSearcher = { _, _, emit in
            if !firstStarted.raised {
                firstStarted.raise()
                emit([Self.fileItem("partial.txt")])
                guard releaseOldScan.wait(timeout: .now() + 10) == .success else {
                    return XCTFail("hidden scan was never released")
                }
                emit([Self.fileItem("stale.txt")])
                DispatchQueue.main.async { staleBatchDrained.raise() }
            } else {
                emit([Self.fileItem("resumed.txt")])
            }
        }
        model.query = "find notes"
        await awaitResults(model) { $0.first?.title == "partial.txt" }
        model.panelDidHide()

        model.reset(clearQuery: false)

        await awaitResults(model) { $0.first?.title == "resumed.txt" }
        XCTAssertEqual(model.query, "find notes")
        XCTAssertEqual(model.fileRunsStarted, 2)
        releaseOldScan.signal()
        await awaitCondition { staleBatchDrained.raised }
        XCTAssertEqual(model.results.map(\.title), ["resumed.txt"])
    }

    func testReshowRefreshesTopHitsWhenQueryIsAlreadyEmpty() {
        let alpha = Self.appItem(id: "app:alpha", title: "Alpha")
        let amber = Self.appItem(id: "app:amber", title: "Amber")
        let model = makeModel(items: [alpha, amber])
        XCTAssertTrue(model.results.isEmpty)
        model.searchModel?.recordSelection(alpha)

        model.reset(clearQuery: true)

        XCTAssertEqual(model.results.map(\.id), [alpha.id])
        model.searchModel?.recordSelection(amber)
        model.searchModel?.recordSelection(amber)
        model.reset(clearQuery: false)
        XCTAssertEqual(model.results.map(\.id), [amber.id, alpha.id])
    }

    /// A run already inside the runner when the panel hides is past the
    /// debounce-cancel window — its late completion must hit the
    /// generation stale-drop instead of landing rows on the hidden list.
    func testPanelDidHideDropsInflightFilterRun() async throws {
        // The bounded busy-spin keeps the run in flight far longer than
        // the observe-then-hide hop takes even on a loaded CI main actor,
        // so hide provably lands first — rows arriving before it would be
        // legitimate, not dropped.
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() {
                const t = Date.now();
                while (Date.now() - t < 2000) {}
                return { items: [{ title: "x" }] };
            }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.commandRunner = CommandRunner()
        model.query = "jf x"

        await awaitStarts(model, atLeast: 1)
        model.panelDidHide()

        // The completion still ticks — dropped runs count — but the
        // bumped generation keeps its rows off the hidden list.
        await awaitCompletions(model, atLeast: 1)
        XCTAssertTrue(model.results.isEmpty)
    }

    /// A scan already handed to the detached window is off `fileSession`
    /// when the panel hides — dismissal must not kill it.
    func testPanelDidHideKeepsDetachedSessionAlive() async throws {
        let model = makeModel(items: [])
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the searcher blocked
        model.fileSearcher = { _, _, emit in
            gate.wait()
            emit([Self.fileItem("late.txt")])
        }
        var detached: FileSearchSession?
        model.onDetachFileSearch = { detached = $0 }
        model.query = "find x"
        await awaitFileStarts(model, atLeast: 1)

        model.submit() // detaches the pending scan
        model.panelDidHide()

        let session = try XCTUnwrap(detached)
        XCTAssertTrue(session.isPending)
        gate.signal()
        let deadline = Date().addingTimeInterval(5)
        while session.isPending, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(session.items.map(\.title), ["late.txt"])
    }

    /// A settled scan isn't pending — ⏎ picks the row, nothing detaches.
    func testSubmitAfterScanCompletesDoesNotDetach() async throws {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("x.txt")]) }
        var detachFired = false
        model.onDetachFileSearch = { _ in detachFired = true }
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.query = "find x"
        await awaitFileCompletions(model, atLeast: 1)
        model.submit()
        XCTAssertFalse(detachFired)
        XCTAssertEqual(submitted?.title, "x.txt")
    }

    /// ⌘⏎ on a file row reveals it in Finder rather than opening — the
    /// performer receives a swapped `.revealInFinder` action.
    func testCommandModifierRevealsFileRow() {
        let url = URL(fileURLWithPath: "/tmp/notes.txt")
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "file:/tmp/notes.txt", title: "notes.txt", subtitle: "/tmp",
            icon: .fileURL(url), action: .openFile(url))])
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(url))
    }

    /// The same ⌘⏎ reveal applies to app rows.
    func testCommandModifierRevealsAppRow() {
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        let model = makeModel(items: [Self.appItem(id: "app:safari", title: "Safari")])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.query = "safari"
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(url))
    }

    /// ⌘⏎ must keep revealing a pasted file even when plain ⏎ also reveals.
    func testCommandModifierKeepsPastedFileOnReveal() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("invoque-\(UUID().uuidString).txt")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "path:/tmp/notes.txt", title: "notes.txt", subtitle: "/tmp",
            icon: .fileURL(url), action: .revealInFinder(url))])
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(url))
    }

    /// ⌘⏎ on a pasted `.app` path must stay reveal — opening a package
    /// launches it, and a pasted bundle must not run on either gesture.
    func testCommandModifierKeepsAppPackageOnReveal() throws {
        let app = FileManager.default.temporaryDirectory
            .appendingPathComponent("Invoque-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: app,
                                                withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: app) }
        let url = URL(fileURLWithPath: app.path)
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "path:\(app.path)", title: app.lastPathComponent, subtitle: "/tmp",
            icon: .fileURL(url), action: .revealInFinder(url))])
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(url))
    }

    /// A pasted executable keeps the reveal too — a +x file runs under
    /// NSWorkspace.open, so ⌘⏎ must not become the launch gesture.
    func testCommandModifierKeepsExecutableOnReveal() throws {
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("invoque-\(UUID().uuidString).sh")
        FileManager.default.createFile(atPath: script.path, contents: Data())
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "path:\(script.path)", title: script.lastPathComponent,
            subtitle: "/tmp", icon: .fileURL(script),
            action: .revealInFinder(script))])
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(script))
    }

    /// ⌘⏎ on a command row reveals the command's directory — the folder
    /// holding its manifest and script — rather than running it.
    func testCommandModifierRevealsCommandRow() throws {
        let command = try makeCommand(name: "demo-cmd")
        let model = makeModel(items: [])
        model.commandLookup = { $0 == "demo-cmd" ? command : nil }
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "cmd:demo-cmd", title: "Demo", subtitle: "",
            icon: .symbol("terminal"), action: .runCommand("demo-cmd", []))])
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(command.directory))
    }

    /// ⌘⏎ on a filter-mode command row reveals its directory instead of
    /// entering filter mode — the same reveal every command row gets.
    func testCommandModifierRevealsFilterCommandRow() throws {
        let command = try makeCommand(name: "demo-filter", mode: "filter")
        let model = makeModel(items: [])
        model.commandLookup = { $0 == "demo-filter" ? command : nil }
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "cmd:demo-filter", title: "Demo Filter", subtitle: "",
            icon: .symbol("terminal"),
            action: .enterFilter(keyword: "jf", commandName: "demo-filter"))])
        model.submit(commandModifier: true)
        XCTAssertEqual(submitted?.action, .revealInFinder(command.directory))
        // Filter mode was not entered — the query did not expand.
        XCTAssertEqual(model.query, "")
    }

    /// ⌘⏎ on an action-command row the lookup can't resolve is a no-op —
    /// the reveal chord must never run what it was asked to inspect.
    func testCommandModifierMissOnActionRowDoesNotRun() {
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "cmd:ghost", title: "Ghost", subtitle: "",
            icon: .symbol("terminal"), action: .runCommand("ghost", []))])
        model.submit(commandModifier: true)
        XCTAssertNil(submitted)
    }

    /// The same miss on a filter row still enters filter mode — the
    /// row's plain action is the fallback, not a dead chord.
    func testCommandModifierEntersFilterWhenLookupMisses() {
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "cmd:ghost", title: "Ghost", subtitle: "",
            icon: .symbol("terminal"),
            action: .enterFilter(keyword: "jf", commandName: "ghost"))])
        model.submit(commandModifier: true)
        XCTAssertNil(submitted)
        XCTAssertEqual(model.query, "jf ")
    }

    /// Plain ⏎ still opens — the reveal swap must not leak into it.
    func testPlainReturnOpensFileRow() {
        let url = URL(fileURLWithPath: "/tmp/notes.txt")
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: "file:/tmp/notes.txt", title: "notes.txt", subtitle: "/tmp",
            icon: .fileURL(url), action: .openFile(url))])
        model.submit()
        XCTAssertEqual(submitted?.action, .openFile(url))
    }

    func testConsequentialSystemActionsRequireCommandReturnConfirmation() {
        for action in [Item.SystemAction.restart, .shutDown, .emptyTrash] {
            let model = makeModel(items: [])
            var submitted: ResultRow?
            model.onSubmit = { submitted = $0 }
            model.showCommandResults([ResultRow(
                id: Item.systemIDPrefix + action.rawValue,
                title: action.rawValue,
                subtitle: "",
                icon: .symbol("exclamationmark.triangle"),
                action: .system(action))])

            model.submit()
            XCTAssertNil(submitted, "\(action) ran without confirmation")
            XCTAssertEqual(model.systemActionConfirmation?.action, action)

            // A habitual double-Return remains neutral.
            model.submit()
            XCTAssertNil(submitted, "\(action) ran on a second plain Return")

            model.submit(commandModifier: true)
            XCTAssertEqual(submitted?.action, .system(action),
                           "\(action) did not run after explicit confirmation")
        }
    }

    func testCommandReturnAloneCannotBypassSystemActionConfirmation() {
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: Item.systemIDPrefix + Item.SystemAction.emptyTrash.rawValue,
            title: "Empty Trash",
            subtitle: "",
            icon: .symbol("trash"),
            action: .system(.emptyTrash))])

        model.submit(commandModifier: true)

        XCTAssertNil(submitted)
        XCTAssertEqual(model.systemActionConfirmation?.action, .emptyTrash)
    }

    func testSafeSystemActionsRemainImmediate() {
        for action in [Item.SystemAction.lockScreen, .sleep] {
            let model = makeModel(items: [])
            var submitted: ResultRow?
            model.onSubmit = { submitted = $0 }
            model.showCommandResults([ResultRow(
                id: Item.systemIDPrefix + action.rawValue,
                title: action.rawValue,
                subtitle: "",
                icon: .symbol("lock"),
                action: .system(action))])

            model.submit()

            XCTAssertNotNil(submitted, "\(action) did not run immediately")
            XCTAssertEqual(submitted?.action, .system(action),
                           "\(action) submitted the wrong action")
        }
    }

    func testSystemActionConfirmationClassificationIsExhaustive() {
        let consequential: [Item.SystemAction] = [.restart, .shutDown, .emptyTrash]

        for action in Item.SystemAction.allCases {
            let expected = consequential.contains(action)
            XCTAssertEqual(action.requiresConfirmation, expected,
                           "\(action) confirmation classification drifted")
            let row = ResultRow(
                id: Item.systemIDPrefix + action.rawValue,
                title: action.rawValue,
                subtitle: "",
                icon: .symbol("gear"),
                action: .system(action))
            let confirmation = SystemActionConfirmation(row: row)
            XCTAssertEqual(confirmation != nil, expected)
            if let confirmation {
                XCTAssertFalse(confirmation.title.isEmpty)
                XCTAssertFalse(confirmation.detail.isEmpty)
                XCTAssertFalse(confirmation.confirmLabel.isEmpty)
            }
        }
    }

    func testConfirmationCardsFreezeSelection() throws {
        let model = makeModel(items: [])
        model.showCommandResults([
            ResultRow(id: "one", title: "One", subtitle: "",
                      icon: .symbol("1.circle"), action: .copyText("one")),
            ResultRow(id: "two", title: "Two", subtitle: "",
                      icon: .symbol("2.circle"), action: .copyText("two")),
        ])
        let grants = makeFreshGrants()
        model.permissionRequest = try makePermissionRequest(grants: grants)

        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 0)

        model.dismissPermissionRequest()
        model.showCommandResults([
            ResultRow(id: Item.systemIDPrefix + "restart", title: "Restart",
                      subtitle: "", icon: .symbol("arrow.clockwise"),
                      action: .system(.restart)),
            ResultRow(id: Item.systemIDPrefix + "sleep", title: "Sleep",
                      subtitle: "", icon: .symbol("moon"),
                      action: .system(.sleep)),
        ])
        model.submit()
        XCTAssertEqual(model.systemActionConfirmation?.action, .restart)

        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 0)
    }

    func testEditingQueryDismissesSystemActionConfirmation() {
        let model = makeModel(items: [])
        model.showCommandResults([ResultRow(
            id: Item.systemIDPrefix + "restart",
            title: "Restart",
            subtitle: "",
            icon: .symbol("arrow.clockwise"),
            action: .system(.restart))])
        model.submit()
        XCTAssertNotNil(model.systemActionConfirmation)

        model.query = "something else"

        XCTAssertNil(model.systemActionConfirmation)
    }

    /// A query edit dismisses a pending consent prompt the same way it
    /// dismisses a system-action card — the prompt belongs to what was typed.
    func testEditingQueryDismissesPermissionRequest() throws {
        let grants = makeFreshGrants()
        let model = makeModel(items: [])
        model.permissionRequest = try makePermissionRequest(grants: grants)

        model.query = "something else"

        XCTAssertNil(model.permissionRequest)
    }

    /// A pending confirmation belongs to the summon that produced it —
    /// the next summon starts clean.
    func testResetClearsPendingSystemActionConfirmationBetweenSummons() {
        let model = makeModel(items: [])
        model.showCommandResults([ResultRow(
            id: Item.systemIDPrefix + "restart",
            title: "Restart", subtitle: "",
            icon: .symbol("arrow.clockwise"),
            action: .system(.restart))])
        model.submit()
        XCTAssertNotNil(model.systemActionConfirmation)

        model.reset(clearQuery: true)

        XCTAssertNil(model.systemActionConfirmation,
                     "a pending confirmation must not greet the next summon")
    }

    /// The card's glyph must mirror the row the user picked — drift (filled
    /// vs outline, a flipped arrow) undermines "this is the action you chose".
    func testConfirmationCardSymbolMirrorsSourceRow() {
        var checked = 0
        for item in SystemSource().items(matching: "") {
            guard case .system(let action) = item.action else { continue }
            let confirmation = SystemActionConfirmation(row: ResultRow(item: item))
            guard action.requiresConfirmation else {
                XCTAssertNil(confirmation,
                             "\(action) must run without a confirmation card")
                continue
            }
            guard case .symbol(let rowSymbol) = item.icon else {
                XCTFail("\(action) row has no symbol for the card to mirror")
                continue
            }
            checked += 1
            XCTAssertEqual(confirmation?.symbolName, rowSymbol,
                           "card glyph drifted from the \(action) row")
        }
        XCTAssertGreaterThan(checked, 0,
                             "empty query returned no confirmation rows — test ran vacuously")
    }

    func testCancellingSystemActionConfirmationRearmsInsteadOfRunning() {
        let model = makeModel(items: [])
        var submitted: ResultRow?
        model.onSubmit = { submitted = $0 }
        model.showCommandResults([ResultRow(
            id: Item.systemIDPrefix + "restart",
            title: "Restart",
            subtitle: "",
            icon: .symbol("arrow.clockwise"),
            action: .system(.restart))])
        model.submit()
        XCTAssertNotNil(model.systemActionConfirmation)

        model.dismissSystemActionConfirmation()
        XCTAssertNil(model.systemActionConfirmation)

        model.submit(commandModifier: true)

        XCTAssertNotNil(model.systemActionConfirmation)
        XCTAssertNil(submitted)
    }

    // MARK: Maker routing

    /// A MakerModel whose LLM is a stub — generation resolves to a clean
    /// draft without touching the network.
    private func makeMaker(responding output: String? = nil) -> MakerModel {
        let client = MakerStubClient()
        client.response = output ?? """
            --- command.json ---
            { "schemaVersion": 1, "name": "gen", "title": "Gen" }
            --- main.js ---
            async function run() { return { title: "done" }; }
            """
        return MakerModel(client: { client },
                          runner: CommandRunner(),
                          writer: CommandWriter(rootURL: commandDirectory),
                          permissionGrants: makeFreshGrants())
    }

    func testMakeKeywordActivatesMaker() {
        let model = makeModel(items: [Self.appItem(id: "app:x", title: "X")])
        model.maker = makeMaker()
        model.query = "make a clipboard formatter"
        XCTAssertEqual(model.makerPrompt, "a clipboard formatter")
        XCTAssertTrue(model.makerIsActive)
        // The maker owns the panel — no search results behind the view.
        XCTAssertTrue(model.results.isEmpty)
    }

    func testMkAliasActivatesMaker() {
        let model = makeModel(items: [])
        model.maker = makeMaker()
        model.query = "mk a thing"
        XCTAssertEqual(model.makerPrompt, "a thing")
        XCTAssertTrue(model.makerIsActive)
    }

    func testBareMakeKeywordStaysSearch() {
        let model = makeModel(items: [Self.appItem(id: "app:maker", title: "Maker")])
        model.maker = makeMaker()
        model.query = "make"
        XCTAssertNil(model.makerPrompt)
        XCTAssertFalse(model.makerIsActive)
        XCTAssertEqual(model.results.map(\.id), ["app:maker"])
    }

    func testUnwiredMakerLeavesQueryAsSearch() {
        // No maker injected — `make x` behaves like an ordinary query.
        let model = makeModel(items: [Self.appItem(id: "app:x", title: "X")])
        model.query = "make x"
        XCTAssertFalse(model.makerIsActive)
    }

    func testSubmitWhileMakerActiveStartsGeneration() async {
        let model = makeModel(items: [])
        let maker = makeMaker()
        model.maker = maker
        model.query = "make something"
        var submitted = false
        model.onSubmit = { _ in submitted = true }
        model.submit()

        // The maker got the prompt instead of a row submission.
        XCTAssertFalse(submitted)
        for _ in 0..<100 {
            if await maker.phase == .readyToSave { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let phase = await maker.phase
        XCTAssertEqual(phase, .readyToSave)
        // Even after the async generation settled, onSubmit must never
        // have fired — the maker owns the submit while it's active.
        XCTAssertFalse(submitted, "submit must route to the maker, not onSubmit")
    }

    func testBackspacingPromptExitsMakerAndRestoresSearch() {
        // Editing back to a bare `make` hands the panel back to search.
        let model = makeModel(items: [Self.appItem(id: "app:maker", title: "Maker")])
        model.maker = makeMaker()
        model.query = "make thing"
        XCTAssertTrue(model.makerIsActive)
        model.query = "make"
        XCTAssertFalse(model.makerIsActive)
        XCTAssertEqual(model.results.map(\.id), ["app:maker"])
    }

    func testGarbageLLMOutputNeverBecomesSavable() async {
        // The unhappy path: output with no manifest/entry blocks must not
        // reach a phase where Save is enabled.
        let model = makeModel(items: [])
        let maker = makeMaker(responding: "sorry, I cannot generate that")
        model.maker = maker
        model.query = "make something"
        model.submit()
        for _ in 0..<100 {
            let phase = await maker.phase
            if phase == .failed || phase == .draft { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let phase = await maker.phase
        // The stub returned unparseable prose — the exact terminal state
        // is .failed, which the negative assertions alone can't pin down
        // (a broken routing would leave .idle and still "pass").
        XCTAssertEqual(phase, .failed)
    }

    // MARK: Result stability

    /// Typing more letters must not reorder rows that still match —
    /// among peers whose fresh rank is equal. Both survivors land
    /// infix-tier with a title-visible hit on "safa", where a fresh
    /// rank would flip them on title length; stability holds the order.
    func testExtendingQueryKeepsStillMatchingRowsInPlace() {
        let model = makeModel(items: [
            Self.appItem(id: "app:degrades", title: "SafxSafay"),
            Self.appItem(id: "app:stable", title: "Xsafa"),
        ])
        model.query = "saf"
        // Prefix hit outranks the infix one.
        XCTAssertEqual(model.results.map(\.id), ["app:degrades", "app:stable"])
        model.query = "safa"
        // Both are now infix hits visible in the title — equal merge
        // keys — so the displayed order holds even though a fresh rank
        // would order the shorter title first.
        XCTAssertEqual(model.results.map(\.id), ["app:degrades", "app:stable"])
    }

    /// The other half of bounded stability: a survivor whose fresh rank
    /// is strictly better promotes past worse peers — "saf"→"safa" drops
    /// "Safxa" to fuzzy while "SafariLong" stays prefix, so the prefix
    /// hit surfaces instead of staying buried. (The reported shape:
    /// "para" had kept "Parallels Desktop" under fuzzy survivors.)
    func testExtensionPromotesBetterTierSurvivor() {
        let model = makeModel(items: [
            Self.appItem(id: "app:degrades", title: "Safxa"),
            Self.appItem(id: "app:stable", title: "SafariLong"),
        ])
        model.query = "saf"
        XCTAssertEqual(model.results.map(\.id), ["app:degrades", "app:stable"])
        model.query = "safa"
        XCTAssertEqual(model.results.map(\.id), ["app:stable", "app:degrades"])
    }

    /// The reported regression end-to-end: typed incrementally, "para"
    /// must surface the sole title-prefix match above fuzzy survivors
    /// inherited from "pa" — positions protect equal ranks, they must
    /// not hold a better match below the fold.
    func testExtensionPromotesPrefixSurvivorPastFuzzyOnes() {
        let model = makeModel(items: [
            Self.appItem(id: "app:pad", title: "Pad"),
            Self.appItem(id: "app:pan", title: "Pan"),
            Self.appItem(id: "app:pandora", title: "Pandora"),
            Self.appItem(id: "app:parallels", title: "Parallels Desktop"),
        ])
        model.query = "pa"
        // All prefix-hit "pa"; shortest titles lead, Parallels last.
        XCTAssertEqual(model.results.map(\.id),
                       ["app:pad", "app:pan", "app:pandora",
                        "app:parallels"])
        model.query = "para"
        // Pad/Pan stop matching; Pandora survives only fuzzily, while
        // Parallels is the prefix hit — it rises to the top.
        XCTAssertEqual(model.results.map(\.id),
                       ["app:parallels", "app:pandora"])
    }

    /// The third merge key: between same-tier survivors, the row whose
    /// title visibly contains the query promotes over one whose match
    /// only lives in the hidden matchText surface.
    func testTitleVisibleHitPromotesOnExtension() {
        let model = makeModel(items: [
            Self.appItem(id: "app:hidden", title: "Safx",
                         matchText: "Safx qsafa"),
            Self.appItem(id: "app:visible", title: "Xsafa"),
        ])
        model.query = "saf"
        // Prefix beats infix: the hidden-surface row leads for now.
        XCTAssertEqual(model.results.map(\.id), ["app:hidden", "app:visible"])
        model.query = "safa"
        // Both land infix-tier ("safa" sits inside "qsafa" and inside
        // "Xsafa") — only Xsafa's *title* shows the query, so it
        // promotes past the hidden hit.
        XCTAssertEqual(model.results.map(\.id), ["app:visible", "app:hidden"])
    }

    /// A pin's lead is part of the promotion key: an unpinned row whose
    /// tier improved may pass unpinned peers, but never a pinned one —
    /// the pin contract outranks a better fresh tier.
    func testPinnedSurvivorHoldsLeadOverPromotedPrefix() {
        let rules = RulesStub()
        rules.pinned = ["app:pandora"]
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:pandora", title: "Pandora"),
            Self.appItem(id: "app:parallels", title: "Parallels Desktop"),
        ], rules: rules)
        model.query = "pa"
        // Pinned band leads; Parallels follows.
        XCTAssertEqual(model.results.map(\.id),
                       ["app:pandora", "app:parallels"])
        model.query = "para"
        // Parallels is the strictly better match (prefix over fuzzy)
        // but Pandora is pinned — the pin keeps the top slot.
        XCTAssertEqual(model.results.map(\.id),
                       ["app:pandora", "app:parallels"])
    }

    /// Non-extension edits re-rank fresh — deletion gets the shorter
    /// query's natural order, not the extended query's leftovers.
    func testShrinkingQueryReranks() {
        let model = makeModel(items: [
            Self.appItem(id: "app:degrades", title: "Safxa"),
            Self.appItem(id: "app:stable", title: "SafariLong"),
        ])
        model.query = "safa"
        XCTAssertEqual(model.results.map(\.id), ["app:stable", "app:degrades"])
        model.query = "saf"
        XCTAssertEqual(model.results.map(\.id), ["app:degrades", "app:stable"])
    }

    /// Rows that stop matching drop out on extension — stability protects
    /// positions, not stale rows.
    func testExtensionDropsNonMatchingRows() {
        let model = makeModel(items: [
            Self.appItem(id: "app:keeper", title: "Safari"),
            Self.appItem(id: "app:gone", title: "SafZ"),
        ])
        model.query = "saf"
        XCTAssertEqual(model.results.map(\.id), ["app:gone", "app:keeper"])
        model.query = "safa"
        // "SafZ" has no second 'a' — it's gone, not merely reordered.
        XCTAssertEqual(model.results.map(\.id), ["app:keeper"])
    }

    /// An extended query keeps the calculator's top slot — a still-matching
    /// survivor must not float above the fresh pinned answer.
    @MainActor
    func testExtensionKeepsCalculatorPinOnTop() async {
        let model = PanelModel()
        let calculator = CalculatorSource(evaluator: { $0 == "1+1" ? "2" : "3" })
        model.calculatorSource = calculator
        calculator.onReload = { [weak model] in model?.refreshResults() }
        model.searchModel = SearchModel(
            sources: [StubSource(stubbed: [
                Self.appItem(id: "app:calc-tool", title: "1+1*2 Helper"),
            ]), calculator],
            frecency: Frecency(defaults: defaults))
        model.query = "1+1"
        await awaitResults(model) { $0.first?.title == "= 2" }
        XCTAssertTrue(model.results.first?.id.hasPrefix("calc:") ?? false)
        model.query = "1+1*2"
        await awaitResults(model) { $0.first?.title == "= 3" }
        XCTAssertTrue(model.results.first?.id.hasPrefix("calc:") ?? false)
        XCTAssertTrue(model.results.contains { $0.id == "app:calc-tool" })
    }

    /// The cap applies to the ranked middle only: a page of survivors
    /// must not slice the pinned web row off the bottom of the merged
    /// list — calculator stays first, web stays last.
    func testPinnedRowsSurviveExtensionAtCap() {
        var items = (0..<60).map {
            Self.appItem(id: "app:\($0)", title: "AB\($0)")
        }
        items.append(Item(id: Item.calculatorIDPrefix + "sum", title: "42",
                          subtitle: "", icon: .symbol("plus"),
                          action: .copyText("42"), matchText: "42"))
        items.append(Item(id: Item.webIDPrefix + "q",
                          title: "Search the web", subtitle: "",
                          icon: .symbol("globe"),
                          action: .openURL(URL(
                            string: "https://example.com")!),
                          matchText: "Search the web"))
        let model = makeModel(items: items)
        model.query = "a"
        XCTAssertEqual(model.results.count, SearchModel.maxResults)
        // "ab" extends "a" and still prefix-matches every "ABn" — all 48
        // displayed rows survive, so the merge is at capacity.
        model.query = "ab"
        XCTAssertEqual(model.results.count, SearchModel.maxResults)
        XCTAssertEqual(model.results.first?.id,
                       Item.calculatorIDPrefix + "sum")
        XCTAssertEqual(model.results.last?.id, Item.webIDPrefix + "q")
    }

    /// File scans get the same stability: rows that still match the grown
    /// text keep their positions *among equal-ranked peers* even when the
    /// fresh scan re-ranks them — here both survivors land infix-tier,
    /// so the stub's flipped emit order must not take.
    func testFileResultsStabilizeOnExtension() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        model.fileSearcher = { text, _, emit in
            // The stub re-ranks per query — under a plain re-sort the
            // shorter name would lead the second pass.
            if text == "saf" {
                emit([Self.fileItem("safxsafay.txt"), Self.fileItem("xsafa.txt")])
            } else {
                emit([Self.fileItem("xsafa.txt"), Self.fileItem("safxsafay.txt")])
            }
        }
        model.query = "find saf"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["safxsafay.txt", "xsafa.txt"])
        model.query = "find safa"
        await awaitFileCompletions(model, atLeast: 2)
        // Both are equal-keyed infix hits now — the order holds.
        XCTAssertEqual(model.results.map(\.title), ["safxsafay.txt", "xsafa.txt"])
    }

    /// The promotion half for scans: a survivor whose match tightened to
    /// a strictly better tier rises past peers that only still match —
    /// the file-mode twin of the "para"/"Parallels Desktop" burial.
    func testFileSurvivorPromotesOnExtension() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        model.fileSearcher = { text, _, emit in
            if text == "saf" {
                emit([Self.fileItem("safxa.txt"), Self.fileItem("safarilong.txt")])
            } else {
                emit([Self.fileItem("safarilong.txt"), Self.fileItem("safxa.txt")])
            }
        }
        model.query = "find saf"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["safxa.txt", "safarilong.txt"])
        model.query = "find safa"
        await awaitFileCompletions(model, atLeast: 2)
        // "safxa.txt" degrades to fuzzy while "safarilong.txt" stays a
        // prefix hit — the better rank surfaces over the kept slot.
        XCTAssertEqual(model.results.map(\.title), ["safarilong.txt", "safxa.txt"])
    }

    /// A row that first appears on the extended completion — a streamed
    /// hit or a refreshed source — joins *below* equal-ranked survivors,
    /// even when the fresh pass emitted it first.
    func testFileNewcomerJoinsBelowEqualRankedSurvivors() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        model.fileSearcher = { text, _, emit in
            if text == "saf" {
                emit([Self.fileItem("safxa.txt")])
            } else {
                emit([Self.fileItem("safbat.txt"), Self.fileItem("safxa.txt")])
            }
        }
        model.query = "find saf"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["safxa.txt"])
        model.query = "find safa"
        await awaitFileCompletions(model, atLeast: 2)
        // "safbat.txt" fuzzy-matches "safa" just like the survivor —
        // equal keys, so the survivor's slot leads and it appends.
        XCTAssertEqual(model.results.map(\.title),
                       ["safxa.txt", "safbat.txt"])
    }

    /// ...but a newcomer with a strictly better tier promotes past the
    /// survivors — joining below only ever protected equal ranks.
    func testFileNewcomerWithBetterTierPromotes() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        model.fileSearcher = { text, _, emit in
            if text == "saf" {
                emit([Self.fileItem("safxa.txt")])
            } else {
                emit([Self.fileItem("safarilong.txt"), Self.fileItem("safxa.txt")])
            }
        }
        model.query = "find saf"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["safxa.txt"])
        model.query = "find safa"
        await awaitFileCompletions(model, atLeast: 2)
        // The newcomer is a prefix hit against a fuzzy survivor — it
        // takes the top slot rather than appending unseen.
        XCTAssertEqual(model.results.map(\.title),
                       ["safarilong.txt", "safxa.txt"])
    }

    /// A survivor whose fresh copy renamed its match surface can't keep
    /// its slot on the stale one — the keep-check and the merge key both
    /// read the surface that would actually display.
    func testFileSurvivorMatchesOnFreshSurface() async throws {
        let model = makeModel(items: [])
        withShortFileDebounce()
        let renamed = Item(id: Self.fileItem("safa-first.txt").id,
                           title: "safa-first.txt", subtitle: "/tmp",
                           icon: .fileURL(URL(fileURLWithPath:
                                              "/tmp/safa-first.txt")),
                           action: .openFile(URL(fileURLWithPath:
                                                 "/tmp/safa-first.txt")),
                           matchText: "renamed.txt")
        model.fileSearcher = { text, _, emit in
            if text == "saf" {
                emit([Self.fileItem("safa-first.txt")])
            } else {
                // Same id, renamed surface — "safa" no longer hits it.
                emit([renamed, Self.fileItem("safa-second.txt")])
            }
        }
        model.query = "find saf"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["safa-first.txt"])
        model.query = "find safa"
        await awaitFileCompletions(model, atLeast: 2)
        // The stale surface would have kept "safa-first.txt" promoted on
        // a phantom prefix; on its real surface it sinks below the hit.
        XCTAssertEqual(model.results.map(\.title),
                       ["safa-second.txt", "safa-first.txt"])
    }

    /// A mode change can't leak the last search's stability anchor — rows
    /// from a file session must not head a later normal search's list.
    func testFileToSearchTransitionReranks() async throws {
        let model = makeModel(items: [
            Self.appItem(id: "app:notes-app", title: "Notes"),
            Self.appItem(id: "app:nope", title: "Nope"),
        ])
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "find notes"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["notes.txt"])
        // "notes" is not an extension of the file text session — a normal
        // search ranks fresh.
        model.query = "notes"
        XCTAssertEqual(model.results.map(\.id), ["app:notes-app"])
    }

    // MARK: Pin & block

    /// A mutable pin/block backing standing in for the `Preferences`
    /// closures — the toggles write into plain sets the test can inspect,
    /// and fire `changed` the way `Preferences.entryRulesChanged` does:
    /// the notification, not the toggle, is what re-lists the panel.
    private final class RulesStub {
        var pinned = Set<String>()
        var blocked = Set<String>()
        var changed: (() -> Void)?
        var entryRules: EntryRules {
            EntryRules(
                isPinned: { [self] in pinned.contains($0) },
                isBlocked: { [self] in blocked.contains($0) },
                togglePin: { [self] id, _ in
                    defer { changed?() }
                    if pinned.contains(id) { pinned.remove(id); return false }
                    blocked.remove(id)
                    pinned.insert(id)
                    return true
                },
                toggleBlock: { [self] id, _ in
                    defer { changed?() }
                    if blocked.contains(id) { blocked.remove(id); return false }
                    pinned.remove(id)
                    blocked.insert(id)
                    return true
                })
        }
    }

    /// A model whose panel and search layers share one rules facade —
    /// the production wiring, minus Preferences: toggles notify through
    /// `changed`, exactly like `entryRulesChanged` → `entryRulesDidChange`.
    private func makeManagedModel(items: [Item], rules: RulesStub) -> PanelModel {
        let model = PanelModel()
        model.searchModel = SearchModel(
            sources: [StubSource(stubbed: items)],
            frecency: Frecency(defaults: defaults),
            entryRules: rules.entryRules)
        model.entryRules = rules.entryRules
        rules.changed = { [weak model] in model?.entryRulesDidChange() }
        return model
    }

    /// Pinning the selection boosts it above a strictly better match and
    /// reports the change as HUD text.
    func testTogglePinBoostsSelection() {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:winner", title: "Safari"),
            Self.appItem(id: "app:loser", title: "SanFran"),
        ], rules: rules)
        model.query = "saf"
        XCTAssertEqual(model.results.map(\.id), ["app:winner", "app:loser"])
        model.moveSelection(by: 1)
        XCTAssertEqual(model.togglePin(), "Pinned SanFran")
        XCTAssertTrue(rules.pinned.contains("app:loser"))
        XCTAssertEqual(model.results.map(\.id), ["app:loser", "app:winner"])
        XCTAssertTrue(model.isPinned(model.results[0]))
    }

    /// A second toggle reverses the first — and the row drops back to
    /// its ranked slot on the same refresh.
    func testTogglePinTwiceUnpins() {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:winner", title: "Safari"),
            Self.appItem(id: "app:loser", title: "SanFran"),
        ], rules: rules)
        model.query = "saf"
        model.togglePin(on: model.results[1])
        XCTAssertEqual(model.togglePin(on: model.results[0]), "Unpinned SanFran")
        XCTAssertTrue(rules.pinned.isEmpty)
        XCTAssertEqual(model.results.map(\.id), ["app:winner", "app:loser"])
    }

    /// Blocking the selection removes the row on the spot and reports it.
    func testToggleBlockRemovesRow() {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:winner", title: "Safari"),
            Self.appItem(id: "app:loser", title: "SanFran"),
        ], rules: rules)
        model.query = "saf"
        XCTAssertEqual(model.toggleBlock(on: model.results[0]),
                       "Blocked Safari")
        XCTAssertTrue(rules.blocked.contains("app:winner"))
        XCTAssertEqual(model.results.map(\.id), ["app:loser"])
    }

    /// Functional rows (`web:`/`calc:`/`path:`) and ephemeral `filter:`
    /// rows aren't entries — no affordance, no toggle.
    func testToggleOnNonManageableRowIsNil() throws {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:safari", title: "Safari"),
            Item(id: "web:saf", title: "Search the web", subtitle: "",
                 icon: .symbol("globe"),
                 action: .openURL(URL(string: "https://example.com")!),
                 matchText: "web"),
        ], rules: rules)
        model.query = "saf"
        let web = try XCTUnwrap(model.results.last)
        XCTAssertEqual(web.id, "web:saf")
        XCTAssertFalse(model.canManage(web))
        XCTAssertNil(model.togglePin(on: web))
        XCTAssertNil(model.toggleBlock(on: web))
        XCTAssertTrue(model.canManage(model.results[0]))
    }

    /// No selection — empty results — means the chords no-op silently.
    func testToggleWithNoSelectionIsNil() {
        let rules = RulesStub()
        let model = makeManagedModel(items: [], rules: rules)
        XCTAssertNil(model.togglePin())
        XCTAssertNil(model.toggleBlock())
    }

    /// The consent card owns the panel: pin/block chords can't act on
    /// the list sitting underneath it.
    func testToggleDuringPermissionRequestIsNil() throws {
        let grants = makeFreshGrants()
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:safari", title: "Safari"),
        ], rules: rules)
        model.query = "safari"
        model.permissionRequest = try makePermissionRequest(grants: grants)
        XCTAssertNil(model.togglePin())
        XCTAssertNil(model.toggleBlock())
        XCTAssertTrue(rules.pinned.isEmpty)
        XCTAssertTrue(rules.blocked.isEmpty)
    }

    /// Block beats pin through the wired path — the stub allows the
    /// overlap a hand-edited defaults file could hold, and "never show"
    /// must win at the panel, not just inside `SearchModel`.
    func testBlockBeatsPin() {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:notes", title: "Notes"),
        ], rules: rules)
        rules.pinned = ["app:notes"]
        rules.blocked = ["app:notes"]
        model.query = "not"
        XCTAssertTrue(model.results.isEmpty)
    }

    /// Extending the query keeps displayed order inside the pin band too:
    /// at "safi" both pins degrade to equal-keyed fuzzy hits, so neither
    /// promotes — the merge holds their slots even where a fresh rank
    /// would weigh them differently.
    func testPinnedSurvivorsKeepOrderOnExtension() {
        let rules = RulesStub()
        rules.pinned = ["app:long", "app:short"]
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:long", title: "Safari Tool"),
            Self.appItem(id: "app:short", title: "Safxafi"),
        ], rules: rules)
        model.query = "saf"
        // Both pinned: "Safxafi" (7-char prefix) outranks "Safari Tool"
        // (11-char prefix) — band order [short, long].
        XCTAssertEqual(model.results.map(\.id), ["app:short", "app:long"])
        model.query = "safi"
        // Fresh rank would now put the still-prefix "Safari Tool" over
        // the now-fuzzy "Safxafi" — stability must hold the swap back.
        XCTAssertEqual(model.results.map(\.id), ["app:short", "app:long"])
    }

    /// The Settings-list path: an outside change plus `entryRulesDidChange`
    /// (what `Preferences.entryRulesChanged` fires) re-lists the open query.
    func testExternalBlockRefreshesOpenResults() {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:winner", title: "Safari"),
            Self.appItem(id: "app:loser", title: "SanFran"),
        ], rules: rules)
        model.query = "saf"
        rules.blocked = ["app:winner"]
        model.entryRulesDidChange()
        XCTAssertEqual(model.results.map(\.id), ["app:loser"])
    }

    /// File mode: a blocked scan hit vanishes from the displayed list
    /// without a second disk walk — the cached raw rows reshape.
    func testFileModeBlockRemovesRowWithoutRescan() async throws {
        let rules = RulesStub()
        let model = makeManagedModel(items: [], rules: rules)
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("keep.txt"), Self.fileItem("drop.txt")])
        }
        model.query = "find txt"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["keep.txt", "drop.txt"])
        let starts = model.fileRunsStarted

        let dropped = model.results[1]
        XCTAssertEqual(model.toggleBlock(on: dropped), "Blocked drop.txt")
        XCTAssertEqual(model.results.map(\.title), ["keep.txt"])
        // The rescan-free reshape: no new scan ran for the same session.
        XCTAssertEqual(model.fileRunsStarted, starts)
    }

    func testFileModeFolderBlockReshapesCachedDescendants() async {
        let rules = RulesStub()
        let model = makeManagedModel(items: [], rules: rules)
        withShortFileDebounce()
        let folder = Self.fileItem("draft")
        let child = Self.fileItem("draft/\u{301}one.txt")
        let nested = Self.fileItem("draft/two/three.txt")
        let sibling = Self.fileItem("drafts/other.txt")
        model.fileSearcher = { _, _, emit in emit([folder, child, nested, sibling]) }
        model.query = "find draft"
        await awaitFileCompletions(model, atLeast: 1)
        let starts = model.fileRunsStarted

        rules.pinned = [nested.id]
        rules.blocked = [folder.id]
        model.entryRulesDidChange()
        XCTAssertEqual(model.results.map(\.id), [sibling.id])

        rules.blocked = []
        model.entryRulesDidChange()
        XCTAssertEqual(model.results.map(\.id), [nested.id, folder.id, child.id, sibling.id])
        XCTAssertEqual(model.fileRunsStarted, starts)
    }

    /// Pinning a file row moves it to the top of the scan list — the
    /// file-mode twin of the ranked pin band.
    func testFileModePinLeads() async throws {
        let rules = RulesStub()
        let model = makeManagedModel(items: [], rules: rules)
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("alpha.txt"), Self.fileItem("beta.txt")])
        }
        model.query = "find txt"
        await awaitFileCompletions(model, atLeast: 1)
        XCTAssertEqual(model.results.map(\.title), ["alpha.txt", "beta.txt"])

        XCTAssertEqual(model.togglePin(on: model.results[1]), "Pinned beta.txt")
        XCTAssertEqual(model.results.map(\.title), ["beta.txt", "alpha.txt"])
        XCTAssertTrue(model.isPinned(model.results[0]))
    }

    /// A rules change while a file session is open reshapes the cached
    /// rows — the same-session rescan `scheduleFileSearch` refuses is
    /// exactly what this path covers.
    func testFileModeExternalRulesChangeReshapes() async throws {
        let rules = RulesStub()
        let model = makeManagedModel(items: [], rules: rules)
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in
            emit([Self.fileItem("alpha.txt"), Self.fileItem("beta.txt")])
        }
        model.query = "find txt"
        await awaitFileCompletions(model, atLeast: 1)
        let starts = model.fileRunsStarted

        rules.blocked = [Self.fileItem("alpha.txt").id]
        model.entryRulesDidChange()
        XCTAssertEqual(model.results.map(\.title), ["beta.txt"])
        XCTAssertEqual(model.fileRunsStarted, starts)
    }

    /// Leaving file mode drops the cached raw rows with the session —
    /// a stale cache must not bleed into the next `find`.
    func testFileModeExitClearsShapedState() async throws {
        let rules = RulesStub()
        let model = makeManagedModel(items: [
            Self.appItem(id: "app:notes", title: "Notes"),
        ], rules: rules)
        withShortFileDebounce()
        model.fileSearcher = { _, _, emit in emit([Self.fileItem("notes.txt")]) }
        model.query = "find notes"
        await awaitFileCompletions(model, atLeast: 1)
        model.query = "notes"
        XCTAssertEqual(model.results.map(\.id), ["app:notes"])
    }

    // MARK: Copy chord (⌘C)

    /// The ⌘C payload follows the action class: paths for file/app rows,
    /// the address for URL rows, the row's own payload for copy rows,
    /// the title for everything else.
    func testCopyPayloadByActionClass() {
        let fileURL = URL(fileURLWithPath: "/tmp/notes.txt")
        let webURL = URL(string: "https://example.com")!
        func row(_ action: Item.Action, title: String = "Row") -> ResultRow {
            ResultRow(id: "x", title: title, subtitle: "", icon: .symbol("s"),
                      action: action)
        }
        XCTAssertEqual(PanelModel.copyPayload(for: row(.openApp(URL(fileURLWithPath: "/Applications/Safari.app")))),
                       "/Applications/Safari.app")
        XCTAssertEqual(PanelModel.copyPayload(for: row(.openFile(fileURL))),
                       "/tmp/notes.txt")
        XCTAssertEqual(PanelModel.copyPayload(for: row(.revealInFinder(fileURL))),
                       "/tmp/notes.txt")
        XCTAssertEqual(PanelModel.copyPayload(for: row(.openURL(webURL))),
                       "https://example.com")
        XCTAssertEqual(PanelModel.copyPayload(for: row(.copyText("4"), title: "= 4")),
                       "4")
        XCTAssertEqual(PanelModel.copyPayload(for: row(.system(.sleep), title: "Sleep")),
                       "Sleep")
        XCTAssertEqual(PanelModel.copyPayload(for: row(.runCommand("fmt", []), title: "Format")),
                       "Format")
        XCTAssertEqual(PanelModel.copyPayload(
            for: row(.enterFilter(keyword: "jf", commandName: "jf"), title: "JF")),
                       "JF")
    }

    /// ⌘C copies the selected row — and nothing when no row is selected.
    func testCopySelectedRowPayloadFollowsSelection() {
        let model = makeModel(items: [
            Self.appItem(id: "app:safari", title: "Safari"),
        ])
        model.query = "safari"
        XCTAssertEqual(model.copySelectedRowPayload(), "/Applications/Safari.app")

        model.query = "zzz"
        XCTAssertNil(model.copySelectedRowPayload())
    }

    // MARK: Query history recall

    /// ↑ on an empty list steps back through recently submitted queries —
    /// Alfred's muscle memory. The rail is exhausted at the oldest entry.
    func testRecallStepsBackThroughHistoryOnEmptyResults() {
        let history = QueryHistory(defaults: defaults)
        history.record("alpha")
        history.record("beta")
        let model = makeModel(items: [])
        model.queryHistory = history
        XCTAssertTrue(model.results.isEmpty)

        model.moveSelection(by: -1)
        XCTAssertEqual(model.query, "beta")
        model.moveSelection(by: -1)
        XCTAssertEqual(model.query, "alpha")
        // Oldest entry: further ↑ recalls nothing and changes nothing.
        model.moveSelection(by: -1)
        XCTAssertEqual(model.query, "alpha")
    }

    /// ↑ at the top row (selection 0) recalls; ↑ mid-list still moves the
    /// selection.
    func testRecallFiresAtTopRowNotMidList() {
        let history = QueryHistory(defaults: defaults)
        history.record("beta")
        let model = makeModel(items: [
            Self.appItem(id: "app:beacon", title: "Beacon"),
            Self.appItem(id: "app:bedlam", title: "Bedlam"),
        ])
        model.queryHistory = history
        model.query = "be"
        XCTAssertEqual(model.results.count, 2)

        // Mid-list ↑ moves the selection, query untouched.
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 1)
        model.moveSelection(by: -1)
        XCTAssertEqual(model.selection, 0)
        XCTAssertEqual(model.query, "be")

        // Top-row ↑ recalls.
        model.moveSelection(by: -1)
        XCTAssertEqual(model.query, "beta")
    }

    /// ↓ at the last row while recalling steps forward, and forward past
    /// the newest entry restores the pre-recall query.
    func testRecallForwardRestoresLiveQuery() {
        let history = QueryHistory(defaults: defaults)
        history.record("alpha")
        history.record("beta")
        let model = makeModel(items: [
            Self.appItem(id: "app:beacon", title: "Beacon"),
        ])
        model.queryHistory = history
        model.query = "be"

        model.moveSelection(by: -1)   // → "beta"
        model.moveSelection(by: -1)   // → "alpha"
        XCTAssertEqual(model.query, "alpha")

        // "alpha" has no results, so ↓ lands on the empty-list guard —
        // stepping forward is a recall hook there too (delta > 0 on an
        // empty list does nothing, matching the pre-recall behavior).
        model.moveSelection(by: 1)
        XCTAssertEqual(model.query, "beta")

        // "beta" matches nothing either; forward again restores the live
        // query and its row.
        model.moveSelection(by: 1)
        XCTAssertEqual(model.query, "be")
        XCTAssertEqual(model.selectedRow?.id, "app:beacon")
    }

    /// Any user edit leaves recall mode — ↓ at the last row wraps again
    /// instead of stepping forward through history.
    func testTypingExitsRecall() {
        let history = QueryHistory(defaults: defaults)
        history.record("beta")
        let model = makeModel(items: [
            Self.appItem(id: "app:beacon", title: "Beacon"),
            Self.appItem(id: "app:bedlam", title: "Bedlam"),
        ])
        model.queryHistory = history
        model.query = "be"
        model.moveSelection(by: -1)
        XCTAssertEqual(model.query, "beta")

        // The user edits the recalled query — a normal didSet write.
        model.query = "bed"
        XCTAssertEqual(model.results.map(\.id), ["app:bedlam"])
        model.moveSelection(by: 1)   // last row, not recalling → wrap
        XCTAssertEqual(model.selection, 0)
        // Forward recall is dead: the query stays as typed, not restored.
        XCTAssertEqual(model.query, "bed")
    }

    /// Unwired or empty history keeps the old behavior exactly: ↑ at the
    /// top row wraps, ↑ on an empty list does nothing.
    func testUnwiredHistoryKeepsWrapBehavior() {
        let model = makeModel(items: [
            Self.appItem(id: "app:beacon", title: "Beacon"),
            Self.appItem(id: "app:bedlam", title: "Bedlam"),
        ])
        model.query = "be"
        model.moveSelection(by: -1)
        XCTAssertEqual(model.selection, 1)   // wrapped to the bottom

        let empty = makeModel(items: [])
        empty.queryHistory = QueryHistory(defaults: defaults)
        empty.moveSelection(by: -1)
        XCTAssertEqual(empty.query, "")
    }

    /// A fresh summon must not resume a stale recall depth — even with
    /// the query kept ("keep query on re-show").
    func testResetExitsRecall() {
        let history = QueryHistory(defaults: defaults)
        history.record("beta")
        let model = makeModel(items: [
            Self.appItem(id: "app:beacon", title: "Beacon"),
            Self.appItem(id: "app:bedlam", title: "Bedlam"),
        ])
        model.queryHistory = history
        model.query = "be"
        model.moveSelection(by: -1)
        XCTAssertEqual(model.query, "beta")

        model.reset(clearQuery: false)
        // No forward recall is live anymore — ↓ at the last row wraps.
        XCTAssertEqual(model.query, "beta")
        model.moveSelection(by: 1)
        XCTAssertEqual(model.query, "beta")
    }

    /// Submitting a recalled query ends the recall — `record` reorders
    /// `entries`, so a stale `recallDepth` would index the wrong slot.
    func testSubmitEndsRecall() {
        let history = QueryHistory(defaults: defaults)
        history.record("alpha")
        history.record("beta")
        let model = makeModel(items: [])
        model.queryHistory = history
        model.moveSelection(by: -1)   // → "beta"
        model.moveSelection(by: -1)   // → "alpha"
        model.recordSubmittedQuery()  // reorders entries; recall must end
        model.moveSelection(by: 1)    // not recalling: no-op on empty
        model.moveSelection(by: 1)
        XCTAssertEqual(model.query, "alpha")
    }

    /// A submitted query records; a blank one never does.
    func testRecordSubmittedQuery() {
        let history = QueryHistory(defaults: defaults)
        let model = makeModel(items: [
            Self.appItem(id: "app:safari", title: "Safari"),
        ])
        model.queryHistory = history
        model.query = "safari"
        model.recordSubmittedQuery()
        model.recordSubmittedQuery()   // consecutive repeat is a no-op
        XCTAssertEqual(history.entries, ["safari"])

        model.query = "   "
        model.recordSubmittedQuery()
        XCTAssertEqual(history.entries, ["safari"])
    }

    // MARK: Title highlight query

    /// Normal mode highlights the trimmed live query; blank highlights
    /// nothing.
    func testHighlightQueryIsTrimmedLiveQuery() {
        let model = makeModel(items: [])
        XCTAssertEqual(model.highlightQuery, nil)
        model.query = "  safari "
        XCTAssertEqual(model.highlightQuery, "safari")
    }

    /// File mode highlights the scan text, not the keyword or the whole
    /// query — the rows match against the text alone.
    func testHighlightQueryInFileModeIsScanText() {
        let model = makeModel(items: [])
        model.fileSearcher = { _, _, _ in }
        model.query = "find notes"
        XCTAssertEqual(model.highlightQuery, "notes")
        model.query = "f  "
        XCTAssertEqual(model.highlightQuery, nil)
    }

    /// Filter mode: rows come from the command, not the matcher — no
    /// query-to-title matching to emphasize.
    func testHighlightQueryInFilterModeIsNil() throws {
        let command = try writeFilterCommand(keyword: "jf", source: """
            async function run() { return { items: [] }; }
            """)
        let model = makeModel(items: [])
        model.filterLookup = { $0 == "jf" ? command : nil }
        model.query = "jf x"
        XCTAssertEqual(model.highlightQuery, nil)
    }

    // MARK: Helpers

    /// Lock-guarded one-way flag for cross-thread signals observed from
    /// `async` tests — `DispatchSemaphore.wait` is unavailable there.
    private final class DrainFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func raise() { lock.withLock { flag = true } }
        var raised: Bool { lock.withLock { flag } }
    }

    /// A thread-safe `Int` log — `$selection` sinks fire on whichever
    /// thread assigns, so a plain array would race with the asserting
    /// test thread (Thread Sanitizer would flag it).
    private final class IntLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func append(_ value: Int) { lock.withLock { values.append(value) } }
        var snapshot: [Int] { lock.withLock { values } }
    }

    private final class MakerStubClient: LLMClientServing, @unchecked Sendable {
        var model = "stub"
        // Written before the model's task is created and read inside it —
        // task-creation happens-before covers the hop; do not mutate while
        // a generation is in flight.
        var response = ""
        func complete(messages: [LLMMessage]) async throws -> String { response }
    }

    private final class StubSource: ItemSource {
        var stubbed: [Item]
        init(stubbed: [Item]) { self.stubbed = stubbed }
        func items(matching query: String) -> [Item] { stubbed }
    }
}
