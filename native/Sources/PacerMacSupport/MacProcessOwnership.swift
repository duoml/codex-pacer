import Foundation
import Darwin
import PacerCore

extension ProcessOwnership {
    public static func owner(of pid: pid_t, currentProcess: pid_t = getpid(), isApplication: (pid_t) -> Bool,
                             parent: (pid_t) -> pid_t? = parentProcess) -> pid_t? {
        findOwner(of: pid, currentProcess: currentProcess, isApplication: isApplication, parent: parent)
    }
    public static func hasExited(_ pid: Int) -> Bool {
        guard pid > 0, let id = pid_t(exactly: pid) else { return false }
        return kill(id, 0) == -1 && errno == ESRCH
    }
    public static func processStartDate(_ pid: pid_t) -> Date? {
        information(pid).map {
            let start = $0.kp_proc.p_starttime
            return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
        }
    }

    public static func parentProcess(_ pid: pid_t) -> pid_t? {
        information(pid).map { $0.kp_eproc.e_ppid }
    }

    /// The device number of `pid`'s controlling terminal: nil for a daemon
    /// under launchd, and for another user's process.
    public static func controllingDevice(of pid: pid_t) -> UInt32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_pid == pid else { return nil }
        // A process without a terminal reports NODEV, which arrives as all ones.
        let device = info.e_tdev
        return device == 0 || device == UInt32.max ? nil : device
    }

    /// The `/dev` path of the serial terminal with device number `device`,
    /// such as `/dev/ttys007`.
    public static func terminalPath(forDevice device: UInt32) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/dev") else { return nil }
        for name in names where name.hasPrefix("ttys") && name.dropFirst(4).allSatisfy(\.isNumber) {
            var status = stat()
            if lstat("/dev/" + name, &status) == 0, UInt32(status.st_rdev) == device { return "/dev/" + name }
        }
        return nil
    }

    /// `pid`'s controlling terminal as a device path, the key a scriptable
    /// terminal matches its surfaces by.
    public static func terminalDevice(of pid: pid_t) -> String? {
        controllingDevice(of: pid).flatMap(terminalPath(forDevice:))
    }

    /// The working directory of one of this user's processes.
    public static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// `proc_pidinfo` is denied for the root-owned `login` that Terminal and
    /// iTerm place above each shell; the process table is readable.
    private static func information(_ pid: pid_t) -> kinfo_proc? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid else { return nil }
        return info
    }
}
