//
//  ToolRegistry.swift
//  PopopxMacNode — P2-02: the tool catalog and its schema gate.
//
//  A tool is a descriptor, not a code path: it names one engine-scoped action
//  the node already knows how to run, the JSON shape its arguments must have,
//  its risk level and its external side-effect class. Registering a tool grants
//  nothing — execution still has to pass the capability evaluator, the approval
//  gate, idempotency and the scheduler. That separation is the point: the
//  registry answers "does this tool exist and is it healthy", never "may this
//  caller run it".
//
//  Registration cross-checks the descriptor against `EngineCapabilityCatalog`
//  (P1): an action `dispatch` does not route cannot be wrapped into a tool, a
//  destructive action cannot be registered as read-only, and the owner-approval
//  funnel of the sentinel lockdown is preserved as risk.
//
//  The schema subset is deliberately small and closed: object/string/integer/
//  number/boolean/array with required, additionalProperties, enum, length and
//  numeric bounds. `validateSchema` rejects anything outside that subset at
//  registration time instead of silently ignoring a constraint later.
//

import Foundation

// MARK: - Risk and availability

public enum ToolRiskLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case readOnly
    case lowRisk
    case sensitive
    case destructive

    private var rank: Int {
        switch self {
        case .readOnly: return 0
        case .lowRisk: return 1
        case .sensitive: return 2
        case .destructive: return 3
        }
    }

    public static func < (lhs: ToolRiskLevel, rhs: ToolRiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    /// `sensitive` and `destructive` calls need an owner decision even when
    /// the capability is green.
    public var requiresOwnerApproval: Bool { self >= .sensitive }
}

public enum ToolAvailability: String, Codable, Sendable, CaseIterable {
    case available
    case disabled
    case revoked
}

// MARK: - Schema subset

public struct ToolArrayItemSchema: Codable, Sendable, Equatable {
    public var type: String
    public var enumValues: [String]?
    public var minLength: Int?
    public var maxLength: Int?

    public init(type: String, enumValues: [String]? = nil, minLength: Int? = nil, maxLength: Int? = nil) {
        self.type = type
        self.enumValues = enumValues
        self.minLength = minLength
        self.maxLength = maxLength
    }
}

public struct ToolPropertySchema: Codable, Sendable, Equatable {
    public var type: String
    public var summary: String
    public var enumValues: [String]?
    public var minLength: Int?
    public var maxLength: Int?
    public var minimum: Double?
    public var maximum: Double?
    public var items: ToolArrayItemSchema?

    public init(
        type: String,
        summary: String = "",
        enumValues: [String]? = nil,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        minimum: Double? = nil,
        maximum: Double? = nil,
        items: ToolArrayItemSchema? = nil
    ) {
        self.type = type
        self.summary = summary
        self.enumValues = enumValues
        self.minLength = minLength
        self.maxLength = maxLength
        self.minimum = minimum
        self.maximum = maximum
        self.items = items
    }
}

public struct ToolParameterSchema: Codable, Sendable, Equatable {
    public var type: String
    public var required: [String]
    public var properties: [String: ToolPropertySchema]
    public var additionalProperties: Bool

    public init(
        type: String = "object",
        required: [String] = [],
        properties: [String: ToolPropertySchema] = [:],
        additionalProperties: Bool = false
    ) {
        self.type = type
        self.required = required
        self.properties = properties
        self.additionalProperties = additionalProperties
    }
}

public enum ToolSchemaValidator {
    public static let supportedPropertyTypes: Set<String> = ["string", "integer", "number", "boolean", "object", "array"]
    public static let supportedItemTypes: Set<String> = ["string", "integer", "number", "boolean"]

