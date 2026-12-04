// Updates from inside the app. Once a day (and from Brain > Check for Updates…) the app asks GitHub
// for the newest release of the repo in Info.plist's BrainUpdates. If it's newer, the user can install
// it: the app downloads Brain-mac.zip, checks the new copy is signed by the same Apple team with the
// same bundle ID, swaps itself for it and restarts. Nothing is installed without a click.
import AppKit
import Foundation
import Observation
import Security

@Observable @MainActor
final class Updater {
    static let shared = Updater()

    struct Release: Equatable { var version: String; var notes: String; var download: URL }

    var available: Release?
    var checking = false
    var installing = false
    var restarting = false       // installed; the prompt closes so the app is allowed to quit
    var status: String?
    var error: String?
    var notice: String?          // the answer to Check for Updates… when there's nothing new
    var settingsNotice: String?  // the same, for Check Now in Settings
    var dismissed: String? = UserDefaults.standard.string(forKey: "updateDismissed")

    var automatic: Bool {
        get { !UserDefaults.standard.bool(forKey: "updatesOff") }
        set { UserDefaults.standard.set(!newValue, forKey: "updatesOff") }
    }

    static var current: String {
        #if DEBUG
        if let v = ProcessInfo.processInfo.environment["BRAIN_TEST_VERSION"] { return v }
        #endif
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// "owner/repo", or nil if this build doesn't check for updates.
    static var repo: String? {
        let r = (Bundle.main.object(forInfoDictionaryKey: "BrainUpdates") as? String ?? "").trimmingCharacters(in: .whitespaces)
        return r.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil ? r : nil
    }

    /// True when a is a newer version than b ("1.10" > "1.9").
    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    private var launchChecked = false

    /// Once per launch: asks GitHub for a newer version and, if there is one, installs it and restarts.
    /// The download is only installed if it's signed by the same team as this copy (see verify).
    /// If installing fails, the update prompt stays up with the reason and an Install button.
    func checkIfDue() {
        guard automatic, Self.repo != nil, !launchChecked else { return }
        launchChecked = true
        Task {
            await check(quiet: true)
            guard available != nil, automatic, !installing, !restarting else { return }
            dismissed = nil
            await install()
        }
    }

    func check(quiet: Bool = false, inSettings: Bool = false) async {
        guard let repo = Self.repo, !checking else { return }
        checking = true; error = nil
        if !quiet { status = nil }
        defer { checking = false }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Brain-Mac-Updater", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = o["tag_name"] as? String else { throw URLError(.badServerResponse) }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "updateChecked")
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let asset = (o["assets"] as? [[String: Any]] ?? []).first { $0["name"] as? String == "Brain-mac.zip" }
            guard Self.newer(version, than: Self.current),
                  let s = asset?["browser_download_url"] as? String, let url = URL(string: s),
                  url.scheme == "https", url.host() == "github.com" else {
                available = nil
                if !quiet { say("You have the newest version of Brain (\(Self.current)).", inSettings) }
                return
            }
            available = Release(version: version, notes: String((o["body"] as? String ?? "").prefix(2000)), download: url)
            if !quiet { dismissed = nil }
        } catch {
            if !quiet { say("Couldn't check for updates. Check your connection and try again.", inSettings) }
        }
    }

    private func say(_ s: String, _ inSettings: Bool) {
        if inSettings { settingsNotice = s } else { notice = s }
    }

    func later() {
        dismissed = available?.version
        UserDefaults.standard.set(dismissed, forKey: "updateDismissed")
    }

    var shouldOffer: Bool { available != nil && available?.version != dismissed && !installing && !restarting }

    // MARK: Installing

