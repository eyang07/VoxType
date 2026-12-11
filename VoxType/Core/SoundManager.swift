import AppKit
import Foundation

final class SoundManager {
    private let startSound: NSSound?
    private let stopSound: NSSound?

    init(bundle: Bundle = .main) {
        startSound = Self.loadSound(bundle: bundle, resourceName: "RecordStart")
        stopSound = Self.loadSound(bundle: bundle, resourceName: "RecordStop")
        startSound?.volume = 0.5
        stopSound?.volume = 0.5
    }

    func playStart() {
        startSound?.stop()
        startSound?.play()
    }

    func playStop() {
        stopSound?.stop()
        stopSound?.play()
    }

    private static func loadSound(bundle: Bundle, resourceName: String) -> NSSound? {
        guard let url = bundle.url(forResource: resourceName, withExtension: "aiff") else {
            return nil
        }
        return NSSound(contentsOf: url, byReference: false)
    }
}
