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
        switch GUIInstanceHandoff.acquireOrHandoff(paths: paths, background: background) {
        case .acquired(let lock):
            let app = NSApplication.shared
            let delegate = AppDelegate(
                instanceLock: lock,
                runtimePaths: paths,
                launchedInBackground: background
            )
            app.delegate = delegate
            app.run()
        case .handedOff:
            exit(EXIT_SUCCESS)
        case .failed(let message):
            fputs("Toki could not start: \(message)\n", stderr)
            exit(EXIT_FAILURE)
        }
    } catch {
        fputs("Toki could not start: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
}
