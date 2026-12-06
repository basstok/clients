import Foundation

// Source facts and one deliberate
// source action, never local Messages filing or Basstok notification setup.
enum XenForoThreadWatchState: String, Codable, Equatable, Sendable { case notWatching = "not_watching", watching }
struct XenForoThreadWatchAvailability: Decodable, Sendable {
    let thread: XenForoThreadID
    let state: XenForoThreadWatchState
}
enum XenForoThreadWatchAction: String, Encodable, Sendable {
    case watchWithoutEmail = "watch_without_email", unwatch
    var desired: XenForoThreadWatchState { self == .watchWithoutEmail ? .watching : .notWatching }
    var label: String { self == .watchWithoutEmail ? "Follow without email" : "Unfollow post" }
}
struct XenForoThreadWatchInput: Encodable, Sendable {
    let generation: String
    let thread: XenForoThreadID
    let url: String
    let source_name: String
    let action: XenForoThreadWatchAction
    let consent_version = "website-server-thread-watch-1"
}
enum XenForoThreadWatchFailure: String, Decodable, Equatable, Sendable {
    case unavailable, unsupported, sourceRejected = "source_rejected", stateChanged = "state_changed"
}
enum WebsiteThreadWatchStatus: Decodable, Equatable, Sendable {
    case notChanged(XenForoThreadWatchFailure)
    case confirmed(XenForoThreadID, XenForoThreadWatchState, url: String)
    case unconfirmed
    private enum Key: String, CodingKey { case state, failure, thread, watch_state, url }
    private struct Field: CodingKey { let stringValue: String; let intValue: Int? = nil; init?(stringValue: String) { self.stringValue = stringValue }; init?(intValue: Int) { return nil } }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: Field.self)
        let fields = try decoder.container(keyedBy: Key.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        switch try fields.decode(String.self, forKey: .state) {
        case "not_changed" where keys == ["state", "failure"]:
            self = .notChanged(try fields.decode(XenForoThreadWatchFailure.self, forKey: .failure))
        case "unconfirmed" where keys == ["state"]: self = .unconfirmed
        case "confirmed" where keys == ["state", "thread", "watch_state", "url"]:
            let child = try raw.superDecoder(forKey: Field(stringValue: "thread")!).container(keyedBy: Field.self)
            guard Set(child.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            let thread = try fields.decode(XenForoThreadID.self, forKey: .thread)
            guard validXenForoID(thread.value) else { throw BasstokTransportError.invalidResponse }
            self = .confirmed(thread, try fields.decode(XenForoThreadWatchState.self, forKey: .watch_state), url: try fields.decode(String.self, forKey: .url))
        default: throw BasstokTransportError.invalidResponse
        }
    }
}
enum WebsiteThreadWatchPresentation: Equatable {
    case changing(XenForoThreadID)
    case finished(XenForoThreadID, WebsiteThreadWatchStatus)
    var isChanging: Bool { if case .changing = self { true } else { false } }
}
struct WebsiteThreadWatchConfirmation {
    let input: XenForoThreadWatchInput
    let community: String
    let title: String
}
