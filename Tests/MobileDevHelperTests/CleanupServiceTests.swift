import Foundation
import XCTest
@testable import MobileDevHelper

final class CleanupServiceTests: XCTestCase {
    @MainActor
    func testListEditsRefreshOnlyCustomTargets() async throws {
        let env = try TestEnvironment()
        defer { env.remove() }
        let model = CleanupViewModel(service: CleanupService(paths: env.paths))
        let first = env.paths.temporaryDirectory.appendingPathComponent("first.apk")
        let other = env.paths.temporaryDirectory.appendingPathComponent("later.apk")
        let log = env.paths.homeDirectory.appendingPathComponent("custom.log")
        try env.createFile(at: first, size: 2_048)
        try env.createFile(at: log, size: 4_096)
        await model.refresh()
        model.setSelected(true, categoryID: .mobileBuildTemporaryFiles)
        try env.createFile(at: other, size: 2_048)

        try await model.saveCustomPaths("~/custom.log", replacing: "")
        XCTAssertEqual(model.snapshot.category(.customPaths).items.map(\.path), [log.path])
        XCTAssertEqual(model.selectedItems.map(\.name), ["first.apk"])
        let row = try XCTUnwrap(model.snapshot.customPaths?.entries.first)
        await model.removeCustomPath(row)
        XCTAssertTrue(model.snapshot.category(.customPaths).items.isEmpty)
        XCTAssertEqual(model.selectedItems.map(\.name), ["first.apk"])
        let contents = try await model.readCustomPaths()
        XCTAssertEqual(contents, "")
        await model.refresh()
        XCTAssertEqual(Set(model.snapshot.category(.mobileBuildTemporaryFiles).items.map(\.name)), ["first.apk", "later.apk"])
    }

    @MainActor
    func testGroupCheckboxUsesOnlyAvailableRowsAndLeavesOtherGroupsAlone() async throws {
        let env = try TestEnvironment()
        defer { env.remove() }
        try env.createFile(at: env.paths.coreDeviceDeltas.appendingPathComponent("install"), size: 2_048)
        try env.createFile(at: env.paths.temporaryDirectory.appendingPathComponent("test.apk"), size: 4_096)
        try env.createFile(at: env.paths.cursorBackup, size: 2_048)
        let model = CleanupViewModel(service: CleanupService(paths: env.paths))
        await model.refresh()

        let group = model.groupSelections(.mobileDevelopment)
        XCTAssertEqual(group.count, 2)
        XCTAssertTrue(model.groupSelections(.custom).isEmpty)
        XCTAssertTrue(model.groupSelections(.claudeCode).isEmpty)
        model.setSelected(true, categoryID: .cursorBackup)
        model.setSelected(true, categoryID: .coreDeviceDeltas)
        XCTAssertEqual(group.filter(\.wrappedValue).count, 1)
        group.forEach { $0.wrappedValue = true }
        XCTAssertEqual(model.selectedCategoryIDs, [.cursorBackup, .coreDeviceDeltas, .mobileBuildTemporaryFiles])
        XCTAssertTrue(group.allSatisfy(\.wrappedValue))
        group.forEach { $0.wrappedValue = false }
        XCTAssertEqual(model.selectedItems.map(\.path), [env.paths.cursorBackup.path])
    }

    @MainActor
    func testCustomRowsPreserveTextAndRemoveOnlyTheChosenLine() async throws {
        let env = try TestEnvironment()
        defer { env.remove() }
        let service = CleanupService(paths: env.paths)
        let model = CleanupViewModel(service: service)
        let first = env.paths.homeDirectory.appendingPathComponent("my log")
        let second = env.paths.homeDirectory.appendingPathComponent("second")
        try env.createFile(at: first, size: 4_096)
        try env.createFile(at: second, size: 4_096)
        let source = "# Keep comments\r\n  ~/my log  \r\n\r\n~/missing\r\nrelative\r\n~/my log\r\n~/.dev"
        try FileManager.default.createDirectory(at: env.paths.homeDirectory.appendingPathComponent(".dev"),
                                                withIntermediateDirectories: true)
        try await service.saveCustomPaths(source, replacing: "")
        await model.refresh()
        let list = try XCTUnwrap(model.snapshot.customPaths)
        XCTAssertEqual(list.entries.map(\.text), ["~/my log", "~/missing", "relative", "~/my log", "~/.dev"])
        XCTAssertEqual(list.entries.compactMap(\.issue).count, 3)
        XCTAssertEqual(model.groupSelections(.custom).count, 1)
        await model.removeCustomPath(list.entries[1])
        await model.addCustomPaths([first.path, second.path, second.path])
        let persisted = try await service.readCustomPaths()
        XCTAssertEqual(persisted, source.replacingOccurrences(of: "~/missing\r\n", with: "") + "\r\n\(second.path)\r\n")
        let last = try XCTUnwrap(model.snapshot.customPaths?.entries.last)
        await model.removeCustomPath(last)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(model.snapshot.customPaths?.items.map(\.path), [first.path])
        XCTAssertTrue(model.selectedItems.isEmpty)
    }

