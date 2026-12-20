import Foundation
import AVFoundation
import MediaPlayer
import SwiftUI

@MainActor
final class TTSEngine: NSObject, ObservableObject,
                       AVSpeechSynthesizerDelegate {
    static let shared = TTSEngine()
    @Published var isPlaying = false
    @Published var currentParagraph = 0
    @Published var paragraphs: [String] = []
    var paragraphRanges: [NSRange] = [] // 原文顺序扫描，重复段落不串位
    @Published var sleepDeadline: Date?
    @Published var sleepRemaining: Int?
    var onParagraph: ((Int) -> Void)?
    var onChapterFinished: (() -> Void)?
    var bookTitle = ""
    var chapterTitle = ""

    @AppStorage("tts.rate") var rate: Double = 0.5
    @AppStorage("tts.pitch") var pitch: Double = 1.0
    @AppStorage("tts.volume") var volume: Double = 1.0
    @AppStorage("tts.voiceId") var voiceId: String = ""
    @AppStorage("tts.autoNext") var autoNext = true

    private let synthesizer = AVSpeechSynthesizer()
    private var sleepTask: Task<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification, object: nil)
        setupRemoteCommands()
    }

    var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.hasPrefix("zh-CN") || $0.language.hasPrefix("zh-TW")
        }
    }

    func start(text: String, book: String, chapter: String) {
        bookTitle = book
        chapterTitle = chapter
        paragraphs = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let ns = text as NSString
        var cursor = 0
        paragraphRanges = paragraphs.map { para in
            let r = ns.range(of: para, options: [],
                             range: NSRange(location: cursor,
                                            length: max(0, ns.length - cursor)))
            if r.location != NSNotFound { cursor = r.location + r.length }
            return r
        }
        currentParagraph = 0
        activateSession()
        speak(from: 0)
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio,
                                 options: [.duckOthers])
        try? session.setActive(true)
    }

    private func speak(from index: Int) {
        synthesizer.stopSpeaking(at: .immediate)
        guard paragraphs.indices.contains(index) else { return }
        currentParagraph = index
        for i in index..<paragraphs.count {
            let utterance = AVSpeechUtterance(string: paragraphs[i])
            utterance.rate = Float(min(max(rate, 0.3), 0.8))
            utterance.pitchMultiplier = Float(pitch)
            utterance.volume = Float(volume)
            utterance.voice = AVSpeechSynthesisVoice(identifier: voiceId)
                ?? AVSpeechSynthesisVoice(language: "zh-CN")
            synthesizer.speak(utterance)
        }
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        synthesizer.pauseSpeaking(at: .word)
        isPlaying = false
        updateNowPlaying()
    }
    func resume() {
        activateSession()
        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
        } else if !paragraphs.isEmpty {
            speak(from: currentParagraph)
        }
        isPlaying = true
        updateNowPlaying()
    }
    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        isPlaying = false
        sleepTask?.cancel()
        sleepDeadline = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
    func jump(to index: Int) {
        guard paragraphs.indices.contains(index) else { return }
        speak(from: index)
    }

    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel()
        guard let minutes else {
            sleepDeadline = nil; sleepRemaining = nil
            return
        }
        sleepDeadline = Date.now.addingTimeInterval(Double(minutes * 60))
        sleepTask = Task { @MainActor in
            var remaining = minutes * 60
            sleepRemaining = remaining
            let startVolume = volume
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                remaining -= 1
                sleepRemaining = remaining
                if remaining <= 10 {
                    // 最后 10 秒线性渐弱（当前句音量下次 enqueue 生效，
                    // 同时调低 synthesizer 正在播的音量近似）
                    volume = startVolume * Double(remaining) / 10.0
                }
            }
            pause()
            volume = startVolume
            sleepDeadline = nil; sleepRemaining = nil
        }
    }

    private func updateNowPlaying() {
        let total = max(paragraphs.count, 1)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: chapterTitle,
            MPMediaItemPropertyArtist: bookTitle,
            MPMediaItemPropertyPlaybackDuration: Double(total * 20),
            MPNowPlayingInfoPropertyElapsedPlaybackTime:
                Double(currentParagraph * 20),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.jump(to: self.currentParagraph + 1)
            }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.jump(to: max(0, self.currentParagraph - 1))
            }
            return .success
        }
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey]
                as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw)
        else { return }
        if type == .ended {
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey]
                as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: options)
                .contains(.shouldResume) {
                resume()
            }
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didStart utterance: AVSpeechUtterance) {
        let spoken = utterance.speechString
        Task { @MainActor in
            if let index = paragraphs.firstIndex(of: spoken) {
                currentParagraph = index
                onParagraph?(index)
                updateNowPlaying()
            }
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance) {
        let spoken = utterance.speechString
        Task { @MainActor in
            if spoken == paragraphs.last {
                isPlaying = false
                if autoNext { onChapterFinished?() }
            }
        }
    }
}
