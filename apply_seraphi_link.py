#!/usr/bin/env python3
"""Apply the Seraphi link (セラフィ連携) to a checkout of irodori-tts-coreml v0.3.1.

Usage:
    python3 apply_seraphi_link.py /path/to/irodori-tts-coreml

What it does (and nothing else):
  1. Copies SeraphiLink.swift (next to this script) into
     Examples/IrodoriV5Trial/ and registers it in the Xcode project.
  2. Adds TrialViewModel.synthesizeQueued(...) plus a throwing playback
     helper, reusing the existing engine / selected reference / clip saving.
  3. Adds a 「セラフィ連携」 tab and foreground start/stop wiring to TrialView.

The bundle ID (app.stackchan.pet.irodoriv5trial), model storage, reference
library, and manual synthesis UI are deliberately untouched, so a Sideloadly
overwrite keeps the downloaded model and registered reference voice.

Every anchor must match exactly once; the script fails loudly instead of
guessing if upstream changed. It is idempotent: running it twice is a no-op.
No secrets are read, written, or embedded.
"""
import pathlib
import shutil
import sys

MARKER = "SeraphiLink.swift — セラフィ連携"


def replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"anchor {label!r} matched {count} times (expected 1); refusing to guess")
    return text.replace(old, new)


def patch_view_model(path: pathlib.Path) -> None:
    text = path.read_text(encoding="utf-8")
    if "synthesizeQueued" in text:
        print(f"  {path.name}: already patched")
        return

    # 1. Throwing playback helper; existing play() keeps its exact behaviour
    #    (toggle-to-stop, alert on failure) on top of it.
    text = replace_once(
        text,
        """    func play(_ url: URL) {
        if playing == url {
            stopPlayback()
            return
        }
        stopPlayback()
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            guard audio.play() else { throw IrodoriV5Error.input("音声を再生できませんでした。") }
            player = audio
            playing = url
        } catch { alert = AlertMessage(text: error.localizedDescription) }
    }
""",
        """    func play(_ url: URL) {
        if playing == url {
            stopPlayback()
            return
        }
        stopPlayback()
        do {
            try startPlayback(url)
        } catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    /// Start playback or throw. Used by the Seraphi link so it only acks a
    /// queued line after the voice actually started sounding.
    func startPlayback(_ url: URL) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        #endif
        let audio = try AVAudioPlayer(contentsOf: url)
        guard audio.play() else { throw IrodoriV5Error.input("音声を再生できませんでした。") }
        player = audio
        playing = url
    }

    /// Synthesize one queued line from the Seraphi link and start playing it.
    /// Throws (without acking) if the model/reference is not ready, another
    /// job is running, synthesis fails, or playback cannot start. The manual
    /// synthesize() path above is unchanged.
    func synthesizeQueued(text: String, style: String, seed: String) async throws {
        guard ready else {
            throw IrodoriV5Error.input("モデルがまだ用意できてないよ。")
        }
        guard !busy else {
            throw IrodoriV5Error.input("今ほかの声を作ってるよ。")
        }
        guard selectedReference != nil else {
            throw IrodoriV5Error.input("参照音声が選ばれてないよ。")
        }
        activity = "セラフィの声を合成中…"
        status = nil
        stopPlayback()
        defer {
            activity = nil
            refreshModels()
        }
        let request = try makeRequest(text: text, style: style, seed: seed, reference: selectedReference)
        let result = try await engine.synthesize(request)
        let clip = try await saveClip(result, style: request.style, previous: currentClip?.url)
        currentClip = clip
        measuringPreload = false
        metrics = result.metrics
        try startPlayback(clip.url)
        history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
    }

    /// Synthesize for SeraphiCall's localhost request and return WAV data
    /// (48kHz mono PCM16) without playing it here; SeraphiCall plays it.
    func synthesizeWAVData(text: String, style: String, seed: String) async throws -> Data {
        guard ready else { throw IrodoriV5Error.input("モデルがまだ用意できてないよ。") }
        guard !busy else { throw IrodoriV5Error.input("今ほかの声を作ってるよ。") }
        guard selectedReference != nil else { throw IrodoriV5Error.input("参照音声が選ばれてないよ。") }
        activity = "SeraphiCallの声を合成中…"
        status = nil
        defer { activity = nil; refreshModels() }
        let request = try makeRequest(text: text, style: style, seed: seed, reference: selectedReference)
        let result = try await engine.synthesize(request)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("seraphicall-\\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try result.writeWAV(to: tmp)
        metrics = result.metrics
        history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
        return try Data(contentsOf: tmp)
    }
""",
        "TrialViewModel.play",
    )
    path.write_text(text, encoding="utf-8")
    print(f"  {path.name}: patched")


