import Foundation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import Supabase

@MainActor
final class PresenceService {
    static let shared = PresenceService()

    private let deviceKeyDefaultsKey = "liberons.presence.device-key"
    private var foregroundID: UUID?
    private var sequence: Int64 = 0
    private var heartbeatTask: Task<Void, Never>?
    private var lastTouch: TimeInterval = -.infinity
    private var userID: UUID?

    private init() {}

    func start(for userID: UUID?) {
        guard let userID, UIApplication.shared.applicationState == .active else { return }
        guard self.userID != userID || foregroundID == nil else { return }
        stop()
        self.userID = userID
        let id = UUID()
        foregroundID = id
        sequence = 0
        lastTouch = -.infinity
        Task { await registerDeviceDetails(for: userID) }
        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // A UIKit transition can end the loop before SwiftUI observes scenePhase.
                // Release the dead lease so the next activation always restarts it.
                if self.foregroundID == id { self.stop() }
            }
            while !Task.isCancelled, self.foregroundID == id,
                  UIApplication.shared.applicationState == .active {
                if let event = self.next("heartbeat") { await self.send(event) }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func stop() {
        guard let event = end() else { return }
        Task { await send(event) }
    }

    func stopBeforeSignOut() async {
        guard let event = end() else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.send(event) }
            group.addTask { try? await Task.sleep(for: .seconds(1)) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    func noteInteraction() {
        guard foregroundID != nil, UIApplication.shared.applicationState == .active else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastTouch >= 3, let event = next("interaction") else { return }
        lastTouch = now
        Task { await send(event) }
    }

    private func end() -> Event? {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        let event = next("close")
        foregroundID = nil
        userID = nil
        return event
    }

    private func next(_ kind: String) -> Event? {
        guard let foregroundID, let userID else { return nil }
        sequence += 1
        return Event(p_foreground_id: foregroundID, p_seq: sequence, p_event: kind, p_device_key: persistentDeviceKey(), p_device_type: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone", userID: userID)
    }

    private func send(_ event: Event) async {
        guard let session = try? await SupabaseService.client.auth.session,
              session.user.id == event.userID, !Task.isCancelled else { return }
        if event.p_event != "close" {
            guard event.p_foreground_id == foregroundID, UIApplication.shared.applicationState == .active else { return }
        }
        _ = try? await SupabaseService.client.rpc("liberons_record_foreground_v3", params: event).execute()
    }

    private func registerDeviceDetails(for userID: UUID) async {
        guard let session = try? await SupabaseService.client.auth.session, session.user.id == userID,
              foregroundID != nil, UIApplication.shared.applicationState == .active else { return }

        let device = UIDevice.current
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let appVersion = build.isEmpty ? version : "\(version) (\(build))"
        let type = device.userInterfaceIdiom == .pad ? "iPad" : "iPhone"

        let payload = PresencePayload(
            device_key: persistentDeviceKey(),
            device_name: device.name,
            device_type: type,
            platform: "iOS",
            app_version: appVersion,
            os_version: "iOS \(device.systemVersion)"
        )

        do {
            let _: PresenceResponse = try await SupabaseService.client.functions
                .invoke("account-presence", options: FunctionInvokeOptions(body: payload))
        } catch {
            // Presence must never interrupt the user experience.
        }
    }

    private func persistentDeviceKey() -> String {
        if let existing = UserDefaults.standard.string(forKey: deviceKeyDefaultsKey), !existing.isEmpty {
            return existing
        }
        let created = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        UserDefaults.standard.set(created, forKey: deviceKeyDefaultsKey)
        return created
    }

    private struct Event: Encodable, Sendable {
        let p_foreground_id: UUID
        let p_seq: Int64
        let p_event: String
        let p_platform = "ios"
        let p_device_key: String
        let p_device_type: String
        let userID: UUID

        enum CodingKeys: String, CodingKey {
            case p_foreground_id, p_seq, p_event, p_platform, p_device_key, p_device_type
        }
    }
}

/// Passive observation: does not recognize a competing gesture or cancel any touch.
final class LiberonsActivityTouchObserver: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        PresenceService.shared.noteInteraction()
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        PresenceService.shared.noteInteraction()
    }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

final class LiberonsActivityAnchor: UIView {
    private let observer = LiberonsActivityTouchObserver(target: nil, action: nil)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        observer.view?.removeGestureRecognizer(observer)
        guard let window else { return }
        observer.cancelsTouchesInView = false
        observer.delaysTouchesBegan = false
        observer.delaysTouchesEnded = false
        window.addGestureRecognizer(observer)
    }
}

private struct PresencePayload: Encodable {
    let device_key: String
    let device_name: String
    let device_type: String
    let platform: String
    let app_version: String
    let os_version: String
}

private struct PresenceResponse: Decodable {
    let ok: Bool
}
