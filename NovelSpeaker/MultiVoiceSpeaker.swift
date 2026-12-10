//
//  MultiVoiceSpeaker.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2020/05/24.
//  Copyright © 2020 IIMURA Takuji. All rights reserved.
//
// AVSpeechSynthesizer で発話する時に、AVSpeechSynthesisVoice が違うobjectを突っ込んで発話させると
// 毎回かなり待たされてから発話が開始するのだけれど、(もしかすると iOS 13から？)
// AVSpeechSynthesizer object を複数作ってそれぞれに対して固有の AVSpeechSynthesisVoice を担当させると
// 初回以外は待たされずに発話できるっぽいみたいなのでそれをするためのclass。
// AVSpeechSynthesizer が複数あると複数が同時に発話することができるみたいなのだけれど、
// 今の所そのような用法は無いはずなので
// このclassでは一度に一個のAVSpeechSynsesizerしか発話しないような動作にする事を目的にします。

import Foundation
import AVFoundation

// 停止通知が届く前に別の話者で再開しても、古い通知で新しいキューを消費させない。
fileprivate final class SpeechQueueDelegate: SpeakRangeDelegate {
    weak var owner: MultiVoiceSpeaker?
    let generation: Int
    init(owner: MultiVoiceSpeaker, generation: Int) {
        self.owner = owner
        self.generation = generation
    }
    func willSpeakRange(range: NSRange) {
        owner?.willSpeakRange(range: range, generation: generation)
    }
    func finishSpeak(isCancel: Bool, speechString: String) {
        owner?.finishSpeak(isCancel: isCancel, speechString: speechString, generation: generation)
    }
    func interruptSpeak(reason: String) { owner?.interruptSpeak(reason: reason, generation: generation) }
    func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID) {
        owner?.interruptSpeakForIrodoriExhaustion(reason: reason, eventID: eventID, generation: generation)
    }
}

fileprivate class SpeechQueue {
    let text:String
    let voiceIdentifier:String?
    let locale:String?
    let type:String
    let pitch:Float
    let rate:Float
    let volume:Float
    let delay:TimeInterval
    let isDummy:Bool
    let fallbackVoiceIdentifier: String
    var queuedSpeaker:SpeechEngineSpeaking?
    init(text:String, voiceIdentifier:String? = nil, locale:String? = nil, type:String = "AVSpeechSynthesizer", pitch:Float = 1, rate:Float = 1, volume:Float = 1, delay:TimeInterval, isDummy:Bool = false, fallbackVoiceIdentifier: String = "") {
        self.text = text
        self.voiceIdentifier = voiceIdentifier
        self.locale = locale
        self.type = type
        self.pitch = pitch
        self.rate = rate
        self.volume = volume
        self.delay = delay
        self.queuedSpeaker = nil
        self.isDummy = isDummy
        self.fallbackVoiceIdentifier = fallbackVoiceIdentifier
    }

    func enqueue(speaker:SpeechEngineSpeaking) {
        self.queuedSpeaker = speaker
        speaker.pitch = pitch
        IrodoriFallbackRate.apply(to: speaker, requestedType: type, mainRate: rate)
        speaker.volume = volume
        speaker.delay = delay
        speaker.Speech(text: text)
    }
    
    func isSpeaking() -> Bool {
        guard let speaker = self.queuedSpeaker else { return false }
        return speaker.isSpeaking()
    }
    
    func isPaused() -> Bool {
        guard let speaker = self.queuedSpeaker else { return false }
        return speaker.isPaused()
    }
    
    func isSpeakEnd() -> Bool {
        guard let speaker = self.queuedSpeaker else { return false }
        if speaker.isSpeaking() { return false }
        return true
    }
    
    func Stop() {
        guard let speaker = self.queuedSpeaker else { return }
        speaker.Stop()
    }
}

