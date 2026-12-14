import Foundation

/// 设备升级态 FTP（29421，根目录 /）
/// 纪律（与 Android 版一致）：
/// - 不用 SIZE 命令，大小从 LIST 行里读；
/// - 一次会话只用一次 PASV ⇒ 每个文件单独开控制连接；
/// - PASV 返回的 IP 若与控制连接不一致且不是 0.0.0.0，一律改用控制连接 IP（不信任设备乱报）；
/// - 数据连接必须读到 EOF，控制连接必须收到 226 才算这个文件成功。
final class FtpClient {
    static let port = 29421
    static let user = "ninebotroot"
    static let pass = "ninebot888"

    struct Node {
        let name: String
        let kind: String     // "-" 文件 / "b" 块设备 / "d" 目录 / "c" 字符设备
        let size: Int64
        var readable: Bool { kind == "-" || kind == "b" }
    }

    struct RetrieveResult {
        var ok: Bool
        var bytes: Int64
        var expected: Int64
        var reason: String
    }

    private let ctrl: Sock
    private(set) var lastError: String = ""

    private init(host: String) { ctrl = Sock(host: host, port: FtpClient.port) }

    static func login(host: String = DeviceNet.host) -> FtpClient? {
        let f = FtpClient(host: host)
        do {
            try f.ctrl.connect(timeout: 6)
            _ = try f.ctrl.recvLine()                       // 220
            guard try f.cmd("USER " + user, expect: [230, 331]) else { f.lastError = "USER 被拒"; f.close(); return nil }
            guard try f.cmd("PASS " + pass, expect: [230]) else { f.lastError = "账号/口令被拒"; f.close(); return nil }
            _ = try? f.cmd("TYPE I", expect: [200])
            return f
        } catch {
            f.lastError = "FTP 连接失败：\(error.localizedDescription)"
            f.close(); return nil
        }
    }

    private func cmd(_ c: String, expect: [Int]) throws -> Bool {
        try ctrl.send(Data((c + "\r\n").utf8))
        let r = try ctrl.recvLine()
        let code = Int(r.prefix(3)) ?? -1
        return expect.contains(code)
    }

    /// LIST 目录；complete=false 表示没收到 226 或数据连接异常，列表不可信。
    func list(_ dir: String, cancelled: () -> Bool = { false }) -> (nodes: [Node], complete: Bool) {
        var out: [Node] = []
        var data: Sock?
        var complete = false
        defer { data?.close() }
        do {
            try ctrl.send(Data(("PASV\r\n").utf8))
            let pasv = try ctrl.recvLine()
            guard let (h, p) = Self.parsePasv(pasv, controlHost: ctrl.host) else {
                lastError = "PASV 应答无法解析：\(pasv.prefix(60))"; return (out, false)
            }
            data = Sock(host: h, port: p)
            try data!.connect(timeout: 6)
            try ctrl.send(Data(("LIST " + dir + "\r\n").utf8))
            let r1 = try ctrl.recvLine()
            guard r1.hasPrefix("150") || r1.hasPrefix("125") else {
                lastError = "LIST 被拒：\(r1.prefix(60))"; return (out, false)
            }
            while true {
                if cancelled() { lastError = "已取消"; return (out, false) }
                let line: String
                do { line = try data!.recvLine() }
                catch let e as NSError {
                    if e.code == 7 { lastError = "LIST 数据连接超时"; return (out, false) }
                    break                                    // 数据连接 EOF 正常结束
                }
                let cols = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                guard cols.count >= 9 else { continue }
                var size: Int64 = -1
                for i in 4..<cols.count { if let v = Int64(cols[i]) { size = v; break } }
                var name = cols[8...].joined(separator: " ")
                if let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
                if name == "." || name == ".." || name.isEmpty { continue }
                let kind = String(cols[0].prefix(1))
                guard ["-", "b", "d", "c"].contains(kind) else { continue }
                out.append(Node(name: name, kind: kind, size: size))
            }
            let fin = (try? ctrl.recvLine()) ?? ""
            complete = fin.hasPrefix("226") || fin.hasPrefix("250")
            if !complete { lastError = "LIST 未收到 226（收到：\(fin.prefix(60))）" }
        } catch {
            lastError = "LIST 异常：\(error.localizedDescription)"
        }
        return (out, complete)
    }

