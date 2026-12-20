import Foundation

/// Cross-platform reference contract. Only commands and routes already present in
/// the verified NinebotDebug-iOS and PC reference implementations are allowed.
enum ReferenceContract {
    static let source = "Boos4721/NinebotDebug-iOS @ 9fa9435c0b2533557d3bddb273c895194556317f"
    static let themeReference = "项目 nbfw.py / current Flasher.swift"
    static let themeCommands = [UInt8(0x76), UInt8(0x77), UInt8(0x78), UInt8(0x8B)]
    static let tftBoard: UInt8 = 0x23
    static let disBoard: UInt8 = 0x01
    static let themeChunkSize = 128

    enum ContractError: LocalizedError {
        case notNTM1
        case sizeMismatch(declared: Int, actual: Int)
        case emptyIdentifier
        case invalidVersion

        var errorDescription: String? {
            switch self {
            case .notNTM1: return "主题文件不是 NTM1 容器"
            case .sizeMismatch(let declared, let actual): return "主题声明大小 \(declared) B 与实际 \(actual) B 不一致"
            case .emptyIdentifier: return "必须明确填写 res_id，禁止自动猜测"
            case .invalidVersion: return "必须明确填写 res_ver，禁止自动猜测"
            }
        }
    }

    /// Validate a theme before any device command is sent. This is deliberately
    /// limited to container integrity; res_id/res_ver still come from the user or
    /// a verified device resource table.
    static func validateTheme(_ data: Data, resID: UInt32?, resVer: UInt16?) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 0x0C,
              bytes[0] == 0x4E, bytes[1] == 0x54, bytes[2] == 0x4D, bytes[3] == 0x31 else {
            throw ContractError.notNTM1
        }
        let declared = Int(UInt32(bytes[8]) | (UInt32(bytes[9]) << 8) |
                           (UInt32(bytes[10]) << 16) | (UInt32(bytes[11]) << 24))
        guard declared == data.count else { throw ContractError.sizeMismatch(declared: declared, actual: data.count) }
        guard let resID, resID != 0 else { throw ContractError.emptyIdentifier }
        guard let resVer, resVer != 0 else { throw ContractError.invalidVersion }
    }
}
