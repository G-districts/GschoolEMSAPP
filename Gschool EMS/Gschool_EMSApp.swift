//
//  Gschool_EMSApp.swift
//  Gschool EMS
//
//  Created by User on 1/5/26.
//

import SwiftUI
import Combine
import UserNotifications
import Foundation
import BackgroundTasks
import UIKit

// MARK: - Notification delegate to present alerts while app is in foreground
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()
    private override init() {}

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}

// MARK: - AppDelegate (BGTaskScheduler registration)
final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {

        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared

        // Register BG tasks once
        BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundRefreshScheduler.refreshID, using: nil) { task in
            handleAppRefresh(task: task as! BGAppRefreshTask)
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundRefreshScheduler.processingID, using: nil) { task in
            handleProcessing(task: task as! BGProcessingTask)
        }

        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        // Schedule when entering background (best effort)
        BackgroundRefreshScheduler.scheduleAppRefresh()
        BackgroundRefreshScheduler.scheduleProcessing()
    }
}

@main
struct Gschool_EMSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var session = SessionViewModel()

    var body: some Scene {
        WindowGroup {
            TabView {
                RootView()
                    .environmentObject(session)
                    .tabItem { Label("Home", systemImage: "house") }

                AlertsView()
                    .environmentObject(session)
                    .tabItem { Label("Alerts", systemImage: "bell.badge") }

                SettingsView()
                    .environmentObject(session)
                    .tabItem { Label("Settings", systemImage: "gear") }
            }
            .environmentObject(session)
            .onAppear {
                NotificationManager.shared.requestAuthorization()
                AlertService.shared.consolePasscode = session.consolePasscode

                // Best effort: schedule immediately
                BackgroundRefreshScheduler.scheduleAppRefresh()
                BackgroundRefreshScheduler.scheduleProcessing()
            }
        }
    }
}

// MARK: - Session / App State
@MainActor
final class SessionViewModel: ObservableObject {
    enum Role: String, CaseIterable, Identifiable {
        case teacher
        case admin
        var id: String { rawValue }
        var displayName: String { rawValue.capitalized }
    }

    @Published var selectedRole: Role? = .teacher
    @Published var serverURL: URL = URL(string: "https://gschoolems.gdistrict.org")!
    @Published var consolePasscode: String = ""
    @Published var lastKnownAlertTimestamp: Int = 0

    @Published var currentAlertTitle: String? = nil
    @Published var currentAlertText: String? = nil

    struct AlertLogItem: Identifiable {
        let id = UUID()
        let date: Date
        let title: String
        let text: String
    }

    @Published var notificationsLog: [AlertLogItem] = []

    init() {
        if let saved = UserDefaults.standard.string(forKey: "serverURL"), let url = URL(string: saved) {
            self.serverURL = url
        }
        self.consolePasscode = UserDefaults.standard.string(forKey: "consolePasscode") ?? ""
    }

    func persistSettings() {
        UserDefaults.standard.set(serverURL.absoluteString, forKey: "serverURL")
        UserDefaults.standard.set(consolePasscode, forKey: "consolePasscode")
    }
}

// MARK: - Root
struct RootView: View {
    @EnvironmentObject private var session: SessionViewModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        DashboardView(role: .teacher)
            .task {
                await AlertService.shared.ensureContinuousPolling(using: session)
            }
            .fullScreenCover(isPresented: Binding(
                get: { session.currentAlertTitle != nil },
                set: { isPresented in
                    if !isPresented {
                        session.currentAlertTitle = nil
                        session.currentAlertText = nil
                    }
                }
            )) {
                AlertAcknowledgeView(title: session.currentAlertTitle ?? "", text: session.currentAlertText ?? "") {
                    session.currentAlertTitle = nil
                    session.currentAlertText = nil
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .background:
                    BackgroundRefreshScheduler.scheduleAppRefresh()
                    BackgroundRefreshScheduler.scheduleProcessing()
                case .inactive:
                    AlertService.shared.cancelContinuousPolling()
                case .active:
                    Task { await AlertService.shared.ensureContinuousPolling(using: session) }
                @unknown default:
                    break
                }
            }
    }
}

struct AlertsView: View {
    @EnvironmentObject private var session: SessionViewModel

    var body: some View {
        NavigationStack {
            List(session.notificationsLog.sorted(by: { $0.date > $1.date })) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(item.title).font(.headline)
                        Spacer()
                        Text(item.date.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !item.text.isEmpty {
                        Text(item.text)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            .navigationTitle("Alerts")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !session.notificationsLog.isEmpty {
                        Button("Clear") { session.notificationsLog.removeAll() }
                    }
                }
            }
        }
    }
}

