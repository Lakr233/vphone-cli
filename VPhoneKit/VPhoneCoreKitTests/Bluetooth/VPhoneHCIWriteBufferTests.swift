import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneHCIWriteBufferTests {
    private func socketPair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (fds[0], fds[1])
    }

    @Test func `a peer that never reads gives EAGAIN and a buffer that reports close above the limit`() {
        let (local, peer) = socketPair()
        defer { close(local); close(peer) }
        _ = fcntl(local, F_SETFL, fcntl(local, F_GETFL) | O_NONBLOCK)
        var buffer = VPhoneHCIWriteBuffer(fileDescriptor: local)
        var result: Int32 = 0
        var attempts = 0
        while result == 0, attempts < 10000 {
            buffer.append(Data(repeating: 0x04, count: 4096))
            result = buffer.flush(to: local)
            attempts += 1
        }
        #expect(result == EAGAIN)
        #expect(!buffer.pending.isEmpty)
        #expect(!buffer.exceedsLimit)
        buffer.append(Data(repeating: 0x04, count: VPhoneHCIWriteBuffer.limit + 1))
        #expect(buffer.exceedsLimit)
    }

    @Test func `a closed peer gives EPIPE and the process survives`() {
        let (local, peer) = socketPair()
        defer { close(local) }
        var buffer = VPhoneHCIWriteBuffer(fileDescriptor: local)
        close(peer)
        buffer.append(Data([0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]))
        #expect(buffer.flush(to: local) == EPIPE)
    }
}
