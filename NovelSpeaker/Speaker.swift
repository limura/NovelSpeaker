//
//  SpeakerSwift.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2020/01/10.
//  Copyright © 2020 IIMURA Takuji. All rights reserved.
//

import Foundation
import AVFoundation

/// Availability and quality are objective inputs; quality is not a promise of personal preference.
enum SystemVoiceSelection {
    struct Candidate: Equatable {
        let identifier: String
        let language: String
        let quality: Int
    }
    struct Identity: Equatable { let engine: String; let identifier: String }
    static func normalizedLanguage(_ language: String?) -> String {
        (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "@", maxSplits: 1).first.map(String.init)?
            .replacingOccurrences(of: "_", with: "-").lowercased() ?? ""
    }
    static func select(_ voices: [Candidate], preferredIdentifier: String? = nil,
                       language: String?, systemDefaultIdentifier: String? = nil) -> String? {
        let available = voices.filter { !$0.identifier.isEmpty }
        // A valid explicit choice remains authoritative, even when its stored locale differs.
        if let id = preferredIdentifier, available.contains(where: { $0.identifier == id }) { return id }
        func matching(_ tag: String) -> [Candidate] {
            guard !tag.isEmpty else { return [] }
            let exact = available.filter { normalizedLanguage($0.language) == tag }
            if !exact.isEmpty { return exact }
            let parts = tag.split(separator: "-")
            let base = parts.first
            if let script = parts.dropFirst().first(where: { $0.count == 4 }) {
                let scriptMatches = available.filter {
                    let other = normalizedLanguage($0.language).split(separator: "-")
                    return other.first == base && other.dropFirst().contains(script)
                }
                if !scriptMatches.isEmpty { return scriptMatches }
            }
            return available.filter { normalizedLanguage($0.language).split(separator: "-").first == base }
        }
        var pool = matching(normalizedLanguage(language))
        if pool.isEmpty, let system = available.first(where: { $0.identifier == systemDefaultIdentifier }) {
            pool = matching(normalizedLanguage(system.language))
        }
        if pool.isEmpty { pool = available }
        return pool.sorted {
            if $0.quality != $1.quality { return $0.quality > $1.quality }
            return $0.identifier < $1.identifier
        }.first?.identifier
    }
    /// The standard setting is tried at most once. Its own failure goes straight to system speech.
    static func shouldTryStandard(requested: Identity, standard: Identity?, alreadyTried: Bool,
                                  isAvailable: (Identity) -> Bool) -> Bool {
        guard !alreadyTried, let standard, standard != requested else { return false }
        return isAvailable(standard)
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedVoices: [AVSpeechSynthesisVoice]?
    nonisolated(unsafe) private static var cachedAt: TimeInterval = 0
    nonisolated(unsafe) private static var choices: [String: String] = [:]
    static func invalidate() {
        lock.lock(); defer { lock.unlock() }
        cachedVoices = nil; choices.removeAll()
    }
    private static func inventoryLocked() -> [AVSpeechSynthesisVoice] {
        let now = ProcessInfo.processInfo.systemUptime
        if cachedVoices == nil || now - cachedAt >= 300 {
            cachedVoices = AVSpeechSynthesisVoice.speechVoices(); cachedAt = now; choices.removeAll()
        }
        return cachedVoices ?? []
    }
    static func availableVoices() -> [AVSpeechSynthesisVoice] {
        lock.lock(); defer { lock.unlock() }
        return inventoryLocked()
    }
    static func exactVoice(identifier: String) -> AVSpeechSynthesisVoice? {
        lock.lock(); defer { lock.unlock() }
        return inventoryLocked().first { $0.identifier == identifier }
    }
    static func voice(preferredIdentifier: String? = nil, language: String?) -> AVSpeechSynthesisVoice? {
        lock.lock(); defer { lock.unlock() }
        let voices = inventoryLocked()
        let targetLanguage = normalizedLanguage(language).isEmpty ? Locale.current.identifier : language
        let key = (preferredIdentifier ?? "") + "|" + normalizedLanguage(targetLanguage)
        let id: String
        if let cached = choices[key] { id = cached }
        else {
            let candidates = voices.map { Candidate(identifier: $0.identifier, language: $0.language, quality: $0.quality.rawValue) }
            id = select(candidates, preferredIdentifier: preferredIdentifier, language: targetLanguage,
                        systemDefaultIdentifier: AVSpeechSynthesisVoice().identifier) ?? ""
            choices[key] = id
        }
        // Use the enumerated object; identifier initializers may silently substitute another voice.
        return voices.first { $0.identifier == id }
    }
    static func languageMatches(_ lhs: String?, _ rhs: String?) -> Bool {
        let a = normalizedLanguage(lhs).split(separator: "-").first
        let b = normalizedLanguage(rhs).split(separator: "-").first
        return a != nil && a == b
    }
    static func individualFallbackVoice(identifier: String, language: String?) -> AVSpeechSynthesisVoice {
        let target = normalizedLanguage(language).isEmpty ? "ja-JP" : language!
        if let exact = exactVoice(identifier: identifier), languageMatches(exact.language, target) { return exact }
        return voice(language: target) ?? osFallback(language: target)
    }
    static func osFallback(language: String?) -> AVSpeechSynthesisVoice {
        let tag = normalizedLanguage(normalizedLanguage(language).isEmpty ? Locale.current.identifier : language)
        if !tag.isEmpty, let voice = AVSpeechSynthesisVoice(language: tag),
           normalizedLanguage(voice.language).split(separator: "-").first == tag.split(separator: "-").first { return voice }
        return AVSpeechSynthesisVoice()
    }
}

protocol SpeakRangeDelegate {
    func willSpeakRange(range:NSRange)
    func finishSpeak(isCancel:Bool, speechString:String)
    /// 未読のまま中断した通知。読み終わりによるページ送りとは分離する。
    func interruptSpeak(reason: String)
    func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID)
}