// MARK: - Dashboard
struct DashboardView: View {
    let role: SessionViewModel.Role
    @ObservedObject private var alertService = AlertService.shared
    @State private var isSending = false
    @State private var lastStatus: String? = nil
    @EnvironmentObject private var session: SessionViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section("Options") {
                    Picker("Mode", selection: $alertService.mode) {
                        Label("DRILL", systemImage: "flag").tag(AlertService.Mode.drill)
                        Label("LIVE", systemImage: "exclamationmark.triangle.fill").tag(AlertService.Mode.live)
                    }
                    .pickerStyle(.segmented)

                    TextField("Zone (e.g., ALL)", text: $alertService.zone)

                    Picker("Severity", selection: $alertService.severity) {
                        Text("Low").tag("LOW")
                        Text("Medium").tag("MEDIUM")
                        Text("High").tag("HIGH")
                        Text("Critical").tag("CRITICAL")
                    }

                    TextField("Details (optional)", text: $alertService.details)
                }

                NavigationLink("Settings") { SettingsView() }

                Section("Quick Alerts") {
                    HStack { AlertButton(title: "Hold", icon: "hand.raised.fill", tint: .purple) { send(.hold) }; Spacer() }
                    HStack { AlertButton(title: "Secure", icon: "shield.fill", tint: .blue) { send(.secure) }; Spacer() }
                    HStack { AlertButton(title: "Shelter", icon: "house.fill", tint: .teal) { send(.shelter) }; Spacer() }
                    HStack { AlertButton(title: "Evacuate", icon: "figure.run", tint: .orange) { send(.evacuate) }; Spacer() }
                    HStack { AlertButton(title: "Lockdown", icon: "lock.shield.fill", tint: .red) { send(.lockdown) }; Spacer() }
                }

                Section("Custom Message") {
                    NavigationLink("Compose Message") {
                        ComposeAlertView { message in
                            send(.custom(message: message))
                        }
                    }
                }

                if let lastStatus {
                    Section("Status") {
                        Text(lastStatus).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("EMS Console")
            .tint(.orange)
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button("Resolve") { Task { await alertService.resolveCurrentAlert(using: session) } }
                }
                ToolbarItem(placement: .automatic) {
                    Button("Test Notification") {
                        NotificationManager.shared.postAlertNotification(title: "Test", body: "Test notification")
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if isSending {
                    ProgressView("Sending…")
                        .padding(12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 16)
                }
            }
#if os(iOS)
            .scrollDismissesKeyboard(.interactively)
#endif
        }
    }

    private func send(_ alert: AlertService.AlertKind) {
        isSending = true
        lastStatus = nil
        Task {
            do {
                let status = try await alertService.trigger(alert, as: role, using: session)
                await MainActor.run {
                    lastStatus = status
                    isSending = false
                }
            } catch {
                await MainActor.run {
                    lastStatus = "Failed: \(error.localizedDescription)"
                    isSending = false
                }
            }
        }
    }
}

// MARK: - Components
struct AlertButton: View {
    let title: String
    let icon: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .symbolVariant(.fill)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(tint, in: RoundedRectangle(cornerRadius: 8))
                Text(title)
                Spacer()
                Image(systemName: "paperplane.fill").foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }
}

struct ComposeAlertView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var message: String = ""
    let onSend: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Message").font(.headline)

            TextEditor(text: $message)
                .frame(minHeight: 160)
                .padding(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))

            Spacer()

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Send") {
                    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    onSend(trimmed)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .navigationTitle("Compose")
    }
}