    @MainActor
    func testCustomRowsSelectIndependentlyAndCountSelectedFoldersOnce() async throws {
        let env = try TestEnvironment()
        defer { env.remove() }
        let service = CleanupService(paths: env.paths)
        let model = CleanupViewModel(service: service)
        let folder = env.paths.homeDirectory.appendingPathComponent("output")
        let file = folder.appendingPathComponent("one.log")
        let sibling = folder.appendingPathComponent("two.log")
        let other = env.paths.homeDirectory.appendingPathComponent("output2")
        for path in [file, sibling, other] { try env.createFile(at: path, size: 4_096) }
        await model.refresh()
        await model.addCustomPaths([file.path, other.path, folder.path])
        let choices = model.groupSelections(.custom)
        XCTAssertEqual(choices.count, 3)
        XCTAssertTrue(model.selectedItems.isEmpty)
        choices.forEach { $0.wrappedValue = true }
        XCTAssertEqual(Set(model.selectedItems.map(\.path)), [other.path, folder.path])
        XCTAssertEqual(model.selectedSize, model.snapshot.category(.customPaths).totalAllocatedSize)
        model.customSelection(file.path).wrappedValue = false
        XCTAssertEqual(model.selectedItems.map(\.path), [other.path])
        choices.forEach { $0.wrappedValue = false }
        model.customSelection(file.path).wrappedValue = true
        XCTAssertEqual(model.selectedItems.map(\.path), [file.path])
        await model.cleanSelected()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(model.snapshot.customPaths?.entries.count, 3)
        XCTAssertEqual(model.groupSelections(.custom).count, 2)
        XCTAssertTrue(model.selectedCustomPaths.isEmpty)
    }

    @MainActor
    func testCustomRowActionsNeverOverwriteAnExternalEdit() async throws {
        let env = try TestEnvironment()
        defer { env.remove() }
        let service = CleanupService(paths: env.paths)
        let model = CleanupViewModel(service: service)
        try env.createFile(at: env.paths.homeDirectory.appendingPathComponent("original"), size: 4_096)
        try await service.saveCustomPaths("~/original", replacing: "")
        await model.refresh()
        let row = try XCTUnwrap(model.snapshot.customPaths?.entries.first)
        model.groupSelections(.custom).forEach { $0.wrappedValue = true }
        let external = "# Edited elsewhere\n~/new\n"
        try await service.saveCustomPaths(external, replacing: "~/original")
        await model.removeCustomPath(row)
        XCTAssertNotNil(model.message)
        model.message = nil
        await model.addCustomPaths(["~/extra"])
        XCTAssertNotNil(model.message)
        let result = try await service.readCustomPaths()
        XCTAssertEqual(result, external)
        await model.refresh()
        XCTAssertTrue(model.selectedCustomPaths.isEmpty)
        XCTAssertEqual(model.snapshot.customPaths?.entries.map(\.text), ["~/new"])
    }

