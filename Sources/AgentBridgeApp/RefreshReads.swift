import AgentBridgeCore
import Foundation

/// Everything the periodic refresh reads from disk. It depends only on the
/// service and the selected session, so it can be loaded off the main thread
/// and applied on it afterwards. Each read keeps its own result so the apply
/// step reports errors exactly where the synchronous refresh did.
struct RefreshReads: Sendable {
    /// One session's reads. Each has its own result, so one that fails does not
    /// stop the others.
    struct SelectedSession: Sendable {
        var events: Result<[AuditEvent], Error>
        var memory: Result<SharedMemorySnapshot, Error>
        var handoffs: Result<[ProjectMemoryHandoff], Error>

        static func load(service: BridgeService, sessionID: UUID) -> SelectedSession {
            SelectedSession(
                events: Result { try service.events(sessionID: sessionID) },
                memory: Result { try service.sharedMemory(sessionID: sessionID) },
                handoffs: Result { try service.projectMemoryHandoffs(sessionID: sessionID) }
            )
        }
    }

    /// The session the selected-session reads belong to: the selection, or the
    /// first session when nothing is selected yet.
    var sessionID: UUID?
    var settings: Result<BridgeSettings, Error>
    var accountProfiles: Result<[AgentProvider: [AccountProfile]], Error>
    var selectedProfileIDs: Result<[AgentProvider: UUID], Error>
    var sessions: Result<[SessionRecord], Error>
    var discussions: Result<[DiscussionRecord], Error>
    var taskRecords: Result<[ParallelTaskRecord], Error>
    var autonomousRuns: Result<[AutonomousRunRecord], Error>
    var activeExtensions: Result<[ActiveExtensionConfigurationSummary], Error>
    /// The last saved `/usage` report for each provider's selected account.
    var savedUsageReports: [ProviderUsageReport]
    var selected: SelectedSession?

    static func load(service: BridgeService, selectedSessionID: UUID?) -> RefreshReads {
        let sessions = Result { try service.sessions() }
        let sessionID = selectedSessionID ?? (try? sessions.get())?.first?.id
        let selected = sessionID.map { SelectedSession.load(service: service, sessionID: $0) }
        let selectedProfileIDs = Result {
            var ids: [AgentProvider: UUID] = [:]
            for provider in AgentProvider.allCases { ids[provider] = try service.selectedAccountProfile(provider: provider).id }
            return ids
        }
        return RefreshReads(
            sessionID: sessionID,
            settings: Result { try service.settings() },
            accountProfiles: Result {
                var profiles: [AgentProvider: [AccountProfile]] = [:]
                for provider in AgentProvider.allCases { profiles[provider] = try service.accountProfiles(provider: provider) }
                return profiles
            },
            selectedProfileIDs: selectedProfileIDs,
            sessions: sessions,
            discussions: Result { try service.discussions() },
            taskRecords: Result { try service.taskRecords() },
            autonomousRuns: Result { try service.autonomousRuns() },
            activeExtensions: Result { try service.activeExtensionConfigurations() },
            savedUsageReports: ((try? selectedProfileIDs.get()) ?? [:]).compactMap { provider, profileID in
                service.latestProviderUsageReport(provider: provider, profileID: profileID)
            },
            selected: selected
        )
    }
}
