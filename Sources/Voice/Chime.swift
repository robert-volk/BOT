import AVFoundation

/// A short two-note "going to sleep" beep, so you know Freddy has stopped listening and needs opening again.
@MainActor
enum Chime {
    private static var player: AVAudioPlayer?

    static func stoppedListening() {
        player = try? AVAudioPlayer(data: wav(notes: [(880, 0.11), (587, 0.17)]))
        player?.volume = 0.8
        player?.play()
    }

    /// 16-bit mono WAV made on the spot, so there is no sound file to ship.
    private static func wav(notes: [(hz: Double, seconds: Double)]) -> Data {
        let rate = 44_100.0
        var samples: [Int16] = []
        for note in notes {
            let count = Int(note.seconds * rate)
            for i in 0..<count {
                let fade = min(1, Double(i) / 300, Double(count - i) / 1500)   // soft edges, no clicks
                samples.append(Int16(sin(2 * .pi * note.hz * Double(i) / rate) * fade * 12_000))
            }
        }
        var data = Data()
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(36 + samples.count * 2); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(1); u32(Int(rate)); u32(Int(rate) * 2); u16(2); u16(16)
        text("data"); u32(samples.count * 2)
        for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }
}
