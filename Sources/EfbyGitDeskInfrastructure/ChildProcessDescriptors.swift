import Darwin
import Foundation
import EfbyGitDeskDomain

/// Pipe() creates inheritable descriptors on macOS. The PTY's fork must never
/// see the interval between pipe creation and setting close-on-exec.
enum ChildProcessDescriptors {
    static let lock = NSLock()

    static func isolatedPipe() throws -> Pipe {
        try lock.withLock {
            let pipe = Pipe()
            for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] {
                let fd = handle.fileDescriptor
                let flags = fcntl(fd, F_GETFD)
                guard flags != -1, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) != -1 else {
                    try? pipe.fileHandleForReading.close()
                    try? pipe.fileHandleForWriting.close()
                    throw DeskError("No se pudo aislar la comunicación con Git del terminal.")
                }
            }
            return pipe
        }
    }
}