extension SpeakRangeDelegate {
    func interruptSpeak(reason: String) {}
    func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID) { interruptSpeak(reason: reason) }
}

// MultiVoiceSpeaker が AVSpeechSynthesizer(Speaker)/VOICEVOX(VoicevoxSpeaker) のどちらでも
// 同じように扱えるようにするための、Speaker の実質的なインターフェース切り出し。
// AVSpeechSynthesisVoice に依存する部分(voice/SetVoiceWith)は各エンジン固有の話者選択方法が
// 違いすぎるためここには含めず、MultiVoiceSpeaker.getSpeaker() 側でエンジンごとに設定する。
/// Irodori-only normalized slider -> physical PCM playback multiplier.
/// Reader temporary-rate adjustment is applied to the slider before this conversion.
enum IrodoriPlaybackRate {
    static func multiplier(from rate: Float) -> Float {
        let safe = rate.isNaN ? AVSpeechUtteranceDefaultSpeechRate : rate
        let x = min(Float(1), max(Float(0), safe))
        return max(Float(1.0 / 32.0), x <= 0.5 ? 2 * x : 1 + 6 * (x - 0.5))
    }
}

/// Approximate Irodori -> system fallback calibration only. No stored-rate migration.
/// Lower domain: mean Mac Kyoko/Otoya cubic; upper: measured pooled median knots.
/// Neither is an O-ren/iOS calibration. Censored high-speed targets cannot be matched.
enum IrodoriFallbackRate {
    static func systemRate(from mainRate: Float) -> Float {
        systemRate(fromMultiplier: IrodoriPlaybackRate.multiplier(from: mainRate))
    }
    static func systemRate(fromMultiplier multiplier: Float) -> Float {
        let safe = multiplier.isNaN ? Float(1) : multiplier
        let m = min(Float(4), max(Float(1.0 / 32.0), safe))
        guard m > Float(0.6) else { return AVSpeechUtteranceMinimumSpeechRate }
        if m <= 2 {
            let z = min(1.0, max(0.0, (Double(m) / 2 - 0.3) / 0.7))
            let u = 1.0 - z
            return Float(3 * 0.538105 * z * u * u + 3 * 0.57986 * z * z * u + 0.62262 * z * z * z)
        }
        // 2x anchor retains the accepted cubic. Remaining knots are matched-duration
        // medians (6 texts x 2 references x 2 Mac voices); 4x includes 5/24 censored
        // samples capped at AV max, not reported as successful matches.
        let values: [Float] = [0.62262, 0.6999497, 0.77638996, 0.8596867, 0.93438786]
        let position = (m - 2) * 2
        let i = min(3, Int(position))
        let value = values[i] + (values[i + 1] - values[i]) * (position - Float(i))
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, value))
    }
    /// Buffered Irodori keeps the normalized slider for its own PCM conversion.
    static func apply(to speaker: SpeechEngineSpeaking, requestedType: String, mainRate: Float) {
        speaker.rate = requestedType == "IRODORI" && speaker is Speaker ? systemRate(from: mainRate) : mainRate
    }
}

