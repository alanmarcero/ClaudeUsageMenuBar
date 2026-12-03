import Foundation

// Reads Claude usage the same way Claude Code's /usage does: it sends the OAuth login
// that Claude Code saves in the keychain to Anthropic's usage endpoint. This skips the
// claude.ai web login, which an SSO device check can block in an embedded web view.
// The app only reads the login. It never refreshes it, because a refresh replaces the
// token and signs Claude Code out.
enum ClaudeCodeUsageAPI {
    // cedar_ember=1 adds the redeemable resets block.
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!
    static let betaHeader = "oauth-2025-04-20"
    // The usage API lists resets only for a Claude Code User-Agent.
    // When the API returns ineligible_reason "cli_version", raise this version.
    static let userAgent = "claude-cli/2.1.333 (external, cli)"
    static let keychainService = "Claude Code-credentials"
    static let requestTimeout: TimeInterval = 20
    static let expiredLoginMessage = "Claude Code's login has expired. Open Claude Code to renew it."
    static let hiddenScopedLimits: Set<String> = ["Fable"]

    struct Login: Equatable {
        let accessToken: String
        let expiresAt: Date?
        let subscriptionType: String?
    }

    // Reads through the security tool, not SecItemCopyMatching. Claude Code writes the
    // item with that tool, so the item's access list already trusts it and no prompt
    // shows. A direct read prompts again after each update of this ad hoc signed app.
    static func readLogin() -> Login? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", keychainService, "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return parseLogin(data)
    }

    static func parseLogin(_ data: Data) -> Login? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let accessToken = oauth["accessToken"] as? String,
              !accessToken.isEmpty else {
            return nil
        }
        let expiresAt = (oauth["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return Login(accessToken: accessToken, expiresAt: expiresAt, subscriptionType: oauth["subscriptionType"] as? String)
    }

    // Returns the same dictionary shape as the page scraping scripts, so UsageService
    // handles both sources the same way.
    static func fetchResult(login: Login, now: Date = Date(), session: URLSession = .shared) async -> [String: Any] {
        if let expiresAt = login.expiresAt, expiresAt <= now {
            return result(["success": false, "error": expiredLoginMessage], debug: ["source": "claudeCodeLogin", "loginExpired": true])
        }

        var request = URLRequest(url: usageURL, timeoutInterval: requestTimeout)
        request.setValue("Bearer \(login.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            return usageResult(from: data, httpStatus: httpStatus, planName: login.subscriptionType?.capitalized)
        } catch {
            return result(
                ["success": false, "error": "Could not reach Anthropic: \(error.localizedDescription)"],
                debug: ["source": "claudeCodeLogin"]
            )
        }
    }

    // Maps the response's "limits" rows: "session" is the 5-hour limit, "weekly_all" the
    // weekly limit, and each "weekly_scoped" row a per-model weekly limit. Rows named in
    // hiddenScopedLimits are dropped.
    static func usageResult(from data: Data, httpStatus: Int, planName: String?, timeZone: TimeZone = .current) -> [String: Any] {
        let debug: [String: Any] = [
            "source": "claudeCodeLogin",
            "httpStatus": httpStatus,
            "body": String(decoding: data.prefix(4000), as: UTF8.self)
        ]
        guard httpStatus != 401 else {
            return result(["success": false, "error": expiredLoginMessage], debug: debug)
        }
        guard httpStatus == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return result(
                ["success": false, "error": "Claude usage request failed (HTTP \(httpStatus)). Will retry automatically."],
                debug: debug
            )
        }

        let limits = json["limits"] as? [[String: Any]] ?? []
        let session = limits.first { $0["kind"] as? String == "session" }
        let weekly = limits.first { $0["kind"] as? String == "weekly_all" }
        let percent = { (limit: [String: Any]?) in (limit?["percent"] as? Double).map { Int($0.rounded()) } }
        let reset = { (limit: [String: Any]?) in
            (limit?["resets_at"] as? String).flatMap { resetText(fromISODate: $0, timeZone: timeZone) }
        }
        let scopeName = { (limit: [String: Any]?) -> String? in
            let scope = limit?["scope"] as? [String: Any]
            let model = scope?["model"] as? [String: Any]
            let surface = scope?["surface"] as? [String: Any]
            return model?["display_name"] as? String ?? surface?["display_name"] as? String ?? scope?["surface"] as? String
        }
        let scoped = limits.filter {
            $0["kind"] as? String == "weekly_scoped" && !hiddenScopedLimits.contains(scopeName($0) ?? "")
        }
        let firstScoped = scoped.first
        let secondScoped = scoped.dropFirst().first
        let hasUsage = session != nil || weekly != nil

        let fields: [String: Any] = [
            "success": hasUsage,
            "error": (hasUsage ? nil : "No Claude usage limits in the response. See body in debug.") as Any,
            "percentage": percent(session) as Any,
            "resetTime": reset(session) as Any,
            "weeklyPercentage": percent(weekly) as Any,
            "weeklyResetTime": reset(weekly) as Any,
            "sonnetWeeklyPercentage": percent(firstScoped) as Any,
            "sonnetWeeklyResetTime": reset(firstScoped) as Any,
            // Scoped labels are full row titles, e.g. "Weekly (Sonnet)", so other
            // providers can reuse these rows with titles of their own.
            "sonnetWeeklyLabel": scopeName(firstScoped).map { "Weekly (\($0))" } as Any,
            "designWeeklyPercentage": percent(secondScoped) as Any,
            "designWeeklyResetTime": reset(secondScoped) as Any,
            "designWeeklyLabel": scopeName(secondScoped).map { "Weekly (\($0))" } as Any,
            "planName": planName as Any
        ]
        let resets = resetFields(from: json["cedar_ember"], timeZone: timeZone)
        let extraUsage = extraUsageFields(from: json["extra_usage"])
        return result(fields.merging(resets) { _, new in new }.merging(extraUsage) { _, new in new }, debug: debug)
    }

    // Lists one row per reset in each cedar_ember grant, as for Codex.
    static func resetFields(from block: Any?, timeZone: TimeZone) -> [String: Any] {
        // An ineligible block sets no fields, so the claude.ai page check still runs.
        guard let block = block as? [String: Any], block["eligible"] as? Bool == true else { return [:] }
        let grants = block["grants"] as? [[String: Any]] ?? []
        let resets = grants.flatMap { grant -> [[String: Any]] in
            let label = (grant["label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let expires = (grant["ends_at"] as? String).flatMap { expiryText(fromISODate: $0, timeZone: timeZone) }
            return Array(repeating: ["title": label as Any, "expires": expires as Any], count: grant["resets_left"] as? Int ?? 0)
        }
        return ["availableResets": resets.count, "resets": resets]
    }

    // Both amounts are in cents.
    // The guard skips is_enabled, which is false when extra usage cannot pay.
    static func extraUsageFields(from block: Any?) -> [String: Any] {
        guard let block = block as? [String: Any],
              let used = block["used_credits"] as? Double,
              let limit = block["monthly_limit"] as? Double, limit > 0 else { return [:] }
        return ["extraUsageUsed": used / 100, "extraUsageLimit": limit / 100]
    }

    // Formats an ISO 8601 reset time as an absolute string the countdown calculators
    // read, e.g. "Resets Oct 21, 2026 2:10 PM".
    static func resetText(fromISODate isoDate: String, timeZone: TimeZone) -> String? {
        format(isoDate, as: "MMM d, yyyy h:mm a", timeZone: timeZone).map { "Resets \($0)" }
    }

    // Formats an expiry like the Codex page, e.g. "Oct 22 at 5:12 PM EDT".
    static func expiryText(fromISODate isoDate: String, timeZone: TimeZone) -> String? {
        format(isoDate, as: "MMM d 'at' h:mm a zzz", timeZone: timeZone)
    }

    // The fraction is removed first because ISO8601DateFormatter does not accept the
    // API's 6 fraction digits. The time is rounded to the nearest minute, because the
    // API can send 06:59:59 for 07:00.
    private static func format(_ isoDate: String, as dateFormat: String, timeZone: TimeZone) -> String? {
        let withoutFraction = isoDate.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        guard let date = ISO8601DateFormatter().date(from: withoutFraction) else { return nil }
        let roundedDate = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = dateFormat
        return formatter.string(from: roundedDate)
    }

    private static func result(_ fields: [String: Any], debug: [String: Any]) -> [String: Any] {
        let debugData = (try? JSONSerialization.data(withJSONObject: debug, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return fields.merging(["debug": String(decoding: debugData, as: UTF8.self)]) { _, new in new }
    }
}
