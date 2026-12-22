import Foundation
import Testing
import EfbyGitDeskDomain
import EfbyGitDeskApplication
import EfbyGitDeskInfrastructure
@testable import EfbyGitDeskPresentation

struct ComparisonRefreshTests {
    @Test func unicodeNormalizationIsARealGitChangeWithCorrectAppKitRanges() throws {
        let before = "caf\u{e9}", after = "cafe\u{301}"
        let comparison = FileComparison(before: before, after: after, beforeLabel: "A", afterLabel: "B",
                                        patch: "@@ -1 +1 @@\n-\(before)\n+\(after)\n")
        let layout = DiffLayout(rows: try DiffAlignment.make(comparison))
        #expect(layout.blocks.count == 1 && layout.lineEndingCount == 0)
        #expect(layout.inline.first?.before == [NSRange(location: 3, length: 1)])
        #expect(layout.inline.first?.after == [NSRange(location: 3, length: 2)])
        #expect(layout.rows.first != DiffRow(before: before, after: before, beforeNumber: 1, afterNumber: 1))
    }

    @Test func honorsGitLocationsWhenRepeatedLinesCouldMatchElsewhere() throws {
        let comparison = FileComparison(before: "start\nrepeat\nold\nrepeat\nend",
                                        after: "start\nrepeat\nnew\nrepeat\nend",
                                        beforeLabel: "A", afterLabel: "B",
                                        patch: "@@ -1,5 +1,5 @@\n start\n-repeat\n-old\n repeat\n+new\n+repeat\n end\n")
        let rows = try DiffAlignment.make(comparison)
        let blocks = DiffChangeOverview.make(rows: rows)
        #expect(blocks.compactMap(\.beforeLines) == [2...3])
        #expect(blocks.compactMap(\.afterLines) == [3...4])
        #expect(rows.contains { $0.beforeNumber == 4 && $0.afterNumber == 2 && !$0.changed })
    }

    @Test func preservesSeparateGitEditsAroundRepeatedIndentedCalls() async throws {
        let f = try await GitFixture.make(); defer { f.cleanup() }
        let first = "start\n    retry()\n    record()\nfinish\n"
        let last = "start\nretry()\n    retry()\n    record()\n    retry()\nfinish\n"
        let a = try await f.commit("sample.py", first, message: "Before")
        let b = try await f.commit("sample.py", last, message: "After")
        for (base, target, added) in [(a, b, true), (b, a, false)] {
            let context = DiffContext.commits(try ComparisonPair(base: base, target: target))
            let file = try #require(try await f.adapter.changes(f.repository, context: context).first)
            let comparison = try await f.adapter.fileComparison(f.repository, context: context, file: file)
            let layout = DiffLayout(rows: try DiffAlignment.make(comparison))
            let changed = layout.rows.filter(\.changed)
            #expect(changed.count == 2)
            #expect(changed.compactMap { added ? $0.afterNumber : $0.beforeNumber } == [2, 5])
            #expect(changed.allSatisfy { added ? $0.before == nil : $0.after == nil })
            #expect(layout.blocks.count == 2)
        }
    }

    @MainActor @Test func refreshDuringHighlightingKeepsSyntaxForSameDocument() async throws {
        let f = try await GitFixture.make(); defer { f.cleanup() }
        let base = try await f.commit("sample.py", "return 1\n", message: "Base")
        let target = try await f.commit("sample.py", "return 2\n", message: "Target")
        let registry = try SQLiteRegistry(path: f.folder.appendingPathComponent("registry.sqlite").path)
        let service = DeskService(git: f.adapter, registry: registry, cloud: BitbucketClient(vault: KeychainVault()))
        let model = DeskModel(service: service, terminalFactory: { PTYTerminal(shell: "/bin/sh", login: false) })
        let repository = try await service.open(path: f.folder.path)
        model.repositories = [repository]
        model.selectedID = repository.id
        model.commits = try await f.adapter.history(repository, tips: [target], offset: 0, search: "")
        model.selectedOIDs = [base, target]
        model.loadFiles()
        try await wait { !model.filesLoading && model.visibleFiles.count == 1 }
        let file = try #require(model.visibleFiles.first)
        model.loadDiff(id: file.id)
        try await wait { !model.diffLoading && model.diffSyntax != nil }
        model.syntaxLanguage = .plain
        model.refreshHighlighting()
        try await wait { model.diffSyntax?.after.first?.isEmpty == true }
        model.syntaxLanguage = .automatic
        model.refreshHighlighting()
        // Simulate the timer advancing the repository generation before the highlighter publishes.
        model.refresh()
        try await wait { !model.loading && !model.filesLoading && model.diffSyntax?.after.first?.first?.kind == .keyword }
        #expect(model.detectedLanguageLabel == "Python")
        #expect(model.diffSyntax?.after.first?.first?.kind == .keyword)
        #expect(model.diffSyntax?.before.first?.first?.kind == .keyword)
        #expect(model.diffBlocks.count == 1)
        model.refreshHighlighting()
        model.closeDiff()
        await Task.yield()
        #expect(model.diffSyntax == nil)
    }

    @MainActor private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready())
    }
}
