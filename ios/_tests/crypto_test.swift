import Foundation

struct Vec: Decodable {
    let name: String
    let secret: String
    let auth: String
    let plain: String
    let wireInitial: String
    let counter: Int
    let wireSession: String
}

func unhex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        guard let b = UInt8(s[i..<j], radix: 16) else { fatalError("bad hex \(s[i..<j])") }
        out.append(b)
        i = j
    }
    return out
}

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02X", $0) }.joined() }

@main
struct CryptoTest {
    static func main() throws {
        let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "_tests/crypto_vectors.json"
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let vectors = try JSONDecoder().decode([Vec].self, from: data)

        var fails = 0
        for v in vectors {
            let crypto = NinebotCrypto(bluetoothName: v.name)
            let plain = unhex(v.plain)

            let wi = crypto.encryptInitial(plain)
            if hex(wi) != v.wireInitial.uppercased() {
                print("FAIL initial-enc \(v.name) \(v.plain.prefix(16)): got \(hex(wi)) want \(v.wireInitial)")
                fails += 1
            }
            let di = crypto.decryptInitial(wi)
            if di != plain {
                print("FAIL initial-dec \(v.name) \(v.plain.prefix(16))")
                fails += 1
            }

            crypto.establish(password16: unhex(v.secret), auth16: unhex(v.auth))
            let ws = crypto.encryptFrame(counter: v.counter, plain: plain)
            if hex(ws) != v.wireSession.uppercased() {
                print("FAIL session-enc \(v.name) ctr=\(v.counter): got \(hex(ws)) want \(v.wireSession)")
                fails += 1
            }
            let df = crypto.decryptFrame(ws)
            if !df.valid || df.counter != v.counter || df.plain != plain {
                print("FAIL session-dec \(v.name) ctr=\(v.counter) valid=\(df.valid)")
                fails += 1
            }
        }
        if fails > 0 {
            print("CRYPTO TEST FAILED: \(fails) mismatches / \(vectors.count) vectors")
            exit(1)
        }
        print("CRYPTO TEST PASS: \(vectors.count) vectors (initial + session, enc + dec)")
    }
}