class MultiVoiceSpeaker: SpeakRangeDelegate {
    var voicevoxSynthesisSession: VoicevoxSynthesisSession?
    var speakerCache:[String:SpeechEngineSpeaking] = [:]
    var voiceCache:[String:AVSpeechSynthesisVoice] = [:]
    var defaultVoice = SystemVoiceSelection.voice(language: Locale.current.identifier) ?? SystemVoiceSelection.osFallback(language: Locale.current.identifier)
    var currentVoiceIdentifier:String? = nil
    var currentVoiceLocale:String? = nil
    var delegate:SpeakRangeDelegate? = nil

    let speechQueueLock = NSLock()
    fileprivate var speechQueue:[SpeechQueue] = []
    private var speechGeneration = 0
    var isStopping = false
    #if DEBUG && targetEnvironment(simulator)
    var speechDispatchObserverForTesting: ((String, SpeechEngineSpeaking) -> Void)?
    #endif
    
    // Legacy entry point; invalid IDs now use language/quality, not identifier word overlap.
    func getNearVoice(voiceIdentifier:String, targetLocale:String?) -> AVSpeechSynthesisVoice? {
        SystemVoiceSelection.voice(preferredIdentifier: voiceIdentifier, language: targetLocale)
    }
    func getVoice(voiceIdentifier:String?, fallbackLocale:String?) -> AVSpeechSynthesisVoice {
        SystemVoiceSelection.voice(preferredIdentifier: voiceIdentifier, language: fallbackLocale)
            ?? SystemVoiceSelection.osFallback(language: fallbackLocale)
    }

    // VOICEVOXの話者は RealmSpeakerSetting.voiceIdentifier に styleId の文字列表現を格納して流用する
    // (SpeakerSettingsViewController でのVOICEVOX選択時の保存形式と合わせる)。
    func getSpeaker(voiceIdentifier:String?, locale:String?, type:String, fallbackVoiceIdentifier: String = "") -> SpeechEngineSpeaking {
        // Mac Catalyst では VOICEVOX は利用不可(VoicevoxCore.swift 冒頭のコメント参照)。
        // watchOS も同様(VOICEVOXエンジンをWatchに載せる予定は無い)。
        // iCloud同期等で type == "VOICEVOX" な話者設定が来た場合でも、無音でブロックが
        // 空回りしないよう AVSpeechSynthesizer(既定話者)へフォールバックさせる。
        #if !targetEnvironment(macCatalyst) && !os(watchOS)
        if StorefrontFeaturePolicy.allowsOptionalFeatures, IrodoriConfiguration.isBufferedEngine(type), type != "IRODORI" || IrodoriConfiguration.supported {
            let styleId = type == "IRODORI" ? IrodoriConfiguration.styleID : VoicevoxCore.styleId(fromVoiceIdentifier: voiceIdentifier)
            let cacheKey = type == "IRODORI" ? "IRODORI:\(voiceIdentifier ?? "irodori"):\(fallbackVoiceIdentifier):\(locale ?? "")" : "VOICEVOX:\(styleId)"
            if let speaker = speakerCache[cacheKey] {
                (speaker as? VoicevoxSpeaker)?.fallbackLanguage = locale
                return speaker
            }
            let speaker = VoicevoxSpeaker(styleId: styleId)
            speaker.fallbackLanguage = locale
            speaker.individualFallbackVoiceIdentifier = fallbackVoiceIdentifier
            speaker.irodoriVoiceIdentifier = voiceIdentifier ?? "irodori"
            speaker.delegate = self
            speakerCache[cacheKey] = speaker
            return speaker
        }
        #endif
        if StorefrontFeaturePolicy.allowsOptionalFeatures, type == "IRODORI", !fallbackVoiceIdentifier.isEmpty {
            let speaker = Speaker()
            speaker.voice = SystemVoiceSelection.individualFallbackVoice(identifier: fallbackVoiceIdentifier, language: locale)
            speaker.delegate = self
            return speaker
        }
        if let id = voiceIdentifier, let speaker = speakerCache[id] {
            // Revalidate availability instead of retaining an obsolete ID's cached substitute forever.
            (speaker as? Speaker)?.voice = getVoice(voiceIdentifier: id, fallbackLocale: locale)
            return speaker
        }
        let speaker = Speaker()
        let voice = getVoice(voiceIdentifier: voiceIdentifier, fallbackLocale: locale)
        speaker.voice = voice
        speaker.delegate = self
        speakerCache[voice.identifier] = speaker
        return speaker
    }

