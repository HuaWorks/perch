import AppKit
import Darwin

enum LegacyInstallation {
    /// Sparkle replaces the bundle at its existing path. Migrate at GUI startup,
    /// before starting the updater, display sync, or any of the panel's services.
    @MainActor static func relaunchIfNeeded(
        bundleURL: URL = Bundle.main.bundleURL,
        applications: [URL] = FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask])
    ) async -> Bool {
        let parent = bundleURL.deletingLastPathComponent().standardizedFileURL
        guard bundleURL.lastPathComponent == "Agent Daily Tools.app",
              applications.contains(where: { $0.standardizedFileURL.path == parent.path }),
              (try? bundleURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
        else { return false }

        let destination = parent.appendingPathComponent("Perch.app", isDirectory: true)
        // The exclusive rename also protects an existing empty directory or dangling symlink.
        guard renamex_np(bundleURL.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { return false }
        let workspace = NSWorkspace.shared
        workspace.noteFileSystemChanged(parent.path)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.promptsUserIfNeeded = false
        do {
            let app = try await workspace.openApplication(at: destination, configuration: configuration)
            if app.processIdentifier != ProcessInfo.processInfo.processIdentifier { return true }
        } catch {
            NSLog("Perch could not relaunch after renaming: %@", error.localizedDescription)
        }
        // A failed launch must leave the old process able to find its bundle resources.
        if renamex_np(destination.path, bundleURL.path, UInt32(RENAME_EXCL)) != 0 {
            NSLog("Perch could not restore its previous installation path (errno %d)", errno)
        }
        workspace.noteFileSystemChanged(parent.path)
        return false
    }
}
