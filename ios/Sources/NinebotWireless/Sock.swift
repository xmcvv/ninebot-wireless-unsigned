import Foundation

/// 极简阻塞式 TCP 客户端（Darwin socket）。OTA 与 FTP 都基于它，跑在后台队列里。
/// 注意：`send` 必须把"写不出去"当错误抛出来——旧版在 n<=0 时直接 return，会把半帧静默丢掉。
final class Sock {
    private var fd: Int32 = -1
    private(set) var host: String
    private(set) var port: Int
    private var rcvTimeout: TimeInterval = 8

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    func connect(timeout: TimeInterval = 8) throws {
        close()
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw sockError(1, "socket() 失败") }
        setOption(SO_RCVTIMEO, timeout)
        setOption(SO_SNDTIMEO, timeout)
        var noDelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            close(); throw sockError(2, "IP 非法：\(host)")
        }
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                Darwin.connect(fd, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r != 0 { close(); throw sockError(2, "connect \(host):\(port) 失败") }
    }

    /// 设置后续读写超时（OTA 各阶段不同）
    func setTimeout(_ t: TimeInterval) {
        rcvTimeout = t
        setOption(SO_RCVTIMEO, t)
        setOption(SO_SNDTIMEO, t)
    }

    private func setOption(_ name: Int32, _ t: TimeInterval) {
        var tv = timeval(tv_sec: Int(t), tv_usec: Int32((t - Double(Int(t))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, name, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func send(_ data: Data) throws {
        guard fd >= 0 else { throw sockError(3, "未连接") }
        guard !data.isEmpty else { return }
        var thrown: NSError?
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.send(fd, base.advanced(by: off), raw.count - off, 0)
                if n <= 0 {
                    thrown = sockError(3, "send 失败（已写 \(off)/\(raw.count) B）")
                    return
                }
                off += n
            }
        }
        if let e = thrown { throw e }
    }

    /// 读一次（最多 max 字节）；EOF 抛 code=4，超时/异常抛 code=6
    func recv(max: Int = 512) throws -> Data {
        guard fd >= 0 else { throw sockError(3, "未连接") }
        var buf = [UInt8](repeating: 0, count: max)
        let n = Darwin.recv(fd, &buf, max, 0)
        if n == 0 { throw sockError(4, "对端正常关闭(EOF)") }
        if n < 0 { throw sockError(6, "读取超时(\(Int(rcvTimeout))s)或连接异常") }
        return Data(buf[0..<Int(n)])
    }

    /// 精确读 n 字节（OTA 应答帧需要）
    func recvExact(_ n: Int) throws -> Data {
        var out = Data()
        while out.count < n {
            let part = try recv(max: n - out.count)
            out.append(part)
            if part.isEmpty { throw sockError(4, "响应截断") }
        }
        return out
    }

    /// FTP 用：读一行文本
    func recvLine() throws -> String {
        guard fd >= 0 else { throw sockError(3, "未连接") }
        var out = ""
        var byte = [UInt8](repeating: 0, count: 1)
        while true {
            let n = Darwin.recv(fd, &byte, 1, 0)
            if n == 0 { throw sockError(5, "FTP 对端关闭(EOF)") }
            if n < 0 { throw sockError(7, "FTP 读取超时") }
            if byte[0] == 0x0A { return out.trimmingCharacters(in: .newlines) }
            if byte[0] != 0x0D {
                if let scalar = UnicodeScalar(UInt32(byte[0])) { out.unicodeScalars.append(scalar) }
            }
        }
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    private func sockError(_ code: Int, _ msg: String) -> NSError {
        NSError(domain: "sock", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    deinit { close() }
}
