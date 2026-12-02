import Darwin
import Foundation
import PacerCore

/// The terminal or editor that runs a command-line agent: the first regular
/// app above a process with that name. opencode has no link to a conversation,
/// so the best Pacer can do is the process working in the task's folder, and
/// through it the terminal that scripts its surfaces.
public enum MacCLIHostApplication {
    /// The app above the first running process named in `executables` that has one.
    public static func host(executables: Set<String>) async -> MacHostApplication? {
        await Task.detached(priority: .utility) {
            for pid in processIDs(named: executables) {
                if let application = MacHostApplication.application(above: pid) { return application }
            }
            return nil
        }.value
    }

    /// The terminal `process` owns, read off the main thread.
    public static func terminalDevice(of process: pid_t) async -> String? {
        await Task.detached(priority: .userInitiated) { () -> String? in
            let device = ProcessOwnership.terminalDevice(of: process)
            return device
        }.value
    }

    /// The process named `executable` that works in a folder called `folder`,
    /// else the first such process that owns a terminal: a daemon without one
    /// never runs the task the user clicked.
    public static func process(executable: String, folder: String?) async -> pid_t? {
        await Task.detached(priority: .utility) {
            let candidates = processIDs(named: [executable]).filter { ProcessOwnership.controllingDevice(of: $0) != nil }
            if let folder {
                if let match = candidates.first(where: { (ProcessOwnership.workingDirectory(of: $0) as NSString?)?.lastPathComponent == folder }) {
                    return match
                }
            }
            return candidates.first
        }.value
    }

    /// How `executable` is running in the folder at `directory`: whether a
    /// process that owns a terminal works there, or only ones without one.
    /// A process works in the folder when its working directory is the folder
    /// or below it. Both paths are followed through symlinks the same way, as
    /// the system names one folder differently in each (the process's working
    /// directory comes from the kernel). A session without a folder belongs
    /// to every such process.
    private static func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    package static func sessionProcess(executable: String, directory: String?) -> LocalSessionProcess {
        let processes = processIDs(named: [executable])
        let terminalElsewhere = processes.contains { ProcessOwnership.controllingDevice(of: $0) != nil }
        guard !processes.isEmpty else { return .init(presence: .absent) }
        let folder = directory.map(Self.canonical)
        func works(_ pid: pid_t) -> Bool {
            guard let folder else { return true }
            guard let working = ProcessOwnership.workingDirectory(of: pid).map(Self.canonical) else { return false }
            return working == folder || working.hasPrefix(folder + "/")
        }
        let here = processes.filter(works)
        if here.contains(where: { ProcessOwnership.controllingDevice(of: $0) != nil }) { return .init(presence: .terminal, terminalElsewhere: true) }
        return .init(presence: here.isEmpty ? .absent : .background, terminalElsewhere: terminalElsewhere)
    }

    /// The ids of this user's processes whose executable name is in `names`,
    /// newest first; the process table is read once, bounded at 4096 entries.
    static func processIDs(named names: Set<String>) -> [pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var info = [kinfo_proc](repeating: kinfo_proc(), count: min(4096, size / stride + 16))
        size = stride * info.count
        guard sysctl(&mib, 3, &info, &size, nil, 0) == 0 else { return [] }
        let used = size / stride
        let uid = getuid()
        var result: [pid_t] = []
        for index in 0..<used {
            let process = info[index]
            guard process.kp_proc.p_pid > 0, process.kp_eproc.e_ucred.cr_uid == uid else { continue }
            let name = withUnsafePointer(to: &info[index].kp_proc.p_comm) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
            }
            if names.contains(name) { result.append(process.kp_proc.p_pid) }
        }
        return result
    }
}