struct AlertAcknowledgeView: View {
    let title: String
    let text: String
    let onAcknowledge: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 48, weight: .bold))
                    .foregroundStyle(.yellow)

                Text(title)
                    .font(.largeTitle).bold()
                    .multilineTextAlignment(.center)

                if !text.isEmpty {
                    Text(text)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }

                Button(action: onAcknowledge) {
                    Text("Acknowledge").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .padding()
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
            .padding(24)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var session: SessionViewModel
    @ObservedObject private var alertService = AlertService.shared

    var body: some View {
        Form {
            Section("Server") {
                TextField("Server URL", text: Binding(
                    get: { session.serverURL.absoluteString },
                    set: {
                        let input = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normalized: String
                        if input.lowercased().hasPrefix("http://") || input.lowercased().hasPrefix("https://") {
                            normalized = input
                        } else {
                            normalized = "https://" + input
                        }
                        if let u = URL(string: normalized) {
                            session.serverURL = u
                            session.persistSettings()
                        }
                    }
                ))
                .autocorrectionDisabled()
            }

            Section("Security") {
                SecureField("Console Passcode", text: $alertService.consolePasscode)
                    .onChange(of: alertService.consolePasscode) { _ in
                        session.consolePasscode = alertService.consolePasscode
                        session.persistSettings()
                    }

                Button("Save Settings") { session.persistSettings() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .navigationTitle("Settings")
    }
}

// MARK: - Background Scheduling (1 minute requests)
struct BackgroundRefreshScheduler {
    static let refreshID = "com.gschoolems.refresh"
    static let processingID = "com.gschoolems.process"

    // You can request 1 minute. iOS may still delay.
    static let earliest: TimeInterval = 60

    @MainActor static func scheduleAppRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliest)
        do {
            try BGTaskScheduler.shared.submit(request)
            print("[BGTask] Requested app refresh in ~\(Int(earliest))s")
        } catch {
            print("[BGTask] Failed to schedule app refresh:", error)
        }
    }

    @MainActor static func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: processingID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliest)
        do {
            try BGTaskScheduler.shared.submit(request)
            print("[BGTask] Requested processing in ~\(Int(earliest))s")
        } catch {
            print("[BGTask] Failed to schedule processing:", error)
        }
    }
}

// MARK: - BGTask Handlers (safe completion + expiration)
private func handleAppRefresh(task: BGAppRefreshTask) {
    BackgroundRefreshScheduler.scheduleAppRefresh()
    BackgroundRefreshScheduler.scheduleProcessing()

    let opQueue = OperationQueue()
    opQueue.maxConcurrentOperationCount = 1

    task.expirationHandler = {
        opQueue.cancelAllOperations()
    }

    let operation = BlockOperation {
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor in
            let session = SessionViewModel()
            await AlertService.shared.startOneShotPoll(using: session)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 25)
    }

    operation.completionBlock = {
        task.setTaskCompleted(success: !operation.isCancelled)
    }

    opQueue.addOperation(operation)
}

private func handleProcessing(task: BGProcessingTask) {
    BackgroundRefreshScheduler.scheduleProcessing()
    BackgroundRefreshScheduler.scheduleAppRefresh()

    let opQueue = OperationQueue()
    opQueue.maxConcurrentOperationCount = 1

    task.expirationHandler = {
        opQueue.cancelAllOperations()
    }

    let operation = BlockOperation {
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor in
            let session = SessionViewModel()
            await AlertService.shared.startOneShotPoll(using: session)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 25)
    }

    operation.completionBlock = {
        task.setTaskCompleted(success: !operation.isCancelled)
    }

    opQueue.addOperation(operation)
}

// MARK: - Alert Service
@MainActor
final class AlertService: ObservableObject {
    static let shared = AlertService()

    enum AlertKind: Equatable {
        case hold, secure, shelter, evacuate, lockdown
        case custom(message: String)

        var description: String {
            switch self {
            case .hold: return "HOLD"
            case .secure: return "SECURE"
            case .shelter: return "SHELTER"
            case .evacuate: return "EVACUATE"
            case .lockdown: return "LOCKDOWN"
            case .custom(let message): return "Custom: \(message)"
            }
        }

        var actionParam: String {
            switch self {
            case .hold: return "HOLD"
            case .secure: return "SECURE"
            case .shelter: return "SHELTER"
            case .evacuate: return "EVACUATE"
            case .lockdown: return "LOCKDOWN"
            case .custom: return "ANNOUNCEMENT"
            }
        }
    }

    enum Mode: String, CaseIterable, Identifiable {
        case drill = "DRILL"
        case live = "LIVE"
        var id: String { rawValue }
    }

    @Published var mode: Mode = .drill
    @Published var zone: String = "ALL"
    @Published var severity: String = "LOW"   // must match picker tags
    @Published var details: String = ""
    @Published var consolePasscode: String = ""

    private init() {}

    private var continuousPollingTask: Task<Void, Never>? = nil
    private var pollInFlight = false