    fileprivate func startSpeech(queue:SpeechQueue) {
        let speaker = getSpeaker(voiceIdentifier: queue.voiceIdentifier, locale: queue.locale, type: queue.type, fallbackVoiceIdentifier: queue.fallbackVoiceIdentifier)
        #if !os(watchOS)
        (speaker as? VoicevoxSpeaker)?.synthesisSession = voicevoxSynthesisSession
        #endif
        speechGeneration += 1
        speaker.delegate = SpeechQueueDelegate(owner: self, generation: speechGeneration)
        isStopping = false
        queue.enqueue(speaker: speaker)
        #if DEBUG && targetEnvironment(simulator)
        if !queue.isDummy { speechDispatchObserverForTesting?(queue.type, speaker) }
        #endif
    }

    func enqueue(text:String, voiceIdentifier:String?, locale:String?, type:String = "AVSpeechSynthesizer", pitch:Float = 1, rate:Float = 1, volume:Float = 1, delay:TimeInterval = 0, isDummy:Bool = false, fallbackVoiceIdentifier: String = "") {
        //print("MultiVoiceSpeaker speech request got: \(text)")
        let queue = SpeechQueue(text: text, voiceIdentifier: voiceIdentifier, locale: locale, type: type, pitch: pitch, rate: rate, volume: volume, delay: delay, isDummy: isDummy, fallbackVoiceIdentifier: fallbackVoiceIdentifier)

        self.speechQueueLock.lock()
        defer { self.speechQueueLock.unlock() }
        let firstQueue = speechQueue.first
        speechQueue.append(queue)
        if firstQueue != nil {
            return
        }
        startSpeech(queue: queue)
    }

    func Speech(text:String, voiceIdentifier:String?, locale:String?, type:String = "AVSpeechSynthesizer", pitch:Float = 1, rate:Float = 1, volume:Float = 1, delay:TimeInterval = 0, fallbackVoiceIdentifier: String = "") {
        enqueue(text: text, voiceIdentifier: voiceIdentifier, locale: locale, type: type, pitch: pitch, rate: rate, volume: volume, delay: delay, fallbackVoiceIdentifier: fallbackVoiceIdentifier)
    }
    
    func Stop() {
        self.speechQueueLock.lock()
        defer { self.speechQueueLock.unlock() }
        isStopping = true
        if let queue = speechQueue.first {
            queue.Stop()
        }
        speechQueue.removeAll()
    }
    
    func willSpeakRange(range:NSRange) {
        willSpeakRange(range: range, generation: nil)
    }

