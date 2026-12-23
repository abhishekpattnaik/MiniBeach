import Foundation
import Network
import Observation
import dnssd

/// Finds Macs on the local network that advertise Screen Sharing over
/// Bonjour (`_rfb._tcp`, declared in Info.plist under NSBonjourServices).
///
/// Browsing is what makes iOS show the Local Network prompt, so it starts
/// only when the user asks for it, never at launch. Connecting by typed
/// hostname or IP address does not depend on this at all.
@MainActor
@Observable
final class NearbyMacBrowser {
    struct NearbyMac: Identifiable, Hashable, Sendable {
        let name: String
        let type: String
        let domain: String
        var id: String { "\(name).\(type)\(domain)" }
    }

    enum Status: Equatable, Sendable {
        case idle
        case searching
        /// iOS refused because Local Network access is off for this app.
        case denied
        case failed(String)
    }

    private(set) var macs: [NearbyMac] = []
    private(set) var status: Status = .idle

    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        stop()
        status = .searching
        let browser = NWBrowser(for: .bonjour(type: "_rfb._tcp", domain: nil), using: NWParameters())
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.handle(state) }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> NearbyMac? in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                return NearbyMac(name: name, type: type, domain: domain)
            }
            Task { @MainActor in
                self?.macs = Array(Set(found)).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        macs = []
        status = .idle
    }

    private func handle(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            status = .searching
        case .waiting(let error), .failed(let error):
            // A denied Local Network permission is reported as a waiting
            // state with this DNS-SD error (Apple TN3179), not as a failure.
            if case .dns(let code) = error, Int(code) == kDNSServiceErr_PolicyDenied {
                status = .denied
            } else {
                status = .failed(error.localizedDescription)
            }
        case .cancelled, .setup:
            break
        @unknown default:
            break
        }
    }

    /// Turns a discovered service into a hostname and port that can be
    /// saved and dialled later, for example `mac-mini.local` and 5900.
    /// A hostname is saved, not the current IP address, because the address
    /// can change when the Mac renews its lease.
    func resolve(_ mac: NearbyMac) async -> (host: String, port: Int)? {
        await ServiceResolver().resolve(name: mac.name, type: mac.type, domain: mac.domain)
    }
}

/// One Bonjour resolve using the system DNS-SD API, which goes through the
/// system resolver and needs no multicast entitlement.
private final class ServiceResolver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MiniBeach.bonjour-resolve")
    // Touched only on `queue`.
    private var ref: DNSServiceRef?
    private var continuation: CheckedContinuation<(host: String, port: Int)?, Never>?

    func resolve(name: String, type: String, domain: String, timeout: TimeInterval = 5) async -> (host: String, port: Int)? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.continuation = continuation
                let context = Unmanaged.passUnretained(self).toOpaque()
                var newRef: DNSServiceRef?
                let error = DNSServiceResolve(&newRef, 0, 0, name, type, domain, { _, _, _, errorCode, _, hostTarget, port, _, _, context in
                    guard let context else { return }
                    let resolver = Unmanaged<ServiceResolver>.fromOpaque(context).takeUnretainedValue()
                    guard errorCode == kDNSServiceErr_NoError, let hostTarget else {
                        resolver.finish(nil)
                        return
                    }
                    var host = String(cString: hostTarget)
                    if host.hasSuffix(".") { host.removeLast() }      // drop the DNS root dot
                    // The port arrives in network byte order.
                    resolver.finish((host, Int(UInt16(bigEndian: port))))
                }, context)
                guard error == kDNSServiceErr_NoError, let newRef else {
                    finish(nil)
                    return
                }
                ref = newRef
                // Callbacks are delivered on `queue`, the same queue that
                // owns the state above.
                DNSServiceSetDispatchQueue(newRef, queue)
                queue.asyncAfter(deadline: .now() + timeout) { [self] in finish(nil) }
            }
        }
    }

    private func finish(_ result: (host: String, port: Int)?) {
        guard let continuation else { return }
        self.continuation = nil
        if let ref {
            DNSServiceRefDeallocate(ref)
            self.ref = nil
        }
        continuation.resume(returning: result)
    }
}
