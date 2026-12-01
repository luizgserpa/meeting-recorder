import ScreenCaptureKit

enum RecordingMode {
    case audioOnly
    case videoOfApp(SCRunningApplication)
}

struct AppInfo: Identifiable {
    let id: String
    let name: String
    let app: SCRunningApplication

    var displayName: String {
        name.isEmpty ? id : name
    }
}