    fileprivate func willSpeakRange(range: NSRange, generation: Int?) {
        var willSpeakDelegate:SpeakRangeDelegate? = nil
        self.speechQueueLock.lock()
        defer {
            self.speechQueueLock.unlock()
            willSpeakDelegate?.willSpeakRange(range: range)
        }
        guard generation == nil || generation == speechGeneration else { return }
        if let queue = speechQueue.first, queue.isDummy == false {
            willSpeakDelegate = delegate
        }
    }
    private func interruptionDelegate(generation: Int?) -> SpeakRangeDelegate? {
        speechQueueLock.lock(); defer { speechQueueLock.unlock() }
        guard generation == nil || (generation == speechGeneration && speechQueue.first?.isDummy == false) else { return nil }
        return delegate
    }
    func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID) {
        interruptSpeakForIrodoriExhaustion(reason: reason, eventID: eventID, generation: nil)
    }
    fileprivate func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID, generation: Int?) {
        let target = interruptionDelegate(generation: generation)
        #if DEBUG
        print("[IrodoriFlow] queue.exhaustion generation=\(String(describing: generation)) accepted=\(target != nil)")
        #endif
        target?.interruptSpeakForIrodoriExhaustion(reason: reason, eventID: eventID)
    }
    func interruptSpeak(reason: String) { interruptSpeak(reason: reason, generation: nil) }
    fileprivate func interruptSpeak(reason: String, generation: Int?) {
        interruptionDelegate(generation: generation)?.interruptSpeak(reason: reason)
    }
    func finishSpeak(isCancel: Bool, speechString: String) {
        finishSpeak(isCancel: isCancel, speechString: speechString, generation: nil)
    }

    fileprivate func finishSpeak(isCancel: Bool, speechString: String, generation: Int?) {
        var finishDelegate:SpeakRangeDelegate? = nil
        self.speechQueueLock.lock()
        defer {
            self.speechQueueLock.unlock()
            finishDelegate?.finishSpeak(isCancel: isCancel, speechString: speechString)
        }
        guard generation == nil || generation == speechGeneration else { return }
        var isDummy = false
        if speechQueue.count > 0 {
            let queue = speechQueue.removeFirst()
            isDummy = queue.isDummy
        }
        if isStopping {
            speechQueue.removeAll()
            finishDelegate = delegate
            return
        }
        if let queue = speechQueue.first {
            startSpeech(queue: queue)
        }else{
            if isDummy == false {
                finishDelegate = delegate
            }
        }
    }

    // 特定の voiceidentifier の speaker について、事前に speech しておく事で初回の speech に時間がかかる問題を回避するためのmethod
    // (AVSpeechSynthesizer固有の問題への対策なので、VOICEVOXでは何もしない)
    func RegisterVoiceIdentifier(voiceIdentifier:String?, locale:String?, type:String = "AVSpeechSynthesizer") {
        if IrodoriConfiguration.isBufferedEngine(type) { return }
        let speaker = getSpeaker(voiceIdentifier: voiceIdentifier, locale: locale, type: type)
        if speaker.isSpeechKicked { return }
        print("register: \(voiceIdentifier ?? "nil"), \(locale ?? "nil")")
        enqueue(text: " ", voiceIdentifier: voiceIdentifier, locale: locale, type: type, pitch: 1, rate: 1, volume: 0, delay: 0, isDummy: true)
    }
    
    func isDummySpeechAlive() -> Bool {
        self.speechQueueLock.lock()
        defer {
            self.speechQueueLock.unlock()
        }
        for queue in self.speechQueue {
            if queue.isDummy { return true }
        }
        return false
    }
    
    func reloadSynthesizer() {
        for (_, speaker) in self.speakerCache {
            speaker.reloadSynthesizer()
        }
    }

    /// 割り込みで止められた事を、全ての話者に伝える。
    /// 1つでも控えられたなら true(=ブロックの頭から頼み直してよい)。
    @discardableResult
    func noteInterruptedForResume() -> Bool {
        var noted = false
        for (_, speaker) in self.speakerCache {
            if speaker.noteInterruptedForResume() { noted = true }
        }
        return noted
    }
    
    #if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
    func ChangeSpeakerWillSpeakRangeType() {
        for (_, speaker) in self.speakerCache {
            speaker.ChangeSpeakerWillSpeakRangeType()
        }
    }
    #endif // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました

    var isSpeaking:Bool {
        get {
            self.speechQueueLock.lock()
            defer { self.speechQueueLock.unlock() }
            for speaker in speechQueue {
                if speaker.isSpeaking() { return true }
            }
            return false
        }
    }
    
    var isPaused:Bool {
        get {
            self.speechQueueLock.lock()
            defer { self.speechQueueLock.unlock() }
            for speaker in speechQueue {
                if speaker.isPaused() { return true }
            }
            return false
        }
    }

    // 下層の AVSpeechSynthesizer が実際にまだ動いている(発話中 or 一時停止中)かどうか。
    // Stop() は speechQueue を即 removeAll するため、上の isSpeaking/isPaused は
    // stopSpeaking(.immediate) のキャンセルが完了する前でも false を返してしまう。
    // 「停止しきっていない synth に再度 speak して AVAudioBuffer を壊し永久固着させる」
    // バグ(synth wedge)を避けるため、ここでは speakerCache 内の synth の実状態を直接見る。
    var isAnySynthesizerActive:Bool {
        get {
            for (_, speaker) in speakerCache {
                if speaker.isSpeaking() || speaker.isPaused() { return true }
            }
            return false
        }
    }
}
