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
guard let bundle = Bundle(url: bundleURL),
      let identifier = bundle.bundleIdentifier, identifier == "com.aistate.desktop",
      bundle.executableURL?.lastPathComponent == "AIStateDesktop" else {
    fail("找不到 AIState 应用包：\(bundleURL.path)")
}

let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    .filter { !$0.isTerminated && $0.executableURL?.lastPathComponent == "AIStateDesktop" }
for application in running where !application.isTerminated {
    if !application.terminate() {
        fail("无法正常退出正在运行的 AIState，已停止启动新版。")
    }
}

let deadline = Date().addingTimeInterval(10)
while running.contains(where: { !$0.isTerminated }) {
    if Date() >= deadline {
        fail("等待当前 AIState 退出超时。")
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
}

// Launch the exact build. Forward only the optional simulator pairing path.
let configuration = NSWorkspace.OpenConfiguration()
if let directory = ProcessInfo.processInfo.environment["AISTATE_SIM_PAIR_DIR"], !directory.isEmpty {
    configuration.environment = ["AISTATE_SIM_PAIR_DIR": directory]
}
NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { app, error in
    guard let app, app.bundleURL?.resolvingSymlinksInPath() == bundleURL else {
        fail(error?.localizedDescription ?? "未能启动刚构建的 AIState。")
    }
    exit(0)
}
RunLoop.main.run(until: Date().addingTimeInterval(15))
fail("等待 AIState 启动超时。")
