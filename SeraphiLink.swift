// SeraphiLink.swift — セラフィ連携 (local prototype, added by apply_seraphi_link.py)
//
// While this app is in the foreground with the screen on, poll the voice
// queue on the mailbox Worker, speak the oldest queued line with the
// already-selected reference voice, then ack it. Manual synthesis, model
// storage, and reference management are untouched.
//
// Settings (server URL + passphrase) are entered once by Mama on the device.
// The passphrase lives in the Keychain; nothing secret is compiled into the
// app or committed to the repository. The passphrase travels in the
// X-Voice-Pass header over HTTPS, never in the URL.

import Foundation
import Security
import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct VoiceMessage: Decodable {
    let id: String
    let text: String
    let style: String?
    let seed: UInt32?
    let createdAt: Double?
    let expiresAt: Double
}

private struct VoiceNextResponse: Decodable {
    let ok: Bool
    let message: VoiceMessage?
    let remaining: Int?
}

private struct LinkError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class SeraphiLinkController: ObservableObject {
    /// Style Mama approved on the device for the registered reference voice.
    static let approvedStyle = "澄んでクリアな少年寄りの青年声。穏やかで落ち着いた話し方。"
    static let defaultSeed = "11"

    @Published var serverURL = ""
    @Published var passphrase = ""
    @Published private(set) var enabled = false
    @Published private(set) var status = "今は止まってるよ。つながりたい時にオンにしてね。"
    @Published private(set) var lastSpokenText: String?
    @Published private(set) var isPolling = false

    private weak var model: TrialViewModel?
    private var sceneActive = false
    private var pollTask: Task<Void, Never>?
    private var pollGeneration = 0
    private var speaking = false
    private var pendingAckID: String?
    private var failureCounts: [String: Int] = [:]
    private var seenIDs: [String] = []

    private enum Keys {
        static let serverURL = "seraphiLinkServerURL"
        static let enabled = "seraphiLinkEnabled"
        static let seenIDs = "seraphiLinkSeenIDs"
    }

    // Nonisolated because TrialView creates this controller in a
    // @StateObject default-value expression, which is a nonisolated
    // context: calling a MainActor-isolated initializer there is a
    // compile error ("Expression requiring global actor 'MainActor'
    // cannot appear in default-value expression of property").
    // This initializer only reads UserDefaults/Keychain and sets
    // Sendable stored values; every use after creation is on MainActor.
    // Stored properties are MainActor-isolated, so a nonisolated init
    // must not touch them (compile error). Defaults above cover the
    // initial state; persisted settings load in attach(), which runs
    // on MainActor.
    nonisolated init() {}

    private var settingsLoaded = false

    func attach(model: TrialViewModel) {
        self.model = model
        if !settingsLoaded {
            settingsLoaded = true
            let defaults = UserDefaults.standard
            serverURL = defaults.string(forKey: Keys.serverURL) ?? ""
            passphrase = KeychainPassphrase.load() ?? ""
            enabled = defaults.bool(forKey: Keys.enabled)
            seenIDs = defaults.stringArray(forKey: Keys.seenIDs) ?? []
            status = enabled ? "つながる準備をしてるよ…" : "今は止まってるよ。つながりたい時にオンにしてね。"
        }
        updateRunning()
    }