protocol SpeechEngineSpeaking: AnyObject {
    func Speech(text:String)
    func Stop()
    func Pause()
    func Resume()
    var pitch:Float { get set }
    var rate:Float { get set }
    var volume:Float { get set }
    var delay:TimeInterval { get set }
    var delegate:SpeakRangeDelegate? { get set }
    func isSpeaking() -> Bool
    func isPaused() -> Bool
    func reloadSynthesizer()
    var isSpeechKicked:Bool { get }
    /// 割り込み(アラーム等)で止められた事を伝える。
    /// 次に**同じ本文**を頼まれた時、頭からではなく止まった所の少し手前から鳴らすための控え。
    /// 途中の位置から頼み直すと本文が変わって作り置きが当たらなくなるので、
    /// 「頼むのはブロック丸ごと・鳴らす時に飛ばす」という形にしてある。
    ///
    /// - Returns: 控えられたか。**true の時だけ**、上位はブロックの頭から頼み直してよい。
    ///   false の話者に頭から頼み直すと、飛ばす手段が無いので丸ごと聞き直しになる。
    @discardableResult
    func noteInterruptedForResume() -> Bool
}

extension SpeechEngineSpeaking {
    // 途中から鳴らし直せるのは、音声をバッファとして持っている VOICEVOX だけ。
    // AVSpeechSynthesizer は合成と再生が一体で、途中から鳴らす手段が無い。
    // (代わりに、途中の位置から頼み直しても合成のやり直しにはならないので、
    //  上位は位置をそのままにして頼み直せばよい)
    @discardableResult
    func noteInterruptedForResume() -> Bool { return false }
}

// Speaker が「発話直前にオーディオセッションを整える」ために使う最小の抽象。
// 具体的なセッション管理(アクティブ化や deactivate のライフサイクル)は上位レイヤが実装し、
// Speaker 自身は上位の具象クラス(StorySpeaker 等)に依存しないようにするためのもの。
// 未登録(coordinator=nil)なら Speaker は何もしないので、単体・他プラットフォームでもそのまま動く。
protocol SpeakerAudioSessionCoordinator: AnyObject {
    // speak 直前に呼ばれる。セッションが落ちていたら同期的に立て直す等の準備を行う。
    func prepareAudioSessionForSpeechSynchronously()
    // オーディオセッションを deactivate する度に増える世代番号。
    // synth がこの世代をまたいでいたら内部オーディオエンジンが切れて固着しうるので、作り直す判定に使う。
    var audioSessionGeneration: Int { get }
}

#if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
class Speaker {
    var speaker_Original:Speaker_Original? = nil
    var speaker_WithoutWillSpeakRange:Speaker_WithoutWillSpeakRange? = nil
    
    init() {
        AssignSpeaker()
    }
    
    func AssignSpeaker() {
        if NovelSpeakerUtility.GetIsDisableWillSpeakRange() {
            if speaker_Original == nil && speaker_WithoutWillSpeakRange != nil {
                return
            }
            speaker_Original = nil
            speaker_WithoutWillSpeakRange = Speaker_WithoutWillSpeakRange()
        }else{
            if speaker_Original != nil && speaker_WithoutWillSpeakRange == nil {
                return
            }
            speaker_Original = Speaker_Original()
            speaker_WithoutWillSpeakRange = nil
        }
    }
    
    func Speech(text:String) {
        speaker_Original?.Speech(text: text)
        speaker_WithoutWillSpeakRange?.Speech(text: text)
    }
    
    func Stop() {
        speaker_Original?.Stop()
        speaker_WithoutWillSpeakRange?.Stop()
    }
    
    func Pause() {
        speaker_Original?.Pause()
        speaker_WithoutWillSpeakRange?.Pause()
    }
    
    func Resume() {
        speaker_Original?.Resume()
        speaker_WithoutWillSpeakRange?.Resume()
    }
    