def patch_view(path: pathlib.Path) -> None:
    text = path.read_text(encoding="utf-8")
    if "SeraphiLinkView" in text:
        print(f"  {path.name}: already patched")
        return

    text = replace_once(
        text,
        "    private enum Page { case synthesis, models, references }",
        "    private enum Page { case synthesis, models, references, link }",
        "TrialView.Page",
    )
    text = replace_once(
        text,
        "    @StateObject var model: TrialViewModel",
        "    @StateObject var model: TrialViewModel\n    @StateObject private var link = SeraphiLinkController()",
        "TrialView.linkState",
    )
    text = replace_once(
        text,
        """            NavigationStack { references }
                .tabItem { Label("参照音声", systemImage: "person.crop.circle") }
                .tag(Page.references)""",
        """            NavigationStack { references }
                .tabItem { Label("参照音声", systemImage: "person.crop.circle") }
                .tag(Page.references)
            NavigationStack { SeraphiLinkView(model: model, link: link) }
                .tabItem { Label("セラフィ連携", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(Page.link)""",
        "TrialView.tab",
    )
    text = replace_once(
        text,
        """        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshModels() }
        }""",
        """        .onAppear {
            link.attach(model: model)
            link.updateRunning(sceneActive: scenePhase == .active)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshModels() }
            link.updateRunning(sceneActive: phase == .active)
        }""",
        "TrialView.scenePhase",
    )
    path.write_text(text, encoding="utf-8")
    print(f"  {path.name}: patched")


def patch_project(path: pathlib.Path) -> None:
    text = path.read_text(encoding="utf-8")
    if "SeraphiLink.swift" in text:
        print(f"  {path.name}: already patched")
        return
    # Fixed, previously-unused object IDs in the upstream numbering scheme.
    text = replace_once(
        text,
        "children = (51858F570000000000000020, 51858F570000000000000021, 51858F570000000000000022, 51858F570000000000000023, 51858F570000000000000024, 51858F570000000000000025, 51858F570000000000000026, 51858F570000000000000027,); path = IrodoriV5Trial;",
        "children = (51858F570000000000000020, 51858F570000000000000021, 51858F570000000000000022, 51858F570000000000000023, 51858F570000000000000024, 51858F570000000000000025, 51858F570000000000000026, 51858F570000000000000027, 51858F570000000000000028,); path = IrodoriV5Trial;",
        "pbxproj.group",
    )
    text = replace_once(
        text,
        "files = (51858F570000000000000040, 51858F570000000000000041, 51858F570000000000000042, 51858F570000000000000043, 51858F570000000000000044, 51858F570000000000000045, 51858F570000000000000047,); runOnlyForDeploymentPostprocessing = 0; };",
        "files = (51858F570000000000000040, 51858F570000000000000041, 51858F570000000000000042, 51858F570000000000000043, 51858F570000000000000044, 51858F570000000000000045, 51858F570000000000000047, 51858F570000000000000048,); runOnlyForDeploymentPostprocessing = 0; };",
        "pbxproj.sources",
    )
    text = replace_once(
        text,
        "\t\t51858F570000000000000027 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = LicenseView.swift; sourceTree = \"<group>\"; };",
        "\t\t51858F570000000000000027 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = LicenseView.swift; sourceTree = \"<group>\"; };\n"
        "\t\t51858F570000000000000028 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = SeraphiLink.swift; sourceTree = \"<group>\"; };",
        "pbxproj.fileRef",
    )
    text = replace_once(
        text,
        "\t\t51858F570000000000000047 = { isa = PBXBuildFile; fileRef = 51858F570000000000000027; };",
        "\t\t51858F570000000000000047 = { isa = PBXBuildFile; fileRef = 51858F570000000000000027; };\n"
        "\t\t51858F570000000000000048 = { isa = PBXBuildFile; fileRef = 51858F570000000000000028; };",
        "pbxproj.buildFile",
    )
    if "app.stackchan.pet.irodoriv5trial" not in text:
        raise SystemExit("bundle ID app.stackchan.pet.irodoriv5trial not found; refusing to patch")
    path.write_text(text, encoding="utf-8")
    print(f"  {path.name}: patched (bundle ID unchanged)")


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    root = pathlib.Path(sys.argv[1]).resolve()
    app_dir = root / "Examples" / "IrodoriV5Trial"
    project = root / "Examples" / "IrodoriV5Trial.xcodeproj" / "project.pbxproj"
    for required in (app_dir / "TrialView.swift", app_dir / "TrialViewModel.swift", project):
        if not required.is_file():
            print(f"not found: {required}")
            return 1

    source = pathlib.Path(__file__).resolve().parent / "SeraphiLink.swift"
    if not source.is_file():
        print(f"not found: {source}")
        return 1
    if MARKER not in source.read_text(encoding="utf-8"):
        print("SeraphiLink.swift next to this script does not look like the link source")
        return 1

    info = app_dir / "Info-iOS.plist"
    if info.is_file():
        t = info.read_text(encoding="utf-8")
        if "UIBackgroundModes" not in t:
            t = t.replace("</dict>", "    <key>UIBackgroundModes</key>\n    <array><string>audio</string></array>\n</dict>", 1)
            info.write_text(t, encoding="utf-8")
            print("  Info-iOS.plist: background audio added")
    print(f"Applying Seraphi link to {root}")
    shutil.copyfile(source, app_dir / "SeraphiLink.swift")
    print("  SeraphiLink.swift: copied")
    patch_view_model(app_dir / "TrialViewModel.swift")
    patch_view(app_dir / "TrialView.swift")
    patch_project(project)
    print("Done. Manual synthesis, model storage, and references are untouched.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