    func install() async {
        guard let release = available, !installing else { return }
        installing = true; error = nil
        defer { installing = false }
        let work = FileManager.default.temporaryDirectory.appending(path: "brain-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            status = "Downloading Brain \(release.version)…"
            let (file, response) = try await URLSession.shared.download(from: release.download)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("The download didn't finish. Try again.") }
            let zip = work.appending(path: "Brain-mac.zip")
            try FileManager.default.moveItem(at: file, to: zip)

            status = "Checking it…"
            let unpacked = work.appending(path: "new")
            try await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
            let newApp = unpacked.appending(path: "Brain.app")
            try Self.verify(newApp, version: release.version)

            status = "Installing…"
            Brain.rememberServer()
            let target = Self.installTarget
            _ = try FileManager.default.replaceItemAt(target, withItemAt: newApp, backupItemName: nil, options: [])
            status = "Restarting…"
            // macOS won't let an app quit while a sheet is open, so close the prompt first.
            restarting = true
            installing = false
            try? await Task.sleep(for: .milliseconds(700))
            Self.relaunch(target)
        } catch let e as UpdateError {
            error = e.message; status = nil
        } catch {
            self.error = "Couldn't install the update. Make sure Brain is in your Applications folder and try again."
            status = nil
        }
    }

    /// Removes downloads left by an update that restarted before it could tidy up.
    nonisolated static func cleanUp() {
        let tmp = FileManager.default.temporaryDirectory
        for u in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        where u.lastPathComponent.hasPrefix("brain-update-") {
            try? FileManager.default.removeItem(at: u)
        }
    }

    private static var installTarget: URL {
        #if DEBUG
        if let t = ProcessInfo.processInfo.environment["BRAIN_TEST_UPDATE_TARGET"] { return URL(filePath: t) }
        #endif
        return Bundle.main.bundleURL
    }

    /// The new copy must be the same app (bundle ID), signed by the same Apple team, with a valid
    /// signature over every file, and the version the release said.
    static func verify(_ app: URL, version: String) throws {
        let bundle = Bundle.main.bundleIdentifier ?? ""
        guard let team = ownTeam(), !bundle.isEmpty else { throw UpdateError("This copy of Brain can't check updates. Download the new version from GitHub instead.") }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError("The download isn't a Brain app.")
        }
        var req: SecRequirement?
        let text = "anchor apple generic and identifier \"\(bundle)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req else {
            throw UpdateError("Couldn't check the download.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess else {
            throw UpdateError("The download isn't signed by Brain's developer, so it wasn't installed.")
        }
        let v = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard v == version else { throw UpdateError("The download is a different version than expected, so it wasn't installed.") }
    }

    private static func ownTeam() -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func run(_ tool: String, _ args: [String]) async throws {
        try await Task.detached {
            let p = Process()
            p.executableURL = URL(filePath: tool)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 { throw UpdateError("The download is damaged. Try again.") }
        }.value
    }

    private static func relaunch(_ app: URL) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["BRAIN_TEST_UPDATE_TARGET"] != nil { return }
        #endif
        // A tiny shell waits for this copy to quit, then opens the new one.
        let p = Process()
        p.executableURL = URL(filePath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
                       String(ProcessInfo.processInfo.processIdentifier), app.path]
        try? p.run()
        UserDefaults.standard.synchronize()
        NSApp.terminate(nil)
        // If anything still blocks quitting, quit anyway: the new copy is already in place.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
    }
}

import SwiftUI

struct UpdateSheet: View {
    @Bindable var updater: Updater
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill").font(.system(size: 30)).foregroundStyle(Color(hex: "#a597ff"))
                VStack(alignment: .leading, spacing: 2) {
                    Text(updater.installing ? "Updating to Brain \(updater.available?.version ?? "")" : "Brain \(updater.available?.version ?? "") is available").font(.title2.bold())
                    Text(updater.installing ? "Brain restarts in a moment." : "You have \(Updater.current). Brain restarts when it's installed.").foregroundStyle(.secondary)
                }
            }
            if let notes = updater.available?.notes, !notes.isEmpty {
                ScrollView {
                    Text(notes).font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 180)
                .padding(10)
                .background(.white.opacity(0.05), in: .rect(cornerRadius: 10))
            }
            if let s = updater.status, updater.installing {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(s).foregroundStyle(.secondary) }
            }
            if let e = updater.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: "#ffb25c"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Later") { updater.later() }.disabled(updater.installing).keyboardShortcut(.cancelAction)
                Button(updater.installing ? "Installing…" : "Install and Restart") { Task { await updater.install() } }
                    .buttonStyle(.borderedProminent).disabled(updater.installing).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}

struct UpdateSettings: View {
    @Bindable var updater = Updater.shared
    @State private var auto = Updater.shared.automatic
    var body: some View {
        LabeledContent("Version") { Text(Updater.current).foregroundStyle(.secondary) }
        if Updater.repo != nil {
            Toggle("Update automatically", isOn: $auto)
                .onChange(of: auto) { _, on in updater.automatic = on }
            HStack {
                Button(updater.checking ? "Checking…" : "Check Now") { Task { await updater.check(inSettings: true) } }
                    .disabled(updater.checking)
                if let n = updater.settingsNotice { Text(n).font(.caption).foregroundStyle(.secondary) }
            }
            Text(auto ? "Each time Brain opens, it asks GitHub for a new version. If there is one, Brain downloads it, checks its signature, installs it and restarts."
                      : "Brain doesn't check for updates. Use Check Now, or Brain > Check for Updates…")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct UpdateError: Error { var message: String; init(_ m: String) { message = m } }