    var voice:AVSpeechSynthesisVoice {
        get {
            if let speaker = speaker_Original {
                return speaker.voice
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.voice
            }
            return AVSpeechSynthesisVoice()
        }
        set(value) {
            speaker_Original?.voice = value
            speaker_WithoutWillSpeakRange?.voice = value
        }
    }
    func SetVoiceWith(identifier:String, language:String) {
        speaker_Original?.SetVoiceWith(identifier: identifier, language: language)
        speaker_WithoutWillSpeakRange?.SetVoiceWith(identifier: identifier, language: language)
    }
    func SetVoiceWith(language:String) {
        speaker_Original?.SetVoiceWith(language: language)
        speaker_WithoutWillSpeakRange?.SetVoiceWith(language: language)
    }
    var pitch:Float {
        get {
            if let speaker = speaker_Original {
                return speaker.pitch
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.pitch
            }
            return 1.0
        }
        set(value) {
            speaker_Original?.pitch = value
            speaker_WithoutWillSpeakRange?.pitch = value
        }
    }
    var rate:Float {
        get {
            if let speaker = speaker_Original {
                return speaker.rate
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.rate
            }
            return 1.0
        }
        set(value) {
            speaker_Original?.rate = value
            speaker_WithoutWillSpeakRange?.rate = value
        }
    }
    var volume:Float {
        get {
            if let speaker = speaker_Original {
                return speaker.volume
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.volume
            }
            return 1.0
        }
        set(value) {
            speaker_Original?.volume = value
            speaker_WithoutWillSpeakRange?.volume = value
        }
    }
    var delay:TimeInterval {
        get {
            if let speaker = speaker_Original {
                return speaker.delay
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.delay
            }
            return 1.0
        }
        set(value) {
            speaker_Original?.delay = value
            speaker_WithoutWillSpeakRange?.delay = value
        }
    }
    var delegate:SpeakRangeDelegate? {
        get {
            if let speaker = speaker_Original {
                return speaker.delegate
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.delegate
            }
            return nil
        }
        set(value) {
            speaker_Original?.delegate = value
            speaker_WithoutWillSpeakRange?.delegate = value
        }
    }

    func isSpeaking() -> Bool {
        if let speaker = speaker_Original {
            return speaker.isSpeaking()
        }
        if let speaker = speaker_WithoutWillSpeakRange {
            return speaker.isSpeaking()
        }
        return false
    }
    
    func reloadSynthesizer() {
        speaker_Original?.reloadSynthesizer()
        speaker_WithoutWillSpeakRange?.reloadSynthesizer()
    }
    
    func ChangeSpeakerWillSpeakRangeType() {
        let prevSpeakerOriginal = speaker_Original
        let prevSpeakerWithoutWillSpeakRange = speaker_WithoutWillSpeakRange
        AssignSpeaker()
        if let speaker = speaker_Original, let prev = prevSpeakerWithoutWillSpeakRange {
            speaker.delegate = prev.delegate
            speaker.voice = prev.voice
            speaker.delay = prev.delay
            speaker.volume = prev.volume
            speaker.rate = prev.rate
            speaker.pitch = prev.pitch
        }
        if let speaker = speaker_WithoutWillSpeakRange, let prev = prevSpeakerOriginal {
            speaker.delegate = prev.delegate
            speaker.voice = prev.voice
            speaker.delay = prev.delay
            speaker.volume = prev.volume
            speaker.rate = prev.rate
            speaker.pitch = prev.pitch
        }
    }
    
    func isPaused() -> Bool {
        if let speaker = speaker_Original {
            return speaker.isPaused()
        }
        if let speaker = speaker_WithoutWillSpeakRange {
            return speaker.isPaused()
        }
        return false
    }

    var isSpeechKicked:Bool {
        get {
            if let speaker = speaker_Original {
                return speaker.isSpeechKicked
            }
            if let speaker = speaker_WithoutWillSpeakRange {
                return speaker.isSpeechKicked
            }
            return false
        }
    }
}
class Speaker_Original: NSObject, AVSpeechSynthesizerDelegate {
}
#endif // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました

// synth の最後の postUtteranceDelay は無視されるため、完了通知をアプリ側で遅らせる。
// 待機中も発話中として扱い、停止は予約を取り消し、一時停止は残り時間を保存する。
final class SpeechCompletionWait {
    private var workItem: DispatchWorkItem?
    private var completion: (() -> Void)?
    private var deadline: TimeInterval = 0
    private var remaining: TimeInterval = 0
    private var generation = 0
    private(set) var isPaused = false
    var isActive: Bool { completion != nil }

