import AppKit

/// A macOS system sound, named as in /System/Library/Sounds without the extension.
struct SystemSound: Hashable {
    static let glass = SystemSound(name: "Glass")
    static let hero = SystemSound(name: "Hero")

    static let all: [SystemSound] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? []
        return Set(files.filter { !$0.hasPrefix(".") }.map { ($0 as NSString).deletingPathExtension })
            .sorted().map(SystemSound.init(name:))
    }()

    let name: String

    private init(name: String) { self.name = name }

    /// Nil for a name that is not a sound on this Local Machine.
    init?(named name: String) {
        guard Self.all.contains(SystemSound(name: name)) else { return nil }
        self.name = name
    }
}

/// Keeps each sound loaded after its first use. NSSound's own name lookup does not hold on to the sound.
@MainActor
final class SoundPlayer {
    private var loaded: [SystemSound: NSSound] = [:]

    // The first play in a process pays the audio device start, so it is paid here and not on the first real alert.
    func preload(_ sounds: [SystemSound]) {
        for sound in sounds { _ = player(sound) }
        guard let warm = sounds.first.flatMap(player) else { return }
        DispatchQueue.main.async {
            let volume = warm.volume
            warm.volume = 0
            let started = DispatchTime.now()
            warm.play()
            warm.stop()
            warm.volume = volume
            AppLog.write("sound warm-up ms=\(Self.milliseconds(since: started))")
        }
    }

    func play(_ sound: SystemSound, for event: String) {
        let started = DispatchTime.now()
        let player = player(sound)
        if player?.isPlaying == true { player?.stop() }
        let played = player?.play() ?? false
        AppLog.write("sound \(event) \(sound.name) played=\(played) ms=\(Self.milliseconds(since: started))")
    }

    private func player(_ sound: SystemSound) -> NSSound? {
        if let cached = loaded[sound] { return cached }
        let player = NSSound(named: sound.name)
        loaded[sound] = player
        return player
    }

    private static func milliseconds(since start: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }
}
