import Foundation

/// Runs a child process with a hard deadline: stdin is written and stdout/stderr are drained while it runs,
/// SIGTERM then SIGKILL after 2 s, and the call returns even if a grandchild keeps the pipes open.
enum ProcessRunner {
    struct Output { let status: Int32; let stdout: Data; let stderr: Data; let timedOut: Bool }

    private final class Drain {
        private let lock = NSLock()
        private var data = Data()
        private let eof = DispatchSemaphore(value: 0)
        private let handle: FileHandle

        init(_ pipe: Pipe) {
            handle = pipe.fileHandleForReading
            handle.readabilityHandler = { [self] h in
                let chunk = h.availableData
                if chunk.isEmpty { h.readabilityHandler = nil; eof.signal() }
                else { lock.lock(); data.append(chunk); lock.unlock() }
            }
        }

        func finish(by deadline: DispatchTime) -> Data {
            _ = eof.wait(timeout: deadline)
            handle.readabilityHandler = nil
            lock.lock(); defer { lock.unlock() }
            return data
        }
    }

    static func stop(_ p: Process) {
        guard p.isRunning else { return }
        p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }

    /// Blocking: call off the main thread. Sets the process's three standard streams itself; throws only if it cannot start.
    /// Writing to a child that already exited needs SIGPIPE ignored (done at launch).
    static func run(_ p: Process, input: Data? = nil, timeout: TimeInterval, cancel: CancelToken? = nil) throws -> Output {
        let out = Pipe(), err = Pipe()
        let inp: Pipe? = input == nil ? nil : Pipe()
        p.standardOutput = out
        p.standardError = err
        if let inp = inp { p.standardInput = inp } else { p.standardInput = FileHandle.nullDevice }
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()

        let outDrain = Drain(out), errDrain = Drain(err)
        cancel?.onCancel { stop(p) }
        if let inp = inp, let input = input {
            DispatchQueue.global(qos: .userInitiated).async {
                try? inp.fileHandleForWriting.write(contentsOf: input)
                try? inp.fileHandleForWriting.close()
            }
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            stop(p)
            _ = exited.wait(timeout: .now() + 3)
        }
        let grace = DispatchTime.now() + (timedOut ? 0.2 : 2)
        let stdout = outDrain.finish(by: grace), stderr = errDrain.finish(by: grace)
        // terminationStatus raises if the process is still running
        return Output(status: p.isRunning ? -1 : p.terminationStatus, stdout: stdout, stderr: stderr, timedOut: timedOut)
    }
}
