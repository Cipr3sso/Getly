import CFNetwork
import Darwin
import Foundation
import Network
import Observation

@MainActor
@Observable
public final class VPNMonitor {
    public static let shared = VPNMonitor()

    public private(set) var isVPNConnected: Bool = false
    public private(set) var activeInterfaceName: String?

    @ObservationIgnored public var onVPNStateChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let monitorQueue = DispatchQueue(label: "com.getly.ios.vpnmonitor")

    private static let tunnelPrefixes = ["utun", "ipsec", "ppp", "tap", "tun", "wg"]

    private init() {
        _ = refreshStatus()
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = self?.refreshStatus()
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    @discardableResult
    public func refreshStatus() -> Bool {
        let detected = Self.detectActiveVPNInterface()
        let newConnected = detected != nil
        let changed = (newConnected != isVPNConnected)

        self.activeInterfaceName = detected
        self.isVPNConnected = newConnected

        if changed {
            onVPNStateChanged?(newConnected)
        }
        return newConnected
    }

    private static func detectActiveVPNInterface() -> String? {
        var scopedTunnelKeys = Set<String>()
        if let proxySettings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
           let scoped = proxySettings["__SCOPED__"] as? [String: Any] {
            for key in scoped.keys {
                let lower = key.lowercased()
                if tunnelPrefixes.contains(where: { lower.hasPrefix($0) }) {
                    scopedTunnelKeys.insert(lower)
                }
            }
        }

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return scopedTunnelKeys.sorted().first
        }
        defer { freeifaddrs(firstAddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let iface = current.pointee
            let flags = Int32(iface.ifa_flags)
            let isUpAndRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)

            if isUpAndRunning, let cName = iface.ifa_name {
                let name = String(cString: cName)
                let lower = name.lowercased()
                let isTunnelName = tunnelPrefixes.contains(where: { lower.hasPrefix($0) })

                if isTunnelName, let sa = iface.ifa_addr {
                    let family = sa.pointee.sa_family
                    let hasRoutableIP = (family == UInt8(AF_INET) || family == UInt8(AF_INET6))
                    if scopedTunnelKeys.contains(lower) {
                        return name
                    }
                    // Explicit non-utun tunnel interfaces (ipsec/ppp/wg/tun/tap) with an IP
                    if !lower.hasPrefix("utun") && hasRoutableIP {
                        return name
                    }
                    // utun with an IPv4 address (real VPN tunnel rather than internal IPv6 link-local)
                    if lower.hasPrefix("utun") && family == UInt8(AF_INET) {
                        return name
                    }
                }
            }
            ptr = iface.ifa_next
        }

        return scopedTunnelKeys.sorted().first
    }
}