    func testCustomPathsPersistAcrossLaunchesAndCanBeCleanedAgain() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }
        let fileManager = FileManager.default
        let output = environment.paths.homeDirectory.appendingPathComponent("my build")
        let artifact = output.appendingPathComponent("game.ipa")
        let log = environment.root.appendingPathComponent("build.log")
        try environment.createFile(at: artifact, size: 4_096)
        try environment.createFile(at: log, size: 4_096)
        let config = "# Build output\r\n~/my build\r\n\r\n\(log.path)\r\n\(output.path)/\r\n~/my build/game.ipa\r\nrelative/path\r\n"

        let firstService = CleanupService(paths: environment.paths)
        let initialText = try await firstService.readCustomPaths()
        XCTAssertEqual(initialText, "")
        try await firstService.saveCustomPaths(config, replacing: initialText)
        let fileURL = try await firstService.prepareCustomPathsFileForEditing()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), config)

        let relaunched = CleanupService(paths: environment.paths)
        let snapshot = await relaunched.scan()
        let category = snapshot.category(.customPaths)
        XCTAssertEqual(Set(category.items.map(\.path)), [output.path, log.path])
        XCTAssertEqual(category.scanErrors.count, 1)
        XCTAssertTrue(category.scanErrors.first?.hasPrefix("Line 7:") == true)

        let result = await relaunched.clean(items: category.items)
        XCTAssertEqual(result.removedCount, 2)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(fileManager.fileExists(atPath: output.path))
        XCTAssertFalse(fileManager.fileExists(atPath: log.path))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), config)

        try environment.createFile(at: artifact, size: 4_096)
        let rescanned = await relaunched.scan()
        XCTAssertEqual(rescanned.category(.customPaths).items.map(\.path), [output.path])
    }

    func testCustomCleanupRevalidatesConfigurationAndProtectsCredentialDirectories() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }
        let fileManager = FileManager.default
        let removedFromConfig = environment.paths.homeDirectory.appendingPathComponent("old.log")
        let build = environment.paths.homeDirectory.appendingPathComponent("build")
        let credentialMarker = build.appendingPathComponent(".dev/marker")
        let redirected = environment.paths.homeDirectory.appendingPathComponent("redirected")
        try environment.createFile(at: removedFromConfig, size: 4_096)
        try environment.createFile(at: build.appendingPathComponent("output.bin"), size: 4_096)
        try fileManager.createSymbolicLink(at: redirected, withDestinationURL: build)
        let service = CleanupService(paths: environment.paths)
        let config = "~/old.log\n~/build\n~/redirected/output.bin\n"
        try await service.saveCustomPaths(config, replacing: "")
        let fileURL = try await service.prepareCustomPathsFileForEditing()
        let before = await service.scan()
        XCTAssertEqual(Set(before.category(.customPaths).items.map(\.path)), [removedFromConfig.path, build.path])
        XCTAssertEqual(before.category(.customPaths).scanErrors.count, 1)

        let externalEdit = "~/build\n"
        try externalEdit.write(to: fileURL, atomically: true, encoding: .utf8)
        do {
            try await service.saveCustomPaths("~/other.log\n", replacing: config)
            XCTFail("An in-app edit overwrote a newer external edit")
        } catch CustomCleanupError.configurationChanged {
            XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), externalEdit)
        }
        try environment.createFile(at: credentialMarker, size: 10)

        let result = await service.clean(items: before.category(.customPaths).items)
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertEqual(result.failures.count, 2)
        XCTAssertTrue(fileManager.fileExists(atPath: removedFromConfig.path))
        XCTAssertTrue(fileManager.fileExists(atPath: credentialMarker.path))
        let after = await service.scan()
        XCTAssertTrue(after.category(.customPaths).items.isEmpty)
        XCTAssertEqual(after.category(.customPaths).scanErrors.count, 1)
    }

    @MainActor
    func testCleanupPublishesDiskUsageReadAfterDeletion() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }
        try environment.createFile(at: environment.paths.cursorBackup, size: 4_096)
        let backup = environment.paths.cursorBackup
        let model = CleanupViewModel(service: CleanupService(
            paths: environment.paths,
            isCursorRunning: { false },
            diskUsageReader: { _ in
                DiskUsage(
                    totalCapacity: 1_000_000_000,
                    availableCapacity: FileManager.default.fileExists(atPath: backup.path)
                        ? 100_000_000 : 200_000_000
                )
            }
        ))
        await model.refresh()
        XCTAssertEqual(model.snapshot.diskUsage?.availableCapacity, 100_000_000)
        model.setSelected(true, categoryID: .cursorBackup)

        await model.cleanSelected()

        XCTAssertFalse(FileManager.default.fileExists(atPath: environment.paths.cursorBackup.path))
        XCTAssertTrue(model.snapshot.category(.cursorBackup).items.isEmpty)
        let usage = try XCTUnwrap(model.snapshot.diskUsage)
        XCTAssertEqual(usage.availableCapacity, 200_000_000)
        XCTAssertEqual(model.message?.title, "Cleanup complete")
    }

    @MainActor
    func testCompactionPublishesDiskUsageReadAfterDatabaseReplacement() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }
        try environment.createCursorDatabase()
        _ = try environment.sqliteQuery("INSERT INTO cursorDiskKV VALUES ('agentKv:large', zeroblob(262144));")
        let database = environment.paths.activeCursorDatabase
        let model = CleanupViewModel(service: CleanupService(
            paths: environment.paths,
            isCursorRunning: { false },
            diskUsageReader: { _ in
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: database.path),
                      let size = attributes[.size] as? NSNumber else { return nil }
                return DiskUsage(totalCapacity: 1_000_000_000, availableCapacity: 1_000_000_000 - size.int64Value)
            }
        ))
        await model.refresh()
        let before = try XCTUnwrap(model.snapshot.diskUsage)

        await model.compactCursorDatabase()

        XCTAssertEqual(model.message?.title, "Cursor database compacted")
        XCTAssertEqual(try environment.sqliteQuery("SELECT key FROM cursorDiskKV;"), ["otherSetting"])
        let usage = try XCTUnwrap(model.snapshot.diskUsage)
        XCTAssertGreaterThan(usage.availableCapacity, before.availableCapacity)
        XCTAssertEqual(model.snapshot.cursorDatabase?.availableDiskSpace, usage.availableCapacity)
    }

    func testScanFindsOnlyAllowlistedItemsAndSkipsSymlinks() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        let coreApp = environment.paths.coreDeviceDeltas.appendingPathComponent("com.example.app")
        try environment.createFile(at: coreApp.appendingPathComponent("delta.bin"), size: 1_024)

        let temporaryBuild = environment.paths.temporaryDirectory.appendingPathComponent("example.apk")
        try environment.createFile(at: temporaryBuild, size: 2_048)
        try environment.createFile(
            at: environment.paths.temporaryDirectory.appendingPathComponent("keep.txt"),
            size: 4_096
        )

        let outside = environment.root.appendingPathComponent("outside.apk")
        try environment.createFile(at: outside, size: 512)
        try FileManager.default.createSymbolicLink(
            at: environment.paths.temporaryDirectory.appendingPathComponent("linked.apk"),
            withDestinationURL: outside
        )

        try environment.createFile(at: environment.paths.cursorBackup, size: 1_024)
        try environment.createFile(at: environment.paths.activeCursorDatabase, size: 1_024)

        try environment.createFile(
            at: environment.paths.xcodeDerivedData
                .appendingPathComponent("ModuleCache.noindex/module"),
            size: 2_048
        )
        try environment.createFile(
            at: environment.paths.xcodeDerivedData
                .appendingPathComponent("CompilationCache.noindex/cache.bin"),
            size: 1_024
        )
        try environment.createFile(
            at: environment.paths.xcodeDerivedData
                .appendingPathComponent("Demo-abcdef/Index/store"),
            size: 4_096
        )
        try environment.createFile(
            at: environment.paths.xcodeDocumentationIndex
                .appendingPathComponent("DeveloperDocumentation.index/index"),
            size: 512
        )
        try environment.createFile(
            at: environment.paths.xcodeDocumentationCache
                .appendingPathComponent("v1/doc"),
            size: 256
        )

        let snapshot = await CleanupService(paths: environment.paths).scan()

        XCTAssertEqual(snapshot.category(.coreDeviceDeltas).items.map(\.name), ["com.example.app"])
        XCTAssertEqual(
            snapshot.category(.xcodeDerivedData).items.map(\.name).sorted(),
            [
                "CompilationCache.noindex",
                "Demo-abcdef",
                "DocumentationCache",
                "DocumentationIndex",
                "ModuleCache.noindex"
            ]
        )
        XCTAssertEqual(snapshot.category(.mobileBuildTemporaryFiles).items.map(\.name), ["example.apk"])
        XCTAssertEqual(snapshot.category(.cursorBackup).items.map(\.name), ["state.vscdb.backup"])
        XCTAssertGreaterThan(snapshot.category(.coreDeviceDeltas).totalAllocatedSize, 0)
        XCTAssertGreaterThan(snapshot.category(.xcodeDerivedData).totalAllocatedSize, 0)
        XCTAssertGreaterThan(snapshot.activeCursorDatabaseSize ?? 0, 0)
    }

    func testCleanRemovesScannedItemsButPreservesOtherFiles() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        let coreApp = environment.paths.coreDeviceDeltas.appendingPathComponent("com.example.app")
        try environment.createFile(at: coreApp.appendingPathComponent("delta.bin"), size: 1_024)
        let temporaryBuild = environment.paths.temporaryDirectory.appendingPathComponent("build.pck")
        try environment.createFile(at: temporaryBuild, size: 2_048)
        let ignoredFile = environment.paths.temporaryDirectory.appendingPathComponent("notes.txt")
        try environment.createFile(at: ignoredFile, size: 2_048)
        try environment.createFile(at: environment.paths.cursorBackup, size: 2_048)
        let moduleCache = environment.paths.xcodeDerivedData
            .appendingPathComponent("ModuleCache.noindex")
        try environment.createFile(
            at: moduleCache.appendingPathComponent("module"),
            size: 2_048
        )
        try environment.createFile(
            at: environment.paths.xcodeDocumentationIndex
                .appendingPathComponent("index"),
            size: 512
        )

        let service = CleanupService(paths: environment.paths)
        let snapshot = await service.scan()
        let selectedItems = snapshot.categories
            .filter { $0.id != .cursorBackup }
            .flatMap(\.items)
        let result = await service.clean(items: selectedItems)

        XCTAssertEqual(result.removedCount, 4)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: coreApp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryBuild.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moduleCache.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: environment.paths.xcodeDocumentationIndex.path)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: environment.paths.coreDeviceDeltas.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: environment.paths.xcodeDerivedData.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ignoredFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: environment.paths.cursorBackup.path))
    }

    func testCleanRejectsForgedXcodePathOutsideDerivedData() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        let userData = environment.paths.homeDirectory
            .appendingPathComponent("Library/Developer/Xcode/UserData/important.txt")
        try environment.createFile(at: userData, size: 1_024)
        let forgedItem = CleanupItem(
            categoryID: .xcodeDerivedData,
            path: userData.path,
            allocatedSize: 1_024
        )

        let result = await CleanupService(paths: environment.paths).clean(items: [forgedItem])

        XCTAssertEqual(result.removedCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: userData.path))
    }

    func testCleanRejectsForgedPathOutsideAllowlist() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        let protectedFile = environment.root.appendingPathComponent("protected.apk")
        try environment.createFile(at: protectedFile, size: 1_024)
        let forgedItem = CleanupItem(
            categoryID: .mobileBuildTemporaryFiles,
            path: protectedFile.path,
            allocatedSize: 1_024
        )

        let result = await CleanupService(paths: environment.paths).clean(items: [forgedItem])

        XCTAssertEqual(result.removedCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedFile.path))
    }

    func testMissingCleanupDirectoriesProduceEmptySnapshot() async throws {
        let environment = try TestEnvironment(createDirectories: false)
        defer { environment.remove() }

        let snapshot = await CleanupService(paths: environment.paths).scan()

        XCTAssertTrue(snapshot.categories.allSatisfy(\.items.isEmpty))
        XCTAssertNil(snapshot.activeCursorDatabaseSize)
    }

    func testCompactCursorDatabaseRemovesAgentKeysAndKeepsSettings() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        try environment.createCursorDatabase()
        let service = CleanupService(paths: environment.paths, isCursorRunning: { false })

        let result = try await service.compactCursorDatabase()

        XCTAssertGreaterThanOrEqual(result.sizeBefore, result.sizeAfter)
        XCTAssertEqual(
            try environment.sqliteQuery("SELECT key FROM cursorDiskKV ORDER BY key;"),
            ["otherSetting"]
        )
        XCTAssertEqual(
            try environment.sqliteQuery("SELECT key FROM ItemTable ORDER BY key;"),
            ["storage.serviceMachineId"]
        )
        XCTAssertEqual(
            try environment.sqliteQuery("SELECT name FROM composerHeaders ORDER BY name;"),
            ["kept-header"]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: environment.paths.activeCursorDatabase.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: environment.paths.compactingCursorDatabase.path))
    }

    func testCompactCursorDatabaseRejectsWhenCursorIsRunning() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        try environment.createCursorDatabase()
        let service = CleanupService(paths: environment.paths, isCursorRunning: { true })

        do {
            _ = try await service.compactCursorDatabase()
            XCTFail("Expected cursorIsRunning")
        } catch let error as CursorCompactError {
            XCTAssertEqual(error, .cursorIsRunning)
        }
        XCTAssertEqual(
            try environment.sqliteQuery("SELECT COUNT(*) FROM cursorDiskKV;"),
            ["5"]
        )
    }

    func testCompactAllowsWhenFreeSpaceIsSmallerThanTheDatabase() {
        let tightDisk = CursorDatabaseStatus(
            path: "/tmp/state.vscdb",
            allocatedSize: 58_000_000_000,
            walSize: 0,
            isCursorRunning: false,
            availableDiskSpace: 10_000_000_000
        )
        let almostFull = CursorDatabaseStatus(
            path: "/tmp/state.vscdb",
            allocatedSize: 58_000_000_000,
            walSize: 0,
            isCursorRunning: false,
            availableDiskSpace: 32 * 1_024 * 1_024
        )

        XCTAssertTrue(tightDisk.hasEnoughDiskSpaceToCompact)
        XCTAssertFalse(almostFull.hasEnoughDiskSpaceToCompact)
    }

    func testCompactCursorDatabaseRejectsMissingDatabase() async throws {
        let environment = try TestEnvironment()
        defer { environment.remove() }

        let service = CleanupService(paths: environment.paths, isCursorRunning: { false })

        do {
            _ = try await service.compactCursorDatabase()
            XCTFail("Expected databaseMissing")
        } catch let error as CursorCompactError {
            XCTAssertEqual(error, .databaseMissing)
        }
    }
}

