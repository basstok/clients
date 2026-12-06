import AVFoundation

@MainActor
func requestMessageCameraAccess(available: Bool, status: AVAuthorizationStatus,
    request: () async -> Bool) async throws -> Bool {
    try Task.checkCancellation()
    guard available else { return false }
    switch status {
    case .authorized: return true
    case .notDetermined:
        let allowed = await request()
        try Task.checkCancellation()
        return allowed
    case .denied, .restricted: return false
    @unknown default: return false
    }
}
