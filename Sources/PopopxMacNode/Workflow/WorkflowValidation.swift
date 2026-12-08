//
//  WorkflowValidation.swift
//  PopopxMacNode — P4-02: DAG validation for workflow definitions.
//
//  A definition is refused as a whole when any step is unusable: an unknown
//  tool would otherwise fail at run time with the owner staring at a run that
//  cannot succeed. The checks are pure and return every finding at once, so
//  the console can show the whole list instead of one error per attempt.
//

import Foundation

public enum WorkflowValidation {
    public static let maximumSteps = 20
    public static let stepIDLimit = 24
    public static let maximumWorkflows = 24

    private static let identifierCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"
    )

    static func isIdentifier(_ raw: String, limit: Int) -> Bool {
        !raw.isEmpty && raw.count <= limit
            && raw.unicodeScalars.allSatisfy { identifierCharacters.contains($0) }
    }

    /// Every reason this definition cannot be saved. Empty means valid.
    public static func validate(
        _ definition: WorkflowDefinition,
        registeredTools: Set<String>
    ) -> [String] {
        var issues: [String] = []
        if !isIdentifier(definition.id, limit: 80) {
            issues.append("workflow id 需为 1–80 字符的字母/数字/._- / workflow id must be 1–80 characters of [A-Za-z0-9._-]")
        }
        let name = definition.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name.count > 120 {
            issues.append("名称需为 1–120 字符 / name must be 1–120 characters")
        }
        if TimeZone(identifier: definition.timezone) == nil || definition.timezone.contains(" ") {
            issues.append("未知时区 / unknown IANA timezone: \(definition.timezone)")
        }
        if let schedule = definition.schedule {
            if !(0...23).contains(schedule.hour) {
                issues.append("hour 需在 0–23 / hour must be 0–23")
            }
            if !(0...59).contains(schedule.minute) {
                issues.append("minute 需在 0–59 / minute must be 0–59")
            }
            if schedule.weekdays.count > 7 || Set(schedule.weekdays).count != schedule.weekdays.count
                || !schedule.weekdays.allSatisfy({ (1...7).contains($0) }) {
                issues.append("weekdays 需为 1–7 的无重复列表 / weekdays must be unique values in 1...7")
            }
        }
        if definition.steps.isEmpty || definition.steps.count > maximumSteps {
            issues.append("步骤数需在 1–\(maximumSteps) / steps must number 1–\(maximumSteps)")
        }

        var seen: Set<String> = []
        for step in definition.steps {
            if !isIdentifier(step.id, limit: stepIDLimit) {
                issues.append("步骤 id 需为 1–\(stepIDLimit) 字符 / step id must be 1–\(stepIDLimit) characters: \"\(step.id)\"")
            }
            if !seen.insert(step.id).inserted {
                issues.append("步骤 id 重复 / duplicate step id: \(step.id)")
            }
            if step.toolID.isEmpty || step.toolID.count > 120 {
                issues.append("步骤 \(step.id) 的 toolID 需为 1–120 字符 / toolID must be 1–120 characters")
            } else if !registeredTools.contains(step.toolID) {
                issues.append("步骤 \(step.id) 绑定了未注册工具 / step \(step.id) binds an unregistered tool: \(step.toolID)")
            }
            if !(1...3600).contains(step.timeoutSeconds) {
                issues.append("步骤 \(step.id) 的超时需在 1–3600 秒 / step \(step.id) timeout must be 1–3600 s")
            }
            if Set(step.dependsOn).count != step.dependsOn.count {
                issues.append("步骤 \(step.id) 的依赖重复 / step \(step.id) repeats a dependency")
            }
            for dependency in Set(step.dependsOn) {
                if dependency == step.id {
                    issues.append("步骤 \(step.id) 依赖自身 / step \(step.id) depends on itself")
                } else if !seen.contains(dependency) && !definition.steps.contains(where: { $0.id == dependency }) {
                    issues.append("步骤 \(step.id) 依赖不存在的步骤 / step \(step.id) depends on unknown step: \(dependency)")
                }
            }
        }
        if topologicalOrder(of: definition.steps) == nil {
            issues.append("步骤依赖成环 / the step dependencies contain a cycle")
        }
        return issues
    }

    /// Stable topological order (steps array order breaks ties). Nil on a
    /// cycle — validation reports it separately so the coordinator can never
    /// run a partial order.
    public static func topologicalOrder(of steps: [WorkflowStepDefinition]) -> [String]? {
        var indegree: [String: Int] = [:]
        var edges: [String: [String]] = [:]
        var known: Set<String> = []
        for step in steps {
            known.insert(step.id)
            indegree[step.id, default: 0] += 0
        }
        for step in steps {
            for dependency in Set(step.dependsOn) {
                guard known.contains(dependency) else { continue }
                edges[dependency, default: []].append(step.id)
                indegree[step.id, default: 0] += 1
            }
        }
        var order: [String] = []
        var ready = steps.map(\.id).filter { indegree[$0] == 0 }
        while !ready.isEmpty {
            let current = ready.removeFirst()
            order.append(current)
            for next in edges[current] ?? [] {
                indegree[next, default: 0] -= 1
                if indegree[next] == 0 { ready.append(next) }
            }
        }
        return order.count == known.count ? order : nil
    }
}