    /// Checks the *schema itself*. Runs at registration; a schema outside the
    /// subset is refused rather than partially enforced.
    public static func validateSchema(_ schema: ToolParameterSchema) -> [String] {
        var issues: [String] = []
        guard schema.type == "object" else {
            return ["schema.type must be 'object'"]
        }
        for (name, property) in schema.properties {
            guard supportedPropertyTypes.contains(property.type) else {
                issues.append("property \(name): unsupported type '\(property.type)'")
                continue
            }
            if let minLength = property.minLength, minLength < 0 {
                issues.append("property \(name): minLength < 0")
            }
            if let maxLength = property.maxLength, let minLength = property.minLength, maxLength < minLength {
                issues.append("property \(name): maxLength < minLength")
            }
            if let minimum = property.minimum, let maximum = property.maximum, maximum < minimum {
                issues.append("property \(name): maximum < minimum")
            }
            if property.enumValues != nil, property.type != "string" {
                issues.append("property \(name): enum is only supported for strings")
            }
            if let items = property.items {
                guard property.type == "array" else {
                    issues.append("property \(name): items without type 'array'")
                    continue
                }
                guard supportedItemTypes.contains(items.type) else {
                    issues.append("property \(name): unsupported items.type '\(items.type)'")
                    continue
                }
                if items.enumValues != nil, items.type != "string" {
                    issues.append("property \(name): items.enum is only supported for strings")
                }
            }
            if property.type == "array", property.items == nil {
                issues.append("property \(name): array without items")
            }
            if property.type != "string", property.minLength != nil || property.maxLength != nil {
                issues.append("property \(name): length bounds are only supported for strings")
            }
        }
        for name in schema.required where schema.properties[name] == nil {
            issues.append("required property \(name) has no declaration")
        }
        return issues
    }

    /// Checks one argument object against the schema. Returns human-readable
    /// issues; an empty array means the arguments are valid.
    public static func validate(arguments: [String: JSONValue], schema: ToolParameterSchema) -> [String] {
        var issues = validateSchema(schema)
        guard issues.isEmpty else { return issues }
        for name in schema.required where arguments[name] == nil {
            issues.append("missing required argument '\(name)'")
        }
        for (name, value) in arguments {
            guard let property = schema.properties[name] else {
                if !schema.additionalProperties {
                    issues.append("unexpected argument '\(name)'")
                }
                continue
            }
            issues.append(contentsOf: check(value: value, against: property, path: name))
        }
        return issues
    }

    private static func check(value: JSONValue, against property: ToolPropertySchema, path: String) -> [String] {
        switch property.type {
        case "string":
            guard case let .string(text) = value else {
                return ["argument '\(path)' must be a string"]
            }
            var issues: [String] = []
            if let allowed = property.enumValues, !allowed.contains(text) {
                issues.append("argument '\(path)' must be one of \(allowed.joined(separator: ", "))")
            }
            if let minLength = property.minLength, text.count < minLength {
                issues.append("argument '\(path)' is shorter than \(minLength)")
            }
            if let maxLength = property.maxLength, text.count > maxLength {
                issues.append("argument '\(path)' is longer than \(maxLength)")
            }
            return issues
        case "integer":
            guard case let .int(number) = value else {
                return ["argument '\(path)' must be an integer"]
            }
            return numericIssues(Double(number), property, path)
        case "number":
            let number: Double
            switch value {
            case let .int(v): number = Double(v)
            case let .double(v): number = v
            default: return ["argument '\(path)' must be a number"]
            }
            return numericIssues(number, property, path)
        case "boolean":
            guard case .bool = value else {
                return ["argument '\(path)' must be a boolean"]
            }
            return []
        case "array":
            guard case let .array(items) = value else {
                return ["argument '\(path)' must be an array"]
            }
            guard let itemSchema = property.items else {
                return []
            }
            var issues: [String] = []
            for (index, item) in items.enumerated() {
                switch itemSchema.type {
                case "string":
                    guard case let .string(text) = item else {
                        issues.append("argument '\(path)[\(index)]' must be a string")
                        continue
                    }
                    if let allowed = itemSchema.enumValues, !allowed.contains(text) {
                        issues.append("argument '\(path)[\(index)]' must be one of \(allowed.joined(separator: ", "))")
                    }
                    if let minLength = itemSchema.minLength, text.count < minLength {
                        issues.append("argument '\(path)[\(index)]' is shorter than \(minLength)")
                    }
                    if let maxLength = itemSchema.maxLength, text.count > maxLength {
                        issues.append("argument '\(path)[\(index)]' is longer than \(maxLength)")
                    }
                case "integer":
                    guard case .int = item else {
                        issues.append("argument '\(path)[\(index)]' must be an integer")
                        continue
                    }
                case "number":
                    switch item {
                    case .int, .double: break
                    default: issues.append("argument '\(path)[\(index)]' must be a number")
                    }
                case "boolean":
                    guard case .bool = item else {
                        issues.append("argument '\(path)[\(index)]' must be a boolean")
                        continue
                    }
                default:
                    issues.append("argument '\(path)[\(index)]' has an unsupported items type")
                }
            }
            return issues
        case "object":
            guard case .object = value else {
                return ["argument '\(path)' must be an object"]
            }
            return []
        default:
            return ["argument '\(path)' has an unsupported type"]
        }
    }