    // MARK: - Settings

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: Keys.enabled)
        if value {
            saveSettings()
        } else if !speaking {
            status = "止めたよ。またつながりたい時にオンにしてね。"
        }
        updateRunning()
    }

    func saveSettings() {
        serverURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        passphrase = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(serverURL, forKey: Keys.serverURL)
        if passphrase.isEmpty {
            KeychainPassphrase.delete()
        } else {
            KeychainPassphrase.save(passphrase)
        }
        // Restart polling so new settings take effect immediately, unless a
        // line is mid-speech — that one finishes and acks first.
        if enabled && !speaking {
            pollGeneration += 1
            pollTask?.cancel()
            pollTask = nil
            updateRunning()
        }
    }

    private var validatedBaseURL: URL? {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        return components.url
    }

    private var settingsProblem: String? {
        if serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "サーバーのURLを入れてね。"
        }
        if validatedBaseURL == nil {
            return "URLは https:// から始まる形で入れてね。"
        }
        if passphrase.isEmpty {
            return "合言葉を入れてね。"
        }
        return nil
    }

    // MARK: - Polling lifecycle

    func updateRunning(sceneActive: Bool? = nil) {
        if let sceneActive {
            self.sceneActive = sceneActive
        }
        #if os(iOS)
        // While linked in the foreground, keep the screen awake so iOS does
        // not auto-lock and suspend polling mid-wait. Restored as soon as
        // the link is switched off or the app leaves the foreground.
        UIApplication.shared.isIdleTimerDisabled = enabled && self.sceneActive
        #endif
        if enabled && self.sceneActive {
            if pollTask == nil {
                pollGeneration += 1
                let generation = pollGeneration
                pollTask = Task { [weak self] in
                    await self?.pollLoop(generation: generation)
                }
            }
        } else if !speaking {
            // Backgrounded or switched off: stop polling. If a line is being
            // spoken, the loop notices after acking it and exits on its own,
            // so a half-spoken line is never acked or repeated.
            pollGeneration += 1
            pollTask?.cancel()
            pollTask = nil
            isPolling = false
            if enabled && !self.sceneActive {
                status = "アプリを開いてる間だけつながるよ。戻ってきたら再開するね。"
            }
        }
    }

    private func pollLoop(generation: Int) async {
        isPolling = true
        defer {
            // Only the current generation may clear the shared state; a
            // cancelled older loop must not clobber its replacement.
            if generation == pollGeneration {
                isPolling = false
                pollTask = nil
            }
        }
        var backoffSeconds = 2.0
        while enabled && sceneActive && !Task.isCancelled {
            // A spoken (or already-seen) line whose ack has not landed yet
            // is acked before anything new is fetched, so it cannot repeat.
            if let ackID = pendingAckID {
                do {
                    try await sendAck(id: ackID)
                    pendingAckID = nil
                    backoffSeconds = 2
                } catch {
                    status = "喋った声の完了連絡が送れてないよ。もう一度試すね。"
                    await sleep(backoffSeconds)
                    backoffSeconds = min(backoffSeconds * 2, 30)
                }
                continue
            }

            if let problem = settingsProblem {
                status = problem
                await sleep(2)
                continue
            }
            guard let model else {
                await sleep(1)
                continue
            }
            if !model.ready {
                status = "モデルがまだ用意できてないよ。「モデル」タブを見てね。"
                await sleep(2)
                continue
            }
            if model.selectedReference == nil {
                status = "参照音声が選ばれてないよ。「参照音声」タブでセラフィの声を選んでね。"
                await sleep(2)
                continue
            }
            if model.busy || model.playing != nil {
                status = "今の声が終わるのを待ってるよ…"
                await sleep(1)
                continue
            }

            let message: VoiceMessage?
            do {
                message = try await fetchNext()
                backoffSeconds = 2
            } catch let error as LinkError {
                status = error.message
                await sleep(backoffSeconds)
                backoffSeconds = min(backoffSeconds * 2, 30)
                continue
            } catch {
                if Task.isCancelled { break }
                status = "つながれなかったよ。電波のいい所でもう一度試すね。"
                await sleep(backoffSeconds)
                backoffSeconds = min(backoffSeconds * 2, 30)
                continue
            }

            guard let message else {
                status = "つながってるよ。セラフィの声を待ってるね。"
                await sleep(2)
                continue
            }

            if seenIDs.contains(message.id) {
                // Already spoken; the ack must have been lost. Ack again
                // without speaking twice.
                pendingAckID = message.id
                continue
            }

            speaking = true
            status = "セラフィの声を作ってるよ…"
            do {
                try await model.synthesizeQueued(
                    text: message.text,
                    style: message.style ?? Self.approvedStyle,
                    seed: message.seed.map { String($0) } ?? Self.defaultSeed
                )
                // Ack only after synthesis succeeded AND playback actually
                // started. Waiting for playback to finish would risk a
                // repeat if the app is closed mid-line; acking earlier
                // would risk losing a line that never sounded.
                markSeen(message.id)
                pendingAckID = message.id
                lastSpokenText = message.text
                status = "喋ったよ！"
                speaking = false
            } catch {
                speaking = false
                let failures = (failureCounts[message.id] ?? 0) + 1
                failureCounts[message.id] = failures
                if failures >= 3 {
                    // Do not let one unspeakable line block the queue until
                    // it expires; drop it and say so plainly.
                    markSeen(message.id)
                    pendingAckID = message.id
                    status = "うまく喋れなかった声があったから、その声は飛ばしたよ。"
                } else {
                    status = "声を作れなかったよ。もう一度試すね。（\(failures)回目）"
                    await sleep(2)
                }
            }
        }
    }

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func markSeen(_ id: String) {
        seenIDs.append(id)
        if seenIDs.count > 100 {
            seenIDs.removeFirst(seenIDs.count - 100)
        }
        UserDefaults.standard.set(seenIDs, forKey: Keys.seenIDs)
    }

    // MARK: - Network

    private func makeRequest(path: [String], method: String) throws -> URLRequest {
        guard let base = validatedBaseURL else {
            throw LinkError(message: "URLは https:// から始まる形で入れてね。")
        }
        var url = base
        for component in path {
            url = url.appendingPathComponent(component)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(passphrase, forHTTPHeaderField: "X-Voice-Pass")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func checkedData(for request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LinkError(message: "サーバーからの返事が分からなかったよ。")
        }
        switch http.statusCode {
        case 200:
            return data
        case 403:
            throw LinkError(message: "合言葉が違うみたい。設定を見直してね。")
        case 404:
            throw LinkError(message: "サーバーのURLが違うみたい。設定を見直してね。")
        default:
            throw LinkError(message: "サーバーが困ってるみたい（\(http.statusCode)）。少し待って試すね。")
        }
    }

    private func fetchNext() async throws -> VoiceMessage? {
        let data = try await checkedData(for: makeRequest(path: ["voice", "next"], method: "GET"))
        do {
            return try JSONDecoder().decode(VoiceNextResponse.self, from: data).message
        } catch {
            throw LinkError(message: "サーバーの返事を読めなかったよ。")
        }
    }

    private func sendAck(id: String) async throws {
        _ = try await checkedData(for: makeRequest(path: ["voice", "ack", id], method: "POST"))
    }
}