    func start(seconds: TimeInterval, completion: @escaping () -> Void) {
        cancel()
        self.completion = completion
        remaining = max(0, seconds)
        schedule()
    }
    private func schedule() {
        deadline = ProcessInfo.processInfo.systemUptime + remaining
        let currentGeneration = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.generation == currentGeneration, !self.isPaused else { return }
            let callback = self.completion
            self.cancel()
            callback?()
        }
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: item)
    }
    func pause() {
        guard isActive, !isPaused else { return }
        remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        isPaused = true
        generation += 1
        workItem?.cancel()
    }
    func resume() {
        guard isActive, isPaused else { return }
        isPaused = false
        schedule()
    }
    func cancel() {
        generation += 1
        workItem?.cancel()
        workItem = nil
        completion = nil
        isPaused = false
    }
}

class Speaker: NSObject, AVSpeechSynthesizerDelegate, SpeechEngineSpeaking {
    private let completionWait = SpeechCompletionWait()
    private var speechGeneration = 0
    var synthesizer = AVSpeechSynthesizer()
    var m_Voice:AVSpeechSynthesisVoice = SystemVoiceSelection.voice(language: Locale.current.identifier) ?? SystemVoiceSelection.osFallback(language: Locale.current.identifier)
    var m_Pitch:Float = 1.0
    var m_Rate:Float = AVSpeechUtteranceDefaultSpeechRate
    var m_Volume:Float = 1.0
    var m_Delay:TimeInterval = 0.0
    var m_Delegate:SpeakRangeDelegate? = nil
    var isSpeechKicked:Bool = false
    // 発話直前にオーディオセッションを整えるための上位レイヤ(任意)。
    // 未登録(nil)なら何もしないので、Speaker 自体は上位の具象クラスに依存せず単体で動く。
    static weak var audioSessionCoordinator: SpeakerAudioSessionCoordinator?
    // この synth が作られた時点のオーディオセッション世代。coordinator の世代と食い違っていれば、
    // この synth は deactivate をまたいで生き残っており内部エンジンが切れて固着しうるので作り直す。
    private var bornAudioSessionGeneration:Int = Speaker.audioSessionCoordinator?.audioSessionGeneration ?? 0

    override init() {
        super.init()
        synthesizer.delegate = self
        SetNotificationHandler()
    }

    deinit {
        RemoveNotificationHandler()
        synthesizer.delegate = nil
    }

    func Speech(text:String) {
        speechGeneration += 1
        if NiftyUtility.isTesting() {
            return
        }
        completionWait.cancel()
        isSpeechKicked = true
        // アプリ全体の不変条件:「オーディオセッションが deactivate された状態/それをまたいだ synth への
        // speak」が固着(synth wedge)の根本原因。全 speak はこの Speech() を通るので、ここで是正する。
        // 具体的なセッション操作は上位レイヤ(coordinator)に委譲し、Speaker は上位の具象クラスに依存しない。
        // coordinator 未登録なら何もしない(従来どおりの素の挙動・他プラットフォームでもそのまま動く)。
        if let coordinator = Speaker.audioSessionCoordinator {
            // (1) セッションが落ちていたら同期的に立て直す。
            coordinator.prepareAudioSessionForSpeechSynchronously()
            // (2) deactivate をまたいで生き残った synth は作り直す(世代が変わらない通常時は何もしない)。
            if bornAudioSessionGeneration != coordinator.audioSessionGeneration {
                synthesizer = AVSpeechSynthesizer()
                synthesizer.delegate = self
                bornAudioSessionGeneration = coordinator.audioSessionGeneration
            }
        }
        let utt = AVSpeechUtterance(string: text)
        utt.voice = m_Voice
        utt.pitchMultiplier = m_Pitch
        utt.rate = m_Rate
        utt.volume = max(0.0, min(1.0, m_Volume))
        synthesizer.speak(utt)
    }
    