    private static func numericIssues(_ number: Double, _ property: ToolPropertySchema, _ path: String) -> [String] {
        var issues: [String] = []
        if let minimum = property.minimum, number < minimum {
            issues.append("argument '\(path)' is below \(minimum)")
        }
        if let maximum = property.maximum, number > maximum {
            issues.append("argument '\(path)' is above \(maximum)")
        }
        return issues
    }
}

// MARK: - Descriptor

public struct ToolDescriptor: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var version: String
    public var summary: String
    public var inputSchema: ToolParameterSchema
    public var outputSchema: ToolParameterSchema?
    /// Capability operations this tool needs (`engine.invoke` by default).
    public var requiredOperations: [String]
    /// The lease must allow this engine; the tool executes its action.
    public var engineScope: EngineKind
    public var engineAction: String
    public var risk: ToolRiskLevel
    public var timeoutSeconds: Int
    public var maxPayloadBytes: Int
    public var externalSideEffect: ExternalSideEffectKind
    public var availability: ToolAvailability
    public var owner: String
    public var builtIn: Bool
    public var revokedAt: Date?

    public init(
        id: String,
        name: String,
        version: String,
        summary: String,
        inputSchema: ToolParameterSchema,
        outputSchema: ToolParameterSchema? = nil,
        requiredOperations: [String] = ["engine.invoke"],
        engineScope: EngineKind,
        engineAction: String,
        risk: ToolRiskLevel,
        timeoutSeconds: Int = 120,
        maxPayloadBytes: Int = 262_144,
        externalSideEffect: ExternalSideEffectKind = .none,
        availability: ToolAvailability = .available,
        owner: String = "node",
        builtIn: Bool = true,
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.requiredOperations = requiredOperations
        self.engineScope = engineScope
        self.engineAction = engineAction
        self.risk = risk
        self.timeoutSeconds = timeoutSeconds
        self.maxPayloadBytes = maxPayloadBytes
        self.externalSideEffect = externalSideEffect
        self.availability = availability
        self.owner = owner
        self.builtIn = builtIn
        self.revokedAt = revokedAt
    }

    /// The guarantee this tool can offer *without* a caller key.
    public var unkeyedGuarantee: ExecutionGuarantee {
        ExternalSideEffectKind.forTool(sideEffect: externalSideEffect, hasIdempotencyKey: false)
    }
}

public struct ToolPreparation: Sendable, Equatable {
    public var descriptor: ToolDescriptor
    public var argumentBytes: Int
    public var requiresOwnerApproval: Bool
    public var guarantee: ExecutionGuarantee
}

public struct ToolAuditEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var verb: String
    public var toolID: String
    public var outcome: String
    public var detail: String

    public init(at: Date, verb: String, toolID: String, outcome: String, detail: String = "") {
        self.at = at
        self.verb = verb
        self.toolID = toolID
        self.outcome = outcome
        self.detail = detail
    }
}

// MARK: - Errors

public enum ToolRegistryError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidDescriptor(String)
    case duplicateID(String)
    case staleVersion(toolID: String, existing: String, offered: String)
    case unknownTool(String)
    case revokedTool(String)
    case unavailableTool(String)
    case invalidArguments(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidDescriptor, .duplicateID, .staleVersion, .unknownTool, .invalidArguments:
            return .userInput
        case .revokedTool, .unavailableTool, .ledgerReadOnly:
            return .permission
        }
    }
}

// MARK: - Registry

