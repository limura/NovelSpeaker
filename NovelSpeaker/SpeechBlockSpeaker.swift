//
//  SpeechBlockSpeaker.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2020/01/10.
//  Copyright © 2020 IIMURA Takuji. All rights reserved.
//

import Foundation
import AVFoundation

/// Coalesce Irodori progress callbacks within a block in either playback route.
/// Explicit refill, a new block, or a lock transition can always scan immediately.
struct IrodoriPrefetchCadence {
    private struct Position: Equatable {
        let session: VoicevoxSynthesisSession
        let block: Int
        let revision: UInt64
    }
    private var last: (position: Position, time: TimeInterval)?

    mutating func shouldScan(session: VoicevoxSynthesisSession, block: Int,
                             route: (usesCPU: Bool, revision: UInt64, foreground: Bool),
                             now: TimeInterval, fromProgress: Bool) -> Bool {
        guard route.foreground || route.usesCPU else { return false }
        let position = Position(session: session, block: block, revision: route.revision)
        if fromProgress, let last, last.position == position, now - last.time < 1 {
            return false
        }
        last = (position, now)
        return true
    }
}

class SpeechBlockSpeaker: NSObject, SpeakRangeDelegate {
    let speaker = MultiVoiceSpeaker()

    var speechBlockArray:[CombinedSpeechBlock] = [] {
        didSet { irodoriPrefetchCadence = .init(); updateVoicevoxModelUse() }
    }
    // 発話中の速度・音量変更(次のブロックから適用)用の倍率。
    // block には話者設定の値が焼き込まれているので、設定変更を発話中に反映したい時は
    // ここに「新しい値 ÷ 焼き込み時の値」を入れる(enqueue 時に block の値へ掛ける)。
    // ブロック列が組み直される時(setSpeechBlockArray)は最新の設定で焼き直されるので 1.0 に戻す。
    var rateMultiplier: Float = 1.0
    var volumeMultiplier: Float = 1.0
    var currentSpeechBlockIndex:Int = 0
    var delegate:SpeakRangeDelegate? = nil
    private var voicevoxModelUse: VoicevoxModelUse?
    private var nextChapterPlaybackSession: VoicevoxSynthesisSession?
    var m_IsSpeaking = false {
        didSet {
            if m_IsSpeaking && !oldValue {
                if let session = nextChapterPlaybackSession, VoicevoxCore.shared.isSynthesisSessionCurrent(session) {
                    speaker.voicevoxSynthesisSession = session
                } else {
                    speaker.voicevoxSynthesisSession = VoicevoxCore.shared.newSynthesisSession(forPlayback: true)
                }
                nextChapterPlaybackSession = nil
            }
            updateVoicevoxModelUse()
        }
    }

    private func updateVoicevoxModelUse() {
        if !m_IsSpeaking || !speechBlockArray.contains(where: { $0.type == "VOICEVOX" }) {
            voicevoxModelUse = nil
        } else if voicevoxModelUse == nil {
            voicevoxModelUse = VoicevoxCore.shared.beginModelUse()
        }
    }
    // 現在のblockの先頭部分が全体のDisplayStringに対してどれだけのオフセットを持っているかの値
    var currentDisplayStringOffset = 0
    // Blockの先頭からの読み上げ開始位置のズレ(読み上げを開始する時はBlockの途中から始まる可能性があり、そのズレを表す)
    var currentBlockDisplayOffset = 0
    var currentBlockSpeechOffset = 0
    // 現在の先頭からの読み上げ中の位置(willSpeakRange で知らされる location と同じ値)
    var currentSpeakingLocation = 0
    // willSpeakRange が呼ばれた回数。synth wedge 検出で「発話が実際に進んだか」の判定に使う。
    var willSpeakRangeCallCount = 0
    // speak() ごとに増える世代番号。停止/次 speak で進行中の wedge watcher を失効させ、
    // 「停止→同じブロックで再生し直し」をまたいだ誤回復を防ぐ。
    private var speakGeneration = 0
    
    // StopSpeech() で実際に読み上げが止まった時のハンドラ
    let stopSpeechHandlerLockObject = NSObject()
    var stopSpeechHandler:(()->Void)? = nil
    private var stopSpeechHandlerGeneration = 0
    
    override init() {
        super.init()
        speaker.delegate = self
    }
    
    var displayText:String {
        get {
            var result:String = ""
            for blockInfo in speechBlockArray {
                result += blockInfo.displayText
            }
            return result
        }
    }
    
    var speechText:String {
        get {
            var result:String = ""
            for blockInfo in speechBlockArray {
                result += blockInfo.speechText
            }
            return result
        }
    }
    var isWaitingToStart: Bool { startWhenIdleWorkItem != nil }
    var isSpeaking:Bool {
        get { return m_IsSpeaking }
    }
    var isSpeakingBySynthesizerState:Bool {
        get { return speaker.isSpeaking }
    }
    var isPausedBySynthesizerState:Bool {
        get { return speaker.isPaused }
    }
    var isAnySynthesizerActive:Bool {
        get { return speaker.isAnySynthesizerActive }
    }
    // 停止しきっていない synth に speak し直すのを避けるため、idle になるのを待ってから開始する予約。
    private var startWhenIdleWorkItem:DispatchWorkItem? = nil

    func GetSpeechTextWith(range:NSRange) -> String {
        let startOffset = DisplayLocationToSpeechLocation(location: range.location)
        let endOffset = DisplayLocationToSpeechLocation(location: range.location + range.length)
        let speechText = self.speechText
        let speechTextCount = speechText.unicodeScalars.count
        if speechTextCount < startOffset || speechTextCount < endOffset { return "" }
        let startIndex = speechText.index(speechText.startIndex, offsetBy: startOffset)
        let endIndex = speechText.index(speechText.startIndex, offsetBy: endOffset)
        return String(speechText[startIndex..<endIndex])
    }
    
    func DisplayLocationToSpeechLocation(location:Int) -> Int {
        var displayLocation = 0
        var speechLocation = 0
        
        for blockInfo in speechBlockArray {
            let displayTextCount = blockInfo.displayText.unicodeScalars.count
            let speechTextCount = blockInfo.speechText.unicodeScalars.count
            if displayLocation + displayTextCount > location {
                let displayOffset = Float(location - displayLocation)
                let speechOffset = displayOffset * Float(speechTextCount) / Float(displayTextCount)
                speechLocation += Int(speechOffset + 0.5)
                break
            }
            displayLocation += displayTextCount
            speechLocation += speechTextCount
        }
        return speechLocation
    }
    func SpeechLocationToDisplayLocation(location:Int) -> Int {
        var displayLocation = 0
        var speechLocation = 0
        
        for blockInfo in speechBlockArray {
            let displayTextCount = blockInfo.displayText.unicodeScalars.count
            let speechTextCount = blockInfo.speechText.unicodeScalars.count
            if speechLocation + speechTextCount > location {
                let speechOffset = Float(location - speechLocation)
                let displayOffset = speechOffset * Float(displayTextCount) / Float(speechTextCount)
                displayLocation += Int(displayOffset + 0.5)
                break
            }
            displayLocation += displayTextCount
            speechLocation += speechTextCount
        }
        return displayLocation
    }
    
    func GenerateSpeechTextFrom(displayTextRange:NSRange) -> String {
        var result = ""
        var location = 0
        for block in speechBlockArray {
            let currentBlockDisplayTextLength = block.displayText.unicodeScalars.count
            if currentBlockDisplayTextLength <= 0 { continue }
            if location + currentBlockDisplayTextLength <= displayTextRange.location
                || location > (displayTextRange.location + displayTextRange.length) {
                location += currentBlockDisplayTextLength
                continue
            }
            var currentBlockStartLocation = displayTextRange.location - location
            var currentBlockEndLocation = displayTextRange.location + displayTextRange.length - location
            if currentBlockStartLocation < 0 {
                currentBlockStartLocation = 0
            }
            if currentBlockEndLocation > currentBlockDisplayTextLength {
                currentBlockEndLocation = currentBlockDisplayTextLength
            }
            result += block.GenerateSpeechTextFrom(range: NSMakeRange(currentBlockStartLocation, currentBlockEndLocation - currentBlockStartLocation))
            location += currentBlockDisplayTextLength
        }
        return result
    }
    