    func Stop() {
        speechGeneration += 1
        let stoppedGeneration = speechGeneration
        let wasWaiting = completionWait.isActive
        completionWait.cancel()
        synthesizer.stopSpeaking(at: .immediate)
        if wasWaiting {
            // MultiVoiceSpeaker.Stop()はキューのロックを保持している。
            // 同期通知ではそのロックへ再入するため、VOICEVOX側と同様に非同期で返す。
            // 再開・再停止・synth再作成後には古い通知で新しいキューを消費させない。
            let stoppedDelegate = delegate
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.speechGeneration == stoppedGeneration else { return }
                stoppedDelegate?.finishSpeak(isCancel: true, speechString: "")
            }
        }
    }
    
    func Pause() {
        if completionWait.isActive { completionWait.pause(); return }
        synthesizer.pauseSpeaking(at: .immediate)
    }
    
    func Resume() {
        if completionWait.isActive { completionWait.resume(); return }
        synthesizer.continueSpeaking()
    }
    
    var voice:AVSpeechSynthesisVoice {
        get { return m_Voice }
        set(value) { m_Voice = value }
    }
    func SetVoiceWith(identifier:String, language:String) {
        m_Voice = SystemVoiceSelection.voice(preferredIdentifier: identifier, language: language)
            ?? SystemVoiceSelection.osFallback(language: language)
    }
    func SetVoiceWith(language:String) {
        m_Voice = SystemVoiceSelection.voice(language: language) ?? SystemVoiceSelection.osFallback(language: language)
    }
    var pitch:Float {
        get { return m_Pitch }
        set(value) { m_Pitch = value }
    }
    var rate:Float {
        get { return m_Rate }
        set(value) {
            if value > AVSpeechUtteranceMaximumSpeechRate {
                m_Rate = AVSpeechUtteranceMaximumSpeechRate
                return
            }
            if value < AVSpeechUtteranceMinimumSpeechRate {
                m_Rate = AVSpeechUtteranceMinimumSpeechRate
                return
            }
            m_Rate = value
        }
    }
    var volume:Float {
        get { return m_Volume }
        set(value) {
            m_Volume = max(0.0, min(1.0, value))
        }
    }
    var delay:TimeInterval {
        get { return m_Delay }
        set(value) { m_Delay = value }
    }
    var delegate:SpeakRangeDelegate? {
        get { return m_Delegate }
        set(value) { m_Delegate = value }
    }
    
    func SetNotificationHandler() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sessionDidInterrupt(notification:)), name: AVAudioSession.interruptionNotification, object: nil)
    }
    func RemoveNotificationHandler() {
        let center = NotificationCenter.default
        center.removeObserver(self)
    }
    
    // ★「割り込まれた時にどうするか」の判断は StorySpeaker が持っている。
    // アラームや電話は VOICEVOX でも起きるので、エンジンごとに違う振る舞いに
    // なっていると追えなくなるため、あちらでまとめて止める/戻すを決めている。
    // ここでやるのは、その判断が届く前に音を止めておく事だけ。
    // (StorySpeaker が止めた後なら pause/continue はどちらも空振りする)
    @objc func sessionDidInterrupt(notification:Notification) {
        guard let interruptType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber, let type = AVAudioSession.InterruptionType(rawValue: interruptType.uintValue) else { return }
        switch type {
        case AVAudioSession.InterruptionType.began:
            Pause()
        case AVAudioSession.InterruptionType.ended:
            Resume()
        default:
            break
        }
    }
    
    @objc func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let seconds = max(0, m_Delay)
        guard seconds > 0 else {
            delegate?.finishSpeak(isCancel: false, speechString: utterance.speechString)
            return
        }
        completionWait.start(seconds: seconds) { [weak self] in
            guard let self = self else { return }
            self.delegate?.finishSpeak(isCancel: false, speechString: utterance.speechString)
        }
    }
    @objc func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        completionWait.cancel()
        delegate?.finishSpeak(isCancel: true, speechString: utterance.speechString)
    }

    #if !os(watchOS)
    @objc func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        if let delegate = self.m_Delegate {
            delegate.willSpeakRange(range: characterRange)
        }
    }
    #endif
    
    func isSpeaking() -> Bool {
        return completionWait.isActive || self.synthesizer.isSpeaking
    }
    
    func reloadSynthesizer() {
        speechGeneration += 1
        completionWait.cancel()
        synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
    }
    
    func isPaused() -> Bool {
        return completionWait.isPaused || self.synthesizer.isPaused
    }
}
#if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
class Speaker_WithoutWillSpeakRange: NSObject, AVSpeechSynthesizerDelegate {
    var synthesizer = AVSpeechSynthesizer()
    var m_Voice:AVSpeechSynthesisVoice = SystemVoiceSelection.voice(language: Locale.current.identifier) ?? SystemVoiceSelection.osFallback(language: Locale.current.identifier)
    var m_Pitch:Float = 1.0
    var m_Rate:Float = AVSpeechUtteranceDefaultSpeechRate
    var m_Volume:Float = 1.0
    var m_Delay:TimeInterval = 0.0
    var m_Delegate:SpeakRangeDelegate? = nil
    var isSpeechKicked:Bool = false
    
