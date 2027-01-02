import AppKit
import Darwin

@MainActor
enum DesktopInstance {
    static func acquire() -> Int32? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            NSLog("AIState: cannot create instance directory: %@", error.localizedDescription)
            return nil
        }

        // Keep the inode in place. The kernel releases the lock even on a crash.
        let path = folder.appendingPathComponent("desktop.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            let code = errno
            if code != EWOULDBLOCK { NSLog("AIState: cannot acquire instance lock (%d)", code) }
            return nil
        }

        // Versions predating the lock may already be running in Applications.
        // Ignore other lock-aware contenders to avoid both quitting on a simultaneous launch.
        let legacy = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .first(where: isLegacyClient)
        if let legacy {
            close(fd)
            legacy.activate(options: [])
            return nil
        }
        return fd
    }

    static func isLegacyClient(_ app: NSRunningApplication) -> Bool {
        guard app.processIdentifier != getpid(), !app.isTerminated,
              app.bundleIdentifier == Bundle.main.bundleIdentifier,
              app.executableURL?.lastPathComponent == "AIStateDesktop",
              let url = app.bundleURL, let bundle = Bundle(url: url) else { return false }
        return bundle.object(forInfoDictionaryKey: "AIStateSingleInstance") as? Bool != true
    }
}
