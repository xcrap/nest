import Foundation
import NestLib

@main
struct TestRunner {
    @MainActor
    static func main() async {
        print("Running Nest tests...\n")

        var totalPassed = 0
        var totalFailed = 0

        func run(_ name: String, _ block: () -> (passed: Int, failed: Int)) {
            print("Suite: \(name)")
            let (p, f) = block()
            totalPassed += p
            totalFailed += f
            print("  \(p) passed, \(f) failed\n")
        }

        run("Site Model", SiteTests.runAll)
        run("AppSettings", AppSettingsTests.runAll)
        run("RuntimePaths", RuntimePathsTests.runAll)
        run("Validation", ValidationTests.runAll)
        run("PrerequisiteChecker", PrerequisiteCheckerTests.runAll)
        run("ProjectCommandResolver", ProjectCommandResolverTests.runAll)
        run("ProjectLaunchPlanner", ProjectLaunchPlannerTests.runAll)
        run("ProjectLifecycle", ProjectLifecycleTests.runAll)
        run("PFRestorePlanner", PFRestorePlannerTests.runAll)
        run("PFConfEditor", PFConfEditorTests.runAll)
        run("ParkedFolderScanner", ParkedFolderScannerTests.runAll)
        run("ConfigRenderer", ConfigRendererTests.runAll)
        run("SiteStorePersistence", SiteStorePersistenceTests.runAll)
        run("Route Explanation", RouteExplanationTests.runAll)
        run("LogTailReader", LogTailReaderTests.runAll)
        run("LogLine", LogLineTests.runAll)
        run("TunnelConfigRenderer", TunnelConfigRendererTests.runAll)
        run("MindImportService", MindImportServiceTests.runAll)
        run("MigrationService", MigrationServiceTests.runAll)
        run("Robustness", RobustnessTests.runAll)

        print("Suite: Reliability")
        let reliability = await ReliabilityTests.runAll()
        totalPassed += reliability.passed
        totalFailed += reliability.failed
        print("  \(reliability.passed) passed, \(reliability.failed) failed\n")

        print("Suite: Tunnel Sync Preview")
        let preview = await TunnelSyncPreviewTests.runAll()
        totalPassed += preview.passed
        totalFailed += preview.failed
        print("  \(preview.passed) passed, \(preview.failed) failed\n")

        print("Suite: Tunnel Publication")
        let tunnels = await TunnelPublicationTests.runAll()
        totalPassed += tunnels.passed
        totalFailed += tunnels.failed
        print("  \(tunnels.passed) passed, \(tunnels.failed) failed\n")

        print("Suite: Tunnel Safety")
        let safety = await TunnelSafetyTests.runAll()
        totalPassed += safety.passed
        totalFailed += safety.failed
        print("  \(safety.passed) passed, \(safety.failed) failed\n")

        print("Suite: Data Safety")
        let data = await DataSafetyTests.runAll()
        totalPassed += data.passed
        totalFailed += data.failed
        print("  \(data.passed) passed, \(data.failed) failed\n")

        print("Suite: Service Watch")
        let services = await ServiceWatchTests.runAll()
        totalPassed += services.passed
        totalFailed += services.failed
        print("  \(services.passed) passed, \(services.failed) failed\n")

        print("Suite: Process Controller")
        let controller = await ProcessControllerTests.runAll()
        totalPassed += controller.passed
        totalFailed += controller.failed
        print("  \(controller.passed) passed, \(controller.failed) failed\n")

        print("Suite: Storage Apply")
        let storage = await StorageApplyTests.runAll()
        totalPassed += storage.passed
        totalFailed += storage.failed
        print("  \(storage.passed) passed, \(storage.failed) failed\n")

        print("Total: \(totalPassed) passed, \(totalFailed) failed")

        if totalFailed > 0 {
            exit(1)
        }
    }
}
