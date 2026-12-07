import Foundation

struct ProcUsage: Identifiable, Hashable {
    let id: Int32
    let name: String
    let cpu: Double   // %
    let mem: Double   // %
    var executablePath: String? = nil

    /// Helpers inside the same outer app bundle belong together. Never group
    /// unrelated processes merely because their display names happen to match.
    var applicationPath: String? {
        guard let executablePath, executablePath.hasPrefix("/") else { return nil }
        let components = (executablePath as NSString).pathComponents
        guard let index = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(components.prefix(index + 1)))
    }
}

enum ProcessSampler {
    /// Top processes by CPU *and* by memory. A process that is idle but holding
    /// gigabytes of RAM never appears in a purely CPU-ranked head, so we take the
    /// top `limit` from each ranking and merge, so a caller re-sorting by either
    /// metric sees that metric's true leaders.
    ///
    /// `ps` stays the source: it is setuid root, and roughly a third of all
    /// processes (WindowServer, kernel_task and other system-owned ones) refuse
    /// per-task statistics to an unprivileged `proc_pidinfo`. One `ps` run is
    /// ranked both ways here instead of running it once per ranking.
    static func sample(limit: Int = 40) -> [ProcUsage] {
        let r = Shell.run("/bin/ps", ["-A", "-o", "pid=,pcpu=,pmem=,comm="])
        guard r.status == 0 else { return [] }
        return merge(rows: parse(r.stdout), limit: limit)
    }

    static func parse(_ output: String) -> [ProcUsage] {
        output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count >= 4,
                  let pid = Int32(parts[0]),
                  let cpu = Double(parts[1]),
                  let mem = Double(parts[2]) else { return nil }
            let command = parts[3].trimmingCharacters(in: .whitespaces)
            return ProcUsage(id: pid, name: (command as NSString).lastPathComponent, cpu: cpu, mem: mem,
                             executablePath: command)
        }
    }

    static func merge(rows: [ProcUsage], limit: Int) -> [ProcUsage] {
        var merged: [Int32: ProcUsage] = [:]
        for ranking in [rows.sorted { $0.cpu > $1.cpu }, rows.sorted { $0.mem > $1.mem }] {
            for proc in ranking.prefix(limit) where merged[proc.id] == nil {
                merged[proc.id] = proc
            }
        }
        return Array(merged.values)
    }
}