    // 読み上げ中のSpeechBlockを次の物を指すように変化させます。
    // 次の物がなければ false を返します。
    func setNextSpeechBlock() -> Bool {
        // currentBlock が取り出せない場合はエラー
        guard currentSpeechBlockIndex < speechBlockArray.count else { return false }
        let currentBlock = speechBlockArray[currentSpeechBlockIndex]
        currentSpeechBlockIndex += 1
        currentDisplayStringOffset += currentBlock.displayText.unicodeScalars.count
        currentBlockDisplayOffset = 0
        currentBlockSpeechOffset = 0
        currentSpeakingLocation = currentDisplayStringOffset
        // 次のblock を取り出せないなら終わったという意味で false を返す
        guard currentSpeechBlockIndex < speechBlockArray.count else { return false }
        return true
    }
    
    func enqueueSpeechBlock(){
        guard currentSpeechBlockIndex < speechBlockArray.count else {
            self.finishSpeak(isCancel: true, speechString: "")
            return
        }
        let block = speechBlockArray[currentSpeechBlockIndex]
        let location = block.ComputeDisplayLocationFrom(speechLocation: currentBlockSpeechOffset) + currentDisplayStringOffset
        self.delegate?.willSpeakRange(range: NSMakeRange(location, 1))
        let speechText = block.GenerateSpeechTextFrom(displayLocation: currentBlockDisplayOffset)
        // 発音すべき文字を含まない(改行・空白のみの)発話を AVSpeechSynthesizer に渡すと、
        // 端末によってはコールバック(didStart/willSpeakRange/didFinish)を一切返さず synth が
        // 永久固着し、以後その声(使い回しの synth オブジェクト)での発話が全て無音になる。
        // これが「改行が沢山ある部分で発話できなくなる」バグの真因。
        // そのような block は synth に渡さず、即「発話完了」扱いにして次の block へ進める。
        // (deep recursion を避けるため main queue に逃がす。block.delay があれば尊重する)
        // VOICEVOX(OpenJTalkによる形態素解析が前提)は、句読点・記号・空白だけで実際に発話しうる
        // 文字が1つも無いテキスト("。。。。。。。。。。。。。。。。。"のような装飾的な区切り線等)を渡すと、
        // 「先頭のモーラがpauseになってはいけない」("First mora should not be short pause")という
        // 警告とともに形態素解析自体に失敗し(実機ログで確認)、そのブロックが無音のまま
        // スキップされ続ける事があった。AVSpeechSynthesizerはこの種の入力でも問題にならないため、
        // VOICEVOXの時だけ、この既存の「空白のみはskip」判定に「発話しうる文字が無い」場合も含める。
        if speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (IrodoriConfiguration.isBufferedEngine(block.type) && Self.hasNoSpeakableCharacter(speechText)) {
            let skipDelay = max(0, block.delay)
            DispatchQueue.main.asyncAfter(deadline: .now() + skipDelay) { [weak self] in
                guard let self = self else { return }
                self.finishSpeak(isCancel: false, speechString: speechText)
            }
            return
        }
        speakGeneration += 1
        let generation = speakGeneration
        // VoicevoxCoreの先行合成ログ(絶対時刻付き)と突き合わせて「どこで無音になったか」を
        // 追えるように、実際に発話を発注した瞬間も同じ絶対時刻フォーマットでログする。
        let effectiveRate = min(max(block.rate * rateMultiplier, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        let effectiveVolume = min(max(block.volume * volumeMultiplier, 0.0), 1.0)
        #if DEBUG && !os(watchOS)
        if block.type == "IRODORI", currentBlockDisplayOffset > 0 {
            let key = VoicevoxDiskCacheStore.key(text: speechText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: block.voiceIdentifier)
            IrodoriTrace.log("partial_block", key: key, voice: block.voiceIdentifier, detail: "block=\(currentSpeechBlockIndex) displayOffset=\(currentBlockDisplayOffset) characters=\(speechText.count) excerpt=\((String(reflecting: String(speechText.prefix(4))) + "..." + String(reflecting: String(speechText.suffix(4)))))")
        }
        #endif
        speaker.Speech(text: speechText, voiceIdentifier: block.voiceIdentifier, locale: block.locale, type: block.type, pitch: block.pitch, rate: effectiveRate, volume: effectiveVolume, delay: block.delay, fallbackVoiceIdentifier: block.fallbackVoiceIdentifier)
        //print("Speech: \(speechText)")
        scheduleWedgeWatch(blockIndex: currentSpeechBlockIndex, willSpeakRangeCountAtSpeak: willSpeakRangeCallCount, speechTextCount: speechText.unicodeScalars.count, speechText: speechText, type: block.type, generation: generation)
        refillVoicevoxPrefetchIfNeeded()
    }

    // VOICEVOXはブロック全体を一括合成してから再生開始する方式のため、現在のブロックを再生している
    // 間に次のブロックの合成が終わっていないと、発話と発話の間に無音の間ができてしまう
    // (ブロックを小さくするほど、この「合成待ち」の割合が相対的に増えて顕著になる)。
    // 現在のブロックより先の(連続する)VOICEVOXブロックを、合計文字数が一定の目安に達するまで
    // 先行してバックグラウンドで合成しておく(VOICEVOX_IOS_INTEGRATION.md §6-2のSynthesisWorker相当、
    // ただし本実装はシンプルな「先行合成キャッシュ」止まりで、ページ跨ぎ生成等の作り込みはしていない)。
    // 冪等(同じブロックへ何度呼んでもキャッシュ済み/進行中なら即返るだけ)なので、
    // enqueueSpeechBlock() の度に呼んで問題ない。
    // VOICEVOXの合成はactor上で完全に直列化されており(1つのC呼び出しが終わるまで次は始まらない)、
    // かつRTF≈1(合成には結果の音声と同程度の時間がかかる)なので、先読みを「大きな目安文字数」まで
    // 一気に貯め込んでも合成の総所要時間そのものは短縮できない。それどころか、会話文の相槌のような
    // 短いブロック("「異世界」"等)が連続する場面では、1ブロックあたりの固定オーバーヘッド
    // (OpenJTalk解析等)の比率が相対的に大きくなり、実際の合成には「そのブロックの再生時間」より
    // 長くかかる事がある。目安文字数を大きくして一度に何十ブロックも先読み予約すると、
    // (実機で確認: 200→2000文字にした結果、約40ブロックが一括で先読みキューに積まれ、
    //  それを直列に捌き切るのに約58秒かかった一方、その間の実際の再生はもっと早く先読み済みの
    //  ブロックを消費し尽くしてしまい、後方の未着手ブロックの順番待ちで無音が続いた)
    // 「先読みの深さを増やす」のではなく「一度に予約するブロック数の上限を小さく保つ」事で、
    // 直列合成キューが実際の再生ペースより先に積み上がり過ぎないようにする。
    private let voicevoxPrefetchTargetCharacterCount = 300
    // VOICEVOXブロックはハード上限(120文字/ブロック、StoryTextClassifier参照)で切られるため、
    // 1ブロックが上限一杯の場合、文字数目安だけでは先読みが1ブロック分しか進まない事がある。
    private let voicevoxPrefetchMinimumBlockCount = 3
    // 上記の「一度に大量予約しない」ためのハード上限。目安文字数・最低ブロック数のどちらを
    // 満たす前でも、これに達したら打ち切る(短いブロックの連続でキューが際限なく膨らむのを防ぐ)。
    private let voicevoxPrefetchMaxBlockCountToQueue = 8
    // 会話文(「」)等で別エンジンのブロックが短く挟まると、そのブロックの再生時間が短いために
    // 先読みの猶予がほとんど無くなる(実機で「短い会話文の直後だけ間が開く」現象として確認)。
    // 挟まる他エンジンのブロックでは先読みを打ち切らず、飛び越えてその先のVOICEVOXブロックも
    // 探しにいく(ただし際限なく本文全体を舐めないよう、走査するブロック数には上限を設ける)。
    private let voicevoxPrefetchMaxBlocksToScan = 40
    // 以前は「前回スキャンを打ち切った続きから」予約を伸ばすために走査開始位置を
    // 覚えていた(nextPrefetchScanIndex)。しかし待ち行列が満杯で予約を弾かれても
    // 走査位置だけは前進するため、呼び出しを重ねるうちに開始位置が現在位置から
    // 際限なく離れていき、実機では block=58 / 133 / 221 といった遥か先のブロックを
    // 合成していた(その間、次に再生するブロックは未合成で無音)。
    // 待ち行列側が重複・上限・優先順位を全て面倒見るようになったので、
    // 毎回「現在位置の直後から」走査すれば良い。
    private var irodoriPrefetchCadence = IrodoriPrefetchCadence()

    private func refillVoicevoxPrefetchIfNeeded(fromProgress: Bool = false) {
        guard let session = speaker.voicevoxSynthesisSession,
              VoicevoxCore.shared.isSynthesisSessionCurrent(session) else { return }
        let lockedIrodori: Bool
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        if currentBlock?.type == "IRODORI" {
            let route = IrodoriRuntime.shared.playbackRoute
            lockedIrodori = !route.foreground
            guard irodoriPrefetchCadence.shouldScan(session: session, block: currentSpeechBlockIndex,
                route: route, now: ProcessInfo.processInfo.systemUptime, fromProgress: fromProgress) else { return }
        } else { lockedIrodori = false }
        #else
        lockedIrodori = false
        #endif
        // バックグラウンド かつ バッテリー駆動の時は、iOS の「60秒平均 CPU 80%」上限で
        // プロセスが強制終了されるため、先読みを最小限に絞る(VoicevoxPrefetchThrottle 参照)。
        // 前景・充電中は従来どおりの積極的な先読みのまま。
        let parameters = VoicevoxPrefetchThrottleMonitor.shared.currentParameters
        // 現在の再生位置を待ち行列に伝える。追い越された(もう再生されない)予約は捨てられ、
        // 合成中でも即座に「次に合成すべき対象」が入れ替わる。
        VoicevoxCore.shared.notePlaybackBlockIndex(currentSpeechBlockIndex)
        // 既にどれだけ「未再生の貯金」があるかを見て、足りているなら合成しない。
        // 1回あたりのブロック数を絞るだけでは、呼び出しの度に少しずつ予約が積み増され、
        // 総量に歯止めが掛からず先行合成が CPU を焼き続ける。実機ではこれが
        // 「CPU率が100.8%に張り付いて背面CPU上限で強制終了される」事と、
        // 「再生に必要な合成が先行合成の待ち行列に並ばされ平均15秒待たされる(無音率74.8%)」
        // 事の共通の原因だった。貯金が足りている間は止めて CPU を空ける。
        let currentLead = Self.contiguousPrefetchedDuration(
            blocks: speechBlockArray, fromIndex: currentSpeechBlockIndex + 1, maxScanCount: 200,
            untilSeconds: lockedIrodori ? parameters.targetLeadSeconds : .infinity
        ) { text, styleId, voiceIdentifier in
            VoicevoxCore.shared.prefetchedDuration(text: text, styleId: styleId, voiceIdentifier: voiceIdentifier)
        }
        #if DEBUG && !os(watchOS) && !targetEnvironment(macCatalyst)
        if currentBlock?.type == "IRODORI", IrodoriRuntime.prefetchDetailLoggingEnabled() {
            IrodoriPlaybackMetrics.record(style: IrodoriConfiguration.styleID, values: [
                "event": "prefetch_lead", "block_index": currentSpeechBlockIndex,
                (lockedIrodori ? "ready_lead_audio_seconds" : "memory_lead_audio_seconds"): currentLead
            ])
        }
        #endif
        #if !os(watchOS)
        // 貯めてある音声が心細くなってきたら、読み上げの裏で作り足す。
        // キャッシュから再生している間は合成のCPUがゼロなので、ここが最も作りやすい。
        // (内部で間引くので、毎回呼んで構わない)
        VoicevoxCacheAutoGeneration.shared.evaluateIfNeeded()
        #endif
        // 貯金の量に関わらず、「次に再生するブロック」だけは必ず先行合成しておく。
        //
        // 貯金の上限で走査を打ち切った回でも、「直近の1つ」だけが未合成という状態は
        // 起こり得る(貯金の計算対象は次のブロック以降の連続区間なので、
        // 他エンジンのブロックを挟むと数え方がずれる)。この1つを取りこぼすと
        // 再生側がその場で合成する事になり、実行中の先行合成の完了待ちと合わせて
        // 10秒以上の無音になる(実機で 再生時HIT率38.7% / MISS平均待ち11.5秒 として観測)。
        // ここだけは上限より優先して確保する。
        prefetchImmediateNextBlockIfNeeded()
        if currentLead >= parameters.targetLeadSeconds { return }
        var accumulated = 0
        var prefetchedBlockCount = 0
        var index = currentSpeechBlockIndex + 1
        var scanned = 0
        while index < speechBlockArray.count && scanned < parameters.maxBlocksToScan
            && prefetchedBlockCount < parameters.maxBlockCountToQueue
            && (accumulated < parameters.targetCharacterCount || prefetchedBlockCount < parameters.minimumBlockCount) {
            let block = speechBlockArray[index]
            scanned += 1
            guard IrodoriConfiguration.isBufferedEngine(block.type) else {
                // VOICEVOX以外のブロックは先読み対象では無いが、この先にVOICEVOXブロックが
                // 無いとは限らないので、打ち切らずに読み飛ばして探索を続ける。
                index += 1
                continue
            }
            // styleId は再生側と同じ導出を使う(食い違うとキャッシュのキーが一致せず、
            // 先行合成が全て無駄撃ちになる)。
            let styleId = block.type == "IRODORI" ? IrodoriConfiguration.styleID : VoicevoxCore.styleId(fromVoiceIdentifier: block.voiceIdentifier)
            let text = block.speechText
            // enqueueSpeechBlock() 側の「空白のみ/発話しうる文字が無いテキストはVOICEVOXに
            // 渡さない」判定と同じ基準で、先読みも同様にスキップする(実機でこのガードの
            // 抜けにより空白テキストの先行合成が失敗し続けるログを確認したため)。
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Self.hasNoSpeakableCharacter(text) {
                index += 1
                continue
            }
            // 既にキャッシュ済み/予約済みのブロックは弾かれる。弾かれた分を
            // 「予約した本数」に数えると、実際には1件も積めていないのに上限に達したと
            // 誤認して走査を打ち切ってしまうので、実際に積めた物だけを数える。
            if VoicevoxCore.shared.schedulePrefetch(blockIndex: index, text: text, styleId: styleId, voiceIdentifier: block.voiceIdentifier, session: speaker.voicevoxSynthesisSession) {
                prefetchedBlockCount += 1
            }
            accumulated += text.count
            index += 1
        }
    }

    /// 直近確保を最後に行ったブロック番号。willSpeakRange は 0.1 秒毎に来るため、
    /// 同じブロックに対して何十回も予約要求を投げないようにする(実機ログで
    /// 同一ブロックへの「直近確保」が0.1秒おきに36回並んでいた)。
    private var lastImmediateEnsuredBlockIndex: Int = -1

    private func prefetchImmediateNextBlockIfNeeded() {
        var index = currentSpeechBlockIndex + 1
        // 直後に発話しないブロック(他エンジン・空白のみ)は読み飛ばして、
        // 「次に実際にVOICEVOXで鳴らすブロック」を探す。
        while index < speechBlockArray.count {
            let block = speechBlockArray[index]
            index += 1
            guard IrodoriConfiguration.isBufferedEngine(block.type) else { continue }
            let styleId = block.type == "IRODORI" ? IrodoriConfiguration.styleID : VoicevoxCore.styleId(fromVoiceIdentifier: block.voiceIdentifier)
            let text = block.speechText
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Self.hasNoSpeakableCharacter(text) { continue }
            let blockIndex = index - 1
            if VoicevoxCore.shared.prefetchedDuration(text: text, styleId: styleId, voiceIdentifier: block.voiceIdentifier) == nil {
                if lastImmediateEnsuredBlockIndex != blockIndex {
                    lastImmediateEnsuredBlockIndex = blockIndex
                    // 待ち行列は再生順で手前のものほど優先するので、積まれている
                    // (もっと先の)先行合成より自動的に先に合成される。
                    VoicevoxCore.shared.schedulePrefetch(blockIndex: blockIndex, text: text, styleId: styleId, voiceIdentifier: block.voiceIdentifier, session: speaker.voicevoxSynthesisSession)
                }
            } else {
                lastImmediateEnsuredBlockIndex = blockIndex
            }
            return
        }
    }

    /// 「あと何秒ぶん、合成済みの音声が手元にあるか(未再生ぶんだけ)」を数える。
    ///
    /// 先行合成キャッシュは再生済みのブロックも(会話文の相槌等の使い回しのために)
    /// 保持し続けるので、キャッシュ全体のバイト数を秒に換算した値は「貯金」より
    /// 大きく出てしまう(実機ログで162秒と出ていたが、実際の先行量はもっと小さい)。
    /// 実際に効くのは「次のブロックから連続して合成済みである区間」で、途中に
    /// 未合成のブロックが1つでもあればそこで再生は止まる(=そこまでが貯金)。
    /// ディスクキャッシュを何秒ぶん用意すべきかの設計判断に直結する数値なので、
    /// 連続区間だけを数える。
    ///
    /// - Parameters:
    ///   - cachedByteCountProvider: (speechText, styleId) -> 合成済みならWAVバイト数 / 未合成ならnil
    static func contiguousPrefetchedLeadSeconds(
        blocks: [CombinedSpeechBlock], fromIndex: Int, maxScanCount: Int = 200,
        cachedByteCountProvider: (String, UInt32) -> Int?
    ) -> Double {
        contiguousPrefetchedLeadSeconds(blocks: blocks, fromIndex: fromIndex, maxScanCount: maxScanCount) { text, style, _ in
            cachedByteCountProvider(text, style)
        }
    }

    static func contiguousPrefetchedLeadSeconds(
        blocks: [CombinedSpeechBlock],
        fromIndex: Int,
        maxScanCount: Int = 200,
        cachedByteCountProvider: (String, UInt32, String?) -> Int?
    ) -> Double {
        contiguousPrefetchedDuration(blocks: blocks, fromIndex: fromIndex, maxScanCount: maxScanCount, untilSeconds: .infinity) {
            cachedByteCountProvider($0, $1, $2).map(VoicevoxAudioFormat.audioSeconds(wavByteCount:))
        }
    }

    static func contiguousPrefetchedDuration(
        blocks: [CombinedSpeechBlock], fromIndex: Int, maxScanCount: Int, untilSeconds: Double,
        duration: (String, UInt32, String?) -> Double?
    ) -> Double {
        var seconds = 0.0
        var index = max(0, fromIndex)
        var scanned = 0
        while index < blocks.count && scanned < maxScanCount && seconds < untilSeconds {
            let block = blocks[index]
            index += 1
            scanned += 1
            // VOICEVOX以外のブロック(AVSpeech等)は先行合成の対象ではないので、
            // 貯金の切れ目とは見なさずに読み飛ばす。
            guard IrodoriConfiguration.isBufferedEngine(block.type) else { continue }
            let styleId = block.type == "IRODORI" ? IrodoriConfiguration.styleID : VoicevoxCore.styleId(fromVoiceIdentifier: block.voiceIdentifier)
            let text = block.speechText
            // 合成に出さないテキスト(空白のみ等)も切れ目ではない。
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasNoSpeakableCharacter(text) { continue }
            guard let length = duration(text, styleId, block.voiceIdentifier) else {
                // ここで再生が止まるので、貯金はここまで。
                break
            }
            seconds += length
        }
        return seconds
    }


    // 空白・改行・句読点・記号以外の文字(=実際にVOICEVOXが発話しうる文字)が
    // 1つも含まれていないかどうかを判定する。
    static func hasNoSpeakableCharacter(_ text: String) -> Bool {
        for character in text {
            if character.isWhitespace || character.isNewline { continue }
            if character.isPunctuation || character.isSymbol { continue }
            return false
        }
        return true
    }

    // ログ用に改行・タブ等を見えるエスケープにし、長すぎる場合は切り詰める。
    static func escapeForLog(_ text:String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        if escaped.count > 40 {
            return String(escaped.prefix(40)) + "…"
        }
        return escaped
    }

    /// ★今、音声セッションを他所(音楽アプリ・アラーム・電話等)に取られている最中か。
    ///
    /// 立てるのは StorySpeaker(音声セッションの中断通知を受けている側)。
    /// ここに置いてあるのは、SpeechBlockSpeaker が Watch 側のターゲットにも入っていて
    /// StorySpeaker を参照できないため(Watch では誰も立てないので常に false = 従来どおり)。
    ///
    /// 何に使うか: 下の固着の見張りが、取られている間に「発話が止まっている」と
    /// 判断して勝手に再生し直さないようにするため。再生し直すと音声セッションを
    /// 奪い返してしまい、**利用者が今聴いている音楽アプリの再生を止める**事になる。
    static private(set) var isAudioSessionInterrupted = false

    static func setAudioSessionInterrupted(_ isInterrupted: Bool) {
        isAudioSessionInterrupted = isInterrupted
    }

    // synth wedge 検出(保険):
    // enqueueSpeechBlock で speak を投げたのに、一定時間経っても willSpeakRange が一度も来ず、
    // ブロックも進んでおらず、下層 synth も idle(発話中でも一時停止中でもない)なら、
    // speak が無音で飲まれて固着しているとみなし、ログに残した上で自己回復を試みる。
    // (本文の固着の主因(空白のみ発話)は enqueueSpeechBlock 側で予防済みだが、
    //  別要因で固着した場合でもアプリ再起動なしに復帰できるようにするための保険)
    // wedge とみなすまでの待ち時間。
    // 短すぎると「正当だがまだ立ち上がり中(synth が idle のまま)の発話」を固着と誤検出して
    // しまうため、speak()→isSpeaking=true の立ち上がり時間の最悪値を超える必要がある。
    // 実機計測では立ち上がりは iPhone 6s Plus でも最大 ~0.5秒(音声生成自体の遅さは
    // isSpeaking=true 中なので synthActive 判定で守られ、ここでは無視できる)。
    // その約3倍のマージンとして 1.5秒 とする。
    // watchOS は willSpeakRange デリゲートを実装していない(実装すると synth が約40MB余計に
    // 使うため)ので progressed 判定が常に false になり、blockMoved と synthActive だけが頼りになる。
    // Series 4 実機では「didFinish の配送遅れ」「発話立ち上がりの遅さ」が 1.5秒 を超える事があり、
    // 誤検出→同じブロックの二度読みが起きたため、大きめの値にする(検出後の再確認も併用。下記)
    #if os(watchOS)
    private let wedgeDetectTimeout:TimeInterval = 6.0
    #else
    private let wedgeDetectTimeout:TimeInterval = 1.5
    #endif
    private func scheduleWedgeWatch(blockIndex:Int, willSpeakRangeCountAtSpeak:Int, speechTextCount:Int, speechText:String, type:String, generation:Int) {
        if speechTextCount <= 0 { return } // 空発話はすぐ終わるので対象外
        // この固着検出は AVSpeechSynthesizer 固有の「speak が無音で飲まれて二度とコールバックが
        // 来なくなる」障害モード向けにチューニングされている(1.5秒 = AVSpeechの起動レイテンシの
        // 数倍のマージン)。VOICEVOXはブロック全体を一括合成してから再生開始する方式のため、
        // ブロックが長いと(RTF≈1のため)合成そのものに数秒〜掛かる事があり、これは正常な処理中で
        // あって固着ではない。同じ閾値を当てはめると誤検出でブロックを延々作り直すことになり、
        // (前回試行のVOICEVOX合成がactor上でまだ実行中のまま次々新しい合成を投げてしまい)
        // メモリ/CPUを急激に消費してしまう。
        // そこで VOICEVOX は閾値ではなく**合成中かどうか**で見分ける別の監視に回す。
        if IrodoriConfiguration.isBufferedEngine(type) {
            scheduleVoicevoxWedgeWatch(blockIndex: blockIndex,
                                       willSpeakRangeCountAtSpeak: willSpeakRangeCountAtSpeak,
                                       speechText: speechText,
                                       generation: generation)
            return
        }
        // 停止/次の speak で世代が変わっていたら、この watcher はもう現役ではない
        //(「停止→同じブロックで再生し直し」をまたいだ誤回復を防ぐ)。
        func isStillWedged(_ self: SpeechBlockSpeaker) -> Bool {
            // 音声セッションを他所に取られている最中は固着ではない(下と同じ理由)。
            if SpeechBlockSpeaker.isAudioSessionInterrupted { return false }
            if self.speakGeneration != generation { return false }
            let progressed = self.willSpeakRangeCallCount != willSpeakRangeCountAtSpeak
            let blockMoved = self.currentSpeechBlockIndex != blockIndex
            let synthActive = self.isAnySynthesizerActive
            return self.m_IsSpeaking == true && progressed == false && blockMoved == false && synthActive == false
        }
        func logAndRecover(_ self: SpeechBlockSpeaker) {
            let message = "synth wedge疑い: speakしたが\(self.wedgeDetectTimeout)秒間発話が始まらずsynthもidle blockIndex=\(blockIndex) len=\(speechTextCount) text=\"\(Self.escapeForLog(speechText))\""
            NSLog("NovelSpeaker.SynthWedge: ⚠️ \(message)")
            AppInformationLogger.AddLog(message: message, appendix: [
                "blockIndex": "\(blockIndex)",
                "speechTextCount": "\(speechTextCount)",
                "willSpeakRangeCallCount": "\(self.willSpeakRangeCallCount)",
                "isSpeakingBySynthesizerState": "\(self.isSpeakingBySynthesizerState)",
                "isPausedBySynthesizerState": "\(self.isPausedBySynthesizerState)",
            ], isForDebug: true)
            self.recoverFromWedge(blockIndex: blockIndex)
        }
        // premium/enhanced 音声の起動レイテンシを考慮して長めに待つ。
        DispatchQueue.main.asyncAfter(deadline: .now() + wedgeDetectTimeout) { [weak self] in
            guard let self = self, isStillWedged(self) else { return }
            #if os(watchOS)
            // watchOS は progressed 判定が効かない(willSpeakRange 未実装)ため、
            // 「didFinish の配送が遅れているだけ」でも上の条件が成立しうる。
            // 1秒おいてもう一度確認し、まだ動いていない時だけ回復する(誤検出の二度読み防止)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, isStillWedged(self) else { return }
                logAndRecover(self)
            }
            #else
            logAndRecover(self)
            #endif
        }
    }

    // MARK: - VOICEVOX 用の固着検出

    /// 「発話中のつもりなのに、音も出ていないし合成もしていない」状態を見張る間隔。
    ///
    /// VOICEVOX は合成に数十秒かかる事があるので、経過時間だけでは固着と区別できない。
    /// 代わりに **再生用の合成が進行中かどうか** を見る。合成待ち・CPU予算待ち・合成中は
    /// VoicevoxCore.isPlaybackSynthesisPending が true になるので、その間は正常とみなす。
    private let voicevoxWedgeCheckInterval: TimeInterval = 5.0
    /// 上の条件が連続してこの回数成立したら固着とみなす。
    /// 1回だけで判断すると、合成が終わって再生が始まる隙間で誤検出しうる。
    private let voicevoxWedgeConsecutiveCount = 3

    /// 「VOICEVOX のブロックが固着している」と判断してよいか。
    ///
    /// 経過時間では判断できない。VOICEVOX は1ブロックを丸ごと合成してから再生するので、
    /// 長いブロックでは数十秒何も起きないのが**正常**だからである。
    /// 代わりに「再生用の合成が進行中か」を見る。合成待ち・CPU予算待ち・合成中は
    /// `VoicevoxCore.isPlaybackSynthesisPending` が true になるので、その間は固着ではない。
    ///
    /// - Parameters:
    ///   - isSpeaking: こちらが「発話中のつもり」か。
    ///   - isSameGeneration: 見張り始めた時と同じ発話か(停止や再生し直しを跨いでいないか)。
    ///   - didWillSpeakRangeProgress: 発話位置が進んだか。
    ///   - didBlockMove: 次のブロックへ移ったか。
    ///   - isPlaybackSynthesisPending: 再生に必要な合成が進行中か。
    ///   - isAudioSessionInterrupted: 音声セッションを他所に取られている最中か。
    static func waitsForIrodoriForeground(type: String, canGenerate: Bool) -> Bool { type == "IRODORI" && !canGenerate }

    static func isVoicevoxWedged(isSpeaking: Bool,
                                 isSameGeneration: Bool,
                                 didWillSpeakRangeProgress: Bool,
                                 didBlockMove: Bool,
                                 isPlaybackSynthesisPending: Bool,
                                 isAudioSessionInterrupted: Bool = false) -> Bool {
        // ★取られている最中は固着ではない。ここで再生し直すと音声セッションを
        // 奪い返してしまい、利用者が今聴いている音楽アプリの再生を止める事になる。
        if isAudioSessionInterrupted { return false }
        if isSameGeneration == false { return false }
        if isSpeaking == false { return false }
        if didWillSpeakRangeProgress { return false }
        if didBlockMove { return false }
        // ★合成中は正常。ここを見落とすと、長いブロックの合成を固着と誤検出して
        //  延々と作り直し、CPU と電池を焼く事になる。
        if isPlaybackSynthesisPending { return false }
        return true
    }

    /// VOICEVOX のブロックが固着していないか見張る。
    ///
    /// ★実機で 2026-08-21 に発生。無音の報告が5回続いた後ぱたりと止まり、
    /// (=再生が二度と始まらない) 6分ほど無音のまま。アプリ自体は生きていて
    /// 音声の作り置きは動き続けていた。利用者が再生ボタンを押すと即座に復帰した。
    /// それまで VOICEVOX はこの監視の対象外だったため、誰も気付けなかった。
    private func scheduleVoicevoxWedgeWatch(blockIndex: Int,
                                            willSpeakRangeCountAtSpeak: Int,
                                            speechText: String,
                                            generation: Int) {
        var remaining = voicevoxWedgeConsecutiveCount

        func isStuck(_ speaker: SpeechBlockSpeaker) -> Bool {
            return Self.isVoicevoxWedged(
                isSpeaking: speaker.m_IsSpeaking,
                // 停止/次の speak で世代が変わっていたら、この watcher はもう現役ではない。
                isSameGeneration: speaker.speakGeneration == generation,
                didWillSpeakRangeProgress: speaker.willSpeakRangeCallCount != willSpeakRangeCountAtSpeak,
                didBlockMove: speaker.currentSpeechBlockIndex != blockIndex,
                isPlaybackSynthesisPending: VoicevoxCore.shared.isPlaybackSynthesisPending,
                isAudioSessionInterrupted: SpeechBlockSpeaker.isAudioSessionInterrupted)
        }

        func check() {
            DispatchQueue.main.asyncAfter(deadline: .now() + voicevoxWedgeCheckInterval) { [weak self] in
                guard let self = self else { return }
                guard self.m_IsSpeaking, self.speakGeneration == generation, self.currentSpeechBlockIndex == blockIndex else { return }
                #if !os(watchOS) && !targetEnvironment(macCatalyst)
                if self.speechBlockArray.indices.contains(blockIndex), Self.waitsForIrodoriForeground(type: self.speechBlockArray[blockIndex].type, canGenerate: IrodoriRuntime.shared.canGenerate || IrodoriRuntime.shared.usesCPUForPlayback) {
                    check()
                    return
                }
                #endif
                guard isStuck(self) else { return }
                remaining -= 1
                if remaining > 0 {
                    check()
                    return
                }
                let waited = self.voicevoxWedgeCheckInterval * Double(self.voicevoxWedgeConsecutiveCount)
                NSLog("NovelSpeaker.SynthWedge: ⚠️ VOICEVOX wedge疑い: 発話中のつもりだが \(Int(waited))秒間、音も出ず合成もしていない blockIndex=\(blockIndex) text=\"\(Self.escapeForLog(speechText))\"")
                // 15秒ほどで勝手に戻ってしまうので、既定ではデバッグ用のログにしか残らない。
                // 「VOICEVOX の不調をお知らせに出す」を点けている人にだけ見せる。
                // その時に読まれる文なので、本文は技術的な内容にせず、細かい値は appendix に回す。
                AppInformationLogger.AddLog(
                    message: String(format: NSLocalizedString(
                        "VoicevoxWedge_RecoveredMessageFormat",
                        comment: "VOICEVOXの読み上げが %d秒 止まったままだったので、再生し直しました"), Int(waited)),
                    appendix: [
                        "blockIndex": "\(blockIndex)",
                        "willSpeakRangeCallCount": "\(self.willSpeakRangeCallCount)",
                        "text": Self.escapeForLog(speechText),
                    ], isForDebug: VoicevoxDiagnostics.isForDebug)
                #if DEBUG
                print("[IrodoriFlow] watchdog.recover block=\(blockIndex) generation=\(generation) count=\(self.wedgeRecoveryCount)")
                #endif
                self.recoverFromWedge(blockIndex: blockIndex)
            }
        }
        check()
    }

    // 固着の自己回復: synth を作り直し、固着した block から再生し直す。
    // 原因が何であれアプリ再起動なしで復帰させるための保険。
    // wedgeRecoveryCount は「連続して回復に失敗した回数」。回復が成功して発話が1つでも
    // 進めば finishSpeak / willSpeakRange で 0 にリセットされるので、実際の運用では
    // 「回復は実質無制限・でも同じ箇所で延々失敗する時だけ打ち切り」になる。
    // (打ち切り時も読み上げを止めず、その block を飛ばして次へ進めて全体を継続させる)
    private let maxConsecutiveWedgeRecovery = 5
    private var wedgeRecoveryCount = 0
    func stopIrodoriAtWedgeLimit(blockIndex: Int) -> Bool {
        guard m_IsSpeaking, currentSpeechBlockIndex == blockIndex, speechBlockArray.indices.contains(blockIndex), speechBlockArray[blockIndex].type == "IRODORI" else { return false }
        #if DEBUG
        print("[IrodoriFlow] playback.stop_origin cause=watchdog_limit \(irodoriFlowPlaybackState)")
        #endif
        interruptSpeak(reason: "Irodori playback could not recover. Reading stopped without skipping text.")
        return true
    }
    private func recoverFromWedge(blockIndex:Int) {
        guard m_IsSpeaking, currentSpeechBlockIndex == blockIndex else { return }
        if wedgeRecoveryCount >= maxConsecutiveWedgeRecovery {
            if stopIrodoriAtWedgeLimit(blockIndex: blockIndex) { return }
            // 同じ箇所で連続して回復に失敗した。これ以上 reload ループ(電池/CPU浪費)を
            // 続けず、この block は飛ばして次へ進める(読み上げ全体は止めない)。
            NSLog("NovelSpeaker.SynthWedge: 連続\(wedgeRecoveryCount)回回復失敗。blockIndex=\(blockIndex) を飛ばして次へ進む")
            wedgeRecoveryCount = 0
            speaker.Stop()
            speaker.reloadSynthesizer()
            if setNextSpeechBlock() != true {
                m_IsSpeaking = false
                self.delegate?.finishSpeak(isCancel: true, speechString: "")
                return
            }
            m_IsSpeaking = true
            enqueueSpeechBlock()
            return
        }
        wedgeRecoveryCount += 1
        NSLog("NovelSpeaker.SynthWedge: 回復試行(\(wedgeRecoveryCount)): synth を作り直して blockIndex=\(blockIndex) から再生し直す")
        // 固着した MultiVoiceSpeaker のキューを片付け、AVSpeechSynthesizer を作り直す。
        speaker.Stop()
        speaker.reloadSynthesizer()
        // 同じ block から発話し直す
        m_IsSpeaking = true
        enqueueSpeechBlock()
    }
    
    func setSpeechBlockArray(blockArray:[CombinedSpeechBlock]) {
        speechBlockArray = blockArray
        // 新しいブロック列は最新の話者設定で焼き込まれているので、発話中変更用の倍率は戻す
        rateMultiplier = 1.0
        volumeMultiplier = 1.0
        currentDisplayStringOffset = 0
        currentSpeechBlockIndex = 0
        currentSpeakingLocation = 0
        currentBlockDisplayOffset = 0
        currentBlockSpeechOffset = 0
        lastImmediateEnsuredBlockIndex = -1
        // 本文が丸ごと差し替わったので、それまでのVOICEVOX先行合成キャッシュは無意味になる。
        VoicevoxCore.shared.schedulePrefetchCacheClear()

        resetRegisterdVoices()
    }
    func resetRegisterdVoices() {
        struct VoiceKey: Hashable {
            let voiceIdentifier:String?
            let locale:String?
            let type:String
        }
        var voiceKeySet = Set<VoiceKey>()
        for block in speechBlockArray {
            voiceKeySet.insert(VoiceKey(voiceIdentifier: block.voiceIdentifier, locale: block.locale, type: block.type))
        }
        for key in voiceKeySet {
            speaker.RegisterVoiceIdentifier(voiceIdentifier: key.voiceIdentifier, locale: key.locale, type: key.type)
        }
    }
    
    func SetTextWitoutSettings(content:String) {
        let dummySpeaker = SpeakerSetting() // 既定値は RealmSpeakerSetting の既定値と同じ
        let blockArray = StoryTextClassifier.CategorizeStoryText(content: content, withMoreSplitTargets: [], moreSplitMinimumLetterCount: 99999, defaultSpeaker: dummySpeaker, sectionConfigList: [], waitConfigList: [], sortedSpeechModArray: [])
        setSpeechBlockArray(blockArray: blockArray)
    }
    
    func SetText(content:String, withMoreSplitTargets: [String], moreSplitMinimumLetterCount: Int, defaultSpeaker: SpeakerSetting, sectionConfigList: [SpeechSectionConfig], waitConfigList: [SpeechWaitConfig], sortedSpeechModArray: [SpeechModSetting]) {
        let blockArray = StoryTextClassifier.CategorizeStoryText(content: content, withMoreSplitTargets: withMoreSplitTargets, moreSplitMinimumLetterCount: moreSplitMinimumLetterCount, defaultSpeaker: defaultSpeaker, sectionConfigList: sectionConfigList, waitConfigList: waitConfigList, sortedSpeechModArray: sortedSpeechModArray)
        setSpeechBlockArray(blockArray: blockArray)
    }

    func SetText(content:String, withMoreSplitTargets: [String], moreSplitMinimumLetterCount: Int, defaultSpeaker: SpeakerSetting, sectionConfigList: [SpeechSectionConfig], waitConfigList: [SpeechWaitConfig], speechModArray: [SpeechModSetting]) {
        let blockArray = StoryTextClassifier.CategorizeStoryText(content: content, withMoreSplitTargets: withMoreSplitTargets, moreSplitMinimumLetterCount: moreSplitMinimumLetterCount, defaultSpeaker: defaultSpeaker, sectionConfigList: sectionConfigList, waitConfigList: waitConfigList, speechModArray: speechModArray)
        setSpeechBlockArray(blockArray: blockArray)
    }
    
    #if !os(watchOS)
    private var preparedWithOptionalFeatures: Bool?
    var storyNeedsStorefrontRefresh: Bool {
        guard let preparedWithOptionalFeatures else { return false }
        return preparedWithOptionalFeatures != StorefrontFeaturePolicy.allowsOptionalFeatures
    }

    func SetStory(story:Story, withMoreSplitTargets:[String], moreSplitMinimumLetterCount:Int) {
        // Keep the exact policy used to prepare speech, not the policy by the time it returns.
        let allowed = StorefrontFeaturePolicy.allowsOptionalFeatures
        let blockArray = StoryTextClassifier.CategorizeStoryText(story: story, withMoreSplitTargets: withMoreSplitTargets, moreSplitMinimumLetterCount: moreSplitMinimumLetterCount, allowsOptionalFeatures: allowed)
        setSpeechBlockArray(blockArray: blockArray)
        preparedWithOptionalFeatures = allowed
    }

    func SetStory(story:Story) {
        SetStory(story: story, withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max)
    }
    #endif
    
    func StartSpeech(continuingSession: VoicevoxSynthesisSession? = nil) {
        if m_IsSpeaking == true { return }
        nextChapterPlaybackSession = continuingSession
        // 直前の停止(stopSpeaking(.immediate))が下層 synth 上でまだ完了していない状態で
        // ここで enqueue すると「発話中の synth に再度 speak」になり、AVAudioBuffer が壊れて
        // (mDataByteSize 0)synth が固着する恐れがある(コントロールセンターのシーク連打で
        // 起きていた wedge と同種)。synth が完全に idle になるのを待ってから開始する。
        if isAnySynthesizerActive {
            scheduleStartAfterSynthesizerIdle(retryCount: 0)
            return
        }
        startWhenIdleWorkItem?.cancel()
        startWhenIdleWorkItem = nil
        m_IsSpeaking = true
        enqueueSpeechBlock()
    }

    // synth が idle になるまで短い間隔でポーリングし、idle になってから一度だけ開始する。
    // 最大でも 40 * 0.025 = 1.0秒 待ったら(stopSpeaking のキャンセルには十分な時間)開始を試みる。
    private func scheduleStartAfterSynthesizerIdle(retryCount:Int) {
        startWhenIdleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // 待っている間に別経路で開始済み/再度停止された場合は何もしない
            if self.m_IsSpeaking == true { return }
            if self.isAnySynthesizerActive && retryCount < 40 {
                self.scheduleStartAfterSynthesizerIdle(retryCount: retryCount + 1)
                return
            }
            self.startWhenIdleWorkItem = nil
            if retryCount >= 40 {
                NSLog("NovelSpeaker.SynthWedge: ⚠️ idle 待ちタイムアウト(約1秒)synthActive=\(self.isAnySynthesizerActive) のまま開始する")
            }
            self.m_IsSpeaking = true
            self.enqueueSpeechBlock()
        }
        startWhenIdleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: work)
    }

    #if DEBUG
    var irodoriFlowPlaybackState: String {
        "generation=\(speakGeneration) block=\(currentSpeechBlockIndex) playing=\(m_IsSpeaking) pendingStart=\(isWaitingToStart)"
    }
    #endif
    func StopSpeech(flowSource: String = #function, flowLine: Int = #line, stopSpeechHandler:(()->Void)? = nil) {
        #if DEBUG
        print("[IrodoriFlow] playback.block_stop source=\(flowSource) line=\(flowLine) \(irodoriFlowPlaybackState)")
        #endif
        var generation = 0
        objc_sync_enter(self.stopSpeechHandlerLockObject)
        // idle 待ちの開始予約が残っていれば取り消す(停止が優先)。
        nextChapterPlaybackSession = nil
        startWhenIdleWorkItem?.cancel()
        startWhenIdleWorkItem = nil
        // 世代を進めて、進行中の wedge watcher を失効させる
        //(停止区間をまたいだ誤回復を防ぐ)。
        speakGeneration += 1
        m_IsSpeaking = false
        stopSpeechHandlerGeneration += 1
        generation = stopSpeechHandlerGeneration
        self.stopSpeechHandler = stopSpeechHandler
        objc_sync_exit(self.stopSpeechHandlerLockObject)
        speaker.Stop()
        // 停止したら、まだ着手していない先読み(先行合成)のバックログは止める。
        // 完成済みのキャッシュは残すので、同じ位置から再開した時は再利用できる。
        // (これをしないと、長時間再生で本の残り全ブロックが先読みキューに積まれたまま、
        //  停止後も延々と合成が走り続けてCPU/電池/メモリを浪費する)
        VoicevoxCore.shared.scheduleCancelPendingPrefetch(session: speaker.voicevoxSynthesisSession)
        guard stopSpeechHandler != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self = self else { return }
            guard let handler = self.consumeStopSpeechHandlerIfNeeded(generation: generation) else { return }
            let message = "stopSpeaking完了通知待ちタイムアウト: 停止後処理を継続します"
            NSLog("NovelSpeaker.SynthWedge: \(message) generation=\(generation)")
            AppInformationLogger.AddLog(message: message, appendix: [
                "generation": "\(generation)",
                "currentSpeechBlockIndex": "\(self.currentSpeechBlockIndex)",
                "currentLocation": "\(self.currentLocation)",
                "isSpeakingBySynthesizerState": "\(self.isSpeakingBySynthesizerState)",
                "isPausedBySynthesizerState": "\(self.isPausedBySynthesizerState)",
                "isAnySynthesizerActive": "\(self.isAnySynthesizerActive)",
                "isMainThread": "\(Thread.isMainThread)",
            ], isForDebug: true)
            handler()
        }
    }

    private func consumeStopSpeechHandlerIfNeeded(generation:Int? = nil) -> (() -> Void)? {
        objc_sync_enter(self.stopSpeechHandlerLockObject)
        defer { objc_sync_exit(self.stopSpeechHandlerLockObject) }
        if let generation = generation, generation != stopSpeechHandlerGeneration {
            return nil
        }
        let handler = self.stopSpeechHandler
        self.stopSpeechHandler = nil
        return handler
    }

    /// 読み上げ開始位置を指定します。範囲外を指定された場合は false を返します
    @discardableResult
    func SetSpeechLocation(location:Int) -> Bool {
        var currentLocation = location
        if currentLocation < 0 { return false }
        currentBlockDisplayOffset = 0
        currentBlockSpeechOffset = 0
        currentSpeechBlockIndex = 0
        currentDisplayStringOffset = 0
        for speechBlock in speechBlockArray {
            let blockDisplayTextLength = speechBlock.displayText.unicodeScalars.count
            if currentLocation >= blockDisplayTextLength {
                currentSpeechBlockIndex += 1
                currentDisplayStringOffset += blockDisplayTextLength
                currentLocation -= blockDisplayTextLength
                continue
            }
            currentBlockDisplayOffset = currentLocation
            currentBlockSpeechOffset = speechBlock.ComputeSpeechLocationFrom(displayLocation: currentLocation)
            currentSpeakingLocation = location
            // シーク後は先読みスキャン位置も新しい再生位置基準に戻す
            //(古い位置基準のままだと、後方シーク時に近傍のブロックが先読みされなくなる)。
            //print("SetSpeechLocation(\(location)) -> currentSpeechBlockIndex: \(currentSpeechBlockIndex), currentBlockSpeechOffset: \(currentBlockSpeechOffset)")
            return true
        }
        // ここで currentSpeakingLocation を更新しておかないと、読み上げ開始位置が 0 に戻ってしまう。
        currentSpeakingLocation = location
        //print("SetSpeechLocation(\(location)) -> currentSpeechBlockIndex: \(currentSpeechBlockIndex) (return false)")
        return false
    }
    
    /// 読み上げ開始位置を speechBlockArray の index で指示します
    /// 割り込みで止められた事を、下の話者に伝える。
    /// 次に同じ本文を頼まれた時に、頭からではなく止まった所の少し手前から鳴らすため。
    @discardableResult
    func noteInterruptedForResume() -> Bool {
        return speaker.noteInterruptedForResume()
    }

    /// ★今読んでいるブロックの**先頭**に戻す(ブロックそのものは変えない)。
    ///
    /// 割り込み(アラーム等)から戻る時に使う。
    /// 途中の位置から再開すると、その位置から末尾までが「別の本文」になるため
    /// VOICEVOX の作り置きが当たらず、合成のやり直しになって
    /// 「アラームを止めた瞬間には声が出ない」という間が空く。
    /// ブロックの頭からなら本文が一致するので、貯めてある音声がそのまま使えて即座に鳴る。
    /// 数秒ぶん重ねて聞き直す形になるが、割り込みの前後は聞き逃している事が多いので
    /// そちらの方が都合が良い(ヘッドフォンが抜けた時に25文字戻すのと同じ考え方)。
    func RewindToCurrentBlockStart() {
        currentBlockDisplayOffset = 0
        currentBlockSpeechOffset = 0
        currentSpeakingLocation = currentDisplayStringOffset
    }

    @discardableResult
    func SetSpeechBlockIndex(index:Int) -> Bool {
        if index < 0 || speechBlockArray.count <= index { return false }
        currentBlockDisplayOffset = 0
        currentBlockSpeechOffset = 0
        currentSpeechBlockIndex = 0
        currentDisplayStringOffset = 0
        var index = index
        for speechBlock in speechBlockArray {
            if index < 0 {
                break
            }
            let blockDisplayTextLength = speechBlock.displayText.unicodeScalars.count
            currentDisplayStringOffset += blockDisplayTextLength
            currentSpeechBlockIndex += 1
            index -= 1
        }
        currentSpeakingLocation = currentDisplayStringOffset
        return true
    }

    func willSpeakRange(range: NSRange) {
        willSpeakRangeCallCount += 1
        // 実発話が進んだので、固着回復カウンタをリセットする。
        wedgeRecoveryCount = 0
        // 長いブロックを再生している間もこの delegate コールバックは(進捗表示用に)周期的に
        // 呼ばれ続けるので、そのタイミングで先読みスキャンを続行させる事で、長いブロックの
        // 再生中という実質アイドルな時間も先読みの延伸に使う(前回打ち切った続きから
        // 少しずつ、を毎回繰り返す事で、時間をかけて先読みの深さを伸ばしていく)。
        refillVoicevoxPrefetchIfNeeded(fromProgress: true)
        guard let delegate = delegate, speechBlockArray.count > currentSpeechBlockIndex else { return }
        let block = speechBlockArray[currentSpeechBlockIndex]
        let location = block.ComputeDisplayLocationFrom(speechLocation: range.location + currentBlockSpeechOffset) + currentDisplayStringOffset
        currentSpeakingLocation = location
        delegate.willSpeakRange(range: NSMakeRange(location, range.length))
    }
    
    func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID) {
        #if DEBUG
        print("[IrodoriFlow] playback.stop_origin cause=background_exhaustion \(irodoriFlowPlaybackState)")
        #endif
        guard m_IsSpeaking else { return }
        StopSpeech()
        delegate?.interruptSpeakForIrodoriExhaustion(reason: reason, eventID: eventID)
    }
    func interruptSpeak(reason: String) {
        #if DEBUG
        print("[IrodoriFlow] playback.stop_origin cause=engine_interrupt \(irodoriFlowPlaybackState)")
        #endif
        guard m_IsSpeaking else { return }
        StopSpeech()
        delegate?.interruptSpeak(reason: reason)
    }

    func finishSpeak(isCancel: Bool, speechString: String) {
        if m_IsSpeaking, let session = speaker.voicevoxSynthesisSession,
           speechBlockArray.contains(where: { $0.type == "VOICEVOX" }),
           !VoicevoxCore.shared.isSynthesisSessionCurrent(session) {
            StopSpeech()
            delegate?.finishSpeak(isCancel: true, speechString: speechString)
            return
        }
        // 読み上げを停止させられている場合は何もしません。
        // これは、Stop() した時でも finishSpeak() が呼び出されるためです。
        if m_IsSpeaking != true {
            let handler = consumeStopSpeechHandlerIfNeeded()
            handler?()
            return
        }
        // ここに来た = synth が utterance を完了して次へ進む = 実際に発話が進んだという事。
        // [発話発注]ログと突き合わせて「発注してから実際に発話し終えるまでどれだけ掛かったか
        // (=無音待ちがあったか)」を追えるように、絶対時刻付きでログする。
        // 固着回復の「連続失敗」カウンタをリセットする。
        // (willSpeakRange が飛ばない極短ブロック("。"等)でも確実にリセットするため、
        //  willSpeakRange 側のリセットだけに頼らずここでもリセットする)
        wedgeRecoveryCount = 0
        /* // 一応読み上げ途中で Cancel が発生する問題は回避できた(一度にSpeak()にわたす文字列の長さを短くする事で回避できるぽい)
         // ので、この再開するあたりの処理は封印しておきます。
         // 実際、再開させるようにしても、発話が停止してから2,3拍おいた後に少し戻って発話する感じになるのであまりうれしくないです
        if isCancel == true {
            // isCancel で finishSpeak が来た場合で、かつ、読み上げ中の途中でfinishSpeakが発生している場合、
            // 怪しくその時点で発話を再開します。
            print("currentSpeakingLocation: \(currentSpeakingLocation), displayText.count: \(displayText.unicodeScalars.count)")
            if (currentSpeakingLocation + 3) < displayText.unicodeScalars.count {
                SetSpeechLocation(location: currentSpeakingLocation)
                enqueueSpeechBlock()
                return
            }
        }
        */
        if setNextSpeechBlock() != true {
            m_IsSpeaking = false
            self.delegate?.finishSpeak(isCancel: isCancel, speechString: speechString)
            return
        }
        enqueueSpeechBlock()
    }

    var currentLocation:Int {
        get { return currentSpeakingLocation }
    }
    
    var currentBlockIndex:Int {
        get { return currentSpeechBlockIndex }
    }
    
    var currentBlock:CombinedSpeechBlock? {
        get {
            guard speechBlockArray.count > currentSpeechBlockIndex else { return nil }
            return speechBlockArray[currentSpeechBlockIndex]
        }
    }
    
    func isDummySpeechAlive() -> Bool {
        return speaker.isDummySpeechAlive()
    }
    
    func reloadSynthesizer() {
        let stopHandler = consumeStopSpeechHandlerIfNeeded()
        stopHandler?()
        speaker.reloadSynthesizer()
    }
    #if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
    func ChangeSpeakerWillSpeakRangeType() {
        self.speaker.ChangeSpeakerWillSpeakRangeType()
    }
    #endif
}
