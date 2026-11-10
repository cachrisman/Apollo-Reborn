// Probe for ApolloCaptionTranscriber (copied to main.swift by run_caption_transcriber_probe.sh).
// Prints counts and timings only, never transcript text.
import Foundation

guard CommandLine.arguments.count > 1 else {
    print("usage: caption_transcriber_probe <audio file>")
    exit(2)
}
let path = CommandLine.arguments[1]
let transcriber = ApolloCaptionTranscriber.shared

var wordsCalls = 0
var firstStart: Double?
var lastEnd = 0.0
var totalWords = 0

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

func transcribe() {
    let started = Date()
    transcriber.transcribeFile(at: URL(fileURLWithPath: path), jobID: "probe", words: { texts, starts, ends in
        wordsCalls += 1
        if firstStart == nil { firstStart = starts.map { $0.doubleValue }.min() }
        if let end = ends.map({ $0.doubleValue }).max() { lastEnd = max(lastEnd, end) }
        totalWords += texts.count
    }, completion: { success in
        let elapsed = Date().timeIntervalSince(started)
        say(String(format: "wordsCalls=%d firstStart=%.2f lastEnd=%.2f totalWords=%d success=%@ elapsed=%.2fs",
                   wordsCalls, firstStart ?? 0, lastEnd, totalWords, success ? "true" : "false", elapsed))
        exit(success && wordsCalls > 0 ? 0 : 1)
    })
}

transcriber.checkSupport { supported in
    say("support=\(supported)")
    if !supported { exit(1) }
    transcriber.modelState { state in
        say("modelState=\(state)")
        if state == 0 || state == 4 { exit(1) }
        if state == 1 || state == 2 {
            transcriber.installModel { ok in
                say("install=\(ok)")
                if !ok { exit(1) }
                transcribe()
            }
        } else {
            transcribe()
        }
    }
}

dispatchMain()