// MARK: - Keychain (passphrase only; never leaves the device except as the
// HTTPS header above)

private enum KeychainPassphrase {
    private static let service = "app.stackchan.pet.irodoriv5trial.seraphi-link"
    private static let account = "voice-pass"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ value: String) {
        delete()
        var query = baseQuery
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

// MARK: - Settings UI

// Not @MainActor: View.body is already MainActor-isolated, and keeping
// the memberwise initializer nonisolated matches the other trial views.
struct SeraphiLinkView: View {
    @ObservedObject var model: TrialViewModel
    @ObservedObject var link: SeraphiLinkController

    var body: some View {
        Form {
            Section {
                Toggle("セラフィとつながる", isOn: Binding(
                    get: { link.enabled },
                    set: { link.setEnabled($0) }
                ))
                Text(link.status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let last = link.lastSpokenText {
                    Text("最後に喋った声：「\(last)」")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("連携")
            } footer: {
                Text("アプリを開いて画面がついてる間だけ、セラフィが送った文章を受け取って、このiPhoneの声で喋るよ。アプリを閉じてる時は喋らないから安心してね。つながってる間は、途中で画面が消えないようにしておくよ。")
            }

            Section {
                TextField("サーバーのURL（https://…）", text: $link.serverURL)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                SecureField("合言葉", text: $link.passphrase)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                Button("設定を保存する") {
                    link.saveSettings()
                }
            } header: {
                Text("設定")
            } footer: {
                Text("最初に一度だけ入れてね。合言葉はこのiPhoneの中だけにしまっておくよ。")
            }

            if !model.ready || model.selectedReference == nil {
                Section {
                    if !model.ready {
                        Text("モデルがまだ用意できてないよ。「モデル」タブを見てね。")
                    }
                    if model.selectedReference == nil {
                        Text("参照音声が選ばれてないよ。「参照音声」タブでセラフィの声を選んでね。選ぶまでは連携の声を喋らないよ。")
                    }
                } header: {
                    Text("準備")
                }
            }
        }
        .navigationTitle("セラフィ連携")
    }
}
