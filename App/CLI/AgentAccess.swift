import AppKit
import Database
import Foundation
import Shared

/// "Allow AI agents": the preference gate for `retrace sql` and `retrace mcp`. Both the CLI switch and the agent
/// switch must be on; both are off by default. Settings > Advanced and `retrace config set` change them.
public enum AgentAccess {
    public static let agentAccessKey = "enableAgentAccess"
    public static let cliEnabledKey = "enableRetraceCLI"

    public static func isAllowed(defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: cliEnabledKey) as? Bool ?? false)
            && (defaults.object(forKey: agentAccessKey) as? Bool ?? false)
    }

    public static func require(defaults: UserDefaults) throws {
        guard isAllowed(defaults: defaults) else { throw CLIError.agentAccessDisabled }
    }

    /// The command that registers the MCP server with Claude Code, for example
    /// `claude mcp add retrace -- /Applications/Retrace.app/Contents/MacOS/RetraceCLI mcp`. Other MCP clients run
    /// `<executablePath> mcp` over stdio.
    public static func mcpSetupCommand(executablePath: String, serverName: String = "retrace") -> String {
        "claude mcp add \(shellQuoted(serverName)) -- \(shellQuoted(executablePath)) mcp"
    }

    static func shellQuoted(_ value: String) -> String {
        guard value.contains(where: { !($0.isLetter || $0.isNumber || "/._-+".contains($0)) }) else { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Names of the curated agent SQL views (see `AgentSQLEngine`).
public enum AgentSQLViews {
    public static let names = AgentSQLEngine.viewNames
    public static let columns = AgentSQLEngine.viewColumns
}

/// App display names for bundle IDs, as the CLI shows them.
public enum CLIAppDisplayName {
    public static func resolve(_ bundleID: String) -> String {
        if let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
           let bundle = Bundle(url: applicationURL) {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = bundle.object(forInfoDictionaryKey: key) as? String,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return name
                }
            }
        }
        return AgentSQLEngine.defaultAppName(for: bundleID)
    }
}

// MARK: - Metrics

/// Count-only agent metrics. Requests are counted in memory (MCP) or once per process (`retrace sql`), merged into
/// a small pending dictionary in the settings suite, and written to `daily_metrics` as one row per
/// (metric, surface, tool, outcome) when an initialized CLI or the app flushes it. No query text, results or
/// frame IDs are recorded.
public enum AgentMetrics {
    static let pendingKey = "agentPendingMetricCounts"
    static let maxPendingKeys = 256

    public struct Key: Hashable, Sendable {
        public let metricType: DailyMetricsQueries.MetricType
        public let surface: String
        public let tool: String?
        public let outcome: String

        public init(metricType: DailyMetricsQueries.MetricType, surface: String, tool: String? = nil, outcome: String) {
            self.metricType = metricType
            self.surface = surface
            self.tool = tool
            self.outcome = outcome
        }

        var encoded: String {
            [metricType.rawValue, surface, tool ?? "", outcome].joined(separator: "|")
        }

        init?(encoded: String) {
            let parts = encoded.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, let type = DailyMetricsQueries.MetricType(rawValue: parts[0]) else { return nil }
            self.init(metricType: type, surface: parts[1], tool: parts[2].isEmpty ? nil : parts[2], outcome: parts[3])
        }

        var metadata: [String: Any] {
            var payload: [String: Any] = ["surface": surface, "outcome": outcome]
            if let tool { payload["tool"] = tool }
            return payload
        }
    }

    /// Adds counts to the pending dictionary. Bounded: new keys beyond `maxPendingKeys` are dropped.
    public static func addPending(_ counts: [Key: Int], defaults: UserDefaults) {
        guard !counts.isEmpty else { return }
        var pending = defaults.dictionary(forKey: pendingKey) as? [String: Int] ?? [:]
        for (key, count) in counts where count > 0 {
            let encoded = key.encoded
            if pending[encoded] == nil, pending.count >= maxPendingKeys { continue }
            pending[encoded, default: 0] += count
        }
        defaults.set(pending, forKey: pendingKey)
    }

    /// Writes pending counts as `daily_metrics` rows (metadata `{surface, tool?, outcome, count}`).
    public static func flushPending(coordinator: AppCoordinator, defaults: UserDefaults) async {
        let pending = defaults.dictionary(forKey: pendingKey) as? [String: Int] ?? [:]
        guard !pending.isEmpty else { return }
        var remaining = pending
        for (encoded, count) in pending.sorted(by: { $0.key < $1.key }) {
            guard let key = Key(encoded: encoded), count > 0 else {
                remaining.removeValue(forKey: encoded)
                continue
            }
            var payload = key.metadata
            payload["count"] = count
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  let metadata = String(data: data, encoding: .utf8) else {
                remaining.removeValue(forKey: encoded)
                continue
            }
            do {
                try await coordinator.recordMetricEvent(metricType: key.metricType, metadata: metadata)
                remaining.removeValue(forKey: encoded)
            } catch {
                break
            }
        }
        // Counts added by another process meanwhile are kept: only the flushed keys are subtracted.
        var latest = defaults.dictionary(forKey: pendingKey) as? [String: Int] ?? [:]
        for (encoded, count) in pending where remaining[encoded] == nil {
            let left = (latest[encoded] ?? 0) - count
            latest[encoded] = left > 0 ? left : nil
        }
        defaults.set(latest, forKey: pendingKey)
    }
}

