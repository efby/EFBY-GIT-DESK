import Foundation
import Testing
import EfbyGitDeskDomain
import EfbyGitDeskApplication
import EfbyGitDeskInfrastructure
@testable import EfbyGitDeskPresentation

struct StableIdentityTests {
    @Test func persistentIdentitySurvivesRenumberingButNotDirectoryOrVolumeReplacement() {
        let volume = UUID()
        func observed(_ device: UInt64, on uuid: UUID?, inode: UInt64 = 215, birth: Int = 32) -> GitDirectoryIdentity {
            GitDirectoryIdentity(volume: uuid, device: device, inode: inode, birthSeconds: 10, birthNanoseconds: birth)
        }
        let original = observed(17, on: volume)
        let remounted = observed(15, on: volume)
        #expect(original.legacy != remounted.legacy)
        #expect(original.current == remounted.current)
        #expect(original.current != observed(17, on: UUID()).current)
        #expect(original.current != observed(17, on: volume, inode: 216).current)
        #expect(original.current != observed(17, on: volume, birth: 33).current)
        #expect(observed(17, on: nil).current != observed(15, on: nil).current)
    }

    @Test func reusedInodeCreatedAfterLastOpeningCannotInheritLegacyTrust() {
        let old = Repository(path: "/tmp/repo", gitDirectory: "/tmp/repo/.git", commonDirectory: "/tmp/repo/.git",
                             name: "Sample", trusted: true, lastOpened: Date(timeIntervalSince1970: 50), identity: "17:215")
        let replacement = GitDirectoryIdentity(volume: UUID(), device: 17, inode: 215, birthSeconds: 51, birthNanoseconds: 0)
        let upgraded = old.upgradingIdentity(replacement)
        #expect(!upgraded.trusted && upgraded.needsVolumeReview != true)
    }

    @Test func legacyUpgradePreservesOnlyVerifiedTrustAndDoesNotUndoRevocation() async throws {
        let f = try await GitFixture.make(); defer { f.cleanup() }
        let registry = try SQLiteRegistry(path: f.folder.appendingPathComponent("test.sqlite").path)
        let service = DeskService(git: f.adapter, registry: registry, cloud: BitbucketClient(vault: KeychainVault()))
        let observation = try await f.adapter.directoryIdentity(f.repository.commonDirectory)
        let saved = legacy(f.repository, identity: observation.legacy)
        try await registry.save(saved)
        try await service.upgradeLegacyIdentities()
        let upgraded = try #require(try await registry.repositories().first)
        #expect(upgraded.trusted)
        #expect(upgraded.identity == observation.current)
        #expect(upgraded.favorite && upgraded.group == "Equipo")
        #expect(upgraded.lastOpened == saved.lastOpened)
        #expect(upgraded.needsVolumeReview != true)
        _ = try await f.commit("README.md", "updated\n", message: "External change")
        #expect(try await f.adapter.snapshot(upgraded).head == f.git(["rev-parse", "HEAD"]))
        #expect(try await service.open(path: saved.path).trusted)
        var revoked = saved
        revoked.trusted = false
        try await registry.save(revoked)
        try await registry.upgradeIdentities([saved: observation])
        #expect(try await registry.repositories().first == revoked)
        try await service.upgradeLegacyIdentities()
        #expect(try await registry.repositories().first?.trusted == false)
        #expect(try await registry.repositories().first?.needsVolumeReview != true)
    }

    @MainActor @Test func ambiguousOldVolumeNeedsOneReviewAndExcludesUntrustedProjects() async throws {
        let f = try await GitFixture.make(); defer { f.cleanup() }
        let registry = try SQLiteRegistry(path: f.folder.appendingPathComponent("test.sqlite").path)
        let service = DeskService(git: f.adapter, registry: registry, cloud: BitbucketClient(vault: KeychainVault()))
        let observation = try await f.adapter.directoryIdentity(f.repository.commonDirectory)
        let inode = try #require(GitDirectoryIdentity.legacyInode(observation.legacy))
        let old = legacy(f.repository, identity: "999999:\(inode)")
        let other = Repository(path: "/missing", gitDirectory: "/missing/.git", commonDirectory: "/missing/.git",
                               name: "Untrusted", trusted: false, identity: "123:456")
        try await registry.save(old)
        try await registry.save(other)
        let model = DeskModel(service: service, terminalFactory: { PTYTerminal(shell: "/bin/sh", login: false) })
        await model.load()
        #expect(model.volumeReviews.map(\.id) == [old.id])
        let restricted = try await service.open(path: old.path)
        #expect(!restricted.trusted && restricted.needsVolumeReview == true)
        #expect(restricted.identity == f.repository.identity)
        let report = await service.trustReviewed(model.volumeReviews)
        #expect(report.completed == 1)
        let restarted = DeskModel(service: service, terminalFactory: { PTYTerminal(shell: "/bin/sh", login: false) })
        await restarted.load()
        #expect(restarted.volumeReviews.isEmpty)
        #expect(restarted.repositories.first { $0.id == other.id } == other)
        let reopened = try await service.open(path: old.path)
        #expect(reopened.trusted && reopened.needsVolumeReview != true)
        #expect(reopened.favorite && reopened.group == "Equipo")
    }

    @Test func reviewCannotApproveAReplacementEvenAfterCatalogRescan() async throws {
        let f = try await GitFixture.make(); defer { f.cleanup() }
        let registry = try SQLiteRegistry(path: f.folder.appendingPathComponent("test.sqlite").path)
        let service = DeskService(git: f.adapter, registry: registry, cloud: BitbucketClient(vault: KeychainVault()))
        let observation = try await f.adapter.directoryIdentity(f.repository.commonDirectory)
        let inode = try #require(GitDirectoryIdentity.legacyInode(observation.legacy))
        try await registry.save(legacy(f.repository, identity: "999999:\(inode)"))
        let reviewed = try await service.open(path: f.folder.path)
        #expect(reviewed.needsVolumeReview == true)
        try FileManager.default.moveItem(at: f.folder.appendingPathComponent(".git"), to: f.folder.appendingPathComponent("old.git"))
        _ = try await f.git(["init", "-b", "main"])
        let replacement = try await service.open(path: f.folder.path)
        #expect(!replacement.trusted && replacement.needsVolumeReview != true)
        let report = await service.trustReviewed([reviewed])
        #expect(report.failed == 1 && report.completed == 0)
        #expect(try await registry.repositories().first?.trusted == false)
    }

    private func legacy(_ repo: Repository, identity: String) -> Repository {
        Repository(path: repo.path, gitDirectory: repo.gitDirectory, commonDirectory: repo.commonDirectory,
                   name: repo.name, trusted: true, favorite: true, group: "Equipo", identity: identity)
    }
}