public actor ToolRegistry {
    public static let auditLimit = 256
    public static let toolLimit = 256

    struct LedgerState: Codable {
        var tools: [ToolDescriptor]
        var audit: [ToolAuditEvent]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var tools: [ToolDescriptor]
    private var audit: [ToolAuditEvent]
    private var writesBlocked: Bool
    private let ledgerWarning: String?

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(tools: [], audit: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        self.tools = loaded.state.tools
        self.audit = Array(loaded.state.audit.suffix(Self.auditLimit))
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? { ledgerWarning }

    public func isReadOnly() -> Bool { writesBlocked }

    /// P4-10: the registration check set as a public dry-run seam. Same code
    /// `register` runs; it validates a candidate without touching the ledger.
    public static func registrationIssues(for descriptor: ToolDescriptor) -> [String] {
        issues(in: descriptor)
    }

    // MARK: Reads

    public func descriptor(id: String) -> ToolDescriptor? {
        tools.first { $0.id == id }
    }

    public func allTools() -> [ToolDescriptor] { tools }

    public func availableTools() -> [ToolDescriptor] {
        tools.filter { $0.availability == .available && $0.revokedAt == nil }
    }

    public func auditEvents(limit: Int = 50) -> [ToolAuditEvent] {
        Array(audit.suffix(max(0, limit)))
    }

    // MARK: Mutations

    @discardableResult
    public func register(_ descriptor: ToolDescriptor, source: String = "console") throws -> ToolDescriptor {
        let now = clock()
        let issues = Self.issues(in: descriptor)
        guard issues.isEmpty else {
            throw ToolRegistryError.invalidDescriptor(issues.joined(separator: "; "))
        }
        var stored = descriptor
        var nextTools = tools
        if let index = nextTools.firstIndex(where: { $0.id == descriptor.id }) {
            let existing = nextTools[index]
            if existing.revokedAt != nil {
                throw ToolRegistryError.revokedTool(descriptor.id)
            }
            guard let offered = SemanticVersion(descriptor.version),
                  let current = SemanticVersion(existing.version) else {
                throw ToolRegistryError.invalidDescriptor("version must be x.y.z")
            }
            guard offered != current else {
                throw ToolRegistryError.duplicateID(descriptor.id)
            }
            guard offered > current else {
                throw ToolRegistryError.staleVersion(
                    toolID: descriptor.id,
                    existing: existing.version,
                    offered: descriptor.version
                )
            }
            stored.revokedAt = nil
            nextTools[index] = stored
        } else {
            guard nextTools.count < Self.toolLimit else {
                throw ToolRegistryError.invalidDescriptor("tool catalog is full (\(Self.toolLimit))")
            }
            nextTools.append(stored)
        }
        try persist(tools: nextTools, events: [ToolAuditEvent(
            at: now, verb: "register", toolID: stored.id, outcome: "ok",
            detail: "v\(stored.version) risk=\(stored.risk.rawValue) engine=\(stored.engineScope.rawValue) source=\(source)"
        )])
        return stored
    }

    @discardableResult
    public func revoke(id: String, source: String = "console") throws -> ToolDescriptor {
        let now = clock()
        guard let index = tools.firstIndex(where: { $0.id == id }) else {
            throw ToolRegistryError.unknownTool(id)
        }
        if tools[index].revokedAt == nil {
            var nextTools = tools
            nextTools[index].revokedAt = now
            nextTools[index].availability = .revoked
            try persist(tools: nextTools, events: [ToolAuditEvent(
                at: now, verb: "revoke", toolID: id, outcome: "ok", detail: "source=\(source)"
            )])
        }
        return tools.first { $0.id == id } ?? tools[index]
    }

    @discardableResult
    public func setAvailability(_ availability: ToolAvailability, id: String, source: String = "console") throws -> ToolDescriptor {
        let now = clock()
        guard let index = tools.firstIndex(where: { $0.id == id }) else {
            throw ToolRegistryError.unknownTool(id)
        }
        guard tools[index].revokedAt == nil else {
            throw ToolRegistryError.revokedTool(id)
        }
        var nextTools = tools
        nextTools[index].availability = availability
        try persist(tools: nextTools, events: [ToolAuditEvent(
            at: now, verb: "availability", toolID: id, outcome: availability.rawValue, detail: "source=\(source)"
        )])
        return tools[index]
    }

    public func deregister(id: String, source: String = "console") throws {
        let now = clock()
        guard tools.contains(where: { $0.id == id }) else {
            throw ToolRegistryError.unknownTool(id)
        }
        try persist(tools: tools.filter { $0.id != id }, events: [ToolAuditEvent(
            at: now, verb: "deregister", toolID: id, outcome: "ok", detail: "source=\(source)"
        )])
    }

    // MARK: Runtime preparation

    /// The only path from a tool call to an executable description. Validates
    /// existence, revocation, availability and the argument schema, and
    /// answers with the effective timeout/risk/side-effect the pipeline must
    /// honour. It never executes anything.
    public func prepare(id: String, arguments: [String: JSONValue]) throws -> ToolPreparation {
        guard let descriptor = descriptor(id: id) else {
            throw ToolRegistryError.unknownTool(id)
        }
        if descriptor.revokedAt != nil || descriptor.availability == .revoked {
            throw ToolRegistryError.revokedTool(id)
        }
        guard descriptor.availability == .available else {
            throw ToolRegistryError.unavailableTool(id)
        }
        let issues = ToolSchemaValidator.validate(arguments: arguments, schema: descriptor.inputSchema)
        guard issues.isEmpty else {
            throw ToolRegistryError.invalidArguments(issues.prefix(8).joined(separator: "; "))
        }
        let bytes: Int
        do {
            bytes = try NodeJSON.encoder().encode(JSONValue.object(arguments)).count
        } catch {
            throw ToolRegistryError.invalidArguments("arguments are not JSON-encodable")
        }
        guard bytes <= descriptor.maxPayloadBytes else {
            throw ToolRegistryError.invalidArguments("payload \(bytes) B > limit \(descriptor.maxPayloadBytes) B")
        }
        return ToolPreparation(
            descriptor: descriptor,
            argumentBytes: bytes,
            requiresOwnerApproval: descriptor.risk.requiresOwnerApproval,
            guarantee: descriptor.unkeyedGuarantee
        )
    }

    // MARK: Validation

    static func issues(in descriptor: ToolDescriptor) -> [String] {
        var issues: [String] = []
        let idShape = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        if descriptor.id.isEmpty || descriptor.id.count > 120
            || !descriptor.id.unicodeScalars.allSatisfy({ idShape.contains($0) }) {
            issues.append("id must be 1–120 chars of [A-Za-z0-9._-]")
        }
        if descriptor.name.isEmpty || descriptor.name.count > 120 {
            issues.append("name must be 1–120 characters")
        }
        if SemanticVersion(descriptor.version) == nil {
            issues.append("version must be x.y.z")
        }
        if descriptor.owner.isEmpty {
            issues.append("owner is required")
        }
        if descriptor.timeoutSeconds < 1 || descriptor.timeoutSeconds > 86_400 {
            issues.append("timeoutSeconds must be 1–86400")
        }
        if descriptor.maxPayloadBytes < 1 || descriptor.maxPayloadBytes > 8 * 1_048_576 {
            issues.append("maxPayloadBytes must be 1 B – 8 MiB")
        }
        if descriptor.availability == .revoked {
            issues.append("a new registration cannot be revoked")
        }
        issues.append(contentsOf: ToolSchemaValidator.validateSchema(descriptor.inputSchema))
        if let outputSchema = descriptor.outputSchema {
            issues.append(contentsOf: ToolSchemaValidator.validateSchema(outputSchema).map { "output schema: \($0)" })
        }
        // Cross-check against the routing table P1 pinned. A tool may not
        // advertise an action `dispatch` cannot route, nor downgrade a
        // destructive action's risk.
        if let capability = EngineCapabilityCatalog.capability(for: descriptor.engineScope, action: descriptor.engineAction) {
            if capability.destructive, descriptor.risk != .destructive {
                issues.append("engine action \(capability.action) is destructive; risk must be destructive")
            }
            if capability.requiresOwnerApproval, descriptor.risk < .sensitive {
                issues.append("engine action \(capability.action) requires owner approval; risk must be at least sensitive")
            }
        } else {
            issues.append("engine \(descriptor.engineScope.rawValue) does not route action '\(descriptor.engineAction)'")
        }
        if !descriptor.requiredOperations.contains("engine.invoke") {
            issues.append("an engine-backed tool must require the engine.invoke operation")
        }
        return issues
    }

    // MARK: Persistence

    private func persist(tools nextTools: [ToolDescriptor], events: [ToolAuditEvent]) throws {
        guard !writesBlocked else {
            throw ToolRegistryError.ledgerReadOnly(ledgerWarning ?? "ledger is read-only")
        }
        var nextAudit = audit
        nextAudit.append(contentsOf: events)
        if nextAudit.count > Self.auditLimit {
            nextAudit.removeFirst(nextAudit.count - Self.auditLimit)
        }
        let state = LedgerState(tools: nextTools, audit: nextAudit)
        do {
            try ledger.save(state)
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
        self.tools = nextTools
        self.audit = nextAudit
    }
}
