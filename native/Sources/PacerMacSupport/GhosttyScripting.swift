import Foundation
import PacerCore

/// Ghostty's scripting: every terminal surface reports the `tty` its shell
/// owns, and `focus` brings that surface's window forward and selects its tab
/// and split. That is how Pacer reaches the very tab a task runs in.
public enum GhosttyScripting {
    public static let bundleIdentifier = "com.mitchellh.ghostty"

    /// A serial terminal's device path, and nothing that could end the script's string early.
    public static func validTTY(_ path: String) -> Bool {
        guard path.hasPrefix("/dev/ttys") else { return false }
        let unit = path.dropFirst("/dev/ttys".count).utf8
        return !unit.isEmpty && path.utf8.count <= 32 && unit.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
    }

    public static func script(focusing tty: String) -> String {
        """
        tell application "Ghostty"
            set matches to (every terminal whose tty is "\(tty)")
            if (count of matches) is 0 then return false
            focus (item 1 of matches)
            return true
        end tell
        """
    }

    /// Brings the terminal on `tty` forward. The script runs in osascript off
    /// the main thread and gives up after three seconds; false when no Ghostty
    /// terminal owns `tty`, when Ghostty is not running or the user has not
    /// let Pacer control it.
    public static func focus(terminal tty: String) async -> Bool {
        guard validTTY(tty) else { return false }
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script(focusing: tty)]
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output; process.standardError = errors
            do { try process.run() } catch { return false }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                if process.isRunning { process.terminate() }
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0
                && String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        }.value
    }
}