private extension CleanupSnapshot {
    func category(_ id: CleanupCategoryID) -> CleanupCategory {
        categories.first { $0.id == id }!
    }
}

private final class TestEnvironment {
    let root: URL
    let paths: CleanupPaths

    init(createDirectories: Bool = true) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileDevHelperTests-\(UUID().uuidString)", isDirectory: true)
        paths = CleanupPaths(
            homeDirectory: root.appendingPathComponent("home", isDirectory: true),
            temporaryDirectory: root.appendingPathComponent("tmp", isDirectory: true)
        )

        if createDirectories {
            try FileManager.default.createDirectory(
                at: paths.coreDeviceDeltas,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: paths.temporaryDirectory,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: paths.cursorGlobalStorage,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: paths.xcodeDerivedData,
                withIntermediateDirectories: true
            )
        }
    }

    func createFile(at url: URL, size: Int) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0xA5, count: size).write(to: url)
    }

    func createCursorDatabase() throws {
        try FileManager.default.createDirectory(
            at: paths.cursorGlobalStorage,
            withIntermediateDirectories: true
        )
        try runSQLite(
            """
            CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);
            CREATE TABLE composerHeaders (name TEXT PRIMARY KEY, value BLOB);
            CREATE TABLE cursorDiskKV (key TEXT PRIMARY KEY, value BLOB);
            INSERT INTO ItemTable VALUES ('storage.serviceMachineId', 'keep-me');
            INSERT INTO composerHeaders VALUES ('kept-header', 'header-value');
            INSERT INTO cursorDiskKV VALUES ('agentKv:abc', 'xxxxxxxxxxxxxxxx');
            INSERT INTO cursorDiskKV VALUES ('bubbleId:1', 'yyyyyyyyyyyyyyyy');
            INSERT INTO cursorDiskKV VALUES ('checkpointId:1', 'zzzzzzzzzzzzzzzz');
            INSERT INTO cursorDiskKV VALUES ('composerData:1', 'wwwwwwwwwwwwwwww');
            INSERT INTO cursorDiskKV VALUES ('otherSetting', 'keep-this-too');
            """
        )
    }

    func sqliteQuery(_ sql: String) throws -> [String] {
        try runSQLite(sql)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func runSQLite(_ sql: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [paths.activeCursorDatabase.path]
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(Data(sql.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        let error = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "CleanupServiceTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: error]
            )
        }
        return String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}
