//
//  TipReceiptSigner.swift
//  PopopxMacNode — Ed25519 signer for tip receipts.
//
//  The signing key is generated locally on first use and stored as a 0600
//  hardened file next to the gateway state. Receipts carry the public key and
//  a base64url signature over the canonical receipt body.
//

import Foundation
import CryptoKit

public struct TipReceiptSigner: Sendable {
    public let key: Curve25519.Signing.PrivateKey
    public let persisted: Bool

    public init(key: Curve25519.Signing.PrivateKey, persisted: Bool = true) {
        self.key = key
        self.persisted = persisted
    }

    public init(keyData: Data, persisted: Bool = true) {
        if let loaded = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData) {
            self.key = loaded
            self.persisted = persisted
        } else {
            self.key = Curve25519.Signing.PrivateKey()
            self.persisted = false
        }
    }

    public static func loadOrCreate(at url: URL) -> TipReceiptSigner {
        switch ApprovalKeyFile.loadOrCreate(at: url, generate: { MeshCrypto.randomBytes(32) }) {
        case .loaded(let data):
            return TipReceiptSigner(keyData: data, persisted: true)
        case .created(let data, let persisted):
            return TipReceiptSigner(keyData: data, persisted: persisted)
        }
    }

    public var publicKeyBase64URL: String {
        MeshCrypto.base64URL(key.publicKey.rawRepresentation)
    }

    public func makeReceipt(receiptID: String, orderID: String, coin: String,
                            amountDue: String, amountPaid: String, address: String,
                            paidAt: Date) -> TipReceipt {
        let body = TipReceipt.signingBody(
            receiptID: receiptID, orderID: orderID, coin: coin,
            amountDue: amountDue, amountPaid: amountPaid, address: address, paidAt: paidAt
        )
        let signature = (try? MeshCrypto.sign(body: body, key: key)) ?? ""
        return TipReceipt(
            receiptID: receiptID, orderID: orderID, coin: coin,
            amountDue: amountDue, amountPaid: amountPaid, address: address,
            paidAt: paidAt, signerPublicKey: publicKeyBase64URL, signature: signature
        )
    }

    public func validate(_ receipt: TipReceipt) -> Bool {
        receipt.signerPublicKey == publicKeyBase64URL && receipt.verifies
    }
}