    override init() {
        super.init()
        synthesizer.delegate = self
        SetNotificationHandler()
    }
    
    deinit {
        RemoveNotificationHandler()
        synthesizer.delegate = nil
    }
    
    func Speech(text:String) {
        if NiftyUtility.isTesting() {
            return
        }
        isSpeechKicked = true
        let utt = AVSpeechUtterance(string: text)
        utt.voice = m_Voice
        utt.pitchMultiplier = m_Pitch
        utt.rate = m_Rate
        utt.postUtteranceDelay = m_Delay
        utt.volume = max(0.0, min(1.0, m_Volume))
        synthesizer.speak(utt)
    }
    
    func Stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }
    
    func Pause() {
        synthesizer.pauseSpeaking(at: .immediate)
    }
    
    func Resume() {
        synthesizer.continueSpeaking()
    }
    
    var voice:AVSpeechSynthesisVoice {
        get { return m_Voice }
        set(value) { m_Voice = value }
    }
    func SetVoiceWith(identifier:String, language:String) {
        m_Voice = SystemVoiceSelection.voice(preferredIdentifier: identifier, language: language)
            ?? SystemVoiceSelection.osFallback(language: language)
    }
    func SetVoiceWith(language:String) {
        m_Voice = SystemVoiceSelection.voice(language: language) ?? SystemVoiceSelection.osFallback(language: language)
    }
    var pitch:Float {
        get { return m_Pitch }
        set(value) { m_Pitch = value }
    }
    var rate:Float {
        get { return m_Rate }
        set(value) {
            if value > AVSpeechUtteranceMaximumSpeechRate {
                m_Rate = AVSpeechUtteranceMaximumSpeechRate
                return
            }
            if value < AVSpeechUtteranceMinimumSpeechRate {
                m_Rate = AVSpeechUtteranceMinimumSpeechRate
                return
            }
            m_Rate = value
        }
    }
    var volume:Float {
        get { return m_Volume }
        set(value) {
            m_Volume = max(0.0, min(1.0, value))
        }
    }
    var delay:TimeInterval {
        get { return m_Delay }
        set(value) { m_Delay = value }
    }
    var delegate:SpeakRangeDelegate? {
        get { return m_Delegate }
        set(value) { m_Delegate = value }
    }
    
    func SetNotificationHandler() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sessionDidInterrupt(notification:)), name: AVAudioSession.interruptionNotification, object: nil)
    }
    func RemoveNotificationHandler() {
        let center = NotificationCenter.default
        center.removeObserver(self)
    }
    
    // ★「割り込まれた時にどうするか」の判断は StorySpeaker が持っている。
    // アラームや電話は VOICEVOX でも起きるので、エンジンごとに違う振る舞いに
    // なっていると追えなくなるため、あちらでまとめて止める/戻すを決めている。
    // ここでやるのは、その判断が届く前に音を止めておく事だけ。
    // (StorySpeaker が止めた後なら pause/continue はどちらも空振りする)
    @objc func sessionDidInterrupt(notification:Notification) {
        guard let interruptType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber, let type = AVAudioSession.InterruptionType(rawValue: interruptType.uintValue) else { return }
        switch type {
        case AVAudioSession.InterruptionType.began:
            Pause()
        case AVAudioSession.InterruptionType.ended:
            Resume()
        default:
            break
        }
    }
    
    @objc func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        delegate?.finishSpeak(isCancel: false, speechString: utterance.speechString)
    }
    @objc func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        delegate?.finishSpeak(isCancel: true, speechString: utterance.speechString)
    }

    /*
    #if !os(watchOS)
    @objc func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        if let delegate = self.m_Delegate {
            delegate.willSpeakRange(range: characterRange)
        }
    }
    #endif
     */
    
    func isSpeaking() -> Bool {
        return self.synthesizer.isSpeaking
    }
    
    func reloadSynthesizer() {
        synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
    }
    
    func isPaused() -> Bool {
        return self.synthesizer.isPaused
    }
}
#endif // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
