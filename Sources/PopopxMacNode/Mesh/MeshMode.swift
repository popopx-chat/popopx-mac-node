//
//  MeshMode.swift
//  PopopxMacNode — P3: the three run modes (指令第十八节).
//
//  Mode 1 (discovery only) is the compile-time default and the restart default.
//  There is no automatic upgrade path: `setMode` is the only mutator and it
//  demands a named operator plus an explicit acknowledgement string. Downgrades
//  are always allowed and take effect immediately.
//

import Foundation

public enum MeshMode: String, Codable, Sendable, CaseIterable, Comparable {
    case discoveryOnly
    case trustedNodeManagement
    case controlledRemoteExecution

    private var rank: Int {
        switch self {
        case .discoveryOnly: return 0
        case .trustedNodeManagement: return 1
        case .controlledRemoteExecution: return 2
        }
    }

    public static func < (lhs: MeshMode, rhs: MeshMode) -> Bool { lhs.rank < rhs.rank }
}

public enum MeshModeError: Error, Equatable, Sendable, NodeStructuredError {
    case modeDenied(required: MeshMode, current: MeshMode)
    case acknowledgementMissing

    public var category: NodeErrorCategory {
        switch self {
        case .modeDenied: return .permission
        case .acknowledgementMissing: return .userInput
        }
    }
}

public actor MeshModeGate {
    /// The exact acknowledgement a human must type to enter Mode 2/3. A boolean
    /// default would let a caller flip it in a loop; a phrase cannot be claimed
    /// by accident.
    public static let trustedAcknowledgement = "I-TRUST-PAIRED-NODES"
    public static let executionAcknowledgement = "I-ENABLE-REMOTE-EXECUTION"

    private var mode: MeshMode
    private(set) var lastOperator: String?
    private(set) var changedAt: Date?

    public init(mode: MeshMode = .discoveryOnly) {
        self.mode = mode
    }

    public func current() -> MeshMode { mode }

    /// The single mutator. Upgrades require `acknowledgement` to equal the
    /// constant for the target mode; downgrades require nothing.
    @discardableResult
    public func setMode(_ next: MeshMode, operator name: String, acknowledgement: String? = nil, now: Date = Date()) throws -> MeshMode {
        let operatorName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !operatorName.isEmpty else {
            throw MeshModeError.acknowledgementMissing
        }
        if next > mode {
            let required: String
            switch next {
            case .trustedNodeManagement: required = Self.trustedAcknowledgement
            case .controlledRemoteExecution: required = Self.executionAcknowledgement
            case .discoveryOnly: required = ""
            }
            guard acknowledgement == required else {
                throw MeshModeError.acknowledgementMissing
            }
        }
        mode = next
        lastOperator = operatorName
        changedAt = now
        return mode
    }

    public func requireAtLeast(_ required: MeshMode) throws {
        guard mode >= required else {
            throw MeshModeError.modeDenied(required: required, current: mode)
        }
    }
}
