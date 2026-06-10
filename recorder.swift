// recorder.swift — the audio capture engine for mp3rec.
//
// In plain terms: this records whatever your Mac's *default input device* is
// receiving, and writes it to a file, until you tell it to stop. In this project
// the default input is set to "BlackHole 2ch", so it records the Spotify audio
// flowing through that virtual cable.
//
// WHY THIS EXISTS (instead of just using ffmpeg): ffmpeg's built-in macOS audio
// capture quietly drops ~8-13% of the sound when recording a virtual device,
// which you hear as crackle and a track that ends up too short. This tool uses
// AVAudioEngine's real-time input tap — macOS's proper, well-buffered capture
// path (the same robust approach apps like Audacity use) — so it does NOT drop
// samples. It records at the device's native format, so there's no resampling.
//
// It runs until it receives SIGINT or SIGTERM (the main script sends that when
// the song ends), then stops cleanly and finalizes the file.
//
// Build:  swiftc -O recorder.swift -o recorder
// Usage:  ./recorder /path/to/out.caf          (stop with Ctrl-C / kill -INT)
import AVFoundation
import Darwin

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: recorder.swift <out.caf>\n".data(using: .utf8)!)
    exit(2)
}
let url = URL(fileURLWithPath: args[1])

let engine = AVAudioEngine()
let input = engine.inputNode
let fmt = input.inputFormat(forBus: 0)   // device-native format (no resampling)

let file: AVAudioFile
do {
    file = try AVAudioFile(forWriting: url,
                           settings: fmt.settings,
                           commonFormat: fmt.commonFormat,
                           interleaved: fmt.isInterleaved)
} catch {
    FileHandle.standardError.write("open failed: \(error)\n".data(using: .utf8)!)
    exit(1)
}

let writeQueue = DispatchQueue(label: "write")
var writeError: Error? = nil

input.installTap(onBus: 0, bufferSize: 8192, format: fmt) { buffer, _ in
    writeQueue.async {
        if writeError == nil {
            do { try file.write(from: buffer) } catch { writeError = error }
        }
    }
}

// Clean shutdown on SIGINT/SIGTERM: stop engine, drain writes, flush file.
let sigHandler: @convention(c) (Int32) -> Void = { _ in }
signal(SIGINT, sigHandler)
signal(SIGTERM, sigHandler)
let src1 = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let src2 = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
let stop: () -> Void = {
    input.removeTap(onBus: 0)
    engine.stop()
    writeQueue.sync { }            // drain pending writes
    // file is finalized when it deallocates at process exit
    fputs("FRAMES \(file.length)\n", stderr)
    exit(writeError == nil ? 0 : 1)
}
src1.setEventHandler(handler: stop); src2.setEventHandler(handler: stop)
src1.resume(); src2.resume()

do {
    try engine.start()
} catch {
    FileHandle.standardError.write("engine start failed: \(error)\n".data(using: .utf8)!)
    exit(1)
}
fputs("RECORDING rate=\(fmt.sampleRate) ch=\(fmt.channelCount)\n", stderr)
RunLoop.main.run()
