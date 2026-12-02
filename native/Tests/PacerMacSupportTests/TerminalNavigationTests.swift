import Darwin
import Foundation
import XCTest
@testable import PacerMacSupport
import PacerCore

final class TerminalNavigationTests: XCTestCase {
    func testASerialTerminalIsFoundByItsDeviceNumber() throws {
        var master: Int32 = -1, slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 128)
        guard openpty(&master, &slave, &name, nil, nil) == 0 else { throw XCTSkip("no pty on this host") }
        defer { close(master); close(slave) }
        let path = String(cString: name)
        XCTAssertTrue(path.hasPrefix("/dev/ttys"), path)
        var status = stat()
        XCTAssertEqual(fstat(slave, &status), 0)
        XCTAssertEqual(ProcessOwnership.terminalPath(forDevice: UInt32(status.st_rdev)), path)
        XCTAssertNil(ProcessOwnership.terminalPath(forDevice: 0), "No terminal has device number 0")
    }

    func testTheDevicesOfAProcessWithoutATerminalAndOfOneWithIt() throws {
        // The test runner owns no terminal; the login shell it was started from usually does.
        XCTAssertNil(ProcessOwnership.controllingDevice(of: getpid()))
        XCTAssertNil(ProcessOwnership.terminalDevice(of: getpid() + 1), "An unknown or alien process reads as no terminal")
        let shells = MacCLIHostApplication.processIDs(named: ["zsh", "bash"])
        if let shell = shells.first(where: { ProcessOwnership.controllingDevice(of: $0) != nil }) {
            let device = try XCTUnwrap(ProcessOwnership.terminalDevice(of: shell))
            XCTAssertTrue(GhosttyScripting.validTTY(device), device)
        }
    }

    func testOnlyASerialDevicePathReachesTheScriptAndTheScriptFocusesAMatchingSurface() {
        XCTAssertTrue(GhosttyScripting.validTTY("/dev/ttys007"))
        for path in ["/dev/ttys", "/dev/ttys007\"\r\nquit", "/dev/tty0", "/dev", "", "/dev/ttys007/../../x", "/dev/ttys00é"] {
            XCTAssertFalse(GhosttyScripting.validTTY(path), path)
        }
        let script = GhosttyScripting.script(focusing: "/dev/ttys007")
        XCTAssertTrue(script.contains("every terminal whose tty is \"/dev/ttys007\""))
        XCTAssertTrue(script.contains("focus (item 1 of matches)"))
        XCTAssertTrue(script.contains("if (count of matches) is 0 then return false"))
        XCTAssertEqual(GhosttyScripting.bundleIdentifier, "com.mitchellh.ghostty")
    }

    func testAnUnknownExecutableHasNoProcessAndTheLookupTakesAFolderName() async {
        let none = await MacCLIHostApplication.process(executable: "pacer-no-such-process-4711", folder: nil)
        XCTAssertNil(none)
        // A process without a terminal is skipped: the daemon never shows the task.
        let daemonOnly = await MacCLIHostApplication.process(executable: "pacer-no-such-process-4711", folder: "project")
        XCTAssertNil(daemonOnly)
    }

    func testAFocusOnATerminalNoGhosttyOwnsReportsFalse() async {
        // The path is valid but nothing has it open: Ghostty answers with zero matches.
        let focused = await GhosttyScripting.focus(terminal: "/dev/ttys254")
        XCTAssertFalse(focused)
    }
}

extension TerminalNavigationTests {
    /// Opt-in (`PACER_LIVE_PROBE=1`): resolves the opencode process on this Mac and its
    /// terminal without focusing anything; prints only the pid, the tty and the folder's name.
    /// The host's word on a session: a process is found by the folder it works
    /// in, also when the folder is named through a symlink; nothing is found
    /// in a folder that holds no process, or for a program that is not running.
    func testASessionFolderIsMatchedByTheProcessesThatWorkInIt() throws {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let written = buffer.withUnsafeMutableBytes { proc_pidpath(getpid(), $0.baseAddress, UInt32(MAXPATHLEN)) }
        let executable = URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
        XCTAssertGreaterThan(written, 0)
        let here = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
        let present = MacCLIHostApplication.sessionProcess(executable: executable, directory: here.path)
        XCTAssertNotEqual(present.presence, .absent, "The test itself works in its working directory")
        XCTAssertEqual(present.terminalElsewhere, present.presence == .terminal)
        XCTAssertEqual(MacCLIHostApplication.sessionProcess(executable: executable, directory: nil).presence, present.presence,
                       "A session without a folder belongs to every process")
        XCTAssertEqual(MacCLIHostApplication.sessionProcess(executable: executable, directory: here.appendingPathComponent("no-such-folder").path).presence, .absent,
                       "A folder below the working directory holds no process")
        XCTAssertEqual(MacCLIHostApplication.sessionProcess(executable: "no-such-program", directory: nil).presence, .absent)

        let link = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-link-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: here)
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertEqual(MacCLIHostApplication.sessionProcess(executable: executable, directory: link.path).presence, present.presence,
                       "The folder named through a symlink is the same folder")
    }

    func testLiveProbeResolvesTheOpenCodeProcessAndItsTerminal() async throws {
        guard ProcessInfo.processInfo.environment["PACER_LIVE_PROBE"] == "1" else { throw XCTSkip("opt-in") }
        let process = await MacCLIHostApplication.process(executable: "opencode", folder: nil)
        let pid = try XCTUnwrap(process, "no opencode with a terminal is running")
        let terminal = await MacCLIHostApplication.terminalDevice(of: pid)
        let folder = (ProcessOwnership.workingDirectory(of: pid) as NSString?)?.lastPathComponent ?? "?"
        print("LIVE-PROBE opencode pid=\(pid) tty=\(terminal ?? "none") folder=\(folder)")
        XCTAssertNotNil(terminal)
        if terminal != nil {
            let byFolder = await MacCLIHostApplication.process(executable: "opencode", folder: folder)
            XCTAssertEqual(byFolder, pid, "The folder lookup finds the same process")
        }
    }
}