    func trigger(_ alert: AlertKind, as role: SessionViewModel.Role, using session: SessionViewModel) async throws -> String {
        if case .custom(let message) = alert {
            try await APIClient.shared.sendAnnouncement(message: message, server: session.serverURL)
            let status = "Announcement sent by \(role.displayName) at \(Date.now.formatted(date: .omitted, time: .standard))"
            NotificationManager.shared.postAlertNotification(title: "Announcement", body: status)
            session.notificationsLog.append(.init(date: Date(), title: "Announcement", text: status))
            return status
        } else {
            let url = session.serverURL.appendingPathComponent("api/console/trigger")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !consolePasscode.isEmpty { req.setValue(consolePasscode, forHTTPHeaderField: "X-Console-Passcode") }

            let body: [String: Any] = [
                "action": alert.actionParam,
                "mode": mode.rawValue,
                "zone": zone,
                "details": details,
                "severity": severity
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

            let (_, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw APIClient.APIError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw APIClient.APIError.http(http.statusCode) }

            let status = "Sent \(alert.description) (\(mode.rawValue)) as \(role.displayName) at \(Date.now.formatted(date: .omitted, time: .standard))"
            NotificationManager.shared.postAlertNotification(title: alert.description, body: status)
            session.notificationsLog.append(.init(date: Date(), title: alert.description, text: status))
            return status
        }
    }

    func resolveCurrentAlert(using session: SessionViewModel) async {
        do {
            let url = session.serverURL.appendingPathComponent("api/console/resolve")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            if !consolePasscode.isEmpty { req.setValue(consolePasscode, forHTTPHeaderField: "X-Console-Passcode") }

            let (_, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw APIClient.APIError.invalidResponse
            }

            // No "All Clear" notification. Log only.
            let status = "Resolution posted at \(Date.now.formatted(date: .omitted, time: .standard))"
            session.notificationsLog.append(.init(date: Date(), title: "Resolution", text: status))
        } catch {
            print("Resolve failed:", error)
        }
    }

    func startOneShotPoll(using session: SessionViewModel) async {
        if pollInFlight { return }
        pollInFlight = true
        defer { pollInFlight = false }

        do {
            let latest = try await APIClient.shared.fetchLatest(server: session.serverURL)
            let ts = latest["timestamp"] as? Int ?? 0

            if ts > session.lastKnownAlertTimestamp {
                session.lastKnownAlertTimestamp = ts

                let mode = (latest["mode"] as? String) ?? "IDLE"
                let action = (latest["action"] as? String) ?? ""
                let text = (latest["text"] as? String) ?? ""
                let title = (mode == "IDLE") ? "All Clear" : "\(mode) \(action)"

                session.currentAlertTitle = (mode == "IDLE") ? nil : title
                session.currentAlertText = (mode == "IDLE") ? nil : text
                session.notificationsLog.append(.init(date: Date(), title: title, text: text))

                // Only notify for ACTIVE alerts. No "All Clear" notification.
                if mode != "IDLE" {
                    NotificationManager.shared.postAlertNotification(title: title, body: text)
                }
            }
        } catch {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled {
                print("[Polling] Cancelled (non-fatal)")
            } else {
                print("[Polling] Error:", error)
            }
        }
    }

    func ensureContinuousPolling(using session: SessionViewModel) async {
        if continuousPollingTask != nil { return }
        continuousPollingTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.startOneShotPoll(using: session)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func cancelContinuousPolling() {
        continuousPollingTask?.cancel()
        continuousPollingTask = nil
    }
}

// MARK: - API Client
struct APIClient {
    static let shared = APIClient()
    private init() {}

    enum APIError: Error { case invalidResponse, http(Int), decoding }

    func sendAnnouncement(message: String, server: URL) async throws {
        let url = server.appendingPathComponent("announce")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        let body = "message=\(percentEncode(message))"
        req.httpBody = body.data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<400).contains(http.statusCode) else { throw APIError.invalidResponse }
    }

    func fetchLatest(server: URL) async throws -> [String: Any] {
        let url = server.appendingPathComponent("api/alerts/latest")
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw APIError.invalidResponse }

        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let dict = obj else { throw APIError.decoding }
        return dict
    }

    private func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

// MARK: - Local Notifications
final class NotificationManager {
    static let shared = NotificationManager()
    private init() {}

    func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error {
                print("Notification auth error:", error)
            } else {
                print("Notifications granted:", granted)
            }
        }
    }

    func postAlertNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Gschool EMS"
        content.body = body.isEmpty ? title : "\(title): \(body)"
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Failed to schedule notification:", error)
            }
        }
    }
}

