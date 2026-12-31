import CoreAudio
import Darwin
import Foundation

/// Observe the standalone worker, never the system microphone or keyboard.
final class StandaloneWhisperFlow {
    enum Status { case absent, running, listening }
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/whisperflow", isDirectory: true)

    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var processes = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var input = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var observed = AudioObjectID(kAudioObjectUnknown)
    private let listener: AudioObjectPropertyListenerBlock

    /// Optional, owner-only channel from WhisperFlow's existing capture. Zero ends a hold;
    /// 1...255 are peak levels, including silence. No audio or text is sent or stored.
    static func observeLevels(in directory: URL, receive: @escaping (Double?) -> Void) -> DispatchSourceRead? {
        let path = directory.appendingPathComponent(".vaulty-levels").path
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              mkfifo(path, 0o600) == 0 || errno == EEXIST else { return nil }
        let fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            return nil
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 256)
            let count = read(fd, &bytes, bytes.count)
            guard count > 0 else { return }
            // Coalesce a backlog rather than replaying old speech after a busy main loop.
            let last = bytes[count - 1]
            receive(last == 0 ? nil : Double(last - 1) / 254)
        }
        source.setCancelHandler { close(fd) }
        source.activate()
        return source
    }

    init(onChange: @escaping () -> Void) {
        listener = { _, _ in onChange() }
        if #available(macOS 14.2, *) {
            AudioObjectAddPropertyListenerBlock(system, &processes, .main, listener)
        }
    }

    deinit {
        if #available(macOS 14.2, *) {
            AudioObjectRemovePropertyListenerBlock(system, &processes, .main, listener)
            observe(kAudioObjectUnknown)
        }
    }

    func status() -> Status {
        guard var pid = Self.processID() else {
            observe(kAudioObjectUnknown)
            return .absent
        }
        guard #available(macOS 14.2, *) else { return .running }
        var lookup = processes
        lookup.mSelector = kAudioHardwarePropertyTranslatePIDToProcessObject
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let result = AudioObjectGetPropertyData(system, &lookup, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        observe(result == noErr ? object : kAudioObjectUnknown)
        var active: UInt32 = 0
        guard observed != kAudioObjectUnknown,
              AudioObjectGetPropertyData(observed, &input, 0, nil, &size, &active) == noErr else { return .running }
        return active == 1 ? .listening : .running
    }

    private func observe(_ object: AudioObjectID) {
        guard object != observed else { return }
        if observed != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(observed, &input, .main, listener)
        }
        observed = kAudioObjectUnknown
        if object != kAudioObjectUnknown, AudioObjectAddPropertyListenerBlock(object, &input, .main, listener) == noErr {
            observed = object
        }
    }

    private static func processID() -> pid_t? {
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        let type = UInt32(PROC_UID_ONLY)
        let bytes = proc_listpids(type, getuid(), nil, 0)
        guard bytes > 0 else { return nil }
        let stride = MemoryLayout<pid_t>.stride
        var pids = [pid_t](repeating: 0, count: Int(bytes) / stride + 32)
        let used = proc_listpids(type, getuid(), &pids, Int32(pids.count * stride))
        guard used > 0 else { return nil }
        let folder = directory.resolvingSymlinksInPath().path
        var name = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(Int(used) / stride) {
            guard proc_name(pid, &name, UInt32(name.count)) > 0,
                  String(cString: name).lowercased().hasPrefix("python") else { continue }
            var info = proc_vnodepathinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { continue }
            let cwd = withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            // Only inspect argv for Python running in the known launcher directory.
            guard cwd == folder else { continue }
            let args = LocalToolProcessIdentity.arguments(pid).dropFirst().drop(while: { $0 == "-u" || $0 == "-B" })
            if let script = args.first, ["whisperflow.py", "./whisperflow.py", folder + "/whisperflow.py"].contains(script) {
                return pid
            }
        }
        return nil
    }
}
