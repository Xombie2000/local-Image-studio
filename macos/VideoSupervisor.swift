import Darwin
import Foundation

// LTX may spawn codec processes. Keep the entire group tied to the app lifetime.
private var cancelled: sig_atomic_t = 0
let arguments = CommandLine.arguments
guard arguments.count >= 3, let owner = pid_t(arguments[1]), getppid() == owner else { exit(130) }
signal(SIGTERM) { _ in cancelled = 1 }
signal(SIGINT) { _ in cancelled = 1 }
let child = Process()
child.executableURL = URL(fileURLWithPath: arguments[2])
child.arguments = Array(arguments.dropFirst(3))
child.standardInput = FileHandle.nullDevice
try child.run()
let pid = child.processIdentifier
let target = getpgid(pid) == pid ? -pid : pid
while child.isRunning {
    if cancelled != 0 || getppid() != owner {
        kill(target, SIGTERM)
        for _ in 0..<30 {
            if kill(target, 0) != 0 { break }
            usleep(100_000)
        }
        if kill(target, 0) == 0 { kill(target, SIGKILL) }
        child.waitUntilExit()
        exit(130)
    }
    usleep(150_000)
}
exit(child.terminationStatus)
