import AppKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else {
    fail("Usage: swift scripts/restart-macos.swift <AIState.app>")
}

let bundleURL = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
guard let identifier = Bundle(url: bundleURL)?.bundleIdentifier else {
    fail("找不到 AIState 应用包：\(bundleURL.path)")
}

let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    .filter { $0.bundleURL?.resolvingSymlinksInPath().path == bundleURL.path }
for application in running where !application.isTerminated {
    if !application.terminate() {
        fail("无法正常退出当前工作目录中的 AIState。")
    }
}

let deadline = Date().addingTimeInterval(10)
while running.contains(where: { !$0.isTerminated }) {
    if Date() >= deadline {
        fail("等待当前 AIState 退出超时。")
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
}
