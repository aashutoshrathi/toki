import AppKit
import Foundation

switch UpdateInstaller.helperInvocation(arguments: CommandLine.arguments) {
case .notHelper:
    break
case .invalid(let message):
    fputs("Toki update failed: \(message)\n", stderr)
    exit(EXIT_FAILURE)
case .install(let request):
    exit(UpdateInstaller.runHelper(request) ? EXIT_SUCCESS : EXIT_FAILURE)
}

switch CLIInvocationClassifier.classify(arguments: CommandLine.arguments) {
case .cli(let invocation):
    exit(CLIRunner.runSync(invocation))
case .gui(let background):
    do {
        let paths = try RuntimeDirectory.resolve()
        switch try InstanceLock.tryAcquire(at: paths.lockURL) {
        case .acquired(let lock):
            let app = NSApplication.shared
            let delegate = AppDelegate(
                instanceLock: lock,
                runtimePaths: paths,
                launchedInBackground: background
            )
            app.delegate = delegate
            app.run()
        case .alreadyLocked:
            if !background {
                let req = IPCRequest(method: "ui.open")
                if let payload = try? JSONEncoder().encode(req) {
                    _ = try? UnixSocketClient.send(payload: payload, to: paths.socketURL, timeout: 3)
                }
            }
            exit(EXIT_SUCCESS)
        }
    } catch {
        fputs("Toki could not start: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
}