// MARK: - `retrace sql`

public struct CLISQLLimitsOutput: Codable, Sendable, Equatable {
    public let maxRows: Int
    public let maxBytes: Int
    public let timeoutSeconds: Double
}

public struct CLISQLOutput: Encodable, Sendable, Equatable {
    public let columns: [String]
    public let rows: [[AgentSQLValue]]
    public let rowCount: Int
    public let truncated: Bool
    public let truncation: String?
    public let byteCount: Int
    public let elapsedMilliseconds: Int
    public let views: [String]
    public let limits: CLISQLLimitsOutput

    public init(result: AgentSQLResult, limits: AgentSQLLimits) {
        columns = result.columns
        rows = result.rows
        rowCount = result.rows.count
        truncated = result.truncated
        truncation = result.truncation?.rawValue
        byteCount = result.byteCount
        elapsedMilliseconds = result.elapsedMilliseconds
        views = AgentSQLEngine.viewNames
        self.limits = CLISQLLimitsOutput(
            maxRows: limits.maxRows,
            maxBytes: limits.maxBytes,
            timeoutSeconds: limits.timeout
        )
    }
}

/// Runs agent SQL for the CLI and the MCP `sql` tool. It opens only a read-only connection
/// (`SQLiteReadOnlyConnectionFactory`) and never creates an `AppCoordinator`.
public enum RetraceAgentSQL {
    public static func openEngine(
        databasePath: String = AppPaths.databasePath,
        storageRoot: String = AppPaths.expandedStorageRoot,
        keySource: AgentSQLEngine.KeySource = .retraceSettings,
        limits: AgentSQLLimits = .standard
    ) throws -> AgentSQLEngine {
        try RetraceCLIService.requireStorageVolume(storageRoot: storageRoot)
        do {
            return try AgentSQLEngine(
                databasePath: databasePath,
                keySource: keySource,
                limits: limits,
                appNameResolver: CLIAppDisplayName.resolve
            )
        } catch let error as AgentSQLError {
            throw cliError(error)
        }
    }

    public static func execute(_ query: String, engine: AgentSQLEngine) throws -> CLISQLOutput {
        do {
            return CLISQLOutput(result: try engine.execute(query), limits: engine.limits)
        } catch let error as AgentSQLError {
            throw cliError(error)
        }
    }

    /// The outcome recorded in `agent_sql_query` for a result or error.
    public static func outcome(of result: Result<CLISQLOutput, Error>) -> String {
        switch result {
        case .success(let output):
            return output.truncated ? "truncated" : "ok"
        case .failure(let error):
            guard let cliError = error as? CLIError else { return "error" }
            switch cliError {
            case .sqlRejected(let code, _):
                switch code {
                case AgentSQLError.timedOut(seconds: 0).code: return "timeout"
                case AgentSQLError.invalidQuery(message: "").code: return "error"
                default: return "denied"
                }
            case .agentAccessDisabled: return "disabled"
            case .storageUnavailable, .databaseUnavailable: return "unavailable"
            default: return "error"
            }
        }
    }

    static func cliError(_ error: AgentSQLError) -> CLIError {
        switch error {
        case .databaseUnavailable:
            return .databaseUnavailable(error.errorDescription ?? "The Retrace database could not be opened.")
        default:
            return .sqlRejected(code: error.code, message: error.errorDescription ?? error.code)
        }
    }

    /// `retrace sql`: gate, open, run once, count the outcome.
    public static func runCommand(
        _ request: CLISQLRequest,
        defaults: UserDefaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
    ) throws -> CLISQLOutput {
        let result: Result<CLISQLOutput, Error>
        do {
            try AgentAccess.require(defaults: defaults)
            let engine = try openEngine()
            defer { engine.close() }
            result = .success(try execute(request.query, engine: engine))
        } catch {
            result = .failure(error)
        }
        let outcome = outcome(of: result)
        if outcome != "disabled" {
            AgentMetrics.addPending(
                [AgentMetrics.Key(metricType: .agentSQLQuery, surface: "cli", outcome: outcome): 1],
                defaults: defaults
            )
        }
        return try result.get()
    }
}