    /// 解析 PASV 应答；IP 不合法/与控制连接不一致时回退控制连接 IP（端口仍用设备给的）。
    static func parsePasv(_ s: String, controlHost: String = DeviceNet.host) -> (String, Int)? {
        guard let a = s.firstIndex(of: "("), let b = s.firstIndex(of: ")") else { return nil }
        let nums = s[s.index(after: a)..<b].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 6, nums.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return nil }
        let port = nums[4] * 256 + nums[5]
        guard port > 0 && port < 65536 else { return nil }
        // 不信任 PASV 返回的 IP（可能报 127.0.0.1/169.254/别的网段）：一律连控制面同一主机，端口用设备给的
        return (controlHost, port)
    }

    /// 下载单个节点（独立会话）。成功才把 .part 改名成正式文件；失败保留 .part 供排查，绝不冒充有效备份。
    static func retrieve(host: String = DeviceNet.host, remote: String, to url: URL,
                         expected: Int64 = -1, cancelled: () -> Bool = { false }) -> RetrieveResult {
        if remote.contains("..") || remote.hasSuffix("/") {
            return RetrieveResult(ok: false, bytes: 0, expected: expected, reason: "非法路径")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            return RetrieveResult(ok: false, bytes: 0, expected: expected, reason: "目标已存在，拒绝覆盖")
        }
        let part = url.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)          // 只清理自己的未完成临时文件
        guard let f = login(host: host) else {
            return RetrieveResult(ok: false, bytes: 0, expected: expected, reason: "登录失败")
        }
        defer { f.close() }
        var data: Sock?
        defer { data?.close() }
        do {
            try f.ctrl.send(Data(("PASV\r\n").utf8))
            let pasv = try f.ctrl.recvLine()
            guard let (h, p) = parsePasv(pasv, controlHost: host) else {
                return RetrieveResult(ok: false, bytes: 0, expected: expected, reason: "PASV 解析失败")
            }
            data = Sock(host: h, port: p)
            try data!.connect(timeout: 6)
            try f.ctrl.send(Data(("RETR " + remote + "\r\n").utf8))
            let r1 = try f.ctrl.recvLine()
            guard r1.hasPrefix("150") || r1.hasPrefix("125") else {
                return RetrieveResult(ok: false, bytes: 0, expected: expected, reason: "RETR 被拒：\(r1.prefix(40))")
            }

            FileManager.default.createFile(atPath: part.path, contents: nil)
            let handle = try FileHandle(forWritingTo: part)
            var got: Int64 = 0
            var timedOut = false
            while true {
                if cancelled() { try? handle.close(); return RetrieveResult(ok: false, bytes: got, expected: expected, reason: "已取消") }
                do {
                    let d = try data!.recv(max: 16384)
                    if d.isEmpty { break }
                    handle.write(d)
                    got += Int64(d.count)
                } catch let e as NSError {
                    if e.code == 4 { break }                    // 对端正常关闭 = 传输结束
                    timedOut = true; break                      // 超时/断网，下面的 226 一定收不到
                }
            }
            try? handle.synchronize()
            try? handle.close()

            // 数据连接结束后控制连接应回 226；收不到/收错都算失败
            var final = ""
            var complete226 = false
            for _ in 0..<3 {
                final = (try? f.ctrl.recvLine()) ?? ""
                if final.hasPrefix("226") || final.hasPrefix("250") { complete226 = true; break }
                if final.hasPrefix("4") || final.hasPrefix("5") { break }
            }

            var reason = ""
            if timedOut { reason = "数据连接超时/断网（镜像可能被截断）" }
            else if !complete226 { reason = "未收到 226 结束应答（\(final.prefix(40))）" }
            else if got <= 0 { reason = "读到 0 字节（空镜像）" }
            else if expected > 0 && got != expected { reason = "尺寸不符：LIST=\(expected) 实收=\(got)（截断/稀疏）" }
            else if dataLooksAllFF(part) { reason = "镜像全为 0xFF（无效或未编程区）" }
            guard reason.isEmpty else { return RetrieveResult(ok: false, bytes: got, expected: expected, reason: reason) }

            guard !FileManager.default.fileExists(atPath: url.path) else {
                return RetrieveResult(ok: false, bytes: got, expected: expected, reason: "目标已存在，拒绝覆盖")
            }
            try FileManager.default.moveItem(at: part, to: url)
            return RetrieveResult(ok: true, bytes: got, expected: expected, reason: "")
        } catch {
            return RetrieveResult(ok: false, bytes: 0, expected: expected, reason: "异常：\(error.localizedDescription)")
        }
    }

    /// 抽样检查首尾各 4 KB 是否全 0xFF（避免把空白 flash 当成有效备份）
    static func dataLooksAllFF(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        guard size > 0 else { return true }
        let head = h.readData(ofLength: 4096)
        if !head.isEmpty && head.contains(where: { $0 != 0xFF }) { return false }
        if size > 4096 {
            try? h.seek(toOffset: size - 4096)
            let tail = h.readData(ofLength: 4096)
            if !tail.isEmpty && tail.contains(where: { $0 != 0xFF }) { return false }
        }
        return true
    }

    func close() { ctrl.close() }
}
