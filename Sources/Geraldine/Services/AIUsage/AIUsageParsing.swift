import Foundation

enum AIUsageJSON {
    static func object(from data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func string(_ value: Any?) -> String? {
        guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return (value as? String).flatMap(Double.init)
    }

    static func dictionary(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    static func array(_ value: Any?) -> [Any]? { value as? [Any] }
    static func date(_ value: Any?) -> Date? { AIUsageResetParser.timestamp(value) }
}

enum AIUsageParser {
    private static func ready(_ provider: AICodingProvider, plan: String?, windows: [AIUsageWindow],
                              now: Date, source: String) -> Result<AIUsageSnapshot, AIUsageParseError> {
        .success(AIUsageSnapshot(provider: provider, status: .ready, plan: plan,
                                 windows: windows, fetchedAt: now, sourceLabel: source))
    }

    private static func fail(_ message: String) -> Result<AIUsageSnapshot, AIUsageParseError> {
        .failure(AIUsageParseError(message: message))
    }

    private static func firstNumber(_ object: [String: Any], _ keys: String...) -> Double? {
        for key in keys { if let value = AIUsageJSON.number(object[key]) { return value } }
        return nil
    }

    private static func firstString(_ object: [String: Any], _ keys: String...) -> String? {
        for key in keys { if let value = AIUsageJSON.string(object[key]) { return value } }
        return nil
    }

    private static func firstDate(_ object: [String: Any], _ keys: String...) -> Date? {
        for key in keys { if let value = AIUsageJSON.date(object[key]) { return value } }
        return nil
    }

    private static func quotaUsedPercent(in object: [String: Any], allowSnakeFraction: Bool) -> Double? {
        let fraction = allowSnakeFraction
            ? firstNumber(object, "remainingFraction", "remaining_fraction")
            : AIUsageJSON.number(object["remainingFraction"])
        if let fraction { return AIUsageMath.clampPercent(100 - fraction * 100) }
        if let remaining = AIUsageJSON.number(object["remainingPercent"]) {
            return AIUsageMath.clampPercent(100 - remaining)
        }
        return AIUsageJSON.number(object["usedPercent"]).map(AIUsageMath.percent(from:))
    }

    static func claude(from data: Data, now: Date = Date()) -> Result<AIUsageSnapshot, AIUsageParseError> {
        guard let json = AIUsageJSON.object(from: data) else {
            return fail("Claude usage response was not JSON.")
        }
        let known: [(String, String)] = [
            ("seven_day", "All models"), ("seven_day_overage_included", "Fable"),
            ("seven_day_fable", "Fable"), ("five_hour", "5-hour"),
            ("seven_day_sonnet", "Sonnet"), ("seven_day_opus", "Opus")
        ]
        var windows: [AIUsageWindow] = []
        var seen = Set<String>()
        func appendWindow(id: String, title: String, bucket: [String: Any]) {
            guard !seen.contains(id), let used = firstNumber(bucket, "utilization", "percent") else { return }
            seen.insert(id)
            windows.append(AIUsageWindow(id: id, title: title, usedPercent: AIUsageMath.percent(from: used),
                                         resetsAt: AIUsageJSON.date(bucket["resets_at"])))
        }
        for (key, title) in known {
            if let bucket = AIUsageJSON.dictionary(json[key]) { appendWindow(id: key, title: title, bucket: bucket) }
        }
        for (key, value) in json where key.lowercased().contains("fable") {
            if let bucket = AIUsageJSON.dictionary(value) { appendWindow(id: key, title: "Fable", bucket: bucket) }
        }
        for (index, limit) in (AIUsageJSON.array(json["limits"]) ?? []).enumerated() {
            guard let object = AIUsageJSON.dictionary(limit) else { continue }
            let scope = AIUsageJSON.dictionary(object["scope"]) ?? [:]
            let model = AIUsageJSON.dictionary(scope["model"]) ?? [:]
            let name = firstString(model, "display_name", "id")
                ?? AIUsageJSON.string(scope["model"])
                ?? AIUsageJSON.string(object["display_name"])
            guard let name, name.lowercased().contains("fable") else { continue }
            appendWindow(id: "limit-fable-\(index)", title: "Fable",
                         bucket: AIUsageJSON.dictionary(object["window"]) ?? object)
        }
        guard !windows.isEmpty else { return fail("Claude did not return any usage windows.") }
        return ready(.claude, plan: firstString(json, "subscription_type", "rate_limit_tier"),
                     windows: windows, now: now, source: "Anthropic usage")
    }

    static func codex(from data: Data, now: Date = Date()) -> Result<AIUsageSnapshot, AIUsageParseError> {
        guard let json = AIUsageJSON.object(from: data) else {
            return fail("Codex usage response was not JSON.")
        }
        let rate = AIUsageJSON.dictionary(json["rate_limit"]) ?? json
        var windows = [
            window(from: rate["primary_window"], id: "primary", title: "Session", now: now),
            window(from: rate["secondary_window"], id: "secondary", title: "Weekly", now: now)
        ].compactMap { $0 }
        for (index, extra) in (AIUsageJSON.array(rate["additional_rate_limits"]) ?? []).enumerated() {
            guard let object = AIUsageJSON.dictionary(extra) else { continue }
            let name = firstString(object, "name", "id") ?? "Model \(index + 1)"
            let nested = window(from: object["primary_window"], id: "extra-\(index)-primary", title: name, now: now)
                ?? window(from: object["secondary_window"], id: "extra-\(index)-secondary", title: name, now: now)
                ?? window(from: object, id: "extra-\(index)", title: name, now: now)
            if let nested { windows.append(nested) }
        }
        guard !windows.isEmpty else { return fail("Codex did not return any usage windows.") }
        return ready(.codex, plan: firstString(json, "plan_type", "plan"),
                     windows: windows, now: now, source: "Codex usage")
    }

    static func grok(from billing: Data, user: Data? = nil, now: Date = Date()) -> Result<AIUsageSnapshot, AIUsageParseError> {
        guard let json = AIUsageJSON.object(from: billing) else {
            return fail("Grok billing response was not JSON.")
        }
        let config = AIUsageJSON.dictionary(json["config"]) ?? json
        guard let used = firstNumber(config, "creditUsagePercent", "usagePercent") else {
            return fail("Grok did not return a usage percent.")
        }
        let period = AIUsageJSON.dictionary(config["currentPeriod"]) ?? [:]
        let periodType = (AIUsageJSON.string(period["type"]) ?? "Weekly")
            .replacingOccurrences(of: "USAGE_PERIOD_TYPE_", with: "").capitalized
        let reset = AIUsageJSON.date(period["end"]) ?? AIUsageJSON.date(config["billingPeriodEnd"])
        var windows = [AIUsageWindow(id: "pool", title: periodType.isEmpty ? "Weekly" : periodType,
                                     usedPercent: AIUsageMath.percent(from: used), resetsAt: reset)]
        for (index, product) in (AIUsageJSON.array(config["productUsage"]) ?? []).enumerated() {
            guard let object = AIUsageJSON.dictionary(product),
                  let percent = AIUsageJSON.number(object["usagePercent"]) else { continue }
            let name = AIUsageJSON.string(object["product"]) ?? "Product \(index + 1)"
            windows.append(AIUsageWindow(id: "product-\(index)", title: name.capitalized,
                                         usedPercent: AIUsageMath.percent(from: percent), resetsAt: reset))
        }
        var plan = firstString(json, "subscription_tier", "subscriptionTier")
        if let userJSON = user.flatMap(AIUsageJSON.object(from:)) {
            plan = AIUsageJSON.string(userJSON["subscriptionTier"]) ?? plan
        }
        return ready(.grok, plan: plan, windows: windows, now: now, source: "Grok usage")
    }

    static func cursor(from data: Data, now: Date = Date()) -> Result<AIUsageSnapshot, AIUsageParseError> {
        guard let json = AIUsageJSON.object(from: data) else {
            return fail("Cursor usage response was not JSON.")
        }
        let planUsage = AIUsageJSON.dictionary(json["planUsage"]) ?? AIUsageJSON.dictionary(json["individualUsage"]) ?? json
        let reset = firstDate(planUsage, "resetDate", "billingCycleEnd") ?? firstDate(json, "billingCycleEnd", "nextReset")
        let plan = firstString(json, "membershipType", "planName", "membership")
        let named: [(String, String)] = [
            ("autoPercentUsed", "Cursor models"), ("apiPercentUsed", "Other models"), ("totalPercentUsed", "Included")
        ]
        var windows = named.compactMap { key, title -> AIUsageWindow? in
            guard let used = AIUsageJSON.number(planUsage[key]) ?? AIUsageJSON.number(json[key]) else { return nil }
            return AIUsageWindow(id: key, title: title, usedPercent: AIUsageMath.percent(from: used), resetsAt: reset)
        }
        if windows.isEmpty, let remaining = percentRemaining(in: planUsage) ?? percentRemaining(in: json) {
            windows.append(AIUsageWindow(id: "included", title: "Included",
                                         usedPercent: AIUsageMath.clampPercent(100 - remaining), resetsAt: reset))
        }
        if !windows.isEmpty {
            return ready(.cursor, plan: plan, windows: windows, now: now, source: "Cursor usage")
        }
        let models = AIUsageJSON.dictionary(json["modelUsage"]) ?? json
        let modelWindows = models.compactMap { key, value -> AIUsageWindow? in
            guard let bucket = AIUsageJSON.dictionary(value),
                  let used = firstNumber(bucket, "numRequests", "used"),
                  let limit = firstNumber(bucket, "maxRequestUsage", "limit"), limit > 0 else { return nil }
            return AIUsageWindow(id: key, title: key, usedPercent: AIUsageMath.clampPercent((used / limit) * 100),
                                 resetsAt: AIUsageJSON.date(bucket["resetDate"]))
        }.sorted { $0.title < $1.title }
        guard !modelWindows.isEmpty else { return fail("Cursor did not return included usage.") }
        return ready(.cursor, plan: AIUsageJSON.string(json["membershipType"]),
                     windows: modelWindows, now: now, source: "Cursor usage")
    }

    static func antigravity(from data: Data, now: Date = Date()) -> Result<AIUsageSnapshot, AIUsageParseError> {
        guard let json = AIUsageJSON.object(from: data) else {
            return fail("Antigravity usage response was not JSON.")
        }
        var windows: [AIUsageWindow] = []
        if let credits = AIUsageJSON.number(json["availablePromptCredits"]),
           let monthly = AIUsageJSON.number(AIUsageJSON.dictionary(json["planInfo"])?["monthlyPromptCredits"]
                                            ?? json["monthlyPromptCredits"]),
           monthly > 0 {
            windows.append(AIUsageWindow(id: "prompts", title: "Prompt credits",
                                         usedPercent: AIUsageMath.clampPercent((1 - credits / monthly) * 100),
                                         resetsAt: AIUsageJSON.date(json["resetTime"])))
        }
        let models = AIUsageJSON.dictionary(json["models"])
            ?? AIUsageJSON.dictionary(AIUsageJSON.dictionary(json["userStatus"])?["models"])
            ?? AIUsageJSON.dictionary(AIUsageJSON.dictionary(json["quotaInfo"])?["models"])
        for (key, value) in models ?? [:] {
            guard let object = AIUsageJSON.dictionary(value) else { continue }
            let quota = AIUsageJSON.dictionary(object["quotaInfo"]) ?? object
            guard let used = quotaUsedPercent(in: quota, allowSnakeFraction: true) else { continue }
            windows.append(AIUsageWindow(id: key, title: firstString(object, "displayName", "label") ?? key,
                                         usedPercent: used, resetsAt: firstDate(quota, "resetTime", "reset_time")))
        }
        let buckets = AIUsageJSON.array(json["quotaSummaries"]) ?? AIUsageJSON.array(json["quotas"]) ?? []
        for (index, bucket) in buckets.enumerated() {
            guard let object = AIUsageJSON.dictionary(bucket),
                  let used = quotaUsedPercent(in: object, allowSnakeFraction: false) else { continue }
            windows.append(AIUsageWindow(id: AIUsageJSON.string(object["id"]) ?? "quota-\(index)",
                                         title: firstString(object, "displayName", "name") ?? "Quota \(index + 1)",
                                         usedPercent: used, resetsAt: AIUsageJSON.date(object["resetTime"])))
        }
        guard !windows.isEmpty else { return fail("Antigravity did not return any quota windows.") }
        let plan = AIUsageJSON.string(AIUsageJSON.dictionary(json["planInfo"])?["planType"])
            ?? AIUsageJSON.string(AIUsageJSON.dictionary(json["currentTier"])?["name"])
            ?? AIUsageJSON.string(json["planType"])
        return ready(.antigravity, plan: plan,
                     windows: windows.sorted { $0.remainingPercent < $1.remainingPercent },
                     now: now, source: "Antigravity quota")
    }

    private static func window(from raw: Any?, id: String, title: String, now: Date) -> AIUsageWindow? {
        guard let object = AIUsageJSON.dictionary(raw),
              let used = firstNumber(object, "used_percent", "usedPercent") else { return nil }
        let reset = firstDate(object, "reset_at", "resets_at")
            ?? AIUsageResetParser.countdown(object["reset_after_seconds"], now: now)
        let duration = AIUsageJSON.number(object["limit_window_seconds"])
        let windowTitle: String
        if id == "primary" || id == "secondary" {
            switch duration {
            case 18_000:  windowTitle = "5-hour"
            case 604_800: windowTitle = "Weekly"
            default:      windowTitle = AIUsageJSON.string(object["name"]) ?? title
            }
        } else {
            windowTitle = AIUsageJSON.string(object["name"]) ?? title
        }
        return AIUsageWindow(id: id, title: windowTitle, usedPercent: AIUsageMath.percent(from: used),
                             resetsAt: reset, durationSeconds: duration)
    }

    private static func percentRemaining(in object: [String: Any]) -> Double? {
        if let remaining = firstNumber(object, "remainingPercent", "remaining_percent") {
            return AIUsageMath.percent(from: remaining)
        }
        if let used = firstNumber(object, "totalPercentUsed", "usedPercent", "percentUsed") {
            return AIUsageMath.clampPercent(100 - AIUsageMath.percent(from: used))
        }
        if let remaining = AIUsageJSON.number(object["remaining"]),
           let limit = firstNumber(object, "limit", "totalSpendLimit"), limit > 0 {
            return AIUsageMath.clampPercent((remaining / limit) * 100)
        }
        if let used = firstNumber(object, "used", "totalSpend"),
           let limit = firstNumber(object, "limit", "includedSpendLimit"), limit > 0, used <= limit {
            return AIUsageMath.clampPercent((1 - used / limit) * 100)
        }
        return nil
    }
}
