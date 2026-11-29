//
//  ExternalIMAES.swift
//  PopopxMacNode — the one block-cipher use in this feature, isolated.
//
//  WeCom's secure callback encrypts with AES-256-CBC and pads to **32** bytes,
//  not to AES's 16-byte block. `CommonCrypto`'s PKCS#7 option unpads to 16 and
//  rejects a legitimate 17–32-byte pad, so this file does the padding itself and
//  asks CommonCrypto for raw CBC. The message length inside the decrypted buffer
//  is what bounds the plaintext; the trailing CorpID is what proves the key.
//

import Foundation
import CommonCrypto

enum ExternalIMAES {
    enum Failure: Error, Equatable {
        case invalidKey
        case invalidCiphertext
        case cryptFailed(Int32)
        case malformedPayload
        case wrongCorpID
    }

    /// `EncodingAESKey` is 43 Base64 characters; appending `=` yields 32 bytes.
    static func key(from encodingAESKey: String) throws -> Data {
        let trimmed = encodingAESKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 43,
              let data = Data(base64Encoded: trimmed + "="),
              data.count == 32 else { throw Failure.invalidKey }
        return data
    }

    static func decrypt(_ ciphertext: Data, key: Data) throws -> Data {
        guard key.count == 32, !ciphertext.isEmpty, ciphertext.count % kCCBlockSizeAES128 == 0 else {
            throw Failure.invalidCiphertext
        }
        return try crypt(ciphertext, key: key, encrypt: false)
    }

    static func encrypt(_ plaintext: Data, key: Data) throws -> Data {
        guard key.count == 32, !plaintext.isEmpty else { throw Failure.invalidCiphertext }
        return try crypt(plaintext, key: key, encrypt: true)
    }

    /// WeCom's padding: 1…32 bytes, each equal to the pad length.
    static func pad(_ data: Data) -> Data {
        let remainder = data.count % 32
        let count = remainder == 0 ? 32 : 32 - remainder
        return data + Data(repeating: UInt8(count), count: count)
    }

    static func unpad(_ data: Data) -> Data? {
        guard let last = data.last else { return nil }
        let count = Int(last)
        guard (1...32).contains(count), count <= data.count else { return nil }
        guard data.suffix(count).allSatisfy({ $0 == last }) else { return nil }
        return data.dropLast(count)
    }

    private static func crypt(_ data: Data, key: Data, encrypt: Bool) throws -> Data {
        let iv = key.prefix(kCCBlockSizeAES128)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var written = 0
        let status = output.withUnsafeMutableBytes { outputBytes -> Int32 in
            guard let outputBase = outputBytes.bindMemory(to: UInt8.self).baseAddress else {
                return Int32(kCCParamError)
            }
            return data.withUnsafeBytes { dataBytes -> Int32 in
                guard let dataBase = dataBytes.bindMemory(to: UInt8.self).baseAddress else {
                    return Int32(kCCParamError)
                }
                return key.withUnsafeBytes { keyBytes -> Int32 in
                    guard let keyBase = keyBytes.bindMemory(to: UInt8.self).baseAddress else {
                        return Int32(kCCParamError)
                    }
                    return iv.withUnsafeBytes { ivBytes -> Int32 in
                        guard let ivBase = ivBytes.bindMemory(to: UInt8.self).baseAddress else {
                            return Int32(kCCParamError)
                        }
                        return CCCrypt(
                            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            keyBase,
                            key.count,
                            ivBase,
                            dataBase,
                            data.count,
                            outputBase,
                            outputCapacity,
                            &written
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.cryptFailed(status) }
        return output.prefix(written)
    }
}
