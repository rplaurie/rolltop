import Foundation
import Network

/// Says when the Mac goes online or offline. It asks macOS and contacts nobody.
@MainActor
public final class NetworkWatcher {
    private let monitor = NWPathMonitor()

    public init() {}

    /// Calls `onChange` now and with every change of the network.
    public func start(onChange: @escaping @MainActor (_ isOnline: Bool) -> Void) {
        monitor.pathUpdateHandler = { path in
            let isOnline = path.status == .satisfied
            Task { @MainActor in onChange(isOnline) }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }
}
