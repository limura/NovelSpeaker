//
//  NovelSpeakerUtility.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2019/05/24.
//  Copyright © 2019 IIMURA Takuji. All rights reserved.
//

import UIKit
#if !os(watchOS)
import WebKit
import UniformTypeIdentifiers
#endif
import SSZipArchive
import RealmSwift
import AVFoundation

class NovelSpeakerUtility: NSObject {
    // 本文・上下ボタン設定で同じ旧OS fallbackを使う。
    static func speechViewButtonImage(_ type: SpeechViewButtonTypes,
                                      imageNamed: (String) -> UIImage? = { UIImage(systemName: $0) }) -> UIImage? {
        switch type {
        case .audioCacheColors:
            return imageNamed("paintpalette") ?? imageNamed("square.grid.2x2")
        case .manualDialogue:
            return imageNamed("person.wave.2") ?? imageNamed("person.crop.circle") ?? imageNamed("person")
        case .detail:
            return imageNamed("book.pages") ?? imageNamed("book")
        case .addPageToOtherNovel:
            return imageNamed("book.badge.plus") ?? imageNamed("plus.square")
        default:
            return nil
        }
    }


    enum IPadUpperTabRegion {
        case outsideGate
        case lower
        case upper(CGRect)
        case unknown(String)
    }

    // 実タブ名を含む共通祖先のうち、全幅に広がる前の最も外側の狭い矩形を使う。
    // private class名・child index・固定のタブ幅には依存しない。
    static func iPadUpperTabRegion(controller: UIViewController) -> IPadUpperTabRegion {
        guard #available(iOS 18.0, *), controller.traitCollection.userInterfaceIdiom == .pad,
              !UserDefaults.standard.bool(forKey: IsNeedOverrideTabBarTraitsKey) else { return .outsideGate }
        guard let window = controller.viewIfLoaded?.window,
              let bar = controller.navigationController?.navigationBar, bar.window === window,
              let tabs = controller.tabBarController else { return .unknown("notAttached") }
        let names = Set(((tabs.viewControllers?.compactMap { $0.tabBarItem.title } ?? []) + tabs.tabs.map(\.title))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard let root = tabs.viewIfLoaded, root.window === window else { return .unknown("notAttachedTabs") }
        return findUpperTabRegion(in: root, excluding: [controller.view, bar], titles: names,
                                  window: window, bar: bar, lowerTabBar: tabs.tabBar,
                                  lineHeight: UIFont.preferredFont(forTextStyle: .headline,
                                      compatibleWith: controller.traitCollection).lineHeight)
    }

    // UIKitの公開矩形だけを読む。root外の診断overlayや別windowは候補に入らない。
    static func findUpperTabRegion(in root: UIView, excluding: [UIView], titles names: Set<String>,
                                   window: UIWindow, bar: UINavigationBar, lowerTabBar: UITabBar,
                                   lineHeight: CGFloat) -> IPadUpperTabRegion {
        guard names.count >= 2 else { return .unknown("insufficientTabTitles") }
        func rect(_ view: UIView) -> CGRect { view.convert(view.bounds, to: window) }
        func visible(_ view: UIView) -> Bool {
            let frame = rect(view)
            guard view.window === window, frame.minX.isFinite, frame.minY.isFinite,
                  frame.width.isFinite, frame.height.isFinite, frame.width > 1, frame.height > 1,
                  window.bounds.contains(frame) else { return false }
            var clip = rect(view)
            var parent: UIView? = view
            while let current = parent {
                if current.isHidden || current.alpha < 0.01 { return false }
                if current.clipsToBounds { clip = clip.intersection(rect(current)) }
                parent = current.superview
            }
            return !clip.isNull && !clip.isEmpty
        }
        let nav = rect(bar)
        guard nav.width > 1, nav.height > 1 else { return .unknown("zeroNavigationFrame") }
        let upper = CGRect(x: window.bounds.minX, y: nav.minY, width: window.bounds.width,
                           height: min(nav.height, lineHeight * 3))
        var matches: [UILabel] = []
        var lowerNames: Set<String> = []
        var visited = 0
        var truncated = false
        func walk(_ view: UIView) {
            guard visited < 1000 else { truncated = true; return }
            visited += 1
            // 本文・自前操作・ナビタイトルは探索対象にしない。
            if excluding.contains(where: { $0 === view }) || view.isHidden || view.alpha < 0.01 ||
                (view.accessibilityElementsHidden && !view.isUserInteractionEnabled) { return }
            if let label = view as? UILabel, let text = label.text?.trimmingCharacters(in: .whitespacesAndNewlines),
               names.contains(text), visible(label) {
                let position = rect(label)
                if upper.contains(CGPoint(x: position.midX, y: position.midY)) { matches.append(label) }
                else if position.midY > window.bounds.midY, lowerTabBar.window === window, !lowerTabBar.isHidden,
                        rect(lowerTabBar).contains(CGPoint(x: position.midX, y: position.midY)) { lowerNames.insert(text) }
            }
            for child in view.subviews { walk(child) }
        }
        walk(root)
        guard !truncated else { return .unknown("truncatedSearch") }
        if matches.isEmpty && lowerNames == names { return .lower }
        guard lowerNames.isEmpty, matches.count == names.count,
              Set(matches.compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }) == names else {
            return .unknown("incompleteOrAmbiguousTitles")
        }
        var parent = matches[0].superview
        var selected: CGRect?
        while let candidate = parent {
            if matches.allSatisfy({ $0.isDescendant(of: candidate) }), visible(candidate) {
                let frame = rect(candidate)
                // 全幅ancestor、内容領域、screen外は採用しない。339pt等の観測値は定数にしない。
                if frame.minX > window.bounds.minX, frame.maxX < window.bounds.maxX,
                   frame.height <= upper.height * 1.5, frame.intersects(upper) {
                    if let previous = selected, !frame.contains(previous) { return .unknown("nonNestedGeometry") }
                    selected = frame
                } else if selected != nil { break }
            }
            parent = candidate.superview
        }
        guard let selected else { return .unknown("noCompactCommonAncestor") }
        return .upper(bar.convert(selected, from: window))
    }

    enum RequiredSettingsStatus: Equatable {
        case ready
        case needsRepair
        case requiresDecision(String)
    }

    struct RequiredSettingsRepairResult {
        var createdRecords = 0
        var updatedReferences = 0
        var decisionKey: String?
        var changed: Bool { createdRecords > 0 || updatedReferences > 0 }
    }

    // 読み取り専用。空の任意設定を欠落とみなさず、必須の参照だけを検査する。
    static func requiredSettingsStatus(realm: Realm) -> RequiredSettingsStatus {
        let state = realm.object(ofType: RealmGlobalState.self, forPrimaryKey: RealmGlobalState.UniqueID)
        if state?.isDeleted == true { return .requiresDecision("RequiredSettingsRepair_DeletedGlobal") }
        let base = NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", comment: "標準")
        if state?.defaultDisplaySettingWith(realm: realm) == nil,
           realm.objects(RealmDisplaySetting.self).filter("isDeleted = false").isEmpty,
           realm.object(ofType: RealmDisplaySetting.self, forPrimaryKey: base) != nil {
            return .requiresDecision("RequiredSettingsRepair_DeletedStandard")
        }
        if state?.defaultSpeakerWith(realm: realm) == nil,
           realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").isEmpty,
           realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: base) != nil {
            return .requiresDecision("RequiredSettingsRepair_DeletedStandard")
        }
        guard let state = state,
              state.defaultDisplaySettingWith(realm: realm) != nil,
              state.defaultSpeakerWith(realm: realm) != nil else { return .needsRepair }
        return .ready
    }

    // getterからは呼ばない。呼出し元が選んだ同一Realmで再検査してから書き込む。
    static func repairRequiredSettings(realm: Realm) throws -> RequiredSettingsRepairResult {
        var result = RequiredSettingsRepairResult()
        func repairInTransaction() {
            switch requiredSettingsStatus(realm: realm) {
            case .ready: return
            case .requiresDecision(let key): result.decisionKey = key; return
            case .needsRepair: break
            }
            let state: RealmGlobalState
            if let existing = RealmGlobalState.GetInstanceWith(realm: realm) {
                state = existing
            } else {
                state = RealmGlobalState()
                realm.add(state)
                result.createdRecords += 1
            }
            let base = NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", comment: "標準")
            if state.defaultDisplaySettingWith(realm: realm) == nil {
                let setting: RealmDisplaySetting
                if let existing = realm.objects(RealmDisplaySetting.self).filter("isDeleted = false").sorted(byKeyPath: "name").first {
                    setting = existing
                } else {
                    setting = RealmDisplaySetting()
                    setting.name = base
                    realm.add(setting)
                    result.createdRecords += 1
                }
                state.defaultDisplaySettingID = setting.name
                result.updatedReferences += 1
            }
            if state.defaultSpeakerWith(realm: realm) == nil {
                let setting: RealmSpeakerSetting
                if let existing = realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").sorted(byKeyPath: "name").first {
                    setting = existing
                } else {
                    setting = RealmSpeakerSetting.newSetting(displayName:base)
                    realm.add(setting)
                    result.createdRecords += 1
                }
                state.defaultSpeakerID = setting.name
                result.updatedReferences += 1
            }
        }
        if requiredSettingsStatus(realm: realm) == .ready { return result }
        if realm.isInWriteTransaction { repairInTransaction() }
        else { try realm.write { repairInTransaction() } }
        return result
    }

    /// Reuse a legacy preset ID or a current display label without resetting user changes.
    /// Seeded conversations retain the localized IDs used by older backups.
    /// Settings added by the user still use immutable UUIDs.
    static func conversationSpeakerForDefaultSeed(realm:Realm,title:String,pitch:Float) -> RealmSpeakerSetting {
        if let legacy=RealmSpeakerSetting.SearchFromWith(realm:realm,name:title) {return legacy}
        if let existing=realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").first(where:{$0.displayTitle == title}) {return existing}
        let value=RealmSpeakerSetting.newSetting(displayName:title)
        value.name=title
        value.pitch=pitch
        return value
    }

    static func repairRequiredSettingsAtLaunch(realm: Realm, isCloud: Bool) throws -> RequiredSettingsRepairResult {
        guard !isCloud else { return RequiredSettingsRepairResult() }
        return try repairRequiredSettings(realm: realm)
    }

    static let privacyPolicyURL = URL(string: "https://limura.github.io/NovelSpeaker/PrivacyPolicy.txt")
    static let privacyPolicyKey = "NovelSpeaker_ReadedPrivacyPolicy"
    static let UserCreatedContentPrefix = "https://novelspeaker.example.com/UserCreatedContent/"

    // MARK: - NFC正規化 (本棚検索の NFD/NFC 不一致対策)
    static let normalizeNovelTitleWriterToNFCDoneKey = "NovelSpeakerUtility_NormalizeNovelTitleWriterToNFCDone"
    static let seedMenuItemsNotRemovedDefaultsDoneKey = "NovelSpeakerUtility_SeedMenuItemsNotRemovedDefaultsDone"

    /// 文字列を NFC(precomposed) に正規化する。
    /// Realm の CONTAINS はバイト単位の比較なので、保存文字列が NFD だと NFC で打った検索語に一致しない。その対策。
    /// NFKC/NFKD は使わない(「①→1」「㌔→キロ」等、見た目・意味が変わってしまうため)。
    static func NormalizeNFC(_ string: String) -> String {
        return string.precomposedStringWithCanonicalMapping
    }

    /// 既存の RealmNovel の title / writer を NFC に正規化する。
    /// 変化するレコードだけ書き込む(無駄な iCloud 同期を避けるため必須)。
    /// title/writer は格納フィールドで主キーは novelID なので、変更しても Story/Bulk の紐付けは壊れない。
    static func NormalizeExistingNovelTitlesAndWritersToNFC() {
        RealmUtil.RealmBlock { realm in
            guard let novels = RealmNovel.GetAllObjectsWith(realm: realm) else { return }
            // 注意: Swift の String 比較は正準等価で NFD/NFC を区別しない。
            // Realm の CONTAINS はバイト比較なので、ここも UTF-8 バイト列で差分を判定する。
            let targets = novels.filter { novel in
                !NormalizeNFC(novel.title).utf8.elementsEqual(novel.title.utf8)
                    || !NormalizeNFC(novel.writer).utf8.elementsEqual(novel.writer.utf8)
            }
            guard !targets.isEmpty else { return }
            RealmUtil.WriteWith(realm: realm) { _ in
                for novel in targets {
                    let nfcTitle = NormalizeNFC(novel.title)
                    if !nfcTitle.utf8.elementsEqual(novel.title.utf8) { novel.title = nfcTitle }
                    let nfcWriter = NormalizeNFC(novel.writer)
                    if !nfcWriter.utf8.elementsEqual(novel.writer.utf8) { novel.writer = nfcWriter }
                }
            }
        }
    }

    /// 「本文中の長押しメニュー項目を減らす」で、以前のバージョンでは
    /// canPerformAction では消すことができず、ONにしていても残り続けていた項目を
    /// 「残される長押しメニュー項目」の初期値として入れておく。
    ///
    /// iOS 16 以降はメニューのツリーを走査して「残すと指定した物以外は全部落とす」方式に
    /// 変えたため、何もしないと更新した瞬間に今まで出ていた項目が消えてしまう。
    /// 更新前と見た目が変わらないように、消せなかった項目は最初から「残す」側にしておく。
    ///
    /// 対象は以下の2つ。どちらも実機(iPadOS)で、旧バージョンでは削減設定をONにしていても
    /// 残り続けることを確認している。(他の項目は旧バージョンでも消えていたので対象にしない)
    ///   ・作文ツール(Apple Intelligence)
    ///   ・強調表示部分のリンクをコピー(WebView でリンクを選択した時に WebKit が足してくる)
    ///
    /// 生涯1回だけ行い、以後はユーザが外した選択を尊重する(復活させない)。
    static func SeedMenuItemsNotRemovedDefaultsIfNeeded() {
        if NiftyUtility.isTesting() { return }
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: seedMenuItemsNotRemovedDefaultsDoneKey) { return }
        DispatchQueue.global(qos: .utility).async {
            let targetRawValues = [
                MenuItemsNotRemovedType.writingTools.rawValue,
                MenuItemsNotRemovedType.copyLinkToHighlight.rawValue,
            ]
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                let currentValues = Array(globalState.menuItemsNotRemoved)
                let appendValues = targetRawValues.filter({ currentValues.contains($0) == false })
                if appendValues.count <= 0 {
                    defaults.set(true, forKey: seedMenuItemsNotRemovedDefaultsDoneKey)
                    return
                }
                RealmUtil.WriteWith(realm: realm, block: { (realm) in
                    globalState.menuItemsNotRemoved.append(objectsIn: appendValues)
                })
                defaults.set(true, forKey: seedMenuItemsNotRemovedDefaultsDoneKey)
            }
        }
    }

    /// 起動時に生涯1回だけ、既存 RealmNovel の title/writer を NFC 正規化する。
    /// UserDefaults のフラグでガード(端末ごと = 各端末が自分のローカル Realm を掃除する。iCloud 非同期で正しい)。
    /// メインスレッドを避けてバックグラウンドで実行する。
    static func NormalizeExistingNovelTitlesAndWritersToNFCIfNeeded() {
        if NiftyUtility.isTesting() { return }
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: normalizeNovelTitleWriterToNFCDoneKey) { return }
        DispatchQueue.global(qos: .utility).async {
            NormalizeExistingNovelTitlesAndWritersToNFC()
            defaults.set(true, forKey: normalizeNovelTitleWriterToNFCDoneKey)
        }
    }

    static func GetReadedPrivacyPolicy() -> String {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [privacyPolicyKey : ""])
        return defaults.string(forKey: privacyPolicyKey) ?? ""
    }
    static func SetPrivacyPolicyIsReaded(readedText:String) {
        UserDefaults.standard.set(readedText, forKey: privacyPolicyKey)
    }
    
    static let defaultRegexpSpeechModSettings:[String:String] = [
        "([0-9０-９零壱弐参肆伍陸漆捌玖拾什陌佰阡仟萬〇一二三四五六七八九十百千万億兆]+)\\s*[〜]\\s*([0-9０-９零壱弐参肆伍陸漆捌玖拾什陌佰阡仟萬〇一二三四五六七八九十百千万億兆]+)": "$1から$2", // 100〜200 → 100から200
        "([0-9０-９零壱弐参肆伍陸漆捌玖拾什陌佰阡仟萬〇一二三四五六七八九十百千万億兆]+)\\s*話": "$1は"
    ]
    
    struct SpeechModSetting: Codable {
        let before:String
        let after:String
        let targetNovelUrlArray:[String]?
        let isRegexp:Bool?
        /// この読み替えをどのエンジンに適用するか。
        /// "any" / "AVSpeechSynthesizer" / "VOICEVOX" を並べる。
        ///
        /// **未指定は「まだ確認していない」を意味する。**
        /// 標準の読み替え辞書は AVSpeechSynthesizer の癖を避けるために作られたものが多く、
        /// VOICEVOX でも問題ないかは1件ずつ聞いて確かめている最中である。
        /// 未指定を「全エンジン」と読むと、まだ確認していないものが一斉に
        /// VOICEVOX へ適用されてしまうので、そうはしない(空のまま保存し、
        /// 従来どおりの推測に任せる)。
        let targetSpeechEngineTypeArray:[String]?
        /// VOICEVOX ユーザー辞書へ登録する読み・アクセント・品詞。すべて任意で、
        /// 旧形式の辞書では未指定のまま従来どおり動作する。
        let voicevoxPronunciation:String?
        let voicevoxAccentType:Int?
        let voicevoxWordPriority:Int?
        let voicevoxWordType:String?

        /// 上を列挙型にしたもの。知らない綴りは捨てる。
        var speechEngineTypes:[SpeechEngineType] {
            guard let array = targetSpeechEngineTypeArray else { return [] }
            return array.compactMap { text in
                if text == "any" { return SpeechEngineType.any }
                return SpeechEngineType(typeString: text)
            }
        }
    }
    
    // 標準の読み替え辞書(バンドルの DefaultSpeechModList.json)の (before, after, isRegexp) から
    // 「適用する音声合成」への対応表。
    //
    // 標準辞書と利用者の追加分は同じ Realm テーブルに混ざって保存されていて区別する印が無いため、
    // 値の一致で「標準辞書由来か」を判定している。
    // 対応表にしてあるのは、**JSON に書かれたタグをそのまま使う**ため。
    // これにより、既存の利用者のデータを書き換えなくても
    // 「この読み替えは VOICEVOX でも大丈夫」という判定を配れる
    // (書き換えると数千件が一斉に iCloud へ上がる事になる)。
    //
    // 5000件超あり毎回作るのは無駄なので一度だけ構築してキャッシュする。ここでは(ネットワークに
    // 出る可能性のある getSpeechModSettings ではなく)確実にバンドルの JSON だけを読む。
    private static var cachedDefaultSpeechModSettings: [String:SpeechModSetting]? = nil
    private static var cachedDefaultSpeechModEngineTypes: [String:[SpeechEngineType]]? = nil
    static func DefaultSpeechModKey(before:String, after:String, isRegexp:Bool) -> String {
        return "\(isRegexp ? "1" : "0")\t\(before)\t\(after)"
    }
    /// バンドルした標準辞書を一度だけ読み込む。
    ///
    /// 起動時の移行と通常の読み上げ判定の両方で使う。ネットワーク上の標準辞書は
    /// 設定画面の上書き用なので、起動時の一回限りの移行ではこちらを使って待たせない。
    static func GetBundledDefaultSpeechModSettings() -> [String:SpeechModSetting] {
        if let cached = cachedDefaultSpeechModSettings { return cached }
        var result:[String:SpeechModSetting] = [:]
        if let path = Bundle.main.path(forResource: "DefaultSpeechModList", ofType: "json"),
           let handle = FileHandle(forReadingAtPath: path),
           let decoded = try? JSONDecoder().decode([SpeechModSetting].self, from: handle.readDataToEndOfFile()) {
            for modSetting in decoded {
                let key = DefaultSpeechModKey(before: modSetting.before, after: modSetting.after, isRegexp: modSetting.isRegexp ?? false)
                result[key] = modSetting
            }
        }
        cachedDefaultSpeechModSettings = result
        return result
    }

    static func GetDefaultSpeechModEngineTypes() -> [String:[SpeechEngineType]] {
        if let cached = cachedDefaultSpeechModEngineTypes { return cached }
        var result:[String:[SpeechEngineType]] = [:]
        for (key, modSetting) in GetBundledDefaultSpeechModSettings() {
            result[key] = modSetting.speechEngineTypes
        }
        cachedDefaultSpeechModEngineTypes = result
        return result
    }

    /// 読み替え後に、VOICEVOX に渡すと読み上げられてしまう記号が入っているか。
    ///
    /// 標準の読み替え辞書には「実際」→「"実際"」のように**引用符で囲う**細工が
    /// 1000件以上あり、端末の音声が前後の文字に引きずられて変な読み方をするのを
    /// 避けるためのものである。VOICEVOX にそのまま渡すと引用符が読まれたり
    /// 分割がおかしくなったりする。
    ///
    /// 標準辞書のものは JSON のタグで判定できるが、利用者が自分で足した物や
    /// 標準辞書を編集した物には印が無い。同じ細工をしている可能性が高いので、
    /// 指定が無い場合は VOICEVOX に当てない側へ倒す。
    /// 当てたい人は「適用する音声合成」で選べば、そちらが優先される。
    ///
    /// 実際に入っている記号を数えたところ、引用符(1061件)以外は
    /// 空白・「！」「？」「々」「・」といった読み上げても問題の無いものだけだった。
    static func containsAVSpeechOnlyDecoration(after:String) -> Bool {
        return after.contains("\"")
    }

    /// 保存されている指定と、標準の読み替え辞書からの推測を合わせた、
    /// 「実際に効いている適用先エンジン」。**空 = どのエンジンにも適用する。**
    ///
    /// 対象エンジンをデータで持つようになる前のエントリは全部空になるので、
    /// 空の時は従来どおり「標準の読み替え辞書と値が一致すれば端末の音声専用」
    /// という推測に落とす。ここを「全エンジン」と読むと、まだ VOICEVOX で
    /// 確かめていない標準の読み替えが一斉に適用されてしまう。
    ///
    /// 同じ判断をする場所が3箇所(読み上げ・Apple Watchへの転送・編集画面)あり、
    /// ばらけると画面と実際の挙動がずれるので、ここに寄せてある。
    ///
    /// - Parameter defaultSpeechModEngineTypes: 何度も呼ぶ場合に外から渡す(5000件超あるため)。
    static func EffectiveSpeechEngineTypes(of setting: RealmSpeechModSetting,
                                           defaultSpeechModEngineTypes: [String:[SpeechEngineType]]? = nil) -> [SpeechEngineType] {
        let stored = setting.speechEngineTypes
        if stored.isEmpty == false { return stored }
        let map = defaultSpeechModEngineTypes ?? GetDefaultSpeechModEngineTypes()
        let key = DefaultSpeechModKey(before: setting.before, after: setting.after, isRegexp: setting.isUseRegularExpression)
        if let tagged = map[key] {
            // 標準の読み替え辞書に同じ内容がある。
            // タグが付いていればそれに従う。
            if tagged.isEmpty == false { return tagged }
            // 付いていない = **まだ VOICEVOX で確かめていない**。
            // 「全部に適用」と読むと、確認していない物が一斉に VOICEVOX へ当たるので、
            // 従来どおり端末の音声だけにしておく。
            return [.avSpeechSynthesizer]
        }
        // 利用者が自分で足した物(または標準辞書を編集した物)。
        // 引用符で囲う類の細工が入っていたら、VOICEVOX には当てない。
        if containsAVSpeechOnlyDecoration(after: String(setting.after)) {
            return [.avSpeechSynthesizer]
        }
        return []
    }

    /// 「読みの修正」から VOICEVOX のユーザー辞書を組み立て直し、必要なら反映する。
    ///
    /// 読み替えを編集した時・標準の読み替え辞書を入れ直した時・起動時に呼ぶ。
    /// 中身が変わっていなければ何もしない(作り置きを無駄に捨てないため)。
    static func ReloadVoicevoxUserDictionary() {
        guard VoicevoxCore.isAvailableOnThisOS else { return }
        var entries:[VoicevoxUserDictionaryEntry] = []
        RealmUtil.RealmBlock { (realm) -> Void in
            let defaultSpeechModEngineTypes = GetDefaultSpeechModEngineTypes()
            guard let settings = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
            for setting in settings {
                guard setting.voicevoxPronunciation.count > 0 else { continue }
                let engineTypes = EffectiveSpeechEngineTypes(of: setting, defaultSpeechModEngineTypes: defaultSpeechModEngineTypes)
                guard let entry = VoicevoxUserDictionaryBuilder.entry(
                    before: String(setting.before),
                    after: String(setting.after),
                    isUseRegularExpression: setting.isUseRegularExpression,
                    isAppliedToVoicevox: engineTypes.isApplied(to: .voicevox),
                    pronunciation: String(setting.voicevoxPronunciation),
                    accentType: setting.voicevoxAccentType,
                    priority: setting.voicevoxWordPriority,
                    wordType: VoicevoxUserDictionaryWordType(rawValue: setting.voicevoxWordType)) else { continue }
                entries.append(entry)
            }
        }
        guard VoicevoxUserDictionary.shared.replace(with: entries) else { return }
        let applied = VoicevoxUserDictionary.shared.entries
        // 読み方が変わったので、作り置き済みの音声のうち影響を受ける物は使えない。
        // 鍵には辞書の署名が入っているので、作ってある音声は自然に使われなくなる
        // (古い物は「今の設定で使われない音声」として管理画面から消せる)。
        // ただし**待機中の先行合成が持っている鍵は、変える前の辞書で作った物**なので、
        // そのまま作らせても二度と使われない音になる。ここで捨てる。
        VoicevoxCore.shared.schedulePrefetchCacheClear()
        Task {
            await VoicevoxCore.shared.applyUserDictionary(applied)
        }
    }

    /// 「適用する音声合成」と VOICEVOX の標準読みを、既存の読み替えに一度だけ書き込む。
    ///
    /// 指定が無い読み替えは、その都度「標準の読み替え辞書と同じ内容か」を
    /// 照合して判定している。この照合は**ページをめくる度に**全件ぶん走る
    /// (5000件で母艦16.6ms・全体の7%。遅い端末ではその数倍)。
    /// 一度データに書いてしまえば照合そのものが要らなくなる。VOICEVOX の読み・アクセントも
    /// 標準値が未設定の旧レコードにだけ補う。
    ///
    /// iCloud への上りは1回のトランザクションにまとめれば
    /// 1回の CKModifyRecordsOperation で済む(IceCream が300件ずつに割って送る)。
    ///
    /// **既に指定がある読み替えには触らない。** 利用者が自分で選んだ物を上書きしない。
    ///
    /// 走った後も判定の仕組み自体は残してある。古い版の端末から iCloud 経由で
    /// 指定の無いレコードが降りてくる事があるため。
    static let speechModEngineTypeMigrationVersionKey = "SpeechModEngineTypeMigrationVersion"
    /// 標準の読み替え辞書のタグと VOICEVOX の読みを取り込んだ回数。
    /// 一度取り込んだ後は利用者が編集した値を守るため、同じ版では再実行しない。
    ///
    static let speechModEngineTypeMigrationVersion = 2
    static func MigrateSpeechModEngineTypesIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.integer(forKey: speechModEngineTypeMigrationVersionKey) < speechModEngineTypeMigrationVersion else { return }
        let bundledSettings = GetBundledDefaultSpeechModSettings()
        let engineTypeMap = GetDefaultSpeechModEngineTypes()
        // 現行の標準辞書で after を変更した2件。旧版の標準値と一致する時だけ更新し、
        // 利用者が別の after に編集した行はそのまま残す。
        let legacyAfterUpdates:[String:(oldAfter:String, newAfter:String)] = [
            "嗤い": ("わらい", "笑い"),
            "天鈿女命": ("\"アマのウズメの尊\"", "アマのウズメの尊"),
        ]
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let settings = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
            var engineWriteTargets:[(setting: RealmSpeechModSetting, types: [SpeechEngineType])] = []
            var metadataWriteTargets:[(setting: RealmSpeechModSetting, modSetting: SpeechModSetting)] = []
            var afterWriteTargets:[(setting: RealmSpeechModSetting, after: String)] = []
            for setting in settings {
                let hadNoStoredEngineType = setting.targetSpeechEngineTypeArray.isEmpty
                let currentKey = DefaultSpeechModKey(before: String(setting.before), after: String(setting.after), isRegexp: setting.isUseRegularExpression)
                var bundledModSetting = bundledSettings[currentKey]
                if bundledModSetting == nil,
                   let update = legacyAfterUpdates[String(setting.before)],
                   String(setting.after) == update.oldAfter {
                    let newKey = DefaultSpeechModKey(before: String(setting.before), after: update.newAfter, isRegexp: setting.isUseRegularExpression)
                    bundledModSetting = bundledSettings[newKey]
                }
                if hadNoStoredEngineType {
                    let effective: [SpeechEngineType]
                    if let bundledModSetting = bundledModSetting {
                        effective = bundledModSetting.speechEngineTypes.isEmpty ? [.avSpeechSynthesizer] : bundledModSetting.speechEngineTypes
                    } else {
                        effective = EffectiveSpeechEngineTypes(of: setting, defaultSpeechModEngineTypes: engineTypeMap)
                    }
                    // 判定の結果が「すべて」の時は、空のままにせず .any を入れる。
                    // 空のままだと次も照合してしまう(それを無くすための書き込みなので)。
                    engineWriteTargets.append((setting, effective.isEmpty ? [.any] : effective))
                }

                if setting.voicevoxPronunciation.isEmpty,
                   let modSetting = bundledModSetting,
                   modSetting.voicevoxPronunciation?.isEmpty == false {
                    // 読みが空の行だけを対象にする。既に画面で指定した読みは上書きしない。
                    metadataWriteTargets.append((setting, modSetting))
                }

                if let update = legacyAfterUpdates[String(setting.before)], String(setting.after) == update.oldAfter {
                    let newKey = DefaultSpeechModKey(before: String(setting.before), after: update.newAfter, isRegexp: setting.isUseRegularExpression)
                    if bundledSettings[newKey] != nil {
                        afterWriteTargets.append((setting, update.newAfter))
                    }
                }
            }
            if engineWriteTargets.isEmpty == false || metadataWriteTargets.isEmpty == false || afterWriteTargets.isEmpty == false {
                // ★1回のトランザクションにまとめる事。
                // IceCream は書き込み1回につき1回だけ CloudKit へ送るので、
                // 分けて書くとその回数だけ通信が走る。
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    for target in engineWriteTargets {
                        target.setting.setSpeechEngineTypes(target.types)
                    }
                    for target in metadataWriteTargets {
                        guard let pronunciation = target.modSetting.voicevoxPronunciation else { continue }
                        target.setting.voicevoxPronunciation = pronunciation
                        target.setting.voicevoxAccentType = target.modSetting.voicevoxAccentType ?? 0
                        target.setting.voicevoxWordPriority = target.modSetting.voicevoxWordPriority ?? VoicevoxUserDictionaryEntry.defaultPriority
                        if let wordType = target.modSetting.voicevoxWordType {
                            target.setting.voicevoxWordType = VoicevoxUserDictionaryWordType(jsonName: wordType).rawValue
                        }
                    }
                    for target in afterWriteTargets {
                        target.setting.after = target.after
                    }
                }
            }
            let count = engineWriteTargets.count + metadataWriteTargets.count + afterWriteTargets.count
            if count > 0 {
                AppInformationLogger.AddLog(message: "標準の読み替え設定を移行しました(\(count)件)", isForDebug: true)
            }
        }
        defaults.set(speechModEngineTypeMigrationVersion, forKey: speechModEngineTypeMigrationVersionKey)
        defaults.synchronize()
    }

    static func getSpeechModSettings(completion:([SpeechModSetting])->Void) {
        var speechModSettings:[SpeechModSetting]? = nil
        RealmUtil.RealmBlock { (realm) -> Void in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                if let url = URL(string: globalState.defaultSpeechModURL) ?? URL(string: "https://raw.githubusercontent.com/limura/NovelSpeaker/master/NovelSpeaker/DefaultSpeechModList.json"), let data = try? Data(contentsOf: url), let result = try? JSONDecoder().decode([SpeechModSetting].self, from: data) {
                    speechModSettings = result
                }
            }
        }
        if speechModSettings == nil, let path = Bundle.main.path(forResource: "DefaultSpeechModList", ofType: "json"), let handle = FileHandle(forReadingAtPath: path), let result = try? JSONDecoder().decode([SpeechModSetting].self, from: handle.readDataToEndOfFile()) {
            speechModSettings = result
        }
        completion(speechModSettings ?? [])
    }
    
    static func ForceOverrideHungSpeakStringToSpeechModSettings_NotRegexp(targets:[String:String]) {
        RealmUtil.RealmBlock { (realm) in
            var writeQueue:[String:String] = [:]
            for (before, after) in targets {
                if let setting = RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before){
                    if setting.after != after {
                        writeQueue[before] = after
                    }
                    continue
                }
                writeQueue[before] = after
            }
            if writeQueue.count > 0 {
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    for (before, after) in writeQueue {
                        let speechModSetting = RealmSpeechModSetting()
                        speechModSetting.before = before
                        speechModSetting.after = after
                        speechModSetting.isUseRegularExpression = false
                        speechModSetting.targetNovelIDArray.append(RealmSpeechModSetting.anyTarget)
                        realm.add(speechModSetting, update: .modified)
                    }
                }
            }
        }
    }
    
    static func ForceOverrideHungSpeakStringToSpeechModSettings_Regexp(targets:[String:String]) {
        RealmUtil.RealmBlock { (realm) in
            var writeQueue:[String:String] = [:]
            for (before, after) in targets {
                if let setting = RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before){
                    if setting.after != after {
                        writeQueue[before] = after
                    }
                    continue
                }
                writeQueue[before] = after
            }
            if writeQueue.count > 0 {
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    for (before, after) in writeQueue {
                        let speechModSetting = RealmSpeechModSetting()
                        speechModSetting.before = before
                        speechModSetting.after = after
                        speechModSetting.isUseRegularExpression = true
                        speechModSetting.targetNovelIDArray.append(RealmSpeechModSetting.anyTarget)
                        realm.add(speechModSetting, update: .modified)
                    }
                }
            }
        }
    }
    /// 読み上げ時にハングするような文字を読み上げ時にハングしない文字に変換するようにする読み替え辞書を強制的に登録します
    @objc static func ForceOverrideHungSpeakStringToSpeechModSettings() {
        let targets = ["*": " "]
        ForceOverrideHungSpeakStringToSpeechModSettings_NotRegexp(targets: targets)
        let regexpTargets = ["-{5,}": " "]
        ForceOverrideHungSpeakStringToSpeechModSettings_Regexp(targets: regexpTargets)
    }

    fileprivate static func targetNovelURLArrayToNovelIDArrayWith(novelIDArray:[String], urlArray:[String]?) -> [String] {
        guard let urlArray = urlArray else { return [] }
        var resultSet = Set<String>()
        for urlPattern in urlArray {
            if let firstChar = urlPattern.first, firstChar == "^" {
                // 最初の文字が "^" なら正規表現として扱う
                if let regex = try? NSRegularExpression(pattern: urlPattern, options: []) {
                    for novelID in novelIDArray {
                        if regex.matches(in: novelID, options: [], range: NSMakeRange(0, novelID.count)).count > 0 {
                            resultSet.insert(novelID)
                        }
                    }
                }
            }else{
                // そうでなければ NovelID として扱う
                resultSet.insert(urlPattern)
            }
        }
        return Array(resultSet)
    }

    /// 標準辞書と保存済みの読み替えが同じかを高速に照合するためのキー。
    /// 配列の順番は意味を持たないので、エンジンは rawValue の昇順に正規化する。
    private struct SpeechModSettingMatchKey: Hashable {
        let before: String
        let after: String
        let isRegexp: Bool
        let engineTypes: [Int]
        let voicevoxPronunciation: String
        let voicevoxAccentType: Int
        let voicevoxWordPriority: Int
        let voicevoxWordType: Int
    }

    private static func FullSpeechModSettingMatchKey(_ setting: SpeechModSetting, migrated: Bool = false) -> SpeechModSettingMatchKey {
        var engineTypes: [Int] = setting.targetSpeechEngineTypeArray?.compactMap { value -> Int? in
            if value == "any" { return SpeechEngineType.any.rawValue }
            return SpeechEngineType(typeString: value)?.rawValue
        }.sorted() ?? []
        // 起動時の移行は、標準辞書の未指定を「端末の音声」として保存する。
        // JSON のまま登録された状態と、移行後の状態の両方を標準値として照合する。
        if migrated && engineTypes.isEmpty {
            engineTypes = [SpeechEngineType.avSpeechSynthesizer.rawValue]
        }
        return SpeechModSettingMatchKey(
            before: setting.before,
            after: setting.after,
            isRegexp: setting.isRegexp ?? false,
            engineTypes: engineTypes,
            voicevoxPronunciation: setting.voicevoxPronunciation ?? "",
            voicevoxAccentType: setting.voicevoxAccentType ?? 0,
            voicevoxWordPriority: setting.voicevoxWordPriority ?? VoicevoxUserDictionaryEntry.defaultPriority,
            voicevoxWordType: setting.voicevoxWordType.map { VoicevoxUserDictionaryWordType(jsonName: $0).rawValue } ?? VoicevoxUserDictionaryWordType.properNoun.rawValue)
    }

    private static func FullSpeechModSettingMatchKey(_ setting: RealmSpeechModSetting) -> SpeechModSettingMatchKey {
        return SpeechModSettingMatchKey(
            before: String(setting.before),
            after: String(setting.after),
            isRegexp: setting.isUseRegularExpression,
            engineTypes: Array(setting.targetSpeechEngineTypeArray).sorted(),
            voicevoxPronunciation: String(setting.voicevoxPronunciation),
            voicevoxAccentType: setting.voicevoxAccentType,
            voicevoxWordPriority: setting.voicevoxWordPriority,
            voicevoxWordType: setting.voicevoxWordType)
    }

    private static func LegacySpeechModSettingMatchKey(before: String, after: String, isRegexp: Bool) -> String {
        return DefaultSpeechModKey(before: before, after: after, isRegexp: isRegexp)
    }

    private static func LegacySpeechModSettingMatchKey(_ setting: RealmSpeechModSetting) -> String {
        return LegacySpeechModSettingMatchKey(before: String(setting.before), after: String(setting.after), isRegexp: setting.isUseRegularExpression)
    }

    /// 新しい VOICEVOX 項目がまだ無い旧レコードだけ、旧来の3項目照合を許す。
    /// 読み・アクセント・優先度・品詞のいずれかを利用者が指定した行は、完全一致でのみ削除する。
    private static func CanUseLegacySpeechModSettingMatch(_ setting: RealmSpeechModSetting) -> Bool {
        return setting.targetSpeechEngineTypeArray.isEmpty
            && setting.voicevoxPronunciation.isEmpty
            && setting.voicevoxAccentType == 0
            && setting.voicevoxWordPriority == VoicevoxUserDictionaryEntry.defaultPriority
            && setting.voicevoxWordType == VoicevoxUserDictionaryWordType.properNoun.rawValue
    }

    /// 初期登録直後・移行後・旧形式の標準項目を対象とし、利用者の設定変更は保護する。
    static func DefaultSpeechModSettingsRemovalTargets(
        _ settings: [RealmSpeechModSetting], defaultSettings: [SpeechModSetting]
    ) -> [RealmSpeechModSetting] {
        let fullKeys = Set(defaultSettings.flatMap {
            [FullSpeechModSettingMatchKey($0), FullSpeechModSettingMatchKey($0, migrated: true)]
        })
        let legacyKeys = Set(defaultSettings.map {
            LegacySpeechModSettingMatchKey(before: $0.before, after: $0.after, isRegexp: $0.isRegexp ?? false)
        })
        return settings.filter {
            fullKeys.contains(FullSpeechModSettingMatchKey($0))
                || (CanUseLegacySpeechModSettingMatch($0)
                    && legacyKeys.contains(LegacySpeechModSettingMatchKey($0)))
        }
    }

    // 標準の読み替え辞書を上書き登録します。
    static func OverrideDefaultSpeechModSettingsWith(realm:Realm) {
        getSpeechModSettings { (speechModSettings) in
            let novelIDArray:[String]
            if let lazyNovelIDArray = RealmNovel.GetAllObjectsWith(realm: realm)?.map({$0.novelID}) {
                novelIDArray = Array(lazyNovelIDArray)
            }else{
                novelIDArray = []
            }
            RealmUtil.WriteWith(realm: realm) { (realm) in
                for modSetting in speechModSettings {
                    let before = modSetting.before
                    let after = modSetting.after
                    let targetNovelIDArray = targetNovelURLArrayToNovelIDArrayWith(novelIDArray: novelIDArray, urlArray: modSetting.targetNovelUrlArray)
                    
                    let engineTypes = modSetting.speechEngineTypes
                    if let setting = RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before) {
                        setting.after = after
                        setting.isUseRegularExpression = modSetting.isRegexp ?? false
                        // 未指定(=まだ確認していない)なら、こちらで持っている指定は消さない。
                        // 利用者が自分で選んだ内容を、辞書の更新で黙って捨てないため。
                        if engineTypes.isEmpty == false {
                            setting.setSpeechEngineTypes(engineTypes)
                        }
                        // 既に利用者がこの語の VOICEVOX 読みを編集している場合は、
                        // 標準辞書の更新で上書きしない。旧版からの標準項目は空なので、
                        // 初回導入分だけここで埋められる。
                        if let pronunciation = modSetting.voicevoxPronunciation,
                           setting.voicevoxPronunciation.isEmpty {
                            setting.voicevoxPronunciation = pronunciation
                            setting.voicevoxAccentType = modSetting.voicevoxAccentType ?? 0
                            setting.voicevoxWordPriority = modSetting.voicevoxWordPriority ?? VoicevoxUserDictionaryEntry.defaultPriority
                            if let wordType = modSetting.voicevoxWordType {
                                setting.voicevoxWordType = VoicevoxUserDictionaryWordType(jsonName: wordType).rawValue
                            }
                        }
                        if targetNovelIDArray.count > 0 {
                            setting.targetNovelIDArray.removeAll()
                            setting.targetNovelIDArray.append(objectsIn: targetNovelIDArray)
                        }
                        continue
                    }
                    let speechModSetting = RealmSpeechModSetting()
                    speechModSetting.before = before
                    speechModSetting.after = after
                    speechModSetting.isUseRegularExpression = modSetting.isRegexp ?? false
                    speechModSetting.setSpeechEngineTypes(engineTypes)
                    speechModSetting.voicevoxPronunciation = modSetting.voicevoxPronunciation ?? ""
                    speechModSetting.voicevoxAccentType = modSetting.voicevoxAccentType ?? 0
                    speechModSetting.voicevoxWordPriority = modSetting.voicevoxWordPriority ?? VoicevoxUserDictionaryEntry.defaultPriority
                    if let wordType = modSetting.voicevoxWordType {
                        speechModSetting.voicevoxWordType = VoicevoxUserDictionaryWordType(jsonName: wordType).rawValue
                    }
                    if targetNovelIDArray.count > 0 {
                        speechModSetting.targetNovelIDArray.append(objectsIn: targetNovelIDArray)
                    }else{
                        speechModSetting.targetNovelIDArray.append(RealmSpeechModSetting.anyTarget)
                    }
                    realm.add(speechModSetting, update: .modified)
                }
            }
            ReloadVoicevoxUserDictionary()
        }
    }

    // 保存されている読み替え辞書の中から、標準の読み替え辞書を全て削除します
    static func RemoveAllDefaultSpeechModSettings() {
        getSpeechModSettings { (speechModSettings) in
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let allSpeechModSettings = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
                let removeTargetArray = DefaultSpeechModSettingsRemovalTargets(
                    Array(allSpeechModSettings), defaultSettings: speechModSettings)
                guard removeTargetArray.isEmpty == false else { return }
                let isUseCloudRealm = RealmUtil.IsUseCloudRealm()
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    for targetSpeechModSetting in removeTargetArray {
                        // RealmUtil.Delete と同じ削除方法で、利用判定だけを全件で共有する。
                        // 毎回の UserDefaults 登録・参照で大量削除が遅くなるのを避ける。
                        targetSpeechModSetting.isDeleted = true
                        if !isUseCloudRealm {
                            realm.delete(targetSpeechModSetting)
                        }
                    }
                }
            }
            ReloadVoicevoxUserDictionary()
        }
    }
    
    // 保存されている全ての読み替え辞書を削除します
    static func RemoveAllSpeechModSettings() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let allSpeechModSettings = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
            RealmUtil.WriteWith(realm: realm) { (realm) in
                for targetSpeechModSetting in allSpeechModSettings {
                    targetSpeechModSetting.delete(realm: realm)
                }
            }
        }
        ReloadVoicevoxUserDictionary()
    }
    
    // 指定された realm に、必須データが入っているか否かを判定します。

    static func CheckDefaultSettingsAlive(realm:Realm) -> Bool {
        // 中身が無い事にはできない物について判定して、それが一つでもあったら必須データは入っていないと判定します。
        guard let globalState = realm.object(ofType: RealmGlobalState.self, forPrimaryKey: RealmGlobalState.UniqueID) else { return false }
        if globalState.defaultSpeakerID.count <= 0
            || globalState.defaultDisplaySettingID.count <= 0 { return false }
        // 中身が入っていない状態にできる物については判定しないことにします。
        //if globalState.webImportBookmarkArray.count <= 0 { return false }
        //if realm.objects(RealmSpeakerSetting.self).count <= 0 { return false }
        //if realm.objects(RealmSpeechSectionConfig.self).count <= 0 { return false }
        //if realm.objects(RealmSpeechWaitConfig.self).count <= 0 { return false }
        //if realm.objects(RealmSpeechModSetting.self).count <= 0 { return false }
        return true
    }
    // 標準設定を入れます。結構時間かかるのでバックグラウンドで行われます
    @objc static func InsertDefaultSettingsIfNeeded() {
        // cloudは未取得と欠落を区別できないため、設定画面からの手動修復のみ。
        guard !RealmUtil.IsUseCloudRealm() else { return }
        var isNewLocalDatabase = false
        do {
            let realm = try RealmUtil.GetLocalRealm()
            isNewLocalDatabase = realm.isEmpty
            let result = try repairRequiredSettingsAtLaunch(realm: realm, isCloud: false)
            if result.decisionKey != nil { return }
        } catch {
            NSLog("Required settings startup repair failed")
            return
        }
        // 従来の任意設定の初期投入は、新規DBにだけ行う。既存DBの空設定は維持する。
        guard isNewLocalDatabase else { return }
        DispatchQueue.global(qos: .utility).async {
            guard !RealmUtil.IsUseCloudRealm(), let realm = try? RealmUtil.GetLocalRealm() else { return }
            do {
                // 必須設定は同期補完済み。ここは新規DBの初期投入だけを行う。
                let globalState:RealmGlobalState
                if let tmpGlobalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                    globalState = tmpGlobalState
                }else{
                    globalState = RealmGlobalState()
                    RealmUtil.WriteWith(realm: realm, block: { (realm) in
                        realm.add(globalState, update: .modified)
                    })
                }
                RealmUtil.WriteWith(realm: realm, block: { (realm) in
                    if globalState.defaultDisplaySettingWith(realm: realm) == nil {
                        let defaultDisplaySetting = RealmDisplaySetting()
                        defaultDisplaySetting.name = NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", comment: "標準")
                        globalState.defaultDisplaySettingID = defaultDisplaySetting.name
                        realm.add(defaultDisplaySetting, update: .modified)
                    }
                    if globalState.defaultSpeakerWith(realm: realm) == nil {
                        let defaultSpeaker = RealmSpeakerSetting.newSetting(displayName:NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", comment: "標準"))
                        globalState.defaultSpeakerID = defaultSpeaker.name
                        realm.add(defaultSpeaker, update: .modified)
                    }
                    if globalState.webImportBookmarkArray.count <= 0 {
                        let defaultBookmarks = [
                            "小説家になろう\nhttps://syosetu.com/",
                            "青空文庫\nhttp://www.aozora.gr.jp/",
                            "ハーメルン\nhttps://syosetu.org/",
                            "暁\nhttps://www.akatsuki-novels.com/",
                            "カクヨム\nhttps://kakuyomu.jp/",
                            "星空文庫\nhttps://slib.net/",
                            "アルファポリス\nhttps://www.alphapolis.co.jp/novel/",
                            "pixiv小説\nhttps://www.pixiv.net/novel/",
                            "ノベルアップ＋\nhttps://novelup.plus/",
                            "エブリスタ\nhttps://estar.jp/",
                            "ポケモン小説スクエア\nhttps://pokemon.sorakaze.info/"
                        ]
                        globalState.webImportBookmarkArray.append(objectsIn: defaultBookmarks)
                    }
                    if globalState.autoSplitStringList.count <= 0 {
                        let defaultAutoSplitStringList:[String] = [
                            "\n[[改ページ]]", "\n[改ページ]", "\n［＃改ページ］", "\n［＃改丁］", "\n\n\n"
                        ]
                        globalState.autoSplitStringList.append(objectsIn: defaultAutoSplitStringList)
                    }
                })

                if RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm)?.count ?? 0 <= 0 {
                    RealmUtil.WriteWith(realm: realm, block: { (realm) in
                        let talk1Speaker = conversationSpeakerForDefaultSeed(realm:realm,title:NSLocalizedString("GlobalDataSingleton_Conversation1",comment:"会話文"),pitch:1.5)
                        let talk2Speaker = conversationSpeakerForDefaultSeed(realm:realm,title:NSLocalizedString("GlobalDataSingleton_Conversation2",comment:"会話文2"),pitch:1.2)
                        let talk1SectionConfig = RealmSpeechSectionConfig()
                        let talk2SectionConfig = RealmSpeechSectionConfig()
                        
                        talk1SectionConfig.name = NSLocalizedString("GlobalDataSingleton_Conversation1", comment: "会話文")
                        talk1SectionConfig.startText = "「"
                        talk1SectionConfig.endText = "」"
                        talk1SectionConfig.speakerID = talk1Speaker.name
                        talk1SectionConfig.targetNovelIDArray.append(RealmSpeechSectionConfig.anyTarget)

                        talk2SectionConfig.name = NSLocalizedString("GlobalDataSingleton_Conversation2", comment: "会話文2")
                        talk2SectionConfig.startText = "『"
                        talk2SectionConfig.endText = "』"
                        talk2SectionConfig.speakerID = talk2Speaker.name
                        talk2SectionConfig.targetNovelIDArray.append(RealmSpeechSectionConfig.anyTarget)

                        realm.add(talk1Speaker, update: .modified)
                        realm.add(talk2Speaker, update: .modified)
                        realm.add(talk1SectionConfig, update: .modified)
                        realm.add(talk2SectionConfig, update: .modified)
                    })
                }

                if RealmSpeechWaitConfig.GetAllObjectsWith(realm: realm)?.count ?? 0 <= 0 {
                    RealmUtil.WriteWith(realm: realm, block: { (realm) in
                        let waitConfig1 = RealmSpeechWaitConfig()
                        waitConfig1.targetText = "\n\n"
                        waitConfig1.delayTimeInSec = 0.5
                        realm.add(waitConfig1, update: .modified)
                        for target in ["……", "。", "、", "・"] {
                            let waitConfig = RealmSpeechWaitConfig()
                            waitConfig.targetText = target
                            waitConfig.delayTimeInSec = 0.0
                            realm.add(waitConfig, update: .modified)
                        }
                    })
                }

                if RealmSpeechModSetting.GetAllObjectsWith(realm: realm)?.count ?? 0 <= 0 {
                    OverrideDefaultSpeechModSettingsWith(realm: realm)
                }
            }
        }
    }
    
    // タグとして使われる文字として混ざってると変かなという文字を削除します。
    // TODO: String.applyingTransform() で全角から半角にできるみたいなのだけれど、カタカナまで半角にされてしまうのでどうしたもんか
    static func CleanTagString(tag:String) -> String {
        return tag.replacingOccurrences(of: "「", with: "").replacingOccurrences(of: "」", with: "").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "”", with: "").replacingOccurrences(of: "#", with: "").replacingOccurrences(of: "＃", with: "")
    }
    
    #if !os(watchOS)
    static func ProcessNovelSpeakerURLScheme(url:URL) -> Bool {
        guard let host = url.host else { return false }
        let targetUrlString:String
        if host == "downloadncode" {
            DispatchQueue.global(qos: .utility).async {
                let ncodeArray = url.path.components(separatedBy: "-")
                var novelIDArray:[String] = []
                for ncode in ncodeArray {
                    guard let targetURL = URL(string: "https://ncode.syosetu.com/\(ncode.lowercased())/") else { continue }
                    let novelID = targetURL.absoluteString
                    RealmUtil.Write { (realm) in
                        let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) ?? RealmNovel()
                        if novel.novelID != novelID {
                            novel.novelID = novelID
                            novel.url = novelID
                            novel.type = .URL
                            realm.add(novel, update: .modified)
                        }
                    }
                    novelIDArray.append(novelID)
                }
                NovelDownloadQueue.shared.addQueueArray(novelIDArray: novelIDArray)
            }
            return true
        }else if host == "downloadurl" {
            guard let absoluteString = url.absoluteString.removingPercentEncoding else { return false }
            guard let regex = try? NSRegularExpression(pattern: "^novelspeaker://downloadurl/([^#]*)#?(.*)$", options: []) else { return false }
            let matches = regex.matches(in: absoluteString, options: [], range: NSRange(location: 0, length: absoluteString.count))
            guard matches.count >= 1 else { return false }
            let match = matches[0]
            guard let urlRange = Range(match.range(at: 1), in: absoluteString) else { return false }
            targetUrlString = String(absoluteString[urlRange])
            let cookieString:String?
            if let cookieRange = Range(match.range(at: 2), in: absoluteString), let cookieStringCandidate =    String(absoluteString[cookieRange]).removingPercentEncoding {
                cookieString = cookieStringCandidate
            }else{
                cookieString = nil
            }
            guard let targetURL = URL(string: targetUrlString), let rootViewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return false }
            DispatchQueue.main.async {
                NiftyUtility.checkUrlAndConifirmToUser(viewController: rootViewController, url: targetURL, cookieString: cookieString, isNeedFallbackImportFromWebPageTab: true)
            }
            return true
        }else if host == "shareurl" {
            let targetURLString = url.absoluteString.replacingOccurrences(of: "^novelspeaker://shareurl/", with: "", options: .regularExpression)
            if targetURLString == url.absoluteString { return false }
            guard let targetURL = URL(string: targetURLString) else { return false }
            return ProcessURL(url: targetURL)
        }
        return false
    }
    #endif
    
    #if !os(watchOS)
    static func ProcessPDFFile(url:URL) -> Bool {
        let isSecureURL = url.startAccessingSecurityScopedResource()
        defer { if isSecureURL { url.stopAccessingSecurityScopedResource() } }
        guard let text = NiftyUtility.FilePDFToString(url: url) else {
            DispatchQueue.main.async {
                guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
                NiftyUtility.EasyDialogOneButton(
                    viewController: viewController,
                    title: NSLocalizedString("GlobalDataSingleton_PDFToStringFailed_Title", comment: "PDFのテキスト読み込みに失敗"),
                    message: NSLocalizedString("GlobalDataSingleton_PDFToStringFailed_Body", comment: "PDFファイルからの文字列読み込みに失敗しました。\nPDFファイルによっては文字列を読み込めない場合があります。また、iOS11より前のiOSではPDF読み込み機能は動作しません。"),
                    buttonTitle: nil, buttonAction: nil)
            }
            return false
        }
        let fileName = url.deletingPathExtension().lastPathComponent
        DispatchQueue.main.async {
            guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
            NiftyUtility.checkTextImportConifirmToUser(viewController: viewController, title: fileName.count > 0 ? fileName : "unknown title", content: text, hintString: nil) { (registerdNovelID, importOptionSeparated) in
                guard let registerdNovelID = registerdNovelID else { return }
                RegisterOuterNovelFileAttributes(novelID: registerdNovelID, fileUrl: url, importOptionSeparated:importOptionSeparated, fileFormat: OuterNovelFileAttributes.FileFormat.pdf)
            }
        }
        return true
    }
    #endif
    #if !os(watchOS)
    static func ProcessRTFFile(url:URL) -> Bool {
        let isSecureURL = url.startAccessingSecurityScopedResource()
        defer { if isSecureURL { url.stopAccessingSecurityScopedResource() } }
        guard let text = NiftyUtility.FileRTFToAttributedString(url: url)?.string else {
            DispatchQueue.main.async {
                guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
                NiftyUtility.EasyDialogOneButton(
                    viewController: viewController,
                    title: nil,
                    message: NSLocalizedString("GlobalDataSingleton_RTFToStringFailed_Title", comment: "RTFのテキスト読み込みに失敗"),
                    buttonTitle: nil, buttonAction: nil)
            }
            return false
        }
        let fileName = url.deletingPathExtension().lastPathComponent
        DispatchQueue.main.async {
            guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
            NiftyUtility.checkTextImportConifirmToUser(viewController: viewController, title: fileName.count > 0 ? fileName : "unknown title", content: text, hintString: nil) { (registerdNovelID, importOptionSeparated) in
                guard let registerdNovelID = registerdNovelID else { return }
                RegisterOuterNovelFileAttributes(novelID: registerdNovelID, fileUrl: url, importOptionSeparated:importOptionSeparated, fileFormat: OuterNovelFileAttributes.FileFormat.rtf)
            }
        }
        return true
    }
    #endif
    #if !os(watchOS)
    static func ProcessRTFDFile(url:URL) -> Bool {
        let isSecureURL = url.startAccessingSecurityScopedResource()
        defer { if isSecureURL { url.stopAccessingSecurityScopedResource() } }
        guard let text = NiftyUtility.FileRTFDToAttributedString(url: url)?.string else {
            DispatchQueue.main.async {
                guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
                NiftyUtility.EasyDialogOneButton(
                    viewController: viewController,
                    title: nil,
                    message: NSLocalizedString("GlobalDataSingleton_RTFToStringFailed_Title", comment: "RTFのテキスト読み込みに失敗"),
                    buttonTitle: nil, buttonAction: nil)
            }
            return false
        }
        let fileName = url.deletingPathExtension().lastPathComponent
        DispatchQueue.main.async {
            guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
            NiftyUtility.checkTextImportConifirmToUser(viewController: viewController, title: fileName.count > 0 ? fileName : "unknown title", content: text, hintString: nil)
        }
        return true
    }
    #endif
    #if !os(watchOS)
    static func ProcessTextFile(url:URL) -> Bool {
        let isSecureURL = url.startAccessingSecurityScopedResource()
        defer { if isSecureURL { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: NiftyUtility.DetectEncoding(data: data)) else { return false }
        let fileName = url.deletingPathExtension().lastPathComponent
        DispatchQueue.main.async {
            guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
            NiftyUtility.checkTextImportConifirmToUser(viewController: viewController, title: fileName.count > 0 ? fileName : "unknown title", content: text, hintString: nil) { (registerdNovelID, importOptionSeparated) in
                guard let registerdNovelID = registerdNovelID else { return }
                RegisterOuterNovelFileAttributes(novelID: registerdNovelID, fileUrl: url, importOptionSeparated:importOptionSeparated, fileFormat: OuterNovelFileAttributes.FileFormat.plainText)
            }
        }
        return true
    }
    #endif
    #if !os(watchOS)
    static func ProcessHtmlFile(url:URL) -> Bool {
        let isSecureURL = url.startAccessingSecurityScopedResource()
        defer { if isSecureURL { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return false }
        
        let (html, guessedEncoding) = NiftyUtility.decodeHTMLStringFrom(data: data, headerEncoding: NiftyUtility.DetectEncoding(data: data))
        let text:String?
        if let html = html {
            text = NiftyUtility.HTMLToString(htmlString: html)
        }else{
            text = NiftyUtility.HTMLDataToString(htmlData: data, encoding: guessedEncoding ?? .utf8)
        }
        guard let text = text else { return false }
        let fileName = url.deletingPathExtension().lastPathComponent
        DispatchQueue.main.async {
            guard let viewController = NiftyUtility.GetToplevelViewController(controller: nil) else { return }
            NiftyUtility.checkTextImportConifirmToUser(viewController: viewController, title: fileName.count > 0 ? fileName : "unknown title", content: text, hintString: nil) { (registerdNovelID, importOptionSeparated) in
                guard let registerdNovelID = registerdNovelID else { return }
                RegisterOuterNovelFileAttributes(novelID: registerdNovelID, fileUrl: url, importOptionSeparated:importOptionSeparated, fileFormat: OuterNovelFileAttributes.FileFormat.html)
            }
        }
        return true
    }
    #endif

    #if !os(watchOS)
    static let backupArchiveExtension="novelspeaker-backup-zip"
    static var backupArchiveContentType:UTType {
        UTType(exportedAs:"com.limuraproducts.novelspeaker.backupdocumentarchive",conformingTo:.data)
    }
    static var legacyBackupArchiveContentType:UTType {
        UTType(exportedAs:"com.limuraproducts.novelspeaker.backupdataziputi",conformingTo:.zip)
    }
    enum BackupFileKind:Equatable {
        case archive,json
        init?(url:URL) {
            switch url.pathExtension.lowercased() {
            case NovelSpeakerUtility.backupArchiveExtension,"novelspeaker-backup+zip":
                // ZIP extraction uses a filesystem path, so a Web download
                // must supply the completed local file.
                guard url.isFileURL else{return nil}
                self = .archive
            case "novelspeaker-backup-json","novelspeaker-backup+json":
                // Retain the legacy shared HTTP(S) JSON route; its reader
                // accepts a URL directly, unlike the archive reader.
                guard url.isFileURL || ["http","https"].contains(url.scheme?.lowercased() ?? "") else{return nil}
                self = .json
            default:return nil
            }
        }
    }

    @discardableResult
    @objc public static func ProcessURL(url:URL?) -> Bool {
        guard let url = url else { return false }
        print("ProcessURL: \(url.absoluteString)")
        if let scheme = url.scheme, scheme == "novelspeaker" || scheme == "limuraproducts.novelspeaker" {
            return ProcessNovelSpeakerURLScheme(url: url)
        }
        if BackupFileKind(url:url) != nil {
            return ProcessNovelSpeakerBackupFile(url:url)
        }
        if url.pathExtension == "pdf" {
            return ProcessPDFFile(url:url)
        }
        if url.pathExtension == "rtf" {
            return ProcessRTFFile(url:url)
        }
        if url.pathExtension == "rtfd" {
            return ProcessRTFDFile(url:url)
        }
        if url.scheme == "http" || url.scheme == "https" {
            // fetch しようとしてみる。
            if let toplevelViewController = NiftyUtility.GetRegisterdToplevelViewController() {
                DispatchQueue.main.async {
                    NiftyUtility.checkUrlAndConifirmToUser(viewController: toplevelViewController, url: url, cookieString: nil, isNeedFallbackImportFromWebPageTab: true)
                }
                return true
            }
        }
        if url.pathExtension == "html" {
            return ProcessHtmlFile(url:url)
        }
        if url.pathExtension == "csv" {
            return ProcessSiteInfoCSVFile(url:url)
        }
        if IrodoriVoiceAssetStore.isVoiceArchive(url) {
            return ProcessIrodoriVoiceArchive(url: url)
        }
        if url.pathExtension.lowercased() == "zip" { return false }
        return ProcessTextFile(url:url)
    }

    // The Scene (cold/warm Open In), legacy app delegate and document picker share this route.
    @discardableResult static func ProcessIrodoriVoiceArchive(url: URL) -> Bool {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        Task { @MainActor in
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let message: String
            let title: String
            do {
                let configuration = try RealmUtil.GetRealm().configuration
                let ids = try await Task.detached(priority: .utility) {
                    try IrodoriVoiceAssetStore.shared.importSharedVoices(realm: Realm(configuration: configuration), source: url)
                }.value
                title = NSLocalizedString("IrodoriShare_ImportedTitle", comment: "")
                message = String(ids.count) + NSLocalizedString("IrodoriBatch_Imported", comment: "")
                NotificationCenter.default.post(name: Notification.Name("IrodoriVoiceImportCompleted"), object: nil)
            } catch {
                title = NSLocalizedString("IrodoriShare_ImportFailed", comment: "")
                message = error.localizedDescription
            }
            IrodoriImportResultPresenter.enqueue(title: title, message: message)
        }
        return true
    }

    static func ImportIrodoriVoiceArchive(url: URL, configuration: Realm.Configuration,
                                        store: IrodoriVoiceAssetStore = .shared) throws -> String {
        try store.importSharedVoice(realm: Realm(configuration: configuration), source: url)
    }

    // 共有等で渡された .csv を「最優先SiteInfo」として取り込む(SiteInfoエディタ Phase4)。
    // 中身を見て SiteInfo 用CSV(pageElementV2 列を持つ)のみ受理。違えば「SiteInfo用CSVではない」を表示する。
    // 設計メモ: DESIGN_SiteInfoエディタ.md
    static func ProcessSiteInfoCSVFile(url:URL) -> Bool {
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        func showMessage(_ message:String) {
            DispatchQueue.main.async {
                if let vc = NiftyUtility.GetRegisterdToplevelViewController() {
                    NiftyUtility.EasyDialogOneButton(viewController: vc, title: nil, message: message, buttonTitle: nil, buttonAction: nil)
                }
            }
        }
        guard let result = LocalSiteInfoStore.shared.importCSVText(text) else {
            showMessage(NSLocalizedString("SiteInfoEditor_Import_NotSiteInfoCSV", comment: "このCSVファイルは最優先SiteInfo用のデータではないようです(pageElementV2 列が見当たりません)。取り込みを中止しました。"))
            return true
        }
        _ = LocalSiteInfoStore.shared.save()
        StoryHtmlDecoder.shared.ReloadLocalPreferredSiteInfo()
        showMessage(String(format: NSLocalizedString("SiteInfoEditor_Import_Done", comment: "最優先SiteInfo を取り込みました。\n追加: %d件 / 更新: %d件"), result.added, result.updated))
        return true
    }
    #endif
    
    #if !os(watchOS)
    static func RestoreSpeechMod_V_1_0_0(dic:NSDictionary){
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let speechModArray = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
            for (key, value) in dic {
                guard let before = key as? String, let after = value as? String else { continue }
                var hit = false
                for speechMod in speechModArray {
                    if before == speechMod.before {
                        hit = true
                        if speechMod.after != after {
                            RealmUtil.WriteWith(realm: realm) { (realm) in
                                speechMod.after = after
                            }
                        }
                        break
                    }
                }
                if !hit {
                    RealmUtil.WriteWith(realm: realm) { (realm) in
                        let speechMod = RealmSpeechModSetting()
                        speechMod.before = before
                        speechMod.after = after
                        speechMod.isUseRegularExpression = false
                        speechMod.targetNovelIDArray.append(RealmSpeechModSetting.anyTarget)
                        realm.add(speechMod)
                    }
                }
            }
        }
    }
    static func RestoreSpeechMod_V_1_1_0(dic: NSDictionary) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let speechModArray = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
            for (key, value) in dic {
                guard let valueDic = value as? NSDictionary, let before = key as? String, let after = valueDic.object(forKey: "afterString") as? String, let type = (valueDic.object(forKey: "type") as? NSNumber)?.intValue else { continue }
                var hit = false
                for speechMod in speechModArray {
                    if before == speechMod.before {
                        hit = true
                        if speechMod.after != after || speechMod.isUseRegularExpression != true {
                            RealmUtil.WriteWith(realm: realm) { (realm) in
                                speechMod.after = after
                                speechMod.isUseRegularExpression = type == Int(SpeechModSettingConvertType.regexp.rawValue)
                            }
                        }
                        break
                    }
                }
                if !hit {
                    RealmUtil.WriteWith(realm: realm) { (realm) in
                        let speechMod = RealmSpeechModSetting()
                        speechMod.before = before
                        speechMod.after = after
                        speechMod.isUseRegularExpression = type == Int(SpeechModSettingConvertType.regexp.rawValue)
                        speechMod.targetNovelIDArray.append(RealmSpeechModSetting.anyTarget)
                        realm.add(speechMod, update: .modified)
                    }
                }
            }
        }
    }

    static func RestoreWebImportBookmarks_V_1_0_0(array: NSArray) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalStatus = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            RealmUtil.WriteWith(realm: realm) { (realm) in
                for target in array {
                    guard let target = target as? NSDictionary else { continue }
                    for (key, value) in target {
                        guard let name = key as? String, let url = value as? String else { continue }
                        let bookmark:String
                        if name == "アルファポリス(Web取込 非対応サイトになりました。詳細はサポートサイト下部にありますQ&Aを御覧ください)\nhttps://www.alphapolis.co.jp/novel/" {
                            bookmark = "アルファポリス\n\(url)"
                        }else{
                            bookmark = "\(name)\n\(url)"
                        }
                        if globalStatus.webImportBookmarkArray.contains(bookmark) { continue }
                        globalStatus.webImportBookmarkArray.append(bookmark)
                        realm.add(globalStatus, update: .modified)
                    }
                }
            }
        }
    }
    
    static func RestoreSpeakPitch_V_1_0_0(dic:NSDictionary) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let defaultSpeaker = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm) else { return }
            if let defaultDictionary = dic.object(forKey: "default") as? NSDictionary, let pitch = defaultDictionary.object(forKey: "pitch") as? NSNumber, let rate = defaultDictionary.object(forKey: "rate") as? NSNumber {
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    let pitchValue = pitch.floatValue
                    let rateValue = rate.floatValue
                    if pitchValue >= 0.5 && pitchValue <= 2.0 {
                        defaultSpeaker.pitch = pitch.floatValue
                    }
                    if rateValue >= AVSpeechUtteranceMinimumSpeechRate && rateValue <= AVSpeechUtteranceMaximumSpeechRate {
                        defaultSpeaker.rate = rate.floatValue
                    }
                }
            }
            guard let othersArray = dic.object(forKey: "others") as? NSArray, let speechSectionArray = RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm) else { return }
            for obj in othersArray {
                guard let dic = obj as? NSDictionary,
                    let title = dic.object(forKey: "title") as? String,
                    let start_text = dic.object(forKey: "start_text") as? String,
                    let end_text = dic.object(forKey: "end_text") as? String,
                    let pitch = dic.object(forKey: "pitch") as? NSNumber else { continue }
                let pitchValue = pitch.floatValue
                if pitchValue < 0.5 || pitchValue > 2.0 { continue }
                if let speaker = RealmSpeakerSetting.SearchFromWith(realm: realm, name: title) {
                    RealmUtil.WriteWith(realm: realm) { (realm) in
                        speaker.voiceIdentifier = defaultSpeaker.voiceIdentifier
                        speaker.locale = defaultSpeaker.locale
                        speaker.type = defaultSpeaker.type
                        speaker.rate = defaultSpeaker.rate
                        speaker.pitch = pitchValue
                    }
                    if let section = speechSectionArray.filter("startText = %@ AND endText = %@", start_text, end_text).first {
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            section.speakerID = speaker.name
                        }
                    }else{
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            let section = RealmSpeechSectionConfig()
                            section.speakerID = speaker.name
                            section.name = speaker.name
                            section.startText = start_text
                            section.endText = end_text
                            section.targetNovelIDArray.append(RealmSpeechSectionConfig.anyTarget)
                            realm.add(section, update: .modified)
                        }
                    }
                }else{
                    let speaker = RealmSpeakerSetting()
                    speaker.pitch = pitchValue
                    speaker.name = title
                    speaker.voiceIdentifier = defaultSpeaker.voiceIdentifier
                    speaker.rate = defaultSpeaker.rate
                    speaker.locale = defaultSpeaker.locale
                    speaker.type = defaultSpeaker.type
                    RealmUtil.WriteWith(realm: realm) { (realm) in
                        realm.add(speaker, update: .modified)
                    }
                    if let section = speechSectionArray.filter("startText = %@ AND endText = %@", start_text, end_text).first {
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            section.speakerID = speaker.name
                        }
                    }else{
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            let section = RealmSpeechSectionConfig()
                            section.speakerID = speaker.name
                            section.name = speaker.name
                            section.startText = start_text
                            section.endText = end_text
                            section.targetNovelIDArray.append(RealmSpeechSectionConfig.anyTarget)
                            realm.add(section, update: .modified)
                        }
                    }
                }
            }
        }
    }
    
    static func RestoreSpeechWaitConfig_V_1_0_0(waitArray:NSArray) {
        for dic in waitArray {
            if let dic = dic as? NSDictionary, let target_text = dic.object(forKey: "target_text") as? String, let delay_time_in_sec = dic.object(forKey: "delay_time_in_sec") as? NSNumber, target_text.count > 0 && delay_time_in_sec.floatValue >= 0 {
                let delayTimeInSec = delay_time_in_sec.floatValue
                // 改行の保存形式は \r\n から \n に変更されました。
                let targetText = NovelSpeakerUtility.NormalizeNewlineString(string: target_text)
                RealmUtil.RealmBlock { (realm) -> Void in
                    if let speechWaitConfig = RealmSpeechWaitConfig.GetAllObjectsWith(realm: realm)?.filter("targetText = %@", targetText).first {
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            speechWaitConfig.delayTimeInSec = delayTimeInSec
                        }
                    }else{
                        let speechWaitConfig = RealmSpeechWaitConfig()
                        speechWaitConfig.delayTimeInSec = delayTimeInSec
                        speechWaitConfig.targetText = targetText
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            realm.add(speechWaitConfig, update: .modified)
                        }
                    }
                }
            }
        }
    }
    
    static func RestoreMiscSettings_V_1_0_0(dic:NSDictionary) -> String? {
        return RealmUtil.RealmBlock { (realm) -> String? in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let defaultSpeaker = globalState.defaultSpeakerWith(realm: realm), let defaultDisplaySetting = globalState.defaultDisplaySettingWith(realm: realm) else { return nil }
            var currentReadingContent:String? = nil
            RealmUtil.WriteWith(realm: realm) { (realm) in
                if let max_speech_time_in_sec = dic.value(forKey: "max_speech_time_in_sec") as? NSNumber {
                    globalState.maxSpeechTimeInSec = max_speech_time_in_sec.intValue
                }
                if let text_size_value = dic.value(forKey: "text_size_value") as? NSNumber {
                    let value = text_size_value.floatValue
                    if value >= 1.0 || value <= 100 {
                        defaultDisplaySetting.textSizeValue = value
                    }
                }
                if let speech_wait_setting_use_experimental_wait = dic.value(forKey: "speech_wait_setting_use_experimental_wait") as? NSNumber {
                    globalState.isSpeechWaitSettingUseExperimentalWait = speech_wait_setting_use_experimental_wait.boolValue
                }
                if let default_voice_identifier = dic.value(forKey: "default_voice_identifier") as? String {
                    defaultSpeaker.voiceIdentifier = default_voice_identifier
                }
                if let content_sort_type = dic.value(forKey: "content_sort_type") as? NSNumber {
                    globalState.bookShelfSortType = NarouContentSortType(rawValue: content_sort_type.intValue) ?? NarouContentSortType.Title
                }
                if let menuitem_is_add_speech_mod_setting_only = dic.value(forKey: "menuitem_is_add_speech_mod_setting_only") as? NSNumber {
                    globalState.isMenuItemIsAddNovelSpeakerItemsOnly = menuitem_is_add_speech_mod_setting_only.boolValue
                }
                if let override_ruby_is_enabled = dic.value(forKey: "override_ruby_is_enabled") as? NSNumber {
                    globalState.isOverrideRubyIsEnabled = override_ruby_is_enabled.boolValue
                }
                if let is_ignore_url_speech_enabled = dic.value(forKey: "is_ignore_url_speech_enabled") as? NSNumber {
                    globalState.isIgnoreURIStringSpeechEnabled = is_ignore_url_speech_enabled.boolValue
                }
                if let not_ruby_charactor_array = dic.value(forKey: "not_ruby_charactor_array") as? String {
                    globalState.notRubyCharactorStringArray = not_ruby_charactor_array
                }
                if let force_siteinfo_reload_is_enabled = dic.value(forKey: "force_siteinfo_reload_is_enabled") as? NSNumber {
                    RealmGlobalState.SetIsForceSiteInfoReloadIsEnabled(newValue: force_siteinfo_reload_is_enabled.boolValue)
                }
                if let is_reading_progress_display_enabled = dic.value(forKey: "is_reading_progress_display_enabled") as? NSNumber {
                    globalState.isReadingProgressDisplayEnabled = is_reading_progress_display_enabled.boolValue
                }
                if let is_short_skip_enabled = dic.value(forKey: "is_short_skip_enabled") as? NSNumber {
                    globalState.isShortSkipEnabled = is_short_skip_enabled.boolValue
                }
                if let is_playback_duration_enabled = dic.value(forKey: "is_playback_duration_enabled") as? NSNumber {
                    globalState.isPlaybackDurationEnabled = is_playback_duration_enabled.boolValue
                }
                if let is_page_turning_sound_enabled = dic.value(forKey: "is_page_turning_sound_enabled") as? NSNumber {
                    globalState.isPageTurningSoundEnabled = is_page_turning_sound_enabled.boolValue
                }
                if let display_font_name = dic.value(forKey: "display_font_name") as? String {
                    defaultDisplaySetting.fontID = display_font_name
                }
                if let repeat_speech_type = dic.value(forKey: "repeat_speech_type") as? NSNumber {
                    globalState.repeatSpeechType = RepeatSpeechType(rawValue: repeat_speech_type.intValue) ?? RepeatSpeechType.NoRepeat
                }
                /* /// この設定はバックアップデータからの読み込みを停止します
                if let is_escape_about_speech_position_display_bug_on_ios12_enabled = dic.value(forKey: "is_escape_about_speech_position_display_bug_on_ios12_enabled") as? NSNumber {
                    globalState.isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled = is_escape_about_speech_position_display_bug_on_ios12_enabled.boolValue
                }
                 */
                if let is_mix_with_others_enabled = dic.value(forKey: "is_mix_with_others_enabled") as? NSNumber {
                    globalState.isMixWithOthersEnabled = is_mix_with_others_enabled.boolValue
                }
                if let is_duck_others_enabled = dic.value(forKey: "is_duck_others_enabled") as? NSNumber {
                    globalState.isDuckOthersEnabled = is_duck_others_enabled.boolValue
                }
                if let is_open_recent_novel_in_start_time_enabled = dic.value(forKey: "is_open_recent_novel_in_start_time_enabled") as? NSNumber {
                    globalState.isOpenRecentNovelInStartTime = is_open_recent_novel_in_start_time_enabled.boolValue
                }
                if let is_disallows_cellular_access = dic.value(forKey: "is_disallows_cellular_access") as? NSNumber {
                    globalState.IsDisallowsCellularAccess = is_disallows_cellular_access.boolValue
                }
                if let is_need_confirm_delete_book = dic.value(forKey: "is_need_confirm_delete_book") as? NSNumber {
                    globalState.IsNeedConfirmDeleteBook = is_need_confirm_delete_book.boolValue
                }
                if let display_color_settings = dic.value(forKey: "display_color_settings") as? NSDictionary {
                    if let background = display_color_settings.value(forKey: "background") as? NSDictionary, let red = background.value(forKey: "red") as? NSNumber, let green = background.value(forKey: "green") as? NSNumber, let blue = background.value(forKey: "blue") as? NSNumber, let alpha = background.value(forKey: "alpha") as? NSNumber {
                        globalState.backgroundColor = UIColor(red: CGFloat(red.floatValue), green: CGFloat(green.floatValue), blue: CGFloat(blue.floatValue), alpha: CGFloat(alpha.floatValue))
                    }
                    if let foreground = display_color_settings.value(forKey: "background") as? NSDictionary, let red = foreground.value(forKey: "red") as? NSNumber, let green = foreground.value(forKey: "green") as? NSNumber, let blue = foreground.value(forKey: "blue") as? NSNumber, let alpha = foreground.value(forKey: "alpha") as? NSNumber {
                        globalState.backgroundColor = UIColor(red: CGFloat(red.floatValue), green: CGFloat(green.floatValue), blue: CGFloat(blue.floatValue), alpha: CGFloat(alpha.floatValue))
                    }
                }
                realm.add(globalState, update: .modified)
                if let current_reading_content = dic.value(forKey: "current_reading_content") as? String {
                    currentReadingContent = current_reading_content
                }
            }
            return currentReadingContent
        }
    }
    
    static func RestoreBookshelf_ncode_V_1_0_0(novel:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?) {
        guard let ncode = novel.object(forKey: "ncode") as? String else { return }
        RealmUtil.Write { (realm) in
            let urlString = CoreDataToRealmTool.NcodeToUrlString(ncode: ncode, no: 1, end: false)
            let realmNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: urlString) ?? RealmNovel()
            if realmNovel.novelID != urlString {
                realmNovel.novelID = urlString
            }
            let novelID = realmNovel.novelID
            let currentReadingChapterNumber:Int
            if let current_reading_chapter_number = novel.object(forKey: "current_reading_chapter_number") as? NSNumber {
                currentReadingChapterNumber = current_reading_chapter_number.intValue
                realmNovel.m_readingChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: currentReadingChapterNumber)
                if let currentReadLocation = novel.object(forKey: "current_reading_chapter_read_location") as? NSNumber {
                    Story.SetReadLocationWith(realm: realm, novelID: novelID, chapterNumber: currentReadingChapterNumber, location: currentReadLocation.intValue)
                    realmNovel.m_readingChapterReadingPoint = currentReadLocation.intValue
                }
            }else{
                currentReadingChapterNumber = 0
            }
            let isNewFlug:Bool
            if let is_new_flug = novel.object(forKey: "is_new_flug") as? NSNumber {
                isNewFlug = is_new_flug.boolValue
            }else{
                isNewFlug = false
            }
            if let novelupdated_at = novel.object(forKey: "novelupdated_at") as? String, let lastDownloadDate = NiftyUtility.ISO8601String2Date(iso8601String: novelupdated_at) {
                realmNovel.lastDownloadDate = lastDownloadDate
                if isNewFlug {
                    realmNovel.lastReadDate = lastDownloadDate.addingTimeInterval(-1)
                }else{
                    realmNovel.lastReadDate = lastDownloadDate.addingTimeInterval(1)
                }
            }else{
                if isNewFlug {
                    realmNovel.lastDownloadDate = Date(timeIntervalSinceNow: 0)
                    realmNovel.lastReadDate = Date(timeIntervalSinceNow: -1)
                }else{
                    realmNovel.lastDownloadDate = Date(timeIntervalSinceNow: -1)
                    realmNovel.lastReadDate = Date(timeIntervalSinceNow: 0)
                }
            }
            realmNovel.url = urlString
            realmNovel.type = .URL
            if let writer = novel.object(forKey: "writer") as? String {
                realmNovel.writer = NormalizeNFC(writer)
            }
            if let title = novel.object(forKey: "title") as? String {
                realmNovel.title = NormalizeNFC(title)
            }
            realm.add(realmNovel, update: .modified)
            if let keyword = novel.object(forKey: "keyword") as? String {
                for tag in keyword.components(separatedBy: CharacterSet.whitespacesAndNewlines) {
                    let tagName = CleanTagString(tag: tag)
                    RealmNovelTag.AddTag(realm: realm, name: tagName, novelID: novelID, type: RealmNovelTag.TagType.Keyword)
                }
            }

            if let content_directory = novel.object(forKey: "content_directory") as? String, let contentDirectory = extractedDirectory?.appendingPathComponent(content_directory, isDirectory: true), let end = novel.object(forKey: "end") as? NSNumber {
                var no = 0
                var storyArray:[Story] = []
                repeat {
                    no += 1
                    let targetFilePath = contentDirectory.appendingPathComponent("\(no).txt")
                    guard let data = try? Data(contentsOf: targetFilePath), let content = String(data: data, encoding: NiftyUtility.DetectEncoding(data: data))  else { break }
                    var story = Story()
                    story.novelID = novelID
                    story.chapterNumber = no
                    story.content = NormalizeNewlineString(string: content).replacingOccurrences(of: "\u{00}", with: "")
                    story.url = CoreDataToRealmTool.NcodeToUrlString(ncode: ncode, no: no, end: end.boolValue)
                    storyArray.append(story)
                    if no == currentReadingChapterNumber {
                        realmNovel.m_readingChapterContentCount = story.content.count
                    }
                    if storyArray.count >= RealmStoryBulk.bulkCount {
                        RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                        storyArray.removeAll()
                    }
                }while(true)
                if storyArray.count > 0 {
                    RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                    storyArray.removeAll()
                }
                no -= 1
                if no >= 0 {
                    realmNovel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: no)
                    realm.add(realmNovel, update: .modified)
                }
                for _ in 0...no {
                    realmNovel.AppendDownloadDate(realm: realm, date: realmNovel.lastDownloadDate)
                }
            }else{
                NovelDownloadQueue.shared.addQueue(novelID: novelID)
            }
        }
    }

    static func RestoreBookshelf_url_V_1_0_0(novel:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?) -> [HTTPCookie] {
        guard let url = novel.object(forKey: "url") as? String else { return [] }
        var cookieArray:[HTTPCookie] = []
        func addNewCookie(urlSecret:String, urlString:String, lastUpdateDate:Date) {
            // 元のcookieでは path や expire date がどう指定されていたかを推測できないため、
            // とりあえず path は '/' 固定で、最終ダウンロード日時から1日後まで有効、という事にします。
            guard let fullPathURL = URL(string: urlString), let host = fullPathURL.host, let scheme = fullPathURL.scheme, let url = URL(string: "\(scheme)://\(host)") else { return }
            let expireDate = lastUpdateDate.addingTimeInterval(60*60*24)
            let newCookieArray = NiftyUtility.ConvertJavaScriptCookieStringToHTTPCookieArray(javaScriptCookieString: urlSecret, targetURL: url, expireDate: expireDate)
            cookieArray = NiftyUtility.RemoveExpiredCookie(cookieArray: NiftyUtility.MergeCookieArray(currentCookieArray: cookieArray, newCookieArray: newCookieArray))
        }
        RealmUtil.Write { (realm) in
            let realmNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: url) ?? RealmNovel()
            if realmNovel.novelID != url {
                realmNovel.novelID = url
                realmNovel.url = url
                realmNovel.type = .URL
            }
            let novelID = realmNovel.novelID
            let currentReadingChapterNumber:Int
            if let current_reading_chapter_number = (novel.object(forKey: "current_reading_chapter_number") as? NSNumber)?.intValue {
                currentReadingChapterNumber = current_reading_chapter_number
                if let currentReadLocation = novel.object(forKey: "current_reading_chapter_read_location") as? NSNumber {
                    Story.SetReadLocationWith(realm: realm, novelID: novelID, chapterNumber: currentReadingChapterNumber, location: currentReadLocation.intValue)
                    realmNovel.m_readingChapterReadingPoint = currentReadLocation.intValue
                }
            }else{
                currentReadingChapterNumber = 0
            }
            let isNewFlug:Bool
            if let is_new_flug = novel.object(forKey: "is_new_flug") as? NSNumber {
                isNewFlug = is_new_flug.boolValue
            }else{
                isNewFlug = false
            }
            if let novelupdated_at = novel.object(forKey: "novelupdated_at") as? String, let lastDownloadDate = NiftyUtility.ISO8601String2Date(iso8601String: novelupdated_at) {
                realmNovel.lastDownloadDate = lastDownloadDate
                if isNewFlug {
                    realmNovel.lastReadDate = lastDownloadDate.addingTimeInterval(-1)
                }else{
                    realmNovel.lastReadDate = lastDownloadDate.addingTimeInterval(1)
                }
            }else{
                if isNewFlug {
                    realmNovel.lastDownloadDate = Date(timeIntervalSinceNow: 0)
                    realmNovel.lastReadDate = Date(timeIntervalSinceNow: -1)
                }else{
                    realmNovel.lastDownloadDate = Date(timeIntervalSinceNow: -1)
                    realmNovel.lastReadDate = Date(timeIntervalSinceNow: 0)
                }
            }
            if let title = novel.object(forKey: "title") as? String {
                realmNovel.title = NormalizeNFC(title)
            }
            if let secret = novel.object(forKey: "secret") as? String, let urlSecret = NiftyUtility.stringDecrypt(string: secret, key: url) {
                addNewCookie(urlSecret: urlSecret, urlString: novelID, lastUpdateDate: realmNovel.lastDownloadDate)
            }
            if let author = novel.object(forKey: "author") as? String {
                realmNovel.writer = NormalizeNFC(author)
            }
            if currentReadingChapterNumber > 0 {
                realmNovel.m_readingChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: currentReadingChapterNumber)
            }
            realm.add(realmNovel, update: .modified)
            if let content_directory = novel.object(forKey: "content_directory") as? String, let contentDirectory = extractedDirectory?.appendingPathComponent(content_directory, isDirectory: true) {
                var no = 0
                var storyArray:[Story] = []
                repeat {
                    var result:Bool = false
                    autoreleasepool {
                        no += 1
                        let targetFilePath = contentDirectory.appendingPathComponent("\(no).txt")
                        guard let data = try? Data(contentsOf: targetFilePath), let content = String(data: data, encoding: NiftyUtility.DetectEncoding(data: data))  else { return }
                        var story = Story()
                        story.novelID = novelID
                        story.chapterNumber = no
                        story.content = NormalizeNewlineString(string: content).replacingOccurrences(of: "\u{00}", with: "")
                        if no == currentReadingChapterNumber {
                            realmNovel.m_readingChapterContentCount = story.content.count
                        }
                        storyArray.append(story)
                        if storyArray.count >= RealmStoryBulk.bulkCount {
                            autoreleasepool {
                                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                            }
                            storyArray.removeAll()
                        }
                        result = true
                    }
                    if result == false { break }
                }while(true)
                if storyArray.count > 0 {
                    RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                    storyArray.removeAll()
                }
                no -= 1
                if no >= 0 {
                    realmNovel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: no)
                    realm.add(realmNovel, update: .modified)
                }
                for _ in 0...no {
                    realmNovel.AppendDownloadDate(realm: realm, date: realmNovel.lastDownloadDate)
                }
                if no > 0, var story = RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: no), let last_download_url = novel.object(forKey: "last_download_url") as? String {
                    story.url = last_download_url
                    RealmStoryBulk.SetStoryWith(realm: realm, story: story)
                }
            }else{
                NovelDownloadQueue.shared.addQueue(novelID: novelID)
            }
        }
        return cookieArray
    }

    static func RestoreBookshelf_user_V_1_0_0(novel:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?) {
        guard let id = novel.object(forKey: "id") as? String, let title = novel.object(forKey: "title") as? String, let storys = novel.object(forKey: "storys") as? NSArray else { return }
        let novelID = NovelSpeakerUtility.UserCreatedContentPrefix + id
        RealmUtil.Write { (realm) in
            let realmNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) ?? RealmNovel()
            if realmNovel.novelID != novelID {
                realmNovel.novelID = novelID
                realmNovel.type = .UserCreated
            }
            realmNovel.title = NormalizeNFC(title)
            realm.add(realmNovel, update: .modified)

            var no = 0
            var storyArray:[Story] = []
            for storyText in storys {
                guard let storyText = storyText as? String else { continue }
                no += 1
                var story = Story()
                story.novelID = novelID
                story.chapterNumber = no
                story.content = NormalizeNewlineString(string: storyText).replacingOccurrences(of: "\u{00}", with: "")
                storyArray.append(story)
                if storyArray.count >= RealmStoryBulk.bulkCount {
                    RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                    storyArray.removeAll()
                }
            }
            if storyArray.count > 0 {
                RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                storyArray.removeAll()
            }
            if no > 0 {
                realmNovel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: no)
                realm.add(realmNovel, update: .modified)
            }
        }
    }
    
    static func RestoreBookshelf_V_1_0_0(novelArray:NSArray, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?) -> [HTTPCookie] {
        // 一旦ダウンロードは止めておきます。
        NovelDownloadQueue.shared.downloadStop()
        defer { NovelDownloadQueue.shared.downloadStart() }
        var count = 0
        var cookieArray:[HTTPCookie] = []
        for novel in novelArray {
            count += 1
            progressUpdate(NSLocalizedString("GlobalDataSingleton_RestoreingBookProgress", comment: "小説の復元中") + "(\(count)/\(novelArray.count))")
            guard let novel = novel as? NSDictionary, let type = novel.value(forKey: "type") as? String else { continue }
            switch type {
            case "ncode":
                RestoreBookshelf_ncode_V_1_0_0(novel:novel, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory)
            case "url":
                let newCookieArray = RestoreBookshelf_url_V_1_0_0(novel:novel, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory)
                cookieArray = NiftyUtility.RemoveExpiredCookie(cookieArray: NiftyUtility.MergeCookieArray(currentCookieArray: cookieArray, newCookieArray: newCookieArray))
            case "user":
                RestoreBookshelf_user_V_1_0_0(novel:novel, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory)
            default:
                continue
            }
        }
        return cookieArray
    }
    
    /// Legacy backups cannot represent an enrolled/paused page head, clear,
    /// or receipt. Check before the first settings, asset, or novel mutation.
    private static func verifyLegacyBackupRestore(_ directory: NSDictionary, legacy: Bool,
                                                  progress: (String) -> Void) -> Bool {
        do {
            try RealmUtil.RealmBlock { realm in
                let selectedKeys: Set<String> = ["data_version", "bookshelf", "manual_dialogue"]
                let keys = Set(directory.allKeys.compactMap { $0 as? String })
                guard !legacy, keys.isSubset(of: selectedKeys) else {
                    // A full/old restore can modify shared voice dependencies
                    // and old book IDs may be generated from several formats.
                    try ManualDialogueStore.requireLegacyTransferSafe(realm)
                    return
                }
                let shelf = directory["bookshelf"] as? NSArray ?? []
                let targetNovels = Set(shelf.compactMap { ($0 as? NSDictionary)?["novelID"] as? String })
                try ManualDialogueStore.requireLegacyTransferSafe(realm, novelIDs: targetNovels)
                if let dialogue = directory["manual_dialogue"] as? [String: Any] {
                    try ManualDialogueStore.requireLegacyDialogueRestoreSafe(realm, data: dialogue)
                }
            }
            return true
        } catch {
            progress(error.localizedDescription)
            return false
        }
    }

    static func ProcessNovelSpeakerBackupJSONData_V_1_0_0(toplevelDictionary:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?) -> Bool {
        guard verifyLegacyBackupRestore(toplevelDictionary, legacy: true,progress: progressUpdate) else { return false }
        // misc_settings を一番先に読み出すのは
        // misc_settings に default_voice_identifier があるからで、
        // default_voice_identifier で標準の読み上げ話者が設定された物を
        // 後で RestoreSpeakPitch_V_1_0_0 側で使うというトリッキーな事をしています。
        // さらに、currentReadingNovelID も misc_settings にあるため、
        // コレを取り出して後で使っています。(´・ω・`)
        let currentReadingNovelID:String?
        if let miscDictionary = toplevelDictionary.object(forKey: "misc_settings") as? NSDictionary {
            currentReadingNovelID = RestoreMiscSettings_V_1_0_0(dic:miscDictionary)
        }else{
            currentReadingNovelID = nil
        }
        if let speechModDictionary = toplevelDictionary.object(forKey: "word_replacement_dictionary") as? NSDictionary {
            RestoreSpeechMod_V_1_0_0(dic: speechModDictionary)
        }
        if let webImportBookmarks = toplevelDictionary.object(forKey: "web_import_bookmarks") as? NSArray {
            RestoreWebImportBookmarks_V_1_0_0(array: webImportBookmarks)
        }
        if let speakPitchDictionary = toplevelDictionary.object(forKey: "speak_pitch_config") as? NSDictionary {
            RestoreSpeakPitch_V_1_0_0(dic: speakPitchDictionary)
        }
        if let waitArray = toplevelDictionary.object(forKey: "speech_wait_config") as? NSArray {
            RestoreSpeechWaitConfig_V_1_0_0(waitArray:waitArray)
        }
        var newCookieArray:[HTTPCookie] = []
        if let novelArray = toplevelDictionary.object(forKey: "bookshelf") as? NSArray {
            newCookieArray = RestoreBookshelf_V_1_0_0(novelArray:novelArray, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory)
        }
        RealmUtil.RealmBlock { (realm) -> Void in
            if let targetNovelID = currentReadingNovelID, let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                let coreDataNarouContent = NarouContentCacheData()
                coreDataNarouContent.ncode = targetNovelID
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    if newCookieArray.count > 0 {
                        HTTPCookieSyncTool.shared.SaveCookiesFromCookieArrayWith(realm: realm, cookieArray: newCookieArray)
                        HTTPCookieSyncTool.shared.LoadCookiesFromRealmWith(realm: realm)
                    }
                    if coreDataNarouContent.isURLContent() {
                        globalState.currentReadingNovelID = targetNovelID
                    }else if targetNovelID.hasPrefix("_u") {
                        globalState.currentReadingNovelID = NovelSpeakerUtility.UserCreatedContentPrefix + targetNovelID
                    }else{
                        globalState.currentReadingNovelID = CoreDataToRealmTool.NcodeToUrlString(ncode: targetNovelID, no: 1, end: false)
                    }
                }
            }
        }
        return true
    }
    static func ProcessNovelSpeakerBackupJSONData_V_1_1_0(toplevelDictionary:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?) -> Bool {
        guard verifyLegacyBackupRestore(toplevelDictionary, legacy: true,progress: progressUpdate) else { return false }
        // misc_settings を一番先に読み出すのは
        // misc_settings に default_voice_identifier があるからで、
        // default_voice_identifier で標準の読み上げ話者が設定された物を
        // 後で RestoreSpeakPitch_V_1_0_0 側で使うというトリッキーな事をしています。
        // さらに、currentReadingNovelID も misc_settings にあるため、
        // コレを取り出して後で使っています。(´・ω・`)
        let currentReadingNovelID:String?
        if let miscDictionary = toplevelDictionary.object(forKey: "misc_settings") as? NSDictionary {
            currentReadingNovelID = RestoreMiscSettings_V_1_0_0(dic:miscDictionary)
        }else{
            currentReadingNovelID = nil
        }
        if let speechModDictionary = toplevelDictionary.object(forKey: "word_replacement_dictionary") as? NSDictionary {
            RestoreSpeechMod_V_1_1_0(dic: speechModDictionary)
        }
        if let webImportBookmarks = toplevelDictionary.object(forKey: "web_import_bookmarks") as? NSArray {
            RestoreWebImportBookmarks_V_1_0_0(array: webImportBookmarks)
        }
        if let speakPitchDictionary = toplevelDictionary.object(forKey: "speak_pitch_config") as? NSDictionary {
            RestoreSpeakPitch_V_1_0_0(dic: speakPitchDictionary)
        }
        if let waitArray = toplevelDictionary.object(forKey: "speech_wait_config") as? NSArray {
            RestoreSpeechWaitConfig_V_1_0_0(waitArray:waitArray)
        }
        var newCookieArray:[HTTPCookie] = []
        if let novelArray = toplevelDictionary.object(forKey: "bookshelf") as? NSArray {
            newCookieArray = RestoreBookshelf_V_1_0_0(novelArray:novelArray, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory)
        }
        RealmUtil.RealmBlock { (realm) -> Void in
            if let targetNovelID = currentReadingNovelID, let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                let coreDataNarouContent = NarouContentCacheData()
                coreDataNarouContent.ncode = targetNovelID
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    if newCookieArray.count > 0 {
                        HTTPCookieSyncTool.shared.SaveCookiesFromCookieArrayWith(realm: realm, cookieArray: newCookieArray)
                        HTTPCookieSyncTool.shared.LoadCookiesFromRealmWith(realm: realm)
                    }
                    if coreDataNarouContent.isURLContent() {
                        globalState.currentReadingNovelID = targetNovelID
                    }else if targetNovelID.hasPrefix("_u") {
                        globalState.currentReadingNovelID = NovelSpeakerUtility.UserCreatedContentPrefix + targetNovelID
                    }else{
                        globalState.currentReadingNovelID = CoreDataToRealmTool.NcodeToUrlString(ncode: targetNovelID, no: 1, end: false)
                    }
                }
            }
        }
        return true
    }
    static func RestoreSpeechMod_V_2_0_0(dic:NSDictionary, progressUpdate:@escaping(String)->Void){
        RealmUtil.Write { (realm) in
            for (before, speechModDic) in dic {
                guard let speechMod = speechModDic as? NSDictionary,
                    let before = before as? String,
                    let after = speechMod.object(forKey: "afterString") as? String,
                    let isUseRegularExpression = speechMod.object(forKey: "isUseRegularExpression") as? NSNumber else { continue }
                let mod = RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before) ?? RealmSpeechModSetting()
                if mod.before != before {
                    mod.before = before
                }
                mod.after = after
                if let createdDateString = speechMod.object(forKey: "createdDate") as? String, let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                    mod.createdDate = createdDate
                }
                mod.isUseRegularExpression = isUseRegularExpression.boolValue
                mod.targetNovelIDArray.removeAll()
                if let targetNovelIDArray = speechMod.object(forKey: "targetNovelIDArray") as? NSArray {
                    for novelID in targetNovelIDArray {
                        if let novelID = novelID as? String, novelID.count > 0 {
                            mod.targetNovelIDArray.append(novelID)
                        }
                    }
                }
                // 古いバックアップにはこの項目が無い。その場合は空のままにする
                // (空 = 未指定で、従来どおりの推測に落ちる)。
                mod.targetSpeechEngineTypeArray.removeAll()
                if let engineTypeArray = speechMod.object(forKey: "targetSpeechEngineTypeArray") as? NSArray {
                    for rawValue in engineTypeArray {
                        guard let rawValue = (rawValue as? NSNumber)?.intValue else { continue }
                        mod.targetSpeechEngineTypeArray.append(rawValue)
                    }
                }
                // 古いバックアップにはこれらの項目が無い。その場合は既定のままにする。
                mod.voicevoxPronunciation = (speechMod.object(forKey: "voicevoxPronunciation") as? String) ?? ""
                mod.voicevoxAccentType = (speechMod.object(forKey: "voicevoxAccentType") as? NSNumber)?.intValue ?? 0
                mod.voicevoxWordPriority = (speechMod.object(forKey: "voicevoxWordPriority") as? NSNumber)?.intValue ?? VoicevoxUserDictionaryEntry.defaultPriority
                mod.voicevoxWordType = (speechMod.object(forKey: "voicevoxWordType") as? NSNumber)?.intValue ?? VoicevoxUserDictionaryWordType.properNoun.rawValue
                realm.add(mod, update: .modified)
            }
        }
        ReloadVoicevoxUserDictionary()
    }
    
    static func RestoreSpeechWaitConfig_V_2_0_0(waitArray:NSArray, progressUpdate:@escaping(String)->Void) {
        for speechWaitDic in waitArray {
            guard let speechWait = speechWaitDic as? NSDictionary,
                let delayTimeInSec = speechWait.object(forKey: "delayTimeInSec") as? NSNumber,
                let targetText = speechWait.object(forKey: "targetText") as? String else { return }
            RealmUtil.RealmBlock { (realm) -> Void in
                let speechWaitConfig = RealmSpeechWaitConfig.SearchFromWith(realm: realm, targetText: targetText) ?? RealmSpeechWaitConfig()
                if speechWaitConfig.targetText != targetText {
                    speechWaitConfig.targetText = targetText
                }
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    speechWaitConfig.delayTimeInSec = delayTimeInSec.floatValue
                    if let createdDateString = speechWait.object(forKey: "createdDate") as? String,
                        let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                        speechWaitConfig.createdDate = createdDate
                    }
                    realm.add(speechWaitConfig, update: .modified)
                }
            }
        }
    }
    
    static func RestoreSpeakerSettings_V_2_0_0(speakerArray:NSArray, defaultSpeakerSettingID:String, progressUpdate:@escaping(String)->Void) {
        for speaker in speakerArray {
            guard let speaker = speaker as? NSDictionary,
                let name = speaker.object(forKey: "name") as? String,
                let type = speaker.object(forKey: "type") as? String,
                let voiceIdentifier = speaker.object(forKey: "voiceIdentifier") as? String,
                let locale = speaker.object(forKey: "locale") as? String else { continue }
            RealmUtil.RealmBlock { (realm) -> Void in
                let speakerSetting:RealmSpeakerSetting
                if name == defaultSpeakerSettingID {
                    guard let defaultSpeaker = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm) else { return }
                    speakerSetting = defaultSpeaker
                }else{
                    speakerSetting = RealmSpeakerSetting.SearchFromWith(realm:realm, name: name) ?? RealmSpeakerSetting()
                    if speakerSetting.name != name {
                        speakerSetting.name = name
                    }
                }
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    // Old backups keep their IDs. Missing displayName does not erase an existing label.
                    if let displayName = speaker.object(forKey:"displayName") as? String {speakerSetting.displayName=displayName}
                    if let fallback = speaker.object(forKey:"irodoriFallbackVoiceIdentifier") as? String {speakerSetting.irodoriFallbackVoiceIdentifier=fallback}
                    for key in SpeakerAIProfile.stringKeys {if let value=speaker.object(forKey:key) as? String, value.count<=1024 {speakerSetting.setValue(key == "aiGenderImpression" ? SpeakerGenderImpression.normalized(value):value,forKey:key)}}
                    if let value=speaker.object(forKey:"aiVoiceCandidate") as? Bool {speakerSetting.aiVoiceCandidate=value}

                    if let pitch = speaker.object(forKey: "pitch") as? NSNumber {
                        speakerSetting.pitch = pitch.floatValue
                    }
                    if let rate = speaker.object(forKey: "rate") as? NSNumber {
                        speakerSetting.rate = rate.floatValue
                    }
                    if let lmd = speaker.object(forKey: "lmd") as? NSNumber {
                        speakerSetting.lmd = lmd.floatValue
                    }
                    if let acc = speaker.object(forKey: "acc") as? NSNumber {
                        speakerSetting.acc = acc.floatValue
                    }
                    if let base = speaker.object(forKey: "base") as? NSNumber {
                        speakerSetting.base = base.int32Value
                    }
                    if let volume = speaker.object(forKey: "volume") as? NSNumber {
                        speakerSetting.volume = volume.floatValue
                    }
                    speakerSetting.type = type
                    speakerSetting.voiceIdentifier = voiceIdentifier
                    speakerSetting.locale = locale
                    if let createdDateString = speaker.object(forKey: "createdDate") as? String,
                        let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                        speakerSetting.createdDate = createdDate
                    }
                    realm.add(speakerSetting, update: .modified)
                }
            }
        }
    }
    static func RestoreSpeechSectionConfig_V_2_0_0(sectionConfigArray:NSArray, progressUpdate:@escaping(String)->Void, speakerIDMap:[String:String] = [:]){
        RealmUtil.Write { realm in
            if let oldSectionConfigs = RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm) {
                for c in oldSectionConfigs {
                    realm.delete(c)
                }
            }
            struct configTmp {
                var sectionConfigDic:NSDictionary
                var name:String
                var startText:String
                var endText:String
                var speakerID:String
            }
            var newConfigs:[configTmp] = []
            for sectionConfig in sectionConfigArray {
                guard
                    let sectionConfigDic = sectionConfig as? NSDictionary,
                    let name = sectionConfigDic.object(forKey: "name") as? String,
                    let startText = sectionConfigDic.object(forKey: "startText") as? String,
                    let endText = sectionConfigDic.object(forKey: "endText") as? String,
                    let speakerID = sectionConfigDic.object(forKey: "speakerID") as? String
                else { continue }
                newConfigs.append(configTmp(sectionConfigDic: sectionConfigDic, name: name, startText: startText, endText: endText, speakerID: speakerID))
            }
            if newConfigs.count <= 0 { return }
            for newConfig in newConfigs {
                let sectionConfig = RealmSpeechSectionConfig()
                sectionConfig.name = newConfig.name
                sectionConfig.startText = newConfig.startText
                sectionConfig.endText = newConfig.endText
                if let createdDateString = newConfig.sectionConfigDic.object(forKey: "createdDate") as? String,
                   let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                    sectionConfig.createdDate = createdDate
                }
                sectionConfig.speakerID = speakerIDMap[newConfig.speakerID] ?? newConfig.speakerID
                sectionConfig.targetNovelIDArray.removeAll()
                if let targetNovelIDArray = newConfig.sectionConfigDic.object(forKey: "targetNovelIDArray") as? NSArray {
                    for novel in targetNovelIDArray {
                        guard let novel = novel as? String else { continue }
                        sectionConfig.targetNovelIDArray.append(novel)
                    }
                }
                realm.add(sectionConfig, update: .modified)
            }
        }
    }
    static func RestoreDisplaySettings_V_2_0_0(displaySettingArray:NSArray,  defaultSpeakerSettingID:String, progressUpdate:@escaping(String)->Void) {
        for displaySettingObj in displaySettingArray {
            guard let displaySettingDic = displaySettingObj as? NSDictionary,
                let name = displaySettingDic.object(forKey: "name") as? String else { continue }
            RealmUtil.RealmBlock { (realm) -> Void in
                let setting:RealmDisplaySetting
                if name == defaultSpeakerSettingID {
                    guard let defaultSetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm) else { return }
                    setting = defaultSetting
                }else{
                    setting = RealmDisplaySetting.SearchFromWith(realm: realm, name: name) ?? RealmDisplaySetting()
                    if setting.name != name {
                        setting.name = name
                    }
                }
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    if let textSizeValue = displaySettingDic.object(forKey: "textSizeValue") as? NSNumber {
                        setting.textSizeValue = textSizeValue.floatValue
                    }
                    if let fontID = displaySettingDic.object(forKey: "fontID") as? String {
                        setting.fontID = fontID
                    }
                    if let viewTypeString = displaySettingDic.object(forKey: "viewType") as? String, let viewType = RealmDisplaySetting.ViewType(rawValue: viewTypeString) {
                        setting.viewType = viewType
                    }

                    if let createdDateString = displaySettingDic.object(forKey: "createdDate") as? String,
                        let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                        setting.createdDate = createdDate
                    }
                    if let lineSpacing = displaySettingDic.object(forKey: "lineSpacing") as? NSNumber {
                        setting.lineSpacing = lineSpacing.floatValue
                    }
                    setting.targetNovelIDArray.removeAll()
                    if let targetNovelIDArray = displaySettingDic.object(forKey: "targetNovelIDArray") as? NSArray  {
                        for novelID in targetNovelIDArray {
                            guard let novelID = novelID as? String else { continue }
                            setting.targetNovelIDArray.append(novelID)
                        }
                    }
                    realm.add(setting, update: .modified)
                }
            }
        }
    }
    static func RestoreNovelTag_V_2_0_0(novelTagArray:NSArray, progressUpdate:@escaping(String)->Void) {
        RealmUtil.Write { (realm) in
            for tagDic in novelTagArray {
                guard let tagDic = tagDic as? NSDictionary,
                    let name = tagDic.object(forKey: "name") as? String,
                    let type = tagDic.object(forKey: "type") as? String else { continue }
                let tag = RealmNovelTag.SearchWith(realm: realm, name: name, type: type) ?? RealmNovelTag.CreateNewTag(name: name, type: type)
                if let createdDateString = tagDic.object(forKey: "createdDate") as? String,
                    let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString){
                    tag.createdDate = createdDate
                }
                if let hint = tagDic.object(forKey: "hint") as? String {
                    tag.hint = hint
                }
                tag.targetNovelIDArray.removeAll()
                if let targetNovelIDArray = tagDic.object(forKey: "targetNovelIDArray") as? NSArray {
                    for novelID in targetNovelIDArray {
                        guard let novelID = novelID as? String else { continue }
                        tag.targetNovelIDArray.append(novelID)
                    }
                }
                realm.add(tag, update: .modified)
            }
        }
    }
    static func RestoreBookmark_V_2_0_0(bookmarkArray:NSArray, progressUpdate:@escaping(String)->Void) {
        RealmUtil.Write { (realm) in
            for bookmark in bookmarkArray {
                guard let bookmarkDic = bookmark as? NSDictionary, let id = bookmarkDic.object(forKey: "id") as? String, let createdDateString = bookmarkDic.object(forKey: "createdDate") as? String, let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString), let novelID = bookmarkDic.object(forKey: "novelID") as? String, let chapterNumber = (bookmarkDic.object(forKey: "chapterNumber") as? NSNumber)?.intValue, chapterNumber > 0, let location = (bookmarkDic.object(forKey: "location") as? NSNumber)?.intValue else { continue }
                let realmBookmark = RealmBookmark()
                realmBookmark.id = id
                realmBookmark.createdDate = createdDate
                realmBookmark.chapterNumber = chapterNumber
                realmBookmark.novelID = novelID
                realmBookmark.location = location
                realm.add(realmBookmark, update: .modified)
            }
        }
    }
    static func RestoreNovelImportSetting_V_2_0_0(novelImportSettingArray:NSArray, progressUpdate:@escaping(String)->Void) {
        RealmUtil.Write { (realm) in
            for dic in novelImportSettingArray {
                guard let dic = dic as? NSDictionary,
                    let scopeTypeRaw = (dic.object(forKey: "scopeType") as? NSNumber)?.intValue,
                    let scopeType = RealmNovelImportSetting.ScopeType(rawValue: scopeTypeRaw),
                    let siteInfoId = dic.object(forKey: "siteInfoId") as? String, !siteInfoId.isEmpty else { continue }
                let novelID = dic.object(forKey: "novelID") as? String ?? ""
                // novel スコープなのに novelID が無いものは識別子が作れないので捨てる。
                if scopeType == .novel && novelID.isEmpty { continue }
                let effectiveNovelID:String? = scopeType == .novel ? novelID : nil
                let setting = RealmNovelImportSetting.Create(scopeType: scopeType, siteInfoId: siteInfoId, novelID: effectiveNovelID)
                if let createdDateString = dic.object(forKey: "createdDate") as? String,
                    let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                    setting.createdDate = createdDate
                }
                if let targets = dic.object(forKey: "targets") as? NSArray {
                    for t in targets { if let t = t as? String { setting.targets.append(t) } }
                }
                if let seenTargets = dic.object(forKey: "seenTargets") as? NSArray {
                    for t in seenTargets { if let t = t as? String { setting.seenTargets.append(t) } }
                }
                realm.add(setting, update: .modified)
            }
        }
    }

    // Keep historical export spelling canonical. A present but invalid canonical
    // field must not silently defer to a conflicting alias.
    private static func backupSetting(_ dictionary: NSDictionary, canonical: String, alias: String) -> Any? {
        dictionary.object(forKey: canonical) ?? dictionary.object(forKey: alias)
    }
    private static func backupMenuFlag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, number.doubleValue == 0 || number.doubleValue == 1 else { return nil }
        return number.boolValue
    }
    private static func backupDisplayColor(_ value: Any?) -> UIColor? {
        guard let dictionary = value as? NSDictionary else { return nil }
        var components: [CGFloat] = []
        for key in ["red", "green", "blue", "alpha"] {
            guard let number = dictionary.object(forKey: key) as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                  (0...1).contains(number.doubleValue) else { return nil }
            components.append(CGFloat(number.doubleValue))
        }
        return UIColor(red: components[0], green: components[1], blue: components[2], alpha: components[3])
    }
    static func RestoreGlobalState_V_2_0_0(dic:NSDictionary, progressUpdate:@escaping(String)->Void) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            RealmUtil.WriteWith(realm: realm) { (realm) in
                if let maxSpeechTimeInSec = dic.object(forKey: "maxSpeechTimeInSec") as? NSNumber {
                    globalState.maxSpeechTimeInSec = maxSpeechTimeInSec.intValue
                }
                if let webImportBookmarkArray = dic.object(forKey: "webImportBookmarkArray") as? NSArray {
                    for bookmark in webImportBookmarkArray {
                        guard let bookmark = bookmark as? String, !globalState.webImportBookmarkArray.contains(bookmark) else { continue }
                        globalState.webImportBookmarkArray.append(bookmark)
                    }
                }
                if let readedPrivacyPolicy = dic.object(forKey: "readedPrivacyPolicy") as? String {
                    globalState.readedPrivacyPolicy = readedPrivacyPolicy
                }
                if let isOpenRecentNovelInStartTime = dic.object(forKey: "isOpenRecentNovelInStartTime") as? NSNumber {
                    globalState.isOpenRecentNovelInStartTime = isOpenRecentNovelInStartTime.boolValue
                }
                if let isDisallowsCellularAccess = dic.object(forKey: "isDisallowsCellularAccess") as? NSNumber {
                    globalState.IsDisallowsCellularAccess = isDisallowsCellularAccess.boolValue
                }
                if let isNeedConfirmDeleteBook = dic.object(forKey: "isNeedConfirmDeleteBook") as? NSNumber {
                    globalState.IsNeedConfirmDeleteBook = isNeedConfirmDeleteBook.boolValue
                }
                if let isLicenseReaded = dic.object(forKey: "isLicenseReaded") as? NSNumber {
                    globalState.isLicenseReaded = isLicenseReaded.boolValue
                }
                if let isDuckOthersEnabled = dic.object(forKey: "isDuckOthersEnabled") as? NSNumber {
                    globalState.isDuckOthersEnabled = isDuckOthersEnabled.boolValue
                }
                if let isMixWithOthersEnabled = dic.object(forKey: "isMixWithOthersEnabled") as? NSNumber {
                    globalState.isMixWithOthersEnabled = isMixWithOthersEnabled.boolValue
                }
                /* /// この設定はバックアップファイルからの読み込みを停止します
                if let isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled = dic.object(forKey: "isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled") as? NSNumber {
                    globalState.isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled = isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled.boolValue
                }
                */
                if let isPlaybackDurationEnabled = dic.object(forKey: "isPlaybackDurationEnabled") as? NSNumber {
                    globalState.isPlaybackDurationEnabled = isPlaybackDurationEnabled.boolValue
                }
                if let isShortSkipEnabled = dic.object(forKey: "isShortSkipEnabled") as? NSNumber {
                    globalState.isShortSkipEnabled = isShortSkipEnabled.boolValue
                }
                if let isReadingProgressDisplayEnabled = dic.object(forKey: "isReadingProgressDisplayEnabled") as? NSNumber {
                    globalState.isReadingProgressDisplayEnabled = isReadingProgressDisplayEnabled.boolValue
                }
                if let isForceSiteInfoReloadIsEnabled = dic.object(forKey: "isForceSiteInfoReloadIsEnabled") as? NSNumber {
                    RealmGlobalState.SetIsForceSiteInfoReloadIsEnabled(newValue: isForceSiteInfoReloadIsEnabled.boolValue)
                }
                if let value = backupMenuFlag(backupSetting(dic, canonical: "isMenuItemIsAddSpeechModSettingOnly", alias: "isMenuItemIsAddNovelSpeakerItemsOnly")) {
                    globalState.isMenuItemIsAddNovelSpeakerItemsOnly = value
                }
                if let isPageTurningSoundEnabled = dic.object(forKey: "isPageTurningSoundEnabled") as? NSNumber {
                    globalState.isPageTurningSoundEnabled = isPageTurningSoundEnabled.boolValue
                }
                if let m_BookSelfSortType = dic.object(forKey: "bookSelfSortType") as? NSNumber, let bookSelfSortType = NarouContentSortType(rawValue: Int(m_BookSelfSortType.intValue)) {
                    globalState.bookShelfSortType = bookSelfSortType
                }
                if let currentReadingNovelID = dic.object(forKey: "currentReadingNovelID") as? String {
                    globalState.currentReadingNovelID = currentReadingNovelID
                }
                if let readingDisplayColor = dic.object(forKey: "readingDisplayColor") as? NSDictionary {
                    if let color = backupDisplayColor(backupSetting(readingDisplayColor, canonical: "foreground", alias: "foregroundColor")) { globalState.foregroundColor = color }
                    if let color = backupDisplayColor(backupSetting(readingDisplayColor, canonical: "background", alias: "backgroundColor")) { globalState.backgroundColor = color }
                }
                if let currentWebSearchSite = dic.object(forKey: "currentWebSearchSite") as? String {
                    globalState.currentWebSearchSite = currentWebSearchSite
                }
                if let autoSplitStringList = dic.object(forKey: "autoSplitStringList") as? NSArray {
                    globalState.autoSplitStringList.removeAll()
                    for splitString in autoSplitStringList {
                        if let splitString = splitString as? String {
                            globalState.autoSplitStringList.append(splitString)
                        }
                    }
                }
                if let novelSpeakerSiteInfoURL = dic.object(forKey: "novelSpeakerSiteInfoURL") as? String {
                    StoryHtmlDecoder.shared.ClearSiteInfo()
                    globalState.novelSpeakerSiteInfoURL = novelSpeakerSiteInfoURL
                }
                if let autopagerizeSiteInfoURL = dic.object(forKey: "autopagerizeSiteInfoURL") as? String {
                    StoryHtmlDecoder.shared.ClearSiteInfo()
                    globalState.autopagerizeSiteInfoURL = autopagerizeSiteInfoURL
                }
                if let defaultSpeechModURL = dic.object(forKey: "defaultSpeechModURL") as? String {
                    globalState.defaultSpeechModURL = defaultSpeechModURL
                }
                if let searchInfoURL = dic.object(forKey: "searchInfoURL") as? String {
                    globalState.searchInfoURL = searchInfoURL
                }
                if let speechViewButtonSettingArrayData = dic.object(forKey: "speechViewButtonSettingArrayData") as? String, let data = Data(base64Encoded: speechViewButtonSettingArrayData) {
                    globalState.speechViewButtonSettingArrayData = data
                }
                if let cookieArrayData = dic.object(forKey: "cookieArrayData") as? String, let data = Data(base64Encoded: cookieArrayData) {
                    globalState.cookieArrayData = data
                }
                if let m_DisplayType = dic.object(forKey: "novelDisplayType") as? NSNumber, let displayType = NovelDisplayType(rawValue: m_DisplayType.intValue) {
                    globalState.novelDisplayType = displayType
                }
                if let bookshelfViewButtonSettingArrayData = dic.object(forKey: "bookshelfViewButtonSettingArrayData") as? String, let data = Data(base64Encoded: bookshelfViewButtonSettingArrayData) {
                    globalState.bookshelfViewButtonSettingArrayData = data
                }
                if let repeatSpeechType = dic.object(forKey: "repeatSpeechType") as? NSNumber {
                    globalState.repeatSpeechType = RepeatSpeechType(rawValue: repeatSpeechType.intValue) ?? RepeatSpeechType.NoRepeat
                }
                if let repeatSpeechLoopType = dic.object(forKey: "repeatSpeechLoopType") as? String {
                    globalState.repeatSpeechLoopType = RepeatSpeechLoopType(rawValue: repeatSpeechLoopType) ?? RepeatSpeechLoopType.normal
                }
                if let isAnnounceAtRepatSpeechTime = dic.value(forKey: "isAnnounceAtRepatSpeechTime") as? NSNumber {
                    globalState.isAnnounceAtRepatSpeechTime = isAnnounceAtRepatSpeechTime.boolValue
                }
                if let isOverrideRubyIsEnabled = dic.object(forKey: "isOverrideRubyIsEnabled") as?   NSNumber {
                    globalState.isOverrideRubyIsEnabled = isOverrideRubyIsEnabled.boolValue
                }
                if let notRubyCharactorStringArray = dic.object(forKey:  "notRubyCharactorStringArray") as? String {
                    globalState.notRubyCharactorStringArray = notRubyCharactorStringArray
                }
                if let isIgnoreURIStringSpeechEnabled = dic.object(forKey:   "isIgnoreURIStringSpeechEnabled") as? NSNumber {
                    globalState.isIgnoreURIStringSpeechEnabled = isIgnoreURIStringSpeechEnabled.boolValue
                }
                if let isEnableSwipeOnStoryView = dic.object(forKey:   "isEnableSwipeOnStoryView") as? NSNumber {
                    globalState.isEnableSwipeOnStoryView = isEnableSwipeOnStoryView.boolValue
                }
                if let isDisableNarouRuby = dic.object(forKey: "isDisableNarouRuby") as? NSNumber {
                    globalState.isDisableNarouRuby = isDisableNarouRuby.boolValue
                }
                if let isNeedDisableIdleTimerWhenSpeechTime = dic.object(forKey: "isNeedDisableIdleTimerWhenSpeechTime") as? NSNumber {
                    globalState.isNeedDisableIdleTimerWhenSpeechTime = isNeedDisableIdleTimerWhenSpeechTime.boolValue
                }
                if let isDynamicNovelDownloadThrottleEnabled = dic.object(forKey: "isDynamicNovelDownloadThrottleEnabled") as? NSNumber {
                    globalState.isDynamicNovelDownloadThrottleEnabled = isDynamicNovelDownloadThrottleEnabled.boolValue
                }
                if let baseMaxConcurrentNovelDownloadCount = dic.object(forKey: "baseMaxConcurrentNovelDownloadCount") as? NSNumber {
                    globalState.baseMaxConcurrentNovelDownloadCount = min(10, max(1, baseMaxConcurrentNovelDownloadCount.intValue))
                }
                // キーが無いバックアップ(この設定が存在しなかった頃の物)では、
                // 現在の設定を初期値で潰さないように何もしない。
                if let scrollFollowSuspendSecond = dic.object(forKey: "scrollFollowSuspendSecond") as? NSNumber {
                    globalState.scrollFollowSuspendSecond = min(RealmGlobalState.scrollFollowSuspendSecondMax, max(0, scrollFollowSuspendSecond.intValue))
                }
                if let speechViewBottomButtonSettingArrayData = dic.object(forKey: "speechViewBottomButtonSettingArrayData") as? String, let data = Data(base64Encoded: speechViewBottomButtonSettingArrayData) {
                    globalState.speechViewBottomButtonSettingArrayData = data
                }
                if let isSpeechViewBottomButtonOverlapsChapterBar = dic.object(forKey: "isSpeechViewBottomButtonOverlapsChapterBar") as? NSNumber {
                    globalState.isSpeechViewBottomButtonOverlapsChapterBar = isSpeechViewBottomButtonOverlapsChapterBar.boolValue
                }
                if let isDeleteBlockOnBookshelfTreeView = dic.object(forKey: "isDeleteBlockOnBookshelfTreeView") as? NSNumber {
                    globalState.isDeleteBlockOnBookshelfTreeView = isDeleteBlockOnBookshelfTreeView.boolValue
                }
                if let supportRotationMask = dic.object(forKey: "supportRotationMask") as? NSNumber {
                    if supportRotationMask.uintValue == UIInterfaceOrientationMask.all.rawValue {
                        NovelSpeakerUtility.supportRotationMask = .all
                    }else{
                        NovelSpeakerUtility.supportRotationMask = .portrait
                    }
                }
                if let novelLikeOrder = dic.object(forKey: "novelLikeOrder") as? NSArray {
                    globalState.novelLikeOrder.removeAll()
                    for novelID in novelLikeOrder {
                        if let novelID = novelID as? String {
                            globalState.novelLikeOrder.append(novelID)
                        }
                    }
                }
                if let menuItemsNotRemoved = dic.object(forKey: "menuItemsNotRemoved") as? NSArray {
                    globalState.menuItemsNotRemoved.removeAll()
                    for target in menuItemsNotRemoved {
                        if let target = target as? String {
                            globalState.menuItemsNotRemoved.append(target)
                        }
                    }
                }
                if let likeButtonDialogTypeNumber = dic.object(forKey: "likeButtonDialogType") as? NSNumber, let likeButtonDialogType = LikeButtonDialogType(rawValue: likeButtonDialogTypeNumber.intValue) {
                    globalState.likeButtonDialogType = likeButtonDialogType.rawValue
                }
                if let preferredSiteInfoURLList = dic.object(forKey: "preferredSiteInfoURLList") as? NSArray {
                    StoryHtmlDecoder.shared.ClearSiteInfo()
                    globalState.preferredSiteInfoURLList.removeAll()
                    for target in preferredSiteInfoURLList {
                        if let target = target as? String {
                            globalState.preferredSiteInfoURLList.append(target)
                        }
                    }
                }
                realm.add(globalState, update: .modified)
            }
        }
        NovelDownloadQueue.shared.ReloadThrottleSettings()
    }
    
    static func RestoreNovel_V_2_0_0(bookshelf:NSArray, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?, speakerIDMap:[String:String] = [:]) {
        NovelDownloadQueue.shared.downloadStop()
        defer { NovelDownloadQueue.shared.downloadStart() }
        let novelArrayCount = bookshelf.count
        var novelCount = 0
        for novelDic in bookshelf {
            novelCount += 1
            let progressString = NSLocalizedString("NovelSpeakerUtility_RestoreingNovelData", comment: "工程 3/3\n小説を抽出中") + " (\(novelCount)/\(novelArrayCount))"
            progressUpdate(progressString)
            guard let novelDic = novelDic as? NSDictionary,
                let novelID = novelDic.object(forKey: "novelID") as? String,
                let type = novelDic.object(forKey: "type") as? NSNumber else { continue }
            RealmUtil.Write { (realm) in
                let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) ?? RealmNovel()
                if novel.novelID != novelID {
                    novel.novelID = novelID
                }
                novel.type = NovelType(rawValue: type.intValue) ?? NovelType.UserCreated
                if let writer = novelDic.object(forKey: "writer") as? String {
                    novel.writer = NormalizeNFC(writer)
                }
                if let title = novelDic.object(forKey: "title") as? String {
                    novel.title = NormalizeNFC(title)
                }
                if let url = novelDic.object(forKey: "url") as? String {
                    novel.url = url
                }
                if let createdDateString = novelDic.object(forKey: "createdDate") as? String, let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                    novel.createdDate = createdDate
                }
                if let isNeedSpeechAfterDelete = novelDic.object(forKey: "isNeedSpeechAfterDelete") as? NSNumber {
                    novel.isNeedSpeechAfterDelete = isNeedSpeechAfterDelete.boolValue
                }
                if let defaultSpeakerID = novelDic.object(forKey: "defaultSpeakerID") as? String {
                    novel.defaultSpeakerID = speakerIDMap[defaultSpeakerID] ?? defaultSpeakerID
                }
                if let raw = novelDic.object(forKey: "dialogueDetectionRule") as? String, raw.utf8.count <= 256 {
                    novel.dialogueDetectionRuleRaw = raw
                }
                if let isNotNeedUpdateCheck = novelDic.object(forKey: "isNotNeedUpdateCheck") as? Bool {
                    novel.isNotNeedUpdateCheck = isNotNeedUpdateCheck
                }
                if let lastChapterStoryID = novelDic.object(forKey: "lastChapterStoryID") as? String {
                    novel.m_lastChapterStoryID = lastChapterStoryID
                }
                if let lastDownloadDateString = novelDic.object(forKey: "lastDownloadDate") as? String, let lastDownloadDate = NiftyUtility.ISO8601String2Date(iso8601String: lastDownloadDateString) {
                    novel.lastDownloadDate = lastDownloadDate
                }
                if let readingChapterStoryID = novelDic.object(forKey: "readingChapterStoryID") as? String {
                    novel.m_readingChapterStoryID = readingChapterStoryID
                }
                if let lastReadDateString = novelDic.object(forKey: "lastReadDate") as? String, let lastReadDate = NiftyUtility.ISO8601String2Date(iso8601String: lastReadDateString) {
                    novel.lastReadDate = lastReadDate
                }
                if let downloadDateArray = novelDic.object(forKey: "downloadDateArray") as? NSArray {
                    novel.downloadDateArray.removeAll()
                    for downloadDateStringObj in downloadDateArray {
                        if let downloadDateString = downloadDateStringObj as? String, let downloadDate = NiftyUtility.ISO8601String2Date(iso8601String: downloadDateString) {
                            novel.AppendDownloadDate(realm: realm, date: downloadDate)
                        }
                    }
                }
                if let readingChapterReadingPoint = novelDic.object(forKey: "readingChapterReadingPoint") as? NSNumber {
                    novel.m_readingChapterReadingPoint = readingChapterReadingPoint.intValue
                }
                if let readingChapterContentCount = novelDic.object(forKey: "readingChapterContentCount") as? NSNumber {
                    novel.m_readingChapterContentCount = readingChapterContentCount.intValue
                }
                var hasInvalidData = false
                if let storys = novelDic.object(forKey: "storys") as? NSArray {
                    RealmUtil.Write { (realm) in
                        var storyArray:[Story] = []
                        var index = 0
                        for storyDic in storys {
                            index += 1
                            //progressUpdate(progressString + " (\(index)/\(max))")
                            guard let storyDic = storyDic as? NSDictionary,
                                let chapterNumber = storyDic.object(forKey: "chapterNumber") as? NSNumber else { continue }
                            let data:Data
                            if let contentZipedString = storyDic.object(forKey: "contentZiped") as? String, let contentZiped = Data(base64Encoded: contentZipedString) {
                                data = contentZiped
                            }else{
                                guard let contentDirectoryString = novelDic.object(forKey: "contentDirectory") as? String,
                                    let extractedDirectory = extractedDirectory else {
                                    hasInvalidData = true
                                    continue
                                }
                                let contentDirectory = extractedDirectory.appendingPathComponent(contentDirectoryString, isDirectory: true)
                                let contentFilePath = contentDirectory.appendingPathComponent("\(chapterNumber.intValue)")
                                guard let contentData = try? Data(contentsOf: contentFilePath) else {
                                    hasInvalidData = true
                                    continue
                                }
                                data = contentData
                            }
                            guard let content = NiftyUtility.stringDecompress(data: data) else { continue }
                            var story = Story()
                            story.novelID = novelID
                            story.chapterNumber = chapterNumber.intValue
                            story.content = content.replacingOccurrences(of: "\u{00}", with: "")
                            if let url = storyDic.object(forKey: "url") as? String {
                                story.url = url
                            }
                            if let subtitle = storyDic.object(forKey: "subtitle") as? String {
                                story.subtitle = subtitle
                            }
                            if let downloadDateString = storyDic.object(forKey: "downloadDate") as? String, let downloadDate = NiftyUtility.ISO8601String2Date(iso8601String: downloadDateString) {
                                story.downloadDate = downloadDate
                            }
                            storyArray.append(story)
                            if storyArray.count >= RealmStoryBulk.bulkCount {
                                RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                                storyArray.removeAll()
                            }
                        }
                        if storyArray.count > 0 {
                            RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                            storyArray.removeAll()
                        }
                    }
                }
                // 既に登録されているChapterNumberの方が大きい場合は m_lastChapterNumber をそちらの値で上書きしておきます。
                if let lastChapterNumber = RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: novelID).flatMap({$0}).sorted().last {
                    if RealmStoryBulk.StoryIDToChapterNumber(storyID: novel.m_lastChapterStoryID) < lastChapterNumber {
                        novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: lastChapterNumber)
                    }
                }
                if hasInvalidData {
                    NovelDownloadQueue.shared.addQueue(novelID: novelID)
                }
                realm.add(novel, update: .modified)
            }
        }
    }
    
    static func RestoreNovel_V_2_1_0(bookshelf:NSArray, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?, speakerIDMap:[String:String] = [:]) {
        NovelDownloadQueue.shared.downloadStop()
        defer { NovelDownloadQueue.shared.downloadStart() }
        let novelArrayCount = bookshelf.count
        var novelCount = 0
        for novelDic in bookshelf {
            novelCount += 1
            let progressString = NSLocalizedString("NovelSpeakerUtility_RestoreingNovelData", comment: "工程 3/3\n小説を抽出中") + " (\(novelCount)/\(novelArrayCount))"
            progressUpdate(progressString)
            guard let novelDic = novelDic as? NSDictionary,
                let novelID = novelDic.object(forKey: "novelID") as? String,
                let type = novelDic.object(forKey: "type") as? NSNumber else { continue }
            RealmUtil.Write { (realm) in
                let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) ?? RealmNovel()
                if novel.novelID != novelID {
                    novel.novelID = novelID
                }
                novel.type = NovelType(rawValue: type.intValue) ?? NovelType.UserCreated
                if let writer = novelDic.object(forKey: "writer") as? String {
                    novel.writer = NormalizeNFC(writer)
                }
                if let title = novelDic.object(forKey: "title") as? String {
                    novel.title = NormalizeNFC(title)
                }
                if let url = novelDic.object(forKey: "url") as? String {
                    novel.url = url
                }
                if let createdDateString = novelDic.object(forKey: "createdDate") as? String, let createdDate = NiftyUtility.ISO8601String2Date(iso8601String: createdDateString) {
                    novel.createdDate = createdDate
                }
                if let isNeedSpeechAfterDelete = novelDic.object(forKey: "isNeedSpeechAfterDelete") as? NSNumber {
                    novel.isNeedSpeechAfterDelete = isNeedSpeechAfterDelete.boolValue
                }
                if let defaultSpeakerID = novelDic.object(forKey: "defaultSpeakerID") as? String {
                    novel.defaultSpeakerID = speakerIDMap[defaultSpeakerID] ?? defaultSpeakerID
                }
                if let raw = novelDic.object(forKey: "dialogueDetectionRule") as? String, raw.utf8.count <= 256 {
                    novel.dialogueDetectionRuleRaw = raw
                }
                if let isNotNeedUpdateCheck = novelDic.object(forKey: "isNotNeedUpdateCheck") as? Bool {
                    novel.isNotNeedUpdateCheck = isNotNeedUpdateCheck
                }
                if let lastChapterStoryID = novelDic.object(forKey: "lastChapterStoryID") as? String {
                    novel.m_lastChapterStoryID = lastChapterStoryID
                }
                if let lastDownloadDateString = novelDic.object(forKey: "lastDownloadDate") as? String, let lastDownloadDate = NiftyUtility.ISO8601String2Date(iso8601String: lastDownloadDateString) {
                    novel.lastDownloadDate = lastDownloadDate
                }
                if let readingChapterStoryID = novelDic.object(forKey: "readingChapterStoryID") as? String {
                    novel.m_readingChapterStoryID = readingChapterStoryID
                }
                if let lastReadDateString = novelDic.object(forKey: "lastReadDate") as? String, let lastReadDate = NiftyUtility.ISO8601String2Date(iso8601String: lastReadDateString) {
                    novel.lastReadDate = lastReadDate
                }
                if let downloadDateArray = novelDic.object(forKey: "downloadDateArray") as? NSArray {
                    novel.downloadDateArray.removeAll()
                    for downloadDateStringObj in downloadDateArray {
                        if let downloadDateString = downloadDateStringObj as? String, let downloadDate = NiftyUtility.ISO8601String2Date(iso8601String: downloadDateString) {
                            novel.AppendDownloadDate(realm: realm, date: downloadDate)
                        }
                    }
                }
                if let readingChapterReadingPoint = novelDic.object(forKey: "readingChapterReadingPoint") as? NSNumber {
                    novel.m_readingChapterReadingPoint = readingChapterReadingPoint.intValue
                }
                if let readingChapterContentCount = novelDic.object(forKey: "readingChapterContentCount") as? NSNumber {
                    novel.m_readingChapterContentCount = readingChapterContentCount.intValue
                }
                var hasInvalidData = false
                if let storys = novelDic.object(forKey: "storys") as? NSArray {
                    RealmUtil.Write { (realm) in
                        for storyDic in storys {
                            guard let storyDic = storyDic as? NSDictionary,
                                  let id = storyDic.object(forKey: "id") as? String,
                                  let chapterNumber = storyDic.object(forKey: "chapterNumber") as? NSNumber,
                                  let contentDirectoryString = novelDic.object(forKey: "contentDirectory") as? String,
                                  let extractedDirectory = extractedDirectory
                            else { continue }
                            let contentDirectory = extractedDirectory.appendingPathComponent(contentDirectoryString, isDirectory: true)
                            let contentFilePath = contentDirectory.appendingPathComponent("\(chapterNumber.intValue)")
                            guard let storyListAssetBinary = try? Data(contentsOf: contentFilePath) else {
                                hasInvalidData = true
                                continue
                            }
                            if let storyArray = RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData: storyListAssetBinary) {
                                RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                            }
                        }
                    }
                }
                // 既に登録されているChapterNumberの方が大きい場合は m_lastChapterNumber をそちらの値で上書きしておきます。
                if let lastChapterNumber = RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: novelID).flatMap({$0}).sorted().last {
                    if RealmStoryBulk.StoryIDToChapterNumber(storyID: novel.m_lastChapterStoryID) < lastChapterNumber {
                        novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: lastChapterNumber)
                    }
                }
                if hasInvalidData {
                    NovelDownloadQueue.shared.addQueue(novelID: novelID)
                }
                realm.add(novel, update: .modified)
            }
        }
    }

    static func backupSpeakerIDMap(_ dictionary:NSDictionary) -> [String:String] {
        guard let saved=(dictionary["misc_settings"] as? NSDictionary)?["defaultSpeakerID"] as? String else {return [:]}
        return RealmUtil.RealmBlock {realm in
            guard let current=RealmGlobalState.GetInstanceWith(realm:realm)?.defaultSpeakerWith(realm:realm)?.name else {return [:]}
            return [saved:current]
        }
    }
    static func ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?, voiceWarnings: ((IrodoriVoiceAssetStore.BackupResult) -> Void)? = nil) -> Bool {
        guard verifyLegacyBackupRestore(toplevelDictionary, legacy: false,progress: progressUpdate) else { return false }
        let restoredSpeakerIDs=backupSpeakerIDMap(toplevelDictionary)
        do {
            let result = try RealmUtil.RealmBlock { realm in
                try IrodoriVoiceAssetStore.shared.restoreBackup(realm: realm, dictionary: toplevelDictionary, directory: extractedDirectory)
            }
            voiceWarnings?(result)
        } catch {
            let code = (error as? IrodoriAssetFailure)?.code == "immutable" ? "immutable" : "archive_invalid"
            voiceWarnings?(.init(warnings: [.init(assetID: "", code: code)], restoredCount: 0))
            return false
        }
        if let word_replacement_dictionary = toplevelDictionary.object(forKey: "word_replacement_dictionary") as? NSDictionary {
            RestoreSpeechMod_V_2_0_0(dic: word_replacement_dictionary, progressUpdate: progressUpdate)
        }
        if let speech_wait_config = toplevelDictionary.object(forKey: "speech_wait_config") as? NSArray {
            RestoreSpeechWaitConfig_V_2_0_0(waitArray: speech_wait_config, progressUpdate: progressUpdate)
        }
        if let speech_section_config = toplevelDictionary.object(forKey: "speech_section_config") as? NSArray {
            RestoreSpeechSectionConfig_V_2_0_0(sectionConfigArray:speech_section_config, progressUpdate: progressUpdate,speakerIDMap:restoredSpeakerIDs)
        }
        if let novel_tag = toplevelDictionary.object(forKey: "novel_tag") as? NSArray {
            RestoreNovelTag_V_2_0_0(novelTagArray: novel_tag, progressUpdate: progressUpdate)
        }
        if let bookmarks = toplevelDictionary.object(forKey: "bookmark") as? NSArray {
            RestoreBookmark_V_2_0_0(bookmarkArray: bookmarks, progressUpdate: progressUpdate)
        }
        if let novel_import_setting = toplevelDictionary.object(forKey: "novel_import_setting") as? NSArray {
            RestoreNovelImportSetting_V_2_0_0(novelImportSettingArray: novel_import_setting, progressUpdate: progressUpdate)
        }
        // misc_settings には defaultDisplaySettingID,defaultSpeakerID が入っているので
        // 先に取り出しておかないと良くないことがおきます(´・ω・`)
        if let globalStateDic = toplevelDictionary.object(forKey: "misc_settings") as? NSDictionary {
            if let defaultSpeakerID = globalStateDic.object(forKey: "defaultSpeakerID") as? String, let speaker_setting = toplevelDictionary.object(forKey: "speaker_setting") as? NSArray {
                RestoreSpeakerSettings_V_2_0_0(speakerArray:speaker_setting, defaultSpeakerSettingID:defaultSpeakerID, progressUpdate: progressUpdate)
            }
            if let defaultDisplaySettingID = globalStateDic.object(forKey: "defaultDisplaySettingID") as? String, let display_setting = toplevelDictionary.object(forKey: "display_setting") as? NSArray {
                RestoreDisplaySettings_V_2_0_0(displaySettingArray:display_setting, defaultSpeakerSettingID:defaultDisplaySettingID, progressUpdate: progressUpdate)
            }
            
            RestoreGlobalState_V_2_0_0(dic:globalStateDic, progressUpdate: progressUpdate)
        }
        if let bookshelf = toplevelDictionary.object(forKey: "bookshelf") as? NSArray {
            RestoreNovel_V_2_0_0(bookshelf:bookshelf, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory,speakerIDMap:restoredSpeakerIDs)
        }
        if let data = toplevelDictionary.object(forKey: "manual_dialogue") as? [String:Any] {
            var restoreFailure: Error?
            RealmUtil.Write { realm in
                do { try ManualDialogueStore.restore(realm: realm, data: data, speakerIDMap: restoredSpeakerIDs) }
                catch { restoreFailure = error }
            }
            if let restoreFailure { progressUpdate(restoreFailure.localizedDescription); return false }
        }
        return true
    }

    static func ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary:NSDictionary, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?, voiceWarnings: ((IrodoriVoiceAssetStore.BackupResult) -> Void)? = nil, portraitStore:ManualDialogueUserImageStore = .shared) -> Bool {
        guard verifyLegacyBackupRestore(toplevelDictionary, legacy: false,progress: progressUpdate) else { return false }
        let restoredCrops:[ManualDialoguePortraitBackup.Entry]
        do {
            let value=toplevelDictionary[ManualDialoguePortraitBackup.key]
            if let dialogue=toplevelDictionary["manual_dialogue"] as? [String:Any] {
                try ManualDialoguePeopleCompletion.validateBackup(dialogue["peopleCompletion"])
            }
            restoredCrops=try ManualDialoguePortraitBackup.preflight(value,directory:extractedDirectory)
        } catch {progressUpdate(error.localizedDescription);return false}
        let restoredSpeakerIDs=backupSpeakerIDMap(toplevelDictionary)
        do {
            let result = try RealmUtil.RealmBlock { realm in
                try IrodoriVoiceAssetStore.shared.restoreBackup(realm: realm, dictionary: toplevelDictionary, directory: extractedDirectory)
            }
            voiceWarnings?(result)
        } catch {
            let code = (error as? IrodoriAssetFailure)?.code == "immutable" ? "immutable" : "archive_invalid"
            voiceWarnings?(.init(warnings: [.init(assetID: "", code: code)], restoredCount: 0))
            return false
        }
        if let word_replacement_dictionary = toplevelDictionary.object(forKey: "word_replacement_dictionary") as? NSDictionary {
            RestoreSpeechMod_V_2_0_0(dic: word_replacement_dictionary, progressUpdate: progressUpdate)
        }
        if let speech_wait_config = toplevelDictionary.object(forKey: "speech_wait_config") as? NSArray {
            RestoreSpeechWaitConfig_V_2_0_0(waitArray: speech_wait_config, progressUpdate: progressUpdate)
        }
        if let speech_section_config = toplevelDictionary.object(forKey: "speech_section_config") as? NSArray {
            RestoreSpeechSectionConfig_V_2_0_0(sectionConfigArray:speech_section_config, progressUpdate: progressUpdate,speakerIDMap:restoredSpeakerIDs)
        }
        if let novel_tag = toplevelDictionary.object(forKey: "novel_tag") as? NSArray {
            RestoreNovelTag_V_2_0_0(novelTagArray: novel_tag, progressUpdate: progressUpdate)
        }
        if let bookmarks = toplevelDictionary.object(forKey: "bookmark") as? NSArray {
            RestoreBookmark_V_2_0_0(bookmarkArray: bookmarks, progressUpdate: progressUpdate)
        }
        if let novel_import_setting = toplevelDictionary.object(forKey: "novel_import_setting") as? NSArray {
            RestoreNovelImportSetting_V_2_0_0(novelImportSettingArray: novel_import_setting, progressUpdate: progressUpdate)
        }
        // misc_settings には defaultDisplaySettingID,defaultSpeakerID が入っているので
        // 先に取り出しておかないと良くないことがおきます(´・ω・`)
        if let globalStateDic = toplevelDictionary.object(forKey: "misc_settings") as? NSDictionary {
            if let defaultSpeakerID = globalStateDic.object(forKey: "defaultSpeakerID") as? String, let speaker_setting = toplevelDictionary.object(forKey: "speaker_setting") as? NSArray {
                RestoreSpeakerSettings_V_2_0_0(speakerArray:speaker_setting, defaultSpeakerSettingID:defaultSpeakerID, progressUpdate: progressUpdate)
            }
            if let defaultDisplaySettingID = globalStateDic.object(forKey: "defaultDisplaySettingID") as? String, let display_setting = toplevelDictionary.object(forKey: "display_setting") as? NSArray {
                RestoreDisplaySettings_V_2_0_0(displaySettingArray:display_setting, defaultSpeakerSettingID:defaultDisplaySettingID, progressUpdate: progressUpdate)
            }
            
            RestoreGlobalState_V_2_0_0(dic:globalStateDic, progressUpdate: progressUpdate)
        }
        if let bookshelf = toplevelDictionary.object(forKey: "bookshelf") as? NSArray {
            RestoreNovel_V_2_1_0(bookshelf:bookshelf, progressUpdate:progressUpdate, extractedDirectory:extractedDirectory,speakerIDMap:restoredSpeakerIDs)
        }
        let cropRemaps:[UUID:UUID]
        do {cropRemaps=try ManualDialoguePortraitBackup.install(restoredCrops,store:portraitStore)}
        catch {progressUpdate(error.localizedDescription);return false}
        if let data = toplevelDictionary.object(forKey: "manual_dialogue") as? [String:Any] {
            var restoreFailure: Error?
            RealmUtil.Write { realm in
                do { try ManualDialogueStore.restore(realm: realm, data: data, speakerIDMap: restoredSpeakerIDs,restoredCropIDs:cropRemaps) }
                catch { restoreFailure = error }
            }
            if let restoreFailure { progressUpdate(restoreFailure.localizedDescription); return false }
        }
        return true
    }

    // MARK: バックアップファイルからの書き戻し
    @discardableResult
    static func ProcessNovelSpeakerBackupFile_JSONType(url:URL, progressUpdate:@escaping(String)->Void, extractedDirectory:URL?, voiceWarnings: ((IrodoriVoiceAssetStore.BackupResult) -> Void)? = nil, portraitStore:ManualDialogueUserImageStore = .shared) -> Bool {
        progressUpdate(NSLocalizedString("NovelSpeakerUtility_RestoreingJSONType", comment: "バックアップファイルから設定を読み込んでいます。"))
        guard let data = try? Data(contentsOf: url), let jsonObj = try? JSONSerialization.jsonObject(with: data, options: .allowFragments) as? NSDictionary, let dataVersion = jsonObj["data_version"] as? String else { return false }
        if dataVersion == "1.0.0" {
            return ProcessNovelSpeakerBackupJSONData_V_1_0_0(toplevelDictionary: jsonObj, progressUpdate: progressUpdate, extractedDirectory: extractedDirectory)
        }else if dataVersion == "1.1.0" {
            return ProcessNovelSpeakerBackupJSONData_V_1_1_0(toplevelDictionary: jsonObj, progressUpdate: progressUpdate, extractedDirectory: extractedDirectory)
        }else if dataVersion == "2.0.0" {
            return ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary: jsonObj, progressUpdate: progressUpdate, extractedDirectory: extractedDirectory, voiceWarnings: voiceWarnings)
        }else if dataVersion == "2.1.0" {
            return ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary: jsonObj, progressUpdate: progressUpdate, extractedDirectory: extractedDirectory, voiceWarnings: voiceWarnings, portraitStore:portraitStore)
        }else{
            return false
        }
    }
    @discardableResult
    static func ProcessNovelSpeakerBackupFile_ZIPType(url:URL, progressUpdate:@escaping (String)->Void, voiceWarnings: ((IrodoriVoiceAssetStore.BackupResult) -> Void)? = nil, portraitStore:ManualDialogueUserImageStore = .shared) -> Bool {
        guard KotoCheckPortraitCropMembers(url.path) else{return false}
        let temporaryDirectoryName = backupDirectoryName
        if let temporaryDirectory = NiftyUtility.CreateTemporaryDirectory(directoryName: temporaryDirectoryName) {
            do {
                try FileManager.default.removeItem(at: temporaryDirectory)
            }catch{
                // nothing to do.
            }
        }
        guard let temporaryDirectory = NiftyUtility.CreateTemporaryDirectory(directoryName: temporaryDirectoryName) else { return false }
        let unzipResult = SSZipArchive.unzipFile(atPath: url.path, toDestination: temporaryDirectory.path, overwrite: true, password: nil) { (fileName, fileInfo, progressCurrent, progressAllCount) in
            var progressFloat = Float(progressCurrent) / Float(progressAllCount)
            if progressFloat.isInfinite || progressFloat.isNaN {
                progressFloat = 1.0
            }
            let warningMessage:String
            if progressAllCount >= 65535 {
                warningMessage = NSLocalizedString("NovelSpeakerBackup_ProgressExtractingZip_WarningInvalidPercentage", comment: "\n展開中のバックアップファイル中のファイル数が多いため、進捗(%表示)が不正な値を指すことがあります")
            }else{
                warningMessage = ""
            }
            progressUpdate(NSLocalizedString("NovelSpeakerUtility_UnzipProgress", comment: "バックアップファイルを解凍しています") + " (\(Int(progressFloat * 100))%)\(warningMessage)")
        } completionHandler: { (text, result, err) in
            // nothing to do.
        }
        defer {
            do {
                try FileManager.default.removeItem(at: temporaryDirectory)
            }catch{
                // nothing to do
            }
        }
        if unzipResult == false { return false }
        return ProcessNovelSpeakerBackupFile_JSONType(url: temporaryDirectory.appendingPathComponent("backup_data.json"), progressUpdate: progressUpdate, extractedDirectory: temporaryDirectory, voiceWarnings: voiceWarnings, portraitStore:portraitStore)
    }

    /// Keep the file-provider lease alive while the user decides and until the
    /// asynchronous reader finishes. A picker copy or local URL needs no lease.
    private final class BackupInput {
        let url:URL
        private let scoped:Bool
        init(_ url:URL) {self.url=url;scoped=url.startAccessingSecurityScopedResource()}
        deinit {if scoped {url.stopAccessingSecurityScopedResource()}}
    }

    @discardableResult
    static func ProcessNovelSpeakerBackupFile(url:URL, alreadyConfirmed:Bool=false) -> Bool {
        guard let kind=BackupFileKind(url:url) else{return false}
        let input=BackupInput(url)
        DispatchQueue.main.async {
            guard let presenter=NiftyUtility.GetToplevelViewController(controller:nil) else{return}
            if alreadyConfirmed {restoreBackupFile(input,kind:kind,on:presenter);return}
            let alert=UIAlertController(
                title:NSLocalizedString("BackupRestore_ConfirmTitle",value:"Restore from backup?",comment:""),
                message:String(format:NSLocalizedString("BackupRestore_ConfirmFile",value:"Restore from “%@”? Data in the app may change.",comment:""),url.lastPathComponent),
                preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:""),style:.cancel){_ in
                withExtendedLifetime(input) {}
            })
            alert.addAction(UIAlertAction(title:NSLocalizedString("BackupRestore_ConfirmAction",value:"Restore",comment:""),style:.default){[weak alert,weak presenter] _ in
                DispatchQueue.main.async {
                    let begin={
                        guard let presenter,presenter.viewIfLoaded?.window != nil else{return}
                        restoreBackupFile(input,kind:kind,on:presenter)
                    }
                    if let alert,alert.presentingViewController != nil {
                        if let transition=alert.transitionCoordinator,
                           transition.animate(alongsideTransition:nil,completion:{_ in begin()}) {return}
                        alert.dismiss(animated:false,completion:begin)
                    } else {begin()}
                }
            })
            presenter.present(alert,animated:true)
        }
        return true
    }

    private static func restoreBackupFile(_ input:BackupInput,kind:BackupFileKind,on viewController:UIViewController) {
        var builder = NiftyUtility.EasyDialogBuilder(viewController)
        let titleTag = 100
        let messageTag = 101
        builder = builder.label(text: NSLocalizedString("NovelSpeakerUtility_RestoreBackupTitle", comment: "バックアップデータを読み込んでいます"), textAlignment: .center, tag: titleTag)
        builder = builder.label(text: NSLocalizedString("NovelSpeakerUtility_RestoreBackupMessage", comment: "-"), textAlignment: .center, tag: messageTag)
        let dialog = builder.build()
        DispatchQueue.main.async {
            dialog.show {
                var prevMessageLabelText = ""
                var displayMessageDate = Date(timeIntervalSinceNow: -1.0)
                func applyProgress(text:String) {
                    if prevMessageLabelText == text || displayMessageDate > Date() { return }
                    DispatchQueue.main.async {
                        guard let messageLabel = dialog.view.viewWithTag(messageTag) as? UILabel else { return }
                        messageLabel.text = text
                        prevMessageLabelText = text
                        displayMessageDate = Date(timeIntervalSinceNow: 0.5)
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    var voiceResult = IrodoriVoiceAssetStore.BackupResult.empty
                    defer {
                        let finalVoiceResult = voiceResult
                        DispatchQueue.main.async {
                            dialog.dismiss(animated: false) {
                                if !finalVoiceResult.warnings.isEmpty {
                                    let alert = UIAlertController(title: NSLocalizedString("IrodoriL10n_Voice_asset_restoration_results", value: "Voice asset restoration results", comment: "Irodori and AI interface"), message: finalVoiceResult.message, preferredStyle: .alert)
                                    alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: "Irodori and AI interface"), style: .default))
                                    viewController.present(alert, animated: true)
                                }
                            }
                        }
                        NovelSpeakerNotificationTool.AnnounceGlobalStateChanged()
                    }
                    defer {withExtendedLifetime(input) {}}
                    if kind == .archive {
                        ProcessNovelSpeakerBackupFile_ZIPType(url: input.url, progressUpdate: applyProgress(text:), voiceWarnings: { voiceResult = $0 })
                        return
                    }else{
                        ProcessNovelSpeakerBackupFile_JSONType(url: input.url, progressUpdate: applyProgress(text:), extractedDirectory: nil, voiceWarnings: { voiceResult = $0 })
                    }
                }
            }
        }
    }
    #endif

    // MARK: バックアップデータ生成
    #if !os(watchOS)
    fileprivate static func CreateBackupDataDictionary_Story(novelID:String, contentWriteTo:URL, progressString:String, progress:((_ description:String)->Void)?) -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            let storyBulkArray = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: novelID)
            if let storyBulkArray = storyBulkArray {
                for storyBulk in storyBulkArray {
                    if storyBulk.isDeleted { continue }
                    guard let storyListAssetBinary = storyBulk.LoadCreamAssetBinary() else { continue }
                    do {
                        let filePath = contentWriteTo.appendingPathComponent("\(storyBulk.chapterNumber)")
                        try storyListAssetBinary.write(to: filePath)
                    }catch{
                        print("\(novelID) chapter: \(storyBulk.chapterNumber) content write failed.")
                    }
                    let storyBulkData:[String:Any] = [
                        "id": storyBulk.id,
                        "chapterNumber": storyBulk.chapterNumber,
                    ]
                    result.append(storyBulkData)
                }
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_Bookshelf(forNovelIDArray:[String], forStorySaveNovelIDArray:[String], contentWriteTo:URL, progress:((_ description:String)->Void)?) -> ([[String:Any]], [URL]) {
        let targetNovelIDArray = Array(Set(forNovelIDArray).union(Set(forStorySaveNovelIDArray)))
        var result:[[String:Any]] = []
        var fileArray:[URL] = []
        return RealmUtil.RealmBlock { (realm) -> ([[String:Any]], [URL]) in
            guard let novelArrayTmp = RealmNovel.GetAllObjectsWith(realm: realm) else { return (result, []) }
            let novelArray:Array<RealmNovel>
            if targetNovelIDArray.count > 0 {
                novelArray = novelArrayTmp.filter({targetNovelIDArray.contains($0.novelID)})
            }else{
                novelArray = Array(novelArrayTmp)
            }
            var novelCount = 1
            let novelArrayCount = novelArray.count
            for novel in novelArray {
                let progressString = NSLocalizedString("NovelSpeakerUtility_ExportingNovelData", comment: "小説を抽出中") + " (\(novelCount)/\(novelArrayCount))"
                if let progress = progress {
                    progress(progressString)
                }
                var novelData:[String:Any] = [
                    "novelID": novel.novelID,
                    "type": novel.m_type,
                    "writer": novel.writer,
                    "title": novel.title,
                    "url": novel.url,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: novel.createdDate),
                    "isNeedSpeechAfterDelete": novel.isNeedSpeechAfterDelete,
                    "defaultSpeakerID": novel.defaultSpeakerID,
                    "dialogueDetectionRule": novel.dialogueDetectionRuleRaw,
                    "isNotNeedUpdateCheck": novel.isNotNeedUpdateCheck,
                    "lastChapterStoryID": novel.m_lastChapterStoryID,
                    "lastDownloadDate": NiftyUtility.Date2ISO8601String(date: novel.lastDownloadDate),
                    "readingChapterStoryID": novel.m_readingChapterStoryID,
                    "lastReadDate": NiftyUtility.Date2ISO8601String(date: novel.lastReadDate),
                    "downloadDateArray": Array(novel.downloadDateArray.map({ (date) -> String in
                        NiftyUtility.Date2ISO8601String(date: date)
                    })),
                    "readingChapterReadingPoint": novel.m_readingChapterReadingPoint,
                    "readingChapterContentCount": novel.m_readingChapterContentCount,
                ]
                if !forStorySaveNovelIDArray.contains(novel.novelID) && novel.m_type != NovelType.UserCreated.rawValue {
                    result.append(novelData)
                    continue
                }
                guard let contentDirectory:URL = NiftyUtility.CreateDirectoryFor(path: contentWriteTo, directoryName: "\(novelCount)") else {
                    continue
                }
                novelData["contentDirectory"] = "\(novelCount)"
                novelData["storys"] = CreateBackupDataDictionary_Story(novelID: novel.novelID, contentWriteTo: contentDirectory, progressString: progressString, progress: progress)
                fileArray.append(contentDirectory)
                result.append(novelData)
                novelCount += 1
            }
            return (result, fileArray)
        }
    }
    fileprivate static func CreateBackupDataDictionary_SpeechModSetting() -> [String:[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [String:[String:Any]] in
            var result:[String:[String:Any]] = [:]
            guard let targetArray = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result[setting.before] = [
                    "afterString": setting.after,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate),
                    "isUseRegularExpression": setting.isUseRegularExpression,
                    "targetNovelIDArray": Array(setting.targetNovelIDArray),
                    "targetSpeechEngineTypeArray": Array(setting.targetSpeechEngineTypeArray),
                    "voicevoxPronunciation": setting.voicevoxPronunciation,
                    "voicevoxAccentType": setting.voicevoxAccentType,
                    "voicevoxWordPriority": setting.voicevoxWordPriority,
                    "voicevoxWordType": setting.voicevoxWordType
                ]
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_SpeechWaitConfig() -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            guard let targetArray = RealmSpeechWaitConfig.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result.append([
                    "targetText": setting.targetText,
                    "delayTimeInSec": setting.delayTimeInSec,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate)
                ])
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_SpeakerSetting() -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            guard let targetArray = RealmSpeakerSetting.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result.append([
                    "name": setting.name,
                    "displayName": setting.displayName,
                    "irodoriFallbackVoiceIdentifier": setting.irodoriFallbackVoiceIdentifier,
                    "aiGenderImpression":SpeakerAIProfile(setting).gender,"aiAgeImpression":setting.aiAgeImpression,
                    "aiVoiceFeatures":setting.aiVoiceFeatures,"aiOtherFeatures":setting.aiOtherFeatures,
                    "aiVoiceCandidate":setting.aiVoiceCandidate,"aiVoiceBinding":setting.aiVoiceBinding,

                    "pitch": setting.pitch,
                    "rate": setting.rate,
                    "lmd": setting.lmd,
                    "acc": setting.acc,
                    "base": setting.base,
                    "volume": setting.volume,
                    "type": setting.type,
                    "voiceIdentifier": setting.voiceIdentifier,
                    "locale": setting.locale,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate)
                ])
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_SpeechSectionConfig() -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            guard let targetArray = RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result.append([
                    "name": setting.name,
                    "startText": setting.startText,
                    "endText": setting.endText,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate),
                    "speakerID": setting.speakerID,
                    "targetNovelIDArray": Array(setting.targetNovelIDArray)
                ])
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_GlobalState_TextColor(globalState:RealmGlobalState) -> [String:Any] {
        var result:[String:Any] = [:]
        if let color = globalState.foregroundColor {
            var red:CGFloat = -1.0
            var green:CGFloat = -1.0
            var blue:CGFloat = -1.0
            var alpha:CGFloat = -1.0
            if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
                result["foreground"] = [
                    "red": Float(red),
                    "green": Float(green),
                    "blue": Float(blue),
                    "alpha": Float(alpha)
                ]
            }
        }
        if let color = globalState.backgroundColor {
            var red:CGFloat = -1.0
            var green:CGFloat = -1.0
            var blue:CGFloat = -1.0
            var alpha:CGFloat = -1.0
            if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
                result["background"] = [
                    "red": Float(red),
                    "green": Float(green),
                    "blue": Float(blue),
                    "alpha": Float(alpha)
                ]
            }
        }
        return result
    }
    fileprivate static func CreateBackupDataDictionary_GlobalState() -> [String:Any] {
        return RealmUtil.RealmBlock { (realm) -> [String:Any] in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return [:] }
            return [
                "maxSpeechTimeInSec": globalState.maxSpeechTimeInSec,
                "webImportBookmarkArray": Array(globalState.webImportBookmarkArray),
                "readedPrivacyPolicy": globalState.readedPrivacyPolicy,
                "isOpenRecentNovelInStartTime": globalState.isOpenRecentNovelInStartTime,
                "isDisallowsCellularAccess": globalState.IsDisallowsCellularAccess,
                "isNeedConfirmDeleteBook": globalState.IsNeedConfirmDeleteBook,
                "isLicenseReaded": globalState.isLicenseReaded,
                "isDuckOthersEnabled": globalState.isDuckOthersEnabled,
                "isMixWithOthersEnabled": globalState.isMixWithOthersEnabled,
                "isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled": globalState.isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled,
                "readingDisplayColor": CreateBackupDataDictionary_GlobalState_TextColor(globalState: globalState),
                "isPlaybackDurationEnabled": globalState.isPlaybackDurationEnabled,
                "isShortSkipEnabled": globalState.isShortSkipEnabled,
                "isReadingProgressDisplayEnabled": globalState.isReadingProgressDisplayEnabled,
                "isForceSiteInfoReloadIsEnabled": RealmGlobalState.GetIsForceSiteInfoReloadIsEnabled(),
                "isMenuItemIsAddSpeechModSettingOnly": globalState.isMenuItemIsAddNovelSpeakerItemsOnly,
                //"isBackgroundNovelFetchEnabled": globalState.isBackgroundNovelFetchEnabled,
                "isPageTurningSoundEnabled": globalState.isPageTurningSoundEnabled,
                "bookSelfSortType": globalState.m_bookSelfSortType,
                "currentReadingNovelID": globalState.currentReadingNovelID,
                "currentWebSearchSite": globalState.currentWebSearchSite,
                "autoSplitStringList": Array(globalState.autoSplitStringList),
                "novelSpeakerSiteInfoURL": globalState.novelSpeakerSiteInfoURL,
                "autopagerizeSiteInfoURL": globalState.autopagerizeSiteInfoURL,
                "defaultSpeechModURL": globalState.defaultSpeechModURL,
                "searchInfoURL": globalState.searchInfoURL,
                "speechViewButtonSettingArrayData": globalState.speechViewButtonSettingArrayData.base64EncodedString(),
                //"cookieArrayData": globalState.cookieArrayData.base64EncodedString(),
                "novelDisplayType": globalState.novelDisplayType.rawValue,
                "bookshelfViewButtonSettingArrayData": globalState.bookshelfViewButtonSettingArrayData.base64EncodedString(),

                "defaultDisplaySettingID": globalState.defaultDisplaySettingID,
                "defaultSpeakerID": globalState.defaultSpeakerID,
                "repeatSpeechType": globalState.m_repeatSpeechType,
                "repeatSpeechLoopType": globalState.m_repeatSpeechLoopType,
                "isAnnounceAtRepatSpeechTime": globalState.isAnnounceAtRepatSpeechTime,
                "isOverrideRubyIsEnabled": globalState.isOverrideRubyIsEnabled,
                "notRubyCharactorStringArray": globalState.notRubyCharactorStringArray,
                "isIgnoreURIStringSpeechEnabled": globalState.isIgnoreURIStringSpeechEnabled,
                "isEnableSwipeOnStoryView": globalState.isEnableSwipeOnStoryView,
                "isDisableNarouRuby": globalState.isDisableNarouRuby,
                "isNeedDisableIdleTimerWhenSpeechTime": globalState.isNeedDisableIdleTimerWhenSpeechTime,
                "isDynamicNovelDownloadThrottleEnabled": globalState.isDynamicNovelDownloadThrottleEnabled,
                "baseMaxConcurrentNovelDownloadCount": globalState.baseMaxConcurrentNovelDownloadCount,
                "scrollFollowSuspendSecond": globalState.scrollFollowSuspendSecond,
                "speechViewBottomButtonSettingArrayData": globalState.speechViewBottomButtonSettingArrayData.base64EncodedString(),
                "isSpeechViewBottomButtonOverlapsChapterBar": globalState.isSpeechViewBottomButtonOverlapsChapterBar,
                "supportRotationMask": NovelSpeakerUtility.supportRotationMask.rawValue,
                "novelLikeOrder": Array(globalState.novelLikeOrder),
                "menuItemsNotRemoved": Array(globalState.menuItemsNotRemoved),
                "likeButtonDialogType": globalState.likeButtonDialogType,
                "preferredSiteInfoURLList": Array(globalState.preferredSiteInfoURLList),
                "isDeleteBlockOnBookshelfTreeView": globalState.isDeleteBlockOnBookshelfTreeView,
            ]
        }
    }
    fileprivate static func CreateBackupDataDictionary_DisplaySetting() -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            guard let targetArray = RealmDisplaySetting.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result.append([
                    "textSizeValue": setting.textSizeValue,
                    "lineSpacing": setting.lineSpacing,
                    "fontID": setting.fontID,
                    "name": setting.name,
                    "viewType": setting.viewType.rawValue,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate),
                    "targetNovelIDArray": Array(setting.targetNovelIDArray)
                ])
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_NovelTag() -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            guard let targetArray = RealmNovelTag.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result.append([
                    "name": setting.name,
                    "type": setting.type,
                    "hint": setting.hint,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate),
                    "targetNovelIDArray": Array(setting.targetNovelIDArray)
                ])
            }
            return result
        }
    }
    fileprivate static func CreateBackupDataDictionary_Bookmark() -> [[String:Any]] {
        var result:[[String:Any]] = []
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            guard let targetArray = RealmBookmark.GetAllObjectsWith(realm: realm) else { return result }
            for bookmark in targetArray {
                result.append([
                    "id": bookmark.id,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: bookmark.createdDate),
                    "novelID": bookmark.novelID,
                    "chapterNumber": bookmark.chapterNumber,
                    "location": bookmark.location,
                ])
            }
            return result
        }
    }
    // 取り込み対象選択(「Webサイト毎の取り込み対象を指定する」/「この小説の取り込み対象を指定する」)の設定。
    // id は scopeType/siteInfoId/novelID から復元時に再生成するので持ち出さない。
    // (往復の単体テストから呼べるよう internal にしている。他の Create...Dictionary 系は fileprivate)
    static func CreateBackupDataDictionary_NovelImportSetting() -> [[String:Any]] {
        return RealmUtil.RealmBlock { (realm) -> [[String:Any]] in
            var result:[[String:Any]] = []
            guard let targetArray = RealmNovelImportSetting.GetAllObjectsWith(realm: realm) else { return result }
            for setting in targetArray {
                result.append([
                    "scopeType": setting.scopeType.rawValue,
                    "siteInfoId": setting.siteInfoId,
                    "novelID": setting.novelID,
                    "createdDate": NiftyUtility.Date2ISO8601String(date: setting.createdDate),
                    "targets": Array(setting.targets),
                    "seenTargets": Array(setting.seenTargets),
                ])
            }
            return result
        }
    }

    static func CreateBackupData(withAllStoryContent:Bool, portraitStore:ManualDialogueUserImageStore = .shared, progress:((_ description:String)->Void)?) -> URL? {
        if withAllStoryContent {
            return RealmUtil.RealmBlock { (realm) -> URL? in
                if let novelArray = RealmNovel.GetAllObjectsWith(realm: realm) {
                    let novelIDArray = Array(novelArray.map({$0.novelID}))
                    return CreateBackupData(forNovelIDArray: novelIDArray, forStorySaveNovelIDArray: novelIDArray, includeIrodoriOriginals: true, includePeopleCompletion:true, includePortraitCrops:true, portraitStore:portraitStore, progress: progress)
                }
                return nil
            }
        }
        return CreateBackupData(forNovelIDArray: [], forStorySaveNovelIDArray: [], includePeopleCompletion:true, progress: progress)
    }
    
    static let backupDirectoryName = "NovelSpeakerBackup"
    @objc static func CleanBackupFolder() {
        let tmpDir = NSTemporaryDirectory()
        let temporaryDirectoryPath = URL(fileURLWithPath: tmpDir).appendingPathComponent(backupDirectoryName, isDirectory: true)
        do {
            let fileManager = FileManager.default
            let files = try fileManager.contentsOfDirectory(atPath: tmpDir)
            for file in files.filter({ $0.contains(".novelspeaker-backup") }) {
                let backupFile = URL(fileURLWithPath: tmpDir).appendingPathComponent(file, isDirectory: false)
                try fileManager.removeItem(at: backupFile)
            }
        } catch {
            // nothing to do
        }
        NiftyUtility.RemoveDirectory(directoryPath: temporaryDirectoryPath)
    }

    static func CreateBackupData(forNovelIDArray:[String], forStorySaveNovelIDArray: [String], isOnlyNovelData:Bool = false, fileNamePrefix:String = "", includeIrodoriOriginals: Bool = false, includePeopleCompletion:Bool=false, includePortraitCrops:Bool=false, portraitStore:ManualDialogueUserImageStore = .shared, progress:((_ description:String)->Void)?) -> URL? {
        let scope: Set<String>? = isOnlyNovelData ? Set(forNovelIDArray) : nil
        do {
            try RealmUtil.RealmBlock { try ManualDialogueStore.requireLegacyTransferSafe($0, novelIDs: scope) }
        } catch { progress?(error.localizedDescription); return nil }
        NovelDownloadQueue.shared.downloadStop()
        let directoryName = backupDirectoryName
        CleanBackupFolder()
        // 改めてディレクトリを作り直します。
        guard let outputPath = NiftyUtility.CreateTemporaryDirectory(directoryName: directoryName) else {
            return nil
        }
        let bookshelfResult = CreateBackupDataDictionary_Bookshelf(forNovelIDArray: forNovelIDArray, forStorySaveNovelIDArray: forStorySaveNovelIDArray, contentWriteTo: outputPath, progress: progress)
        defer { NiftyUtility.RemoveDirectory(directoryPath: outputPath) }
        if isOnlyNovelData && forNovelIDArray.count > 0 && bookshelfResult.0.count <= 0 {
            // forNovelIDArray が 0以上 で bookshelfResult に内容が無いようであるなら、それは失敗している(恐らくは指定されたNovelIDの小説が全て存在しなかった)
            return nil
        }
        progress?(NSLocalizedString("NovelSpeakerUtility_ExportOtherSettings", comment: "設定情報の抽出中"))
        let dialogue: [String: Any]
        do {
            dialogue = try RealmUtil.RealmBlock { try ManualDialogueStore.export(realm: $0, novelIDs: scope,includePeopleCompletion:includePeopleCompletion) }
        } catch { progress?(error.localizedDescription); return nil }
        var jsonDictionary:[String:Any]
        if isOnlyNovelData {
            jsonDictionary = [
                "data_version": "2.1.0",
                "bookshelf": bookshelfResult.0,
                "manual_dialogue": dialogue,
            ]
        }else{
            jsonDictionary = [
                "data_version": "2.1.0",
                "bookshelf": bookshelfResult.0,
                "manual_dialogue": dialogue,
                "word_replacement_dictionary": CreateBackupDataDictionary_SpeechModSetting(),
                "speech_wait_config": CreateBackupDataDictionary_SpeechWaitConfig(),
                "speaker_setting": CreateBackupDataDictionary_SpeakerSetting(),
                "speech_section_config": CreateBackupDataDictionary_SpeechSectionConfig(),
                "misc_settings": CreateBackupDataDictionary_GlobalState(),
                "display_setting": CreateBackupDataDictionary_DisplaySetting(),
                "novel_tag": CreateBackupDataDictionary_NovelTag(),
                "bookmark": CreateBackupDataDictionary_Bookmark(),
                "novel_import_setting": CreateBackupDataDictionary_NovelImportSetting(),
            ]
        }
        
        do {
            if !isOnlyNovelData && includePortraitCrops {
                jsonDictionary[ManualDialoguePortraitBackup.key]=try ManualDialoguePortraitBackup.export(store:portraitStore,to:outputPath)
            }
            if !isOnlyNovelData {
                jsonDictionary[IrodoriVoiceAssetStore.backupKey] = try RealmUtil.RealmBlock { realm in
                    try IrodoriVoiceAssetStore.shared.exportBackup(realm: realm, directory: outputPath, includeOriginals: includeIrodoriOriginals)
                }
            }
        } catch { progress?(error.localizedDescription);return nil }

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale.current
        dateFormatter.dateFormat = "yyyyMMddHHmm"
        let dateString = dateFormatter.string(from: Date())
        var ziptargetFiles:[URL] = bookshelfResult.1
        let backupDataFilePath:URL = outputPath.appendingPathComponent("backup_data.json")
        ziptargetFiles.append(backupDataFilePath)
        
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: jsonDictionary, options: [.prettyPrinted])
            try jsonData.write(to: backupDataFilePath)
        }catch{
            print("JSONSerizization.data() failed. or jsonData.write() failed.")
            return nil
        }
        progress?(NSLocalizedString("NovelSpeakerBackup_CompressingBackupData", comment: "圧縮準備中"))
        let zipFilePath = NiftyUtility.GetTemporaryFilePath(fileName: NiftyUtility.Date2ISO8601String(date: Date()) + ".zip")
        let zipResult = SSZipArchive.createZipFile(atPath: zipFilePath.path, withContentsOfDirectory: outputPath.path, keepParentDirectory: false, compressionLevel: 9, password: nil, aes: false) { (progressCount, progressAllCount) in
            var progressFloat = Float(progressCount) / Float(progressAllCount)
            if progressFloat.isNaN || progressFloat.isInfinite {
                progressFloat = 1.0
            }
            let description = NSLocalizedString("NovelSpeakerBackup_CompressingBackupDataProgress", comment: "バックアップデータを圧縮中") + " (\(Int(progressFloat * 100))%)"
            progress?(description)
        }
        if zipResult == false {
            print("zip file create error", zipFilePath.absoluteString)
            return nil
        }
        let backupFilePath = NiftyUtility.GetTemporaryFilePath(fileName: String.init(format: "%@%@.%@", fileNamePrefix, dateString, Self.backupArchiveExtension))
        do {
            try FileManager.default.moveItem(at: zipFilePath, to: backupFilePath)
        }catch let err{
            print("zip file move error", zipFilePath.absoluteString, " to" , backupFilePath.absoluteString, err)
            return nil
        }
        return backupFilePath
    }
    
    static func CreateShareFileFromData(fileName:String, data:Data) -> URL? {
        let directoryName = backupDirectoryName
        CleanBackupFolder()
        // 改めてディレクトリを作り直します。
        guard let outputPath = NiftyUtility.CreateTemporaryDirectory(directoryName: directoryName) else {
            return nil
        }
        defer { NiftyUtility.RemoveDirectory(directoryPath: outputPath) }
        let filePath = NiftyUtility.GetTemporaryFilePath(fileName: fileName)
        do {
            try data.write(to: filePath)
        }catch{
            print("CreateShareFileFromData data.write() failed.")
            return nil
        }
        return filePath
    }
    #endif
    
    static let LicenseReadKey = "NovelSpeaker_IsLicenseReaded"
    static func IsLicenseReaded() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [LicenseReadKey : false])
        return defaults.bool(forKey: LicenseReadKey)
    }
    static func SetLicenseReaded(isRead:Bool) {
        UserDefaults.standard.set(isRead, forKey: LicenseReadKey)
    }

    /*
     iOSが再起動した後、パスコードでロックを解除する前にアプリが起動した場合、
     RealmのデータやUserDefaultsに保存されている値が読み込めなくなるようです。
     この場合、例えば、iCloudを使う(true)と設定されているはずなものが、iCloudは使わない(false)と設定されているかのように読み出されてしまう
     (UserDefaultsの初期値としてfalseを入れてから値を参照しているため、初期値が返っているぽい)事が発生します。
     こうなると色々と誤作動が起こるため、事前にこのような問題が発生するか否かを確認する必要があります。
     今(2023年11月25日)確認したところだと、ファイルの存在は確認できるが、UserDefaultsの値は読めないということらしいので、
     local用のRealmファイルとiCloud用のRealmファイルのそれぞれの存在確認をした上で、
     isUseCloud の値と照合して iCloud を使う設定になっていないとおかしいのに〜という部分を確認します。
     */
    @discardableResult
    @objc static func CheckRealmReadable() -> Bool {
        #if !os(watchOS)
        // まず UIApplication.shared.isProtectedDataAvailable が true を返すならロックされてないのでOKとします
        let isProtectedDataAvailable:Bool
        if Thread.isMainThread {
            isProtectedDataAvailable = UIApplication.shared.isProtectedDataAvailable
        }else{
            isProtectedDataAvailable = DispatchQueue.main.sync {
                return UIApplication.shared.isProtectedDataAvailable
            }
        }
        if isProtectedDataAvailable == true {
            return true
        }
        #endif

        // ロックされているようなのでファイルの存在とUserDefaultsの設定の差異を確認する
        let localExists = RealmUtil.CheckIsLocalRealmCreated()
        let cloudExists = RealmUtil.CheckIsCloudRealmCreated()
        let isUseCloud = RealmUtil.IsUseCloudRealm()
        if isUseCloud {
            // IsUseCloudRealm で確認している値の初期値は false のため、ここで true が読めているのであれば正しい値が読めているので良しとします。
            return true
        }
        // iCloud は使わないのに cloud があるのはなにかおかしいです。
        if cloudExists == true {
            return false
        }
        // iCloud は使わないのに local が無いのもなにかおかしいです。
        if localExists == false {
            return false
        }
        return true
    }

    #if !os(watchOS)
    static let LongLivedOperationIDWatcherID = "AllLongLivedOperationIDWatcher"
    static func GetLongLivedOperationIDWatcherID() -> String {
        return LongLivedOperationIDWatcherID
    }
    
    @objc static func StartAllLongLivedOperationIDWatcher() {
        let activityIndicatorID = LongLivedOperationIDWatcherID
        func AllLongLivedOperationIDWatcher() {
            RealmUtil.FetchAllLongLivedOperationIDs { (operationIDArray, error) in
                if error == nil, let operationIDArray = operationIDArray, operationIDArray.count > 0 {
                    ActivityIndicatorManager.enable(id: activityIndicatorID)
                }else{
                    ActivityIndicatorManager.disable(id: activityIndicatorID)
                }
                DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 1) {
                    AllLongLivedOperationIDWatcher()
                }
            }
        }
        AllLongLivedOperationIDWatcher()
    }
    #endif
    
    static func CheckAndRecoverStoryCountWith(realm:Realm, novel:RealmNovel) {
        let status = RealmStoryBulk.AnalyzeStorySequenceFor(realm: realm, novelID: novel.novelID)
        guard status.unreadableBulkFirstChapter == nil else { return }
        let storyCount = status.count
        let lastStoryChapterNumber = status.lastChapterNumber
        let lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel.novelID, chapterNumber: storyCount)
        if novel.m_lastChapterStoryID != lastChapterStoryID && RealmStoryBulk.CreateUniqueID(novelID: novel.novelID, chapterNumber: lastStoryChapterNumber) == lastChapterStoryID {
            RealmUtil.WriteWith(realm: realm) { (realm) in
                novel.m_lastChapterStoryID = lastChapterStoryID
            }
        }
    }
    
    static func CheckAndRecoverStoryCountWith(realm:Realm, novelID:String) {
        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return }
        CheckAndRecoverStoryCountWith(realm: realm, novel: novel)
    }
    
    static func CheckAndRecoverStoryCount(novelID:String) {
        // これ、いろんな所から呼ばれる(NovelDownloadQueue.addQueue() から呼ばれる)
        // のにもかかわらず RealmUtil.Write を呼び出すので別threadから呼ぶ事にします。(´・ω・`)
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) in
                CheckAndRecoverStoryCountWith(realm: realm, novelID: novelID)
            }
        }
    }
    
    // 指定された NSHTTPCookieStorage に入っている変なkeyになっている cookie項目 を削除します
    // 変なkey: 行頭に空白が入っているもの
    // 補足: この 変なkey があると、同じkeyが延々と追加されていってしまいには cookie header がでかくなりすぎて 400 を返すことになる(と思う)
    @objc static func RemoveInvalidKeyDataFromCookieStorage(storage:HTTPCookieStorage) {
        var deleteTargets:[HTTPCookie] = []
        if let cookies = storage.cookies {
            for cookie in cookies {
                let key = cookie.name
                let validKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                if key != validKey {
                    deleteTargets.append(cookie)
                }
            }
        }
        for cookie in deleteTargets {
            storage.deleteCookie(cookie)
        }
    }
    
    static let isAddedFirstStoryKey = "NovelSpeaker_NovelSpeakerUtility_IsAddedFirstStory"
    static func GetIsAddedFirstStory() -> Bool {
        let userDefaults = UserDefaults.standard
        userDefaults.register(defaults: [NovelSpeakerUtility.isAddedFirstStoryKey : false])
        return userDefaults.bool(forKey: NovelSpeakerUtility.isAddedFirstStoryKey)
    }
    static func SetIsIsAddedFirstStory(newValue:Bool) {
        let userDefaults = UserDefaults.standard
        userDefaults.set(newValue, forKey: NovelSpeakerUtility.isAddedFirstStoryKey)
    }
    fileprivate static let FirstStoryURLString = NSLocalizedString("NovelSpeakerUtility_FirstStoryURLString", comment: "https://limura.github.io/NovelSpeaker/topics/jp/00001.html")
    @objc static func AddFirstStoryIfNeeded() {
        if GetIsAddedFirstStory() { return }
        let novelID = FirstStoryURLString
        RealmUtil.Write { (realm) in
            let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) ?? RealmNovel()
            if novel.novelID != novelID {
                novel.novelID = novelID
                novel.url = novelID
                novel.title = NSLocalizedString("NovelSpeakerUtility_FirstStoryTitleString", comment: "はじめに(ことせかい の使い方)")
                novel.type = .URL
                realm.add(novel, update: .modified)
            }
        }
        NovelDownloadQueue.shared.addQueue(novelID: novelID)
        SetIsIsAddedFirstStory(newValue: true)
    }
    
    #if !os(watchOS)
    static func CreateNovelOnlyBackup(novelIDArray:[String], viewController:UIViewController, successAction:((_ filePath:URL, _ fileName: String)->Void)? = nil) {
        let labelTag = 100
        DispatchQueue.main.async {
            let dialog = NiftyUtility.EasyDialogBuilder(viewController)
                .label(text: NSLocalizedString("SettingsViewController_CreatingBackupData", comment: "バックアップデータ作成中です。\r\nしばらくお待ち下さい……"), textAlignment: NSTextAlignment.center, tag: labelTag)
                .build()
            dialog.show {
                let fileNamePrefix:String
                if novelIDArray.count == 1, let novelID = novelIDArray.first, let title = RealmUtil.RealmBlock(block: { (realm) -> String? in
                        return RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.title
                }), title.count > 0 {
                    fileNamePrefix = title + "_"
                }else{
                    fileNamePrefix = ""
                }
                DispatchQueue.global(qos: .utility).async {
                    guard let backupData = NovelSpeakerUtility.CreateBackupData(forNovelIDArray: novelIDArray, forStorySaveNovelIDArray: novelIDArray, isOnlyNovelData: true, fileNamePrefix: fileNamePrefix, progress: { (description) in
                        DispatchQueue.main.async {
                            if let label = dialog.view.viewWithTag(labelTag) as? UILabel {
                                label.text = NSLocalizedString("SettingsViewController_CreatingBackupData", comment: "バックアップデータ作成中です。\r\nしばらくお待ち下さい……") + "\r\n"
                                    + description
                            }
                        }
                    }) else {
                        DispatchQueue.main.async {
                            dialog.dismiss(animated: false) {
                                DispatchQueue.main.async {
                                    NiftyUtility.EasyDialogOneButton(viewController: viewController, title: NSLocalizedString("SettingsViewController_GenerateBackupDataFailed", comment: "バックアップデータの生成に失敗しました。"), message: nil, buttonTitle: nil, buttonAction: nil)
                                }
                            }
                        }
                        return
                    }
                    let fileName = backupData.lastPathComponent
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: false) {
                            successAction?(backupData, fileName)
                        }
                    }
                }
            }
        }
    }
    #endif
    
    #if !os(watchOS)
    static func SearchStoryFor(selectedStoryID:String, viewController:UIViewController, searchString:String?, selectedResultHandler:((_ story:Story)->Void)? = nil) {
        NiftyUtility.EasyDialogNoButton(
            viewController: viewController,
            title: NSLocalizedString("SpeechViewController_NowSearchingTitle", comment: "検索中"),
            message: nil) { (searchingDialog) in
            RealmUtil.RealmBlock { (realm) -> Void in
                var displayTextArray:[String] = []
                RealmStoryBulk.SearchAllStoryFor(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: selectedStoryID)) { (story) -> Bool in
                    guard let searchString = searchString else { return true }
                    if searchString.count <= 0 { return true }
                    return story.content.contains(searchString) || story.subtitle.contains(searchString)
                } iterate: { (story) in
                    displayTextArray.append("\(story.chapterNumber): \(story.GetSubtitle())")
                }
                var selectedText:String? = nil
                if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: selectedStoryID) {
                    selectedText = "\(story.chapterNumber): " + story.GetSubtitle()
                }
                let picker = PickerViewDialog.createNewDialog(displayTextArray: displayTextArray, firstSelectedString: selectedText) { (selectedText) in
                    guard let number = selectedText.components(separatedBy: ":").first, let chapterNumber = Int(number), let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: selectedStoryID), chapterNumber: chapterNumber)) else { return }
                    selectedResultHandler?(story)
                    //SpeechBlockSpeaker.shared.SetStory(story: story)
                }
                searchingDialog.dismiss(animated: false) {
                    picker?.popup(completion: nil)
                }
            }
        }
    }
    
    static func SearchStoryWithSearchDialog(storyID:String, viewController:UIViewController, selectedResultHandler:((_ story:Story)->Void)? = nil) {
        NiftyUtility.EasyDialogTextInput2Button(
            viewController: viewController,
            title: NSLocalizedString("SpeechViewController_SearchDialogTitle", comment: "検索"),
            message: NSLocalizedString("SpeechViewController_SearchDialogMessage", comment: "本文中から文字列を検索します"),
            textFieldText: nil,
            placeHolder: NSLocalizedString("SpeechViewController_SearchDialogPlaceholderText", comment: "空文字列で検索すると全ての章がリストされます"),
            leftButtonText: NSLocalizedString("Cancel_button", comment: "Cancel"),
            rightButtonText: NSLocalizedString("OK_button", comment: "OK"),
            leftButtonAction: nil,
            rightButtonAction: { (filterText) in
                SearchStoryFor(selectedStoryID: storyID, viewController: viewController, searchString: filterText) { story in
                    selectedResultHandler?(story)
                }
            },
            shouldReturnIsRightButtonClicked: true,
            completion: nil)
    }
    #endif
    
    // 改行文字について全てを "\n" に変更した String を生成します。
    static func NormalizeNewlineString(string:String) -> String {
        // newline に当たる文字は Unicode において (U+000A ~ U+000D, U+0085, U+2028, and U+2029) らしい。
        // 根拠はこれ https://developer.apple.com/documentation/foundation/nscharacterset/1416730-newlines
        // で、
        // U+000A~U+000D はそれぞれ \r\v\f\n になる(Swift だと \v, \f は無いみたいなので \u{} で書く
        let targetPattern = "(\r\n|[\r\u{000B}\u{000C}\u{0085}\u{2028}\u{2029}])"
        let convertTo = "\n"
        return string.replacingOccurrences(of: targetPattern, with: convertTo, options: [.regularExpression])
        //return string.replacingOccurrences(of: targetPattern, with: convertTo, options: [.regularExpression], range: string.range(of: string))
    }
    
    static func RepeatSpeechTypeToString(type:RepeatSpeechType) -> String? {
        switch type {
        case .NoRepeat:
            return NSLocalizedString("SettingTableViewController_RepeatType_NoRepeat", comment: "しない")
        case .RewindToFirstStory:
            return NSLocalizedString("SettingTableViewController_RepeatType_RewindToFirstStory", comment: "最初から")
        case .RewindToThisStory:
            return NSLocalizedString("SettingTableViewController_RepeatType_RewindToThisStory", comment: "一つの章")
        case .GoToNextLikeNovel:
            return NSLocalizedString("SettingTableViewController_RepeatType_GoToNextLikeNovel", comment: "お気に入りのうち未読の物")
        case .GoToNextSameFolderdNovel:
            return NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSameFolderdNovel", comment: "指定フォルダの小説のうち未読の物")
        case .GoToNextSelectedFolderdNovel:
            return NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSelectedFolderdNovel", comment: "指定されたフォルダの小説のうち未読の物を再生")
        case .GoToNextSameWriterNovel:
            return NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSameWriterNovel", comment: "同じ著者の小説のうち未読の物を再生")
        case .GoToNextSameWebsiteNovel:
            return NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSameWebsiteNovel", comment: "同じWebサイトの小説のうち未読の物を再生")
        }
    }
    static func RepeatSpeechStringToType(typeString:String) -> RepeatSpeechType? {
        switch typeString {
        case NSLocalizedString("SettingTableViewController_RepeatType_NoRepeat", comment: "しない"):
            return .NoRepeat
        case NSLocalizedString("SettingTableViewController_RepeatType_RewindToFirstStory", comment: "最初から"):
            return .RewindToFirstStory
        case NSLocalizedString("SettingTableViewController_RepeatType_RewindToThisStory", comment: "一つの章"):
            return .RewindToThisStory
        case NSLocalizedString("SettingTableViewController_RepeatType_GoToNextLikeNovel", comment: "お気に入りのうち未読の物"):
            return .GoToNextLikeNovel
        case NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSameFolderdNovel", comment: "指定フォルダの小説のうち未読の物"):
            return .GoToNextSameFolderdNovel
        case NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSelectedFolderdNovel", comment: "指定フォルダの小説のうち未読の物を再生"):
            return .GoToNextSelectedFolderdNovel
        case NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSameWriterNovel", comment: "同じ著者の小説のうち未読の物を再生"):
            return .GoToNextSameWriterNovel
        case NSLocalizedString("SettingTableViewController_RepeatType_GoToNextSameWebsiteNovel", comment: "同じWebサイトの小説のうち未読の物を再生"):
            return .GoToNextSameWebsiteNovel
        default:
            return nil
        }
    }
    static func GetAllRepeatSpeechType() -> [RepeatSpeechType] {
        return [.NoRepeat, .RewindToFirstStory, .RewindToThisStory, .GoToNextLikeNovel, .GoToNextSameFolderdNovel, .GoToNextSelectedFolderdNovel, .GoToNextSameWriterNovel, .GoToNextSameWebsiteNovel]
    }
    static func RepeatLikeButtonDialogTypeToString(type:LikeButtonDialogType) -> String {
        switch type {
        case .noDialog:
            return NSLocalizedString("SettingTableViewController_LikeButtonDialogType_noDialog", comment: "確認しない")
        case .dialogOnRequested:
            return NSLocalizedString("SettingTableViewController_LikeButtonDialogType_dialogOnRequested", comment: "登録する時のみ確認する")
        case .dialogOffRequested:
            return NSLocalizedString("SettingTableViewController_LikeButtonDialogType_dialogOffRequested", comment: "削除する時のみ確認する")
        case .dialogAlwaysRequested:
            return NSLocalizedString("SettingTableViewController_LikeButtonDialogType_dialogAlwaysRequested:", comment: "いつでも確認する")
        }
    }
    static func LikeButtonDialogTypeStringToType(typeString:String) -> LikeButtonDialogType? {
        switch typeString {
        case NSLocalizedString("SettingTableViewController_LikeButtonDialogType_noDialog", comment: "確認しない"):
            return LikeButtonDialogType.noDialog
        case NSLocalizedString("SettingTableViewController_LikeButtonDialogType_dialogOnRequested", comment: "登録する時のみ確認する"):
            return LikeButtonDialogType.dialogOnRequested
        case NSLocalizedString("SettingTableViewController_LikeButtonDialogType_dialogOffRequested", comment: "削除する時のみ確認する"):
            return LikeButtonDialogType.dialogOffRequested
        case NSLocalizedString("SettingTableViewController_LikeButtonDialogType_dialogAlwaysRequested:", comment: "いつでも確認する"):
            return LikeButtonDialogType.dialogAlwaysRequested
        default:
            return nil
        }
    }
    static func GetAllLikeButtonDialogType() -> [LikeButtonDialogType] {
        return [.noDialog, .dialogOnRequested, .dialogOffRequested, .dialogAlwaysRequested]
    }

    static func RepeatSpeechLoopTypeToString(type:RepeatSpeechLoopType) -> String? {
        switch type {
        case .normal:
            return NSLocalizedString("SettingTableViewController_RepeatSpeechLoopType_Normal", comment: "未読の物を続きから再生")
        case .noCheckReadingPoint:
            return NSLocalizedString("SettingTableViewController_RepeatSpeechLoopType_NoCheckReadingPoint", comment: "順に1ページ目から再生")
        }
    }
    static func RepeatSpeechLoopStringToType(typeString:String) -> RepeatSpeechLoopType? {
        switch typeString {
        case NSLocalizedString("SettingTableViewController_RepeatSpeechLoopType_Normal", comment: "未読の物を続きから再生"):
            return .normal
        case NSLocalizedString("SettingTableViewController_RepeatSpeechLoopType_NoCheckReadingPoint", comment: "順に1ページ目から再生"):
            return .noCheckReadingPoint
        default:
            return nil
        }
    }
    static func GetAllRepeatSpeechLoopType() -> [RepeatSpeechLoopType] {
        return [.normal, .noCheckReadingPoint]
    }
    // ReepatSpeechLoopType が .normal でない場合に対象となる RepeatSpeechType のリスト
    static func GetAllRepeatSpeechLoopTargetRepeatSpeechType() -> [RepeatSpeechType] {
        return [.GoToNextLikeNovel, .GoToNextSameWebsiteNovel, .GoToNextSameWriterNovel, .GoToNextSameFolderdNovel, .GoToNextSelectedFolderdNovel]
    }

    /// 保存されているStoryを調べて、chapterNumber が 1 から順についている事を確認しつつ、
    /// それに沿っていない Story があったら、そこから後ろの Story は全部消すという事をして
    /// 「chapterNumber は必ず 1 から順に1ずつ増加する形になっている」という状態に保とうとします。
    /// - Parameter novelID: 対象の小説の NovelID
    static func CleanInvalidStory(novelID:String) {
        RealmUtil.Write { (realm) in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return }
            guard let storyBulkArray = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: novelID) else { return }
            var isInvalidFound:Bool = false
            var lastChapterStoryID:String? = nil
            var chapterNumber = 1
            for storyBulk in storyBulkArray {
                if isInvalidFound {
                    realm.delete(storyBulk)
                    continue
                }
                guard let storyArray = storyBulk.LoadStoryArray() else { continue }
                var validStoryArray:[Story] = []
                for story in storyArray {
                    if story.chapterNumber == chapterNumber {
                        validStoryArray.append(story)
                        chapterNumber += 1
                        continue
                    }
                    lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: chapterNumber)
                    break
                }
                if validStoryArray.count != storyArray.count {
                    realm.delete(storyBulk)
                    RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: validStoryArray)
                    isInvalidFound = true
                }
            }
            if let lastChapterStoryID = lastChapterStoryID {
                novel.m_lastChapterStoryID = lastChapterStoryID
            }
        }
    }
    
    
    /// 「chapterNumber は必ず 1 から順に1ずつ増加する形になっている」という状態になっていない小説を検索して
    /// その NovelID のリストを返します
    /// - Returns: 不正な状態になっている小説の NovelID のリスト
    static func FindInvalidStoryArrayNovelID() -> [String] {
        return RealmUtil.RealmBlock { (realm) -> [String] in
            guard let novelIDArray = RealmNovel.GetAllObjectsWith(realm: realm)?.map({$0.novelID}) else { return [] }
            var result:[String] = []
            for novelID in novelIDArray {
                guard let storyBulkArray = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: novelID) else { continue }
                var chapterNumber = 0
                for storyBulk in storyBulkArray {
                    guard let storyArray = storyBulk.LoadStoryArray() else {
                        result.append(novelID)
                        break
                    }
                    for story in storyArray {
                        chapterNumber += 1
                        if story.chapterNumber == chapterNumber { continue }
                        result.append(novelID)
                        break
                    }
                }
            }
            return result
        }
    }
    
    #if !os(watchOS)
    /// CoreData側の sqlite ファイルを削除します
    static func RemoveCoreDataDataFile() {
        GlobalDataSingleton.getInstance()?.removeCoreDataDataFile()
    }
    #endif
    
    fileprivate static let isUseWebSearchTabDisabledSite_Key = "isUseWebSearchTabDisabledSite_Key"
    static var isUseWebSearchTabDisabledSite: Bool {
        get {
            let defaults = UserDefaults.standard
            defaults.register(defaults: [isUseWebSearchTabDisabledSite_Key : false])
            return defaults.bool(forKey: isUseWebSearchTabDisabledSite_Key)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: isUseWebSearchTabDisabledSite_Key)
            UserDefaults.standard.synchronize()
        }
    }
    
    fileprivate static let isDebugMenuAlwaysEnabled_Key = "isDebugMenuAlwaysEnabled_Key"
    static var isDebugMenuAlwaysEnabled: Bool {
        get {
            let defaults = UserDefaults.standard
            defaults.register(defaults: [isDebugMenuAlwaysEnabled_Key : false])
            return defaults.bool(forKey: isDebugMenuAlwaysEnabled_Key)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: isDebugMenuAlwaysEnabled_Key)
            UserDefaults.standard.synchronize()
        }
    }
    
    #if !os(watchOS)
    @objc static var currentRotation = UIDeviceOrientation.unknown
    fileprivate static let supportRotationMask_Key = "supportRotationMask_Key"
    @objc static var supportRotationMask: UIInterfaceOrientationMask {
        get {
            if UIDevice.current.userInterfaceIdiom != .phone { return UIInterfaceOrientationMask.all }
            let defaults = UserDefaults.standard
            defaults.register(defaults: [supportRotationMask_Key : UIInterfaceOrientationMask.portrait.rawValue])
            let maskUInt = UInt(defaults.integer(forKey: supportRotationMask_Key))
            switch maskUInt {
            case UIInterfaceOrientationMask.all.rawValue:
                return UIInterfaceOrientationMask.all
            case UIInterfaceOrientationMask.portrait.rawValue:
                return UIInterfaceOrientationMask.portrait
            default:
                return UIInterfaceOrientationMask.portrait
            }
        }
        set {
            currentRotation = UIDevice.current.orientation
            UserDefaults.standard.set(newValue.rawValue, forKey: supportRotationMask_Key)
            UserDefaults.standard.synchronize()
        }
    }
    #endif
    
    #if !os(watchOS)
    static func ShareStory(viewController:UIViewController, novelID:String, barButton:UIBarButtonItem?) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else {
                NiftyUtility.EasyDialogOneButton(viewController: viewController, title: NSLocalizedString("SpeechViewController_UnknownErrorForShare", comment: "不明なエラーでシェアできませんでした。"), message: nil, buttonTitle: NSLocalizedString("OK_button", comment: "OK"), buttonAction: nil)
                return
            }
            let urlString:String
            if novel.type == .URL {
                urlString = novel.url
            }else{
                urlString = ""
            }
            let message = String(format: NSLocalizedString("SpeechViewController_TweetMessage", comment: "%@ %@ #ことせかい %@ %@"), novel.title, novel.writer, urlString, "https://itunes.apple.com/jp/app/kotosekai-xiao-shuo-jianinarou/id914344185")
            NiftyUtility.Share(message: message, viewController: viewController, barButton: barButton)
        }
    }
    #endif
    
    static func GenerateNSError(msg: String, code: Int = 0) -> NSError {
        return NSError(domain: "com.limuraproducts.novelspeaker", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    
    #if false // つくりかけ
    /// 指定されたページ(章)を削除します。
    /// そのページ(章)より後のページ(章)番号が全て書き変わります。
    static func removeStory(storyID:String, completion: @escaping ((_ result:Bool)->Void)) {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) -> Void in
                let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
                let targetChapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: storyID)
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else {
                    completion(false)
                    return
                }
                guard let lastChapterNumber = novel.lastChapterNumber else {
                    completion(true)
                    return
                }
                if lastChapterNumber < targetChapterNumber {
                    completion(true)
                    return
                }
                var blockIndex = RealmStoryBulk.CalcBulkChapterNumber(chapterNumber: targetChapterNumber)
                while blockIndex < lastChapterNumber {
                    let currentBulkStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: blockIndex)
                    guard let currentBulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, storyID: currentBulkStoryID) else {
                        completion(false)
                        return
                    }
                    //TODO: hogehoge
                    blockIndex += RealmStoryBulk.bulkCount
                }
            }
        }
    }
    #endif
    
    /// 短時間で何度も再起動を繰り返しているかどうかを確認するためのツールです。
    /// 動作としては、CheckRestartFrequency() が呼び出されるたびにその時間を UserDefaults に保存します。
    /// その時に、直近の count回前 の CheckRestartFrequency() 呼び出しを行った時間が
    /// 現在時刻から tickTime を引いた時間よりも後であれば、true を返します。(それ以外は false を返します)
    /// 従って、例えば tickTime が 10(秒) で count が 3 であれば、
    /// 10秒以内に 3回以上 CheckRestartFrequency() が呼び出されているなら true が返ります。
    static let CheckRestartFrequencyKey = "CheckRestartFrequencyKey"
    @objc static func CheckRestartFrequency(tickTime:TimeInterval, count:Int) -> Bool {
        let maxCount = 10

        let now = Date()
        let expireDate = now.addingTimeInterval(tickTime * -1)

        let defaults = UserDefaults.standard
        defaults.register(defaults: [CheckRestartFrequencyKey : []])
        var prev = defaults.stringArray(forKey: CheckRestartFrequencyKey) ?? []
        let currentDateTime = NiftyUtility.Date2ISO8601String(date: now)
        prev.append(currentDateTime)
        while prev.count > maxCount {
            prev.removeFirst()
        }
        defaults.set(prev, forKey: CheckRestartFrequencyKey)
        defaults.synchronize()
        while prev.count > count {
            prev.removeFirst()
        }
        if prev.count != count {
            return false
        }
        guard let targetDateTimeString = prev.first, let targetDateTime = NiftyUtility.ISO8601String2Date(iso8601String: targetDateTimeString) else { return false }
        return targetDateTime >= expireDate
    }

    static func ClearCheckRestartFrequency() {
        let defaults = UserDefaults.standard
        let cleardArray:[String] = [NiftyUtility.Date2ISO8601String(date: Date())]
        defaults.set(cleardArray, forKey: CheckRestartFrequencyKey)
        defaults.synchronize()
    }

    static let IsNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialogKey = "IsNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialog"
    static var isNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialog: Bool {
        get {
            let defaults = UserDefaults.standard
            defaults.register(defaults: [IsNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialogKey : false])
            return defaults.bool(forKey: IsNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialogKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: IsNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialogKey)
            UserDefaults.standard.synchronize()
        }
    }
    
    static let NovelBookmarkUserDefaultsKey = "NovelBookmarkUserDefaultsKey"
    static func GetNovelBookmark(novelID:String) -> Data?{
        let defaults = UserDefaults.standard
        if let currentDictionary = defaults.dictionary(forKey: NovelBookmarkUserDefaultsKey) as? [String:Data] {
            return currentDictionary[novelID]
        }
        return nil
    }
    static func SetNovelBookmark(novelID:String, bookmarkData:Data) {
        let defaults = UserDefaults.standard
        var currentDictionary:[String:Data] = defaults.dictionary(forKey: NovelBookmarkUserDefaultsKey) as? [String:Data] ?? [:]
        currentDictionary[novelID] = bookmarkData
        UserDefaults.standard.set(currentDictionary, forKey: NovelBookmarkUserDefaultsKey)
    }
    
    static let WkWebviewIsInspectableKey = "WkWebviewIsInspectableKey"
    static func IsInspectableWkWebview() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [WkWebviewIsInspectableKey: false])
        return defaults.bool(forKey: WkWebviewIsInspectableKey)
    }
    static func SetIsInspectableWkWebview(IsInspectable:Bool) {
        let defaults = UserDefaults.standard
        defaults.setValue(IsInspectable, forKey: WkWebviewIsInspectableKey)
        defaults.synchronize()
    }
    
    static let IsDisplaySpeechModChangeKey = "IsDisplaySpeechModChangeKey"
    static func IsDisplaySpeechModChange() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsDisplaySpeechModChangeKey: false])
        return defaults.bool(forKey: IsDisplaySpeechModChangeKey)
    }
    static func SetIsDisplaySpeechModChange(IsDisplay:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(IsDisplay, forKey: IsDisplaySpeechModChangeKey)
        defaults.synchronize()
    }

    static let IsNotClearToAboutBlankOnDownloadBrowserUrlKey = "IsNotClearToAboutBlankOnDownloadBrowserUrl"
    static func IsNotClearToAboutBlankOnDownloadBrowserUrl() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsNotClearToAboutBlankOnDownloadBrowserUrlKey: false])
        return defaults.bool(forKey: IsNotClearToAboutBlankOnDownloadBrowserUrlKey)
    }
    static func SetIsNotClearToAboutBlankOnDownloadBrowserUrl(IsDisplay:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(IsDisplay, forKey: IsNotClearToAboutBlankOnDownloadBrowserUrlKey)
        defaults.synchronize()
    }

    static let IsNotDisplayUpdateCheckDialogKey = "IsNotDisplayUpdateCheckDialog"
    static func IsNotDisplayUpdateCheckDialog() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsNotDisplayUpdateCheckDialogKey: false])
        return defaults.bool(forKey: IsNotDisplayUpdateCheckDialogKey)
    }
    static func SetIsNotDisplayUpdateCheckDialog(IsDisplay:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(IsDisplay, forKey: IsNotDisplayUpdateCheckDialogKey)
        defaults.synchronize()
    }
    static let IsNotDisplayNovelMultiSelectCheckboxKey = "IsNotDisplayNovelMultiSelectCheckbox"
    static func IsNotDisplayNovelMultiSelectCheckbox() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsNotDisplayNovelMultiSelectCheckboxKey: false])
        return defaults.bool(forKey: IsNotDisplayNovelMultiSelectCheckboxKey)
    }
    static func SetIsNotDisplayNovelMultiSelectCheckbox(IsDisplay:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(IsDisplay, forKey: IsNotDisplayNovelMultiSelectCheckboxKey)
        defaults.synchronize()
    }
    static let IsNeedOverrideTabBarTraitsKey = "IsNeedOverrideTabBarTraits"
    static func IsNeedOverrideTabBarTraits() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsNeedOverrideTabBarTraitsKey: false])
        return defaults.bool(forKey: IsNeedOverrideTabBarTraitsKey)
    }
    static func SetIsNeedOverrideTabBarTraits(IsNeed:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(IsNeed, forKey: IsNeedOverrideTabBarTraitsKey)
        defaults.synchronize()
    }

    static let OuterNovelFileAttributesKey = "OuterNovelFileAttributesKey"
    struct OuterNovelFileAttributes: Codable {
        let modificationDate:Date
        let size:Int
        let bookmark:Data
        let importOptionSeparated:Bool
        let originalUrlAbsoluteString:String
        let isNeedCheckUpdate:Bool?
        enum FileFormat: Int, CodingKey {
            case invalidType = 0
            case plainText = 1
            case html = 2
            case pdf = 3
            case rtf = 4
        }
        func normalizeFileFormat(num:Int) -> FileFormat {
            switch num {
            case FileFormat.plainText.rawValue:
                return FileFormat.plainText
            case FileFormat.html.rawValue:
                return FileFormat.html
            case FileFormat.pdf.rawValue:
                return FileFormat.pdf
            case FileFormat.rtf.rawValue:
                return FileFormat.rtf
            default:
                return FileFormat.invalidType
            }
        }
        let fileFormat:Int?
        var rawFileFormat:FileFormat { get { return normalizeFileFormat(num: fileFormat ?? FileFormat.invalidType.rawValue) } }
    }
    fileprivate static func UpdateOuterNovelData(novelID:String, modificationDate:Date, size:Int, bookmark:Data, importOptionSeparated: Bool, originalUrl:URL, isNeedCheckUpdate:Bool, fileFormat:OuterNovelFileAttributes.FileFormat) -> Bool {
        let outerNovelDataAttribute = OuterNovelFileAttributes(modificationDate: modificationDate, size: size, bookmark: bookmark, importOptionSeparated: importOptionSeparated, originalUrlAbsoluteString: originalUrl.absoluteString, isNeedCheckUpdate: isNeedCheckUpdate, fileFormat: fileFormat.rawValue)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.dataEncodingStrategy = .base64
        guard let encodedData = try? encoder.encode(outerNovelDataAttribute) else {
            print("OuterNovelDataAttribute encode error")
            return false
        }
        let defaults = UserDefaults.standard
        var currentDictionary:[String:Data] = defaults.dictionary(forKey: OuterNovelFileAttributesKey) as? [String:Data] ?? [:]
        currentDictionary[novelID] = encodedData
        defaults.set(currentDictionary, forKey: OuterNovelFileAttributesKey)
        defaults.synchronize()
        return true
    }
    static func RemoveOuterNovelAttributes(novelID:String){
        let defaults = UserDefaults.standard
        guard var currentDictionary:[String:Data] = defaults.dictionary(forKey: OuterNovelFileAttributesKey) as? [String:Data] else {
            return
        }
        currentDictionary.removeValue(forKey: novelID)
        defaults.set(currentDictionary, forKey: OuterNovelFileAttributesKey)
        defaults.synchronize()
    }
    static func GetOuterNovelAttributes(novelID:String) -> OuterNovelFileAttributes? {
        let defaults = UserDefaults.standard
        guard let currentDictionary:[String:Data] = defaults.dictionary(forKey: OuterNovelFileAttributesKey) as? [String:Data] else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.dataDecodingStrategy = .base64
        guard let targetData = currentDictionary[novelID], let targetAttributes = try? decoder.decode(OuterNovelFileAttributes.self, from: targetData) else {
            print("OuterNovelFileAttribute decode error")
            return nil
        }
        return targetAttributes
    }
    static func UpdateOuterNovelFileAttirbuteOnlyNeedCheckUpdate(novelID:String, isNeedCheckUpdate:Bool) -> Bool {
        guard let originalAttributes = GetOuterNovelAttributes(novelID: novelID) else {
            print("novel: \(novelID) not registerd in OuterNovelFile")
            return false
        }
        guard let originalUrl = URL(string: originalAttributes.originalUrlAbsoluteString) else {
            print("originalUrl is not url string?")
            return false
        }
        return UpdateOuterNovelData(novelID: novelID, modificationDate: originalAttributes.modificationDate, size: originalAttributes.size, bookmark: originalAttributes.bookmark, importOptionSeparated: originalAttributes.importOptionSeparated, originalUrl: originalUrl, isNeedCheckUpdate: isNeedCheckUpdate, fileFormat: originalAttributes.rawFileFormat)
    }
    static func UpdateOuterNovelFileAttributesOnlySizeAndDate(novelID:String, fileUrl:URL) -> Bool {
        let scope = fileUrl.startAccessingSecurityScopedResource()
        defer {
            if scope {
                fileUrl.stopAccessingSecurityScopedResource()
            }
        }
        guard let originalAttributes = GetOuterNovelAttributes(novelID: novelID) else {
            print("novel: \(novelID) not registerd in OuterNovelFile")
            return false
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileUrl.path) else {
            print("attributes get failed.")
            return false
        }
        guard let size = attributes[FileAttributeKey.size] as? Int else {
            print("attributes has no size")
            return false
        }
        guard let modificationDate = attributes[FileAttributeKey.modificationDate] as? Date else {
            print("attributes has no modificationDate")
            return false
        }
        guard let originalUrl = URL(string: originalAttributes.originalUrlAbsoluteString) else {
            print("originalUrl is not url string?")
            return false
        }

        return UpdateOuterNovelData(novelID: novelID, modificationDate: modificationDate, size: size, bookmark: originalAttributes.bookmark, importOptionSeparated: originalAttributes.importOptionSeparated, originalUrl: originalUrl, isNeedCheckUpdate: originalAttributes.isNeedCheckUpdate ?? false, fileFormat: originalAttributes.rawFileFormat)
    }
    fileprivate static func RegisterOuterNovelFileAttributes(novelID:String, fileUrl:URL, importOptionSeparated:Bool, fileFormat: OuterNovelFileAttributes.FileFormat, completion: ((_ result:Bool)->Void)? = nil) {
        let scope = fileUrl.startAccessingSecurityScopedResource()
        defer {
            if scope {
                fileUrl.stopAccessingSecurityScopedResource()
            }
        }
        let options:NSURL.BookmarkCreationOptions
        #if os(macOS)
            options = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
            options = .minimalBookmark
        #endif
        #if !os(watchOS)
        ReadFileUrlWithCompletionHandler(url: fileUrl) { data in
            guard let bookmark = try? fileUrl.bookmarkData(options: options
                , includingResourceValuesForKeys: nil, relativeTo: nil) else {
                print("bookmark create failed.")
                completion?(false)
                return
            }

            guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileUrl.path) else {
                print("attributes get failed.")
                completion?(false)
                return
            }
            
            guard let size = attributes[FileAttributeKey.size] as? Int else {
                print("attributes has no size")
                completion?(false)
                return
            }
            guard let modificationDate = attributes[FileAttributeKey.modificationDate] as? Date else {
                print("attributes has no modificationDate")
                completion?(false)
                return
            }
            _ = UpdateOuterNovelData(novelID: novelID, modificationDate: modificationDate, size: size, bookmark: bookmark, importOptionSeparated:importOptionSeparated, originalUrl: fileUrl, isNeedCheckUpdate: true, fileFormat: fileFormat)
            completion?(true)
        }
        #else
        completion?(false)
        #endif
    }
    static func CheckOuterNovelIsModified(novelID: String) -> Bool {
        guard let attributes = GetOuterNovelAttributes(novelID: novelID) else {
            // 保存されたデータが存在しない場合は変更があったとみなす(読み直しを推奨する)
            print("CheckOuterNovelIsModified return true: can not get novel attributes")
            return true
        }
        var isStale = false
        guard let bookmarkUrl = try? URL(resolvingBookmarkData: attributes.bookmark, bookmarkDataIsStale: &isStale), isStale == false else {
            // ブックマークが取得できない場合やブックマークが古くなっている場合は変更があったとみなす(読み直しを推奨する)
            print("can not decode bookmarkUrl or isStale != false")
            return true
        }
        let scope = bookmarkUrl.startAccessingSecurityScopedResource()
        defer {
            if scope {
                bookmarkUrl.stopAccessingSecurityScopedResource()
            }
        }
        guard let fileAttributes = try? FileManager.default.attributesOfItem(atPath: bookmarkUrl.path) else {
            // ファイル情報が取得できない場合は変更があったとみなす(読み直しを推奨する)
            print("CheckOuterNovelIsModified return true: error in FileManager.default.attributesOfItem()")
            return true
        }
        if let size = fileAttributes[FileAttributeKey.size] as? Int, attributes.size != size {
            print("CheckOuterNovelIsModified return true: size. \(size) != \(attributes.size)")
            return true
        }
        if let modificationDate = fileAttributes[FileAttributeKey.modificationDate] as? Date {
            // fileAttributes[] の方のは ミリ秒 まで入っているけれど、
            // attributes.modificationDate は一旦 JSON化 するためにミリ秒部分は落とされているので
            // ミリ秒部分は落として比較します。
            // で、ミリ秒部分を消す方法を探すのが面倒くさかったので DateFormatter で文字列にして比較してしまっています。
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
            let fileDate = formatter.string(from: modificationDate)
            let attributeDate = formatter.string(from: attributes.modificationDate)
            if fileDate != attributeDate {
                print("CheckOuterNovelIsModified return true: modificationDate. \(fileDate) != \(attributeDate)")
                return true
            }
        }
        print("CheckOuterNovelIsModified return false.")
        return false
    }
    #if !os(watchOS)
    // url からデータを読み込みます。
    // 最初に Data(contentsOf:) で読み込もうとして失敗したら、
    // UIDocument を使って読み直そうとします。
    static func ReadFileUrl(url:URL) async -> Data? {
        if let data = try? Data(contentsOf: url) {
            return data
        }
        class dataDocument : UIDocument {
            var data:Data? = nil
            override func load(fromContents contents: Any, ofType typeName: String?) throws {
                guard let contents = contents as? Data else { return }
                data = contents
            }
        }
        let document = await dataDocument(fileURL: url)
        let openStatus = await document.open()
        if openStatus, let data = await document.data {
            return data
        }
        print("can not read document.data")
        return nil
    }
    static func ReadFileUrlWithCompletionHandler(url:URL, completion: @escaping ((_ data:Data?)->Void)) {
        if let data = try? Data(contentsOf: url) {
            completion(data)
            return
        }
        class dataDocument : UIDocument {
            var data:Data? = nil
            override func load(fromContents contents: Any, ofType typeName: String?) throws {
                guard let contents = contents as? Data else { return }
                data = contents
            }
        }
        let document = dataDocument(fileURL: url)
        document.open { result in
            guard result, let data = document.data else {
                completion(nil)
                return
            }
            completion(data)
        }
    }
    fileprivate static func ReadOuterNovel(novelID:String, fileFormat:OuterNovelFileAttributes.FileFormat, completion: @escaping ((_ content:String?, _ fileURL:URL?)->Void)) {
        guard let attributes = GetOuterNovelAttributes(novelID: novelID) else {
            completion(nil, nil)
            return
        }
        print("format: \(attributes.fileFormat ?? -1) novel: \(novelID)")
        var isStale = false
        guard let bookmarkUrl = try? URL(resolvingBookmarkData: attributes.bookmark, bookmarkDataIsStale: &isStale), isStale == false else {
            print("can not read bookmark. error decode bookmarkUrl or isStale != false")
            completion(nil, nil)
            return
        }
        let scope = bookmarkUrl.startAccessingSecurityScopedResource()
        defer {
            if scope {
                bookmarkUrl.stopAccessingSecurityScopedResource()
            }
        }
        func convertDataToString(data:Data) -> String? {
            if let string = String(data: data, encoding: .utf8) {
                return string
            }
            var nsString:NSString?
            let encodingValue = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &nsString, usedLossyConversion: nil)
            if encodingValue != 0 {
                let encoding = String.Encoding(rawValue: encodingValue)
                return String(data: data, encoding: encoding)
            }
            return nil
        }
        func convertPDFDataToString(data:Data) -> String? {
            return NiftyUtility.BinaryPDFToString(data: data)
        }
        func convertRTFDataToString(data:Data) -> String? {
            return NiftyUtility.RTFDataToAttributedString(data: data)?.string
        }
        func convertHTMLDataToString(data:Data) -> String? {
            let (html, guessedEncoding) = NiftyUtility.decodeHTMLStringFrom(data: data, headerEncoding: NiftyUtility.DetectEncoding(data: data))
            if let html = html {
                return NiftyUtility.HTMLToString(htmlString: html)
            }
            return NiftyUtility.HTMLDataToString(htmlData: data, encoding: guessedEncoding ?? .utf8)
        }
        
        ReadFileUrlWithCompletionHandler(url: bookmarkUrl, completion: { data in
            guard let data = data else {
                completion(nil, bookmarkUrl)
                return
            }
            print("format: \(fileFormat.stringValue)")
            let content:String?
            switch fileFormat {
            case .plainText:
                content = convertDataToString(data: data)
            case .html:
                content = convertHTMLDataToString(data: data)
            case .pdf:
                content = convertPDFDataToString(data: data)
            case .rtf:
                content = convertRTFDataToString(data: data)
            default:
                print("unknown format")
                content = nil
            }
            completion(content, bookmarkUrl)
        })
    }
    static func IsRegisteredOuterNovel(novelID:String) -> Bool {
        return GetOuterNovelAttributes(novelID: novelID) != nil
    }
    static func CheckAndUpdateRgisterdOuterNovel(novelID:String) {
        guard let attribute = GetOuterNovelAttributes(novelID: novelID), attribute.isNeedCheckUpdate != false else { return }
        guard CheckOuterNovelIsModified(novelID: novelID) else { return }
        ReadOuterNovel(novelID: novelID, fileFormat: attribute.rawFileFormat) { (content, fileURL) in
            guard let content = content?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            let separatedText = NiftyUtility.CheckShouldSeparate(text: content)
            RealmUtil.RealmBlock { realm in
                if attribute.importOptionSeparated, let separatedText = separatedText, separatedText.count > 1 {
                    RealmUtil.WriteWith(realm: realm) { realm in
                        // StoryBulk を上書きする事で SpeechViewController で表示を更新させようと思ったのだけれど、
                        // うまいことイベントが飛ばないぽいのでいっそのことStoryBulkは全部消してしまって
                        // その削除イベントで本棚に戻す、みたいな残念制御をしています(´・ω・`)
                        //RealmStoryBulk.RemoveStoryChapterAndAfterWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: separatedText.count))
                        RealmStoryBulk.RemoveAllStoryWith(realm: realm, novelID: novelID)
                        _ = RealmNovel.OverrideStoryContentArrayWith(realm: realm, novelID: novelID, contentArray: separatedText)
                    }
                }else{
                    RealmUtil.WriteWith(realm: realm) { realm in
                        //RealmStoryBulk.RemoveStoryChapterAndAfterWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 2))
                        RealmStoryBulk.RemoveAllStoryWith(realm: realm, novelID: novelID)
                        var story = Story()
                        story.novelID = novelID
                        story.chapterNumber = 1
                        story.content = content.replacingOccurrences(of: "\u{00}", with: "")
                        RealmStoryBulk.SetStoryWith(realm: realm, story: story)
                    }
                }
            }
            if let fileURL = fileURL {
                _ = UpdateOuterNovelFileAttributesOnlySizeAndDate(novelID: novelID, fileUrl: fileURL)
            }
        }
    }
    #endif

    // 個々のOS間(場合によってはOSバージョン間)で、同じ名前(?)の話者に別のIdentity文字列が定義されている場合があり、
    // iCloud同期をしている場合や別のOS間でのバックアップファイルの適用をすることで、
    // 同じ話者名なのにIdentity文字列が違う事で話者を選択できない場合がある。
    // これを回避するために、同じ名前で登録されているIdentity文字列についてリストを作って登録しておくことで
    // このリスト内であれば同じ話者であると仮定して設定できるようにする。
    // なお、この呼出は同期的に終了させるために default値 を持ち、初回のアクセス時やデータが取得できなかった時にはその値を返すようにしている。
    // これは、この関数が呼び出されるのは発話周りに関係する事になり、その呼出でネットワーク遅延(最大10秒とか)の「待ち」が入るのを良しとしない事からくる。
    static func GetVoiceIdentifierChangeTable() -> [[String]] {
        let targetURLString = "https://limura.github.io/NovelSpeaker/data/SpeakerConvertTable-Version1.json"
        let cacheFileName = "SpeakerConvertTable-Version1.json"
        let cacheFileExpireTimeinterval:Double = 60*60*24
        let defaultResult:[[String]] = [
            ["com.apple.ttsbundle.siri_O-ren_ja-JP_premium", "com.apple.ttsbundle.siri_female_ja-JP_premium"],
            ["com.apple.voice.enhanced.ja-JP.Kyoko", "com.apple.ttsbundle.Kyoko-premium", "com.apple.speech.synthesis.voice.kyoko.premium"],
            ["com.apple.voice.enhanced.ja-JP.Otoya", "com.apple.ttsbundle.Otoya-premium", "com.apple.speech.synthesis.voice.otoya.premium"],
            ["com.apple.ttsbundle.siri_O-ren_ja-JP_compact", "com.apple.ttsbundle.siri_female_ja-JP_compact"],
            ["com.apple.voice.compact.ja-JP.Kyoko", "com.apple.ttsbundle.Kyoko-compact"],
            ["com.apple.ttsbundle.siri_Hattori_ja-JP_compact", "com.apple.ttsbundle.siri_male_ja-JP_compact"],
            ["com.apple.voice.compact.ja-JP.Otoya", "com.apple.ttsbundle.Otoya-compact"]
        ]
        guard let changeTableURL = URL(string: targetURLString) else {
            return defaultResult
        }
        // 怪しくキャッシュファイルから読み込んで、HTTPリクエストはその後に勝手に出すようにします。
        let result:[[String]]
        if let cachedData = NiftyUtility.GetCachedHttpGetCachedData(url: changeTableURL, cacheFileName: cacheFileName, expireTimeinterval: cacheFileExpireTimeinterval), let table = try? JSONDecoder().decode([[String]].self, from: cachedData) {
            result = table
        }else{
            result = defaultResult
        }
        // 単にキャッシュファイルを更新するためだけの呼び出しです。
        NiftyUtility.FileCachedHttpGet(url: changeTableURL, cacheFileName: cacheFileName, expireTimeinterval: cacheFileExpireTimeinterval, successAction: nil, failedAction: nil)
        return result
    }

    @objc static func ForceStopSpeech() {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { realm in
                StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true)
            }
        }
    }
    /// Lossy only for this optional extension: invalid catalog data must not disable older RemoteConfig fields.
    struct IrodoriRemoteCatalogPayload: Decodable {
        let data: Data?
        init(from decoder: Decoder) throws {
            if let value=try? JSONValue(from:decoder),let encoded=try? JSONEncoder().encode(value),encoded.count <= 1024*1024 {data=encoded} else {data=nil}
        }
        private enum JSONValue: Codable {
            case object([String:JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null
            init(from decoder:Decoder) throws {
                guard decoder.codingPath.count <= 16 else {throw NSError(domain:"IrodoriCatalog",code:1)}
                let c=try decoder.singleValueContainer()
                if c.decodeNil() {self = .null}
                else if let x=try? c.decode(Bool.self) {self = .bool(x)}
                else if let x=try? c.decode(String.self),x.utf8.count <= 131072 {self = .string(x)}
                else if let x=try? c.decode(Double.self),x.isFinite {self = .number(x)}
                else if let x=try? c.decode([JSONValue].self),x.count <= 128 {self = .array(x)}
                else if let x=try? c.decode([String:JSONValue].self),x.count <= 64 {self = .object(x)}
                else {throw NSError(domain:"IrodoriCatalog",code:2)}
            }
            func encode(to encoder:Encoder) throws {
                var c=encoder.singleValueContainer()
                switch self {case .null:try c.encodeNil();case .bool(let x):try c.encode(x);case .number(let x):try c.encode(x);case .string(let x):try c.encode(x);case .array(let x):try c.encode(x);case .object(let x):try c.encode(x)}
            }
        }
    }
    struct NovelSpeakerRemoteConfig : Decodable {
        var novelSpeakerSiteInfoCSVURL:String?
        var privacyTrackingBlockTargetHostArray:[String]?
        /// VOICEVOX の音声モデル(VVM)カタログの置き場所。
        /// 実体はアプリにも同梱してあるので、取れなくても VOICEVOX が使えなくなる事は無い。
        /// VVMが増えた時にアプリ更新を待たせないために、後から差し替えられるようにしてある。
        /// (SiteInfo CSV と同じく「設定にはURLだけ、量のあるデータは別ファイル」の形)
        var voicevoxVoiceModelCatalogURL:String?
        var irodoriModelCatalog:IrodoriRemoteCatalogPayload?
        var irodoriModelCatalogData:Data? {irodoriModelCatalog?.data}
    }
    private static let novelSpeakerRemoteConfigURL = URL(string: "https://raw.githubusercontent.com/limura/NovelSpeaker/gh-pages/data/NovelSpeakerRemoteConfig.json")
    private static let novelSpeakerRemoteConfigCacheFileName = "NovelSpeakerRemoteConfigCache"
    private static func CreateDefaultNovelSpeakerRemoteConfig() -> NovelSpeakerRemoteConfig {
        return NovelSpeakerRemoteConfig(
            privacyTrackingBlockTargetHostArray: []
        )
    }
    private static func OverrideDefaultSettingForNovelSpeakerRemoteConfig(_ config:NovelSpeakerRemoteConfig) -> NovelSpeakerRemoteConfig {
        let defaultSetting = CreateDefaultNovelSpeakerRemoteConfig()
        var remoteConfig = config
        if remoteConfig.privacyTrackingBlockTargetHostArray == nil {
            remoteConfig.privacyTrackingBlockTargetHostArray = defaultSetting.privacyTrackingBlockTargetHostArray
        }
        return remoteConfig
    }
    private static func GetNovelSpeakerRemoteConfigFromCache() -> NovelSpeakerRemoteConfig {
        let defaultSetting = CreateDefaultNovelSpeakerRemoteConfig()
        guard let url = novelSpeakerRemoteConfigURL else {
            return defaultSetting
        }
        let decoder = JSONDecoder()
        guard let cachedData = NiftyUtility.GetCachedHttpGetCachedData(url: url, cacheFileName: novelSpeakerRemoteConfigCacheFileName, expireTimeinterval: nil),
              let cacheRemoteConfig = try? decoder.decode(NovelSpeakerRemoteConfig.self, from: cachedData) else {
            return defaultSetting
        }
        return OverrideDefaultSettingForNovelSpeakerRemoteConfig(cacheRemoteConfig)
    }
    #if !os(watchOS)
    // Keep support routing separate from the six-hour cache used by other settings.
    // The fetch contains no report data; only Mail receives the draft and attachments.
    enum SupportRecipient {
        static let defaultAddress = "limuraproducts@gmail.com"
        private static let cacheKey = "NovelSpeakerLastSupportEmailAddress"

        private static func validatedAddress(_ value: Any?) -> String? {
            guard let raw = value as? String,
                  raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let address = raw.trimmingCharacters(in: .whitespaces)
            guard address.utf8.count <= 254 else { return nil }
            let pattern = #"[A-Za-z0-9_+'%-]+(?:\.[A-Za-z0-9_+'%-]+)*@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\.[A-Za-z]{2,63}"#
            guard address.range(of: pattern, options: .regularExpression) == address.startIndex..<address.endIndex,
                  let at = address.firstIndex(of: "@"), address[..<at].utf8.count <= 64 else { return nil }
            return address
        }

        static func resolve(defaults: UserDefaults, fetch: () async throws -> Data) async -> String {
            do {
                let data = try await fetch()
                if let config = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let address = validatedAddress(config["supportEmailAddress"])
                    // A successfully loaded config with no usable override restores the built-in destination.
                    if let address { defaults.set(address, forKey: cacheKey) }
                    else { defaults.removeObject(forKey: cacheKey) }
                    return address ?? defaultAddress
                }
            } catch {
                // The last valid destination remains available without a network connection.
            }
            return validatedAddress(defaults.string(forKey: cacheKey)) ?? defaultAddress
        }

        static func fetchConfig() async throws -> Data {
            guard let url = NovelSpeakerUtility.novelSpeakerRemoteConfigURL else { throw URLError(.badURL) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 3
            configuration.timeoutIntervalForResource = 3
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  response.url == url, data.count <= 1_048_576 else { throw URLError(.badServerResponse) }
            return data
        }
    }
    #endif

    static func GetNovelSpeakerRemoteConfigAsync() async -> NovelSpeakerRemoteConfig {
        return await withCheckedContinuation { continuation in
            GetNovelSpeakerRemoteConfig { config in
                continuation.resume(returning:config)
            }
        }
    }
    static func GetNovelSpeakerRemoteConfig(completion: @escaping (NovelSpeakerRemoteConfig)->Void) {
        let defaultSetting = CreateDefaultNovelSpeakerRemoteConfig()
        guard let url = novelSpeakerRemoteConfigURL else {
            completion(defaultSetting)
            return
        }
        let expireTimeInterval:TimeInterval = 60*60*6
        NiftyUtility.FileCachedHttpGet(url: url, cacheFileName: novelSpeakerRemoteConfigCacheFileName, expireTimeinterval: expireTimeInterval) { data in
            let decoder = JSONDecoder()
            var remoteConfig:NovelSpeakerRemoteConfig
            if let httpRemoteConfig = try? decoder.decode(NovelSpeakerRemoteConfig.self, from: data) {
                remoteConfig = httpRemoteConfig
            } else {
                guard let cachedData = NiftyUtility.GetCachedHttpGetCachedData(url: url, cacheFileName: novelSpeakerRemoteConfigCacheFileName, expireTimeinterval: nil), let cacheRemoteConfig = try? decoder.decode(NovelSpeakerRemoteConfig.self, from: cachedData) else {
                    completion(defaultSetting)
                    return false
                }
                completion(OverrideDefaultSettingForNovelSpeakerRemoteConfig(cacheRemoteConfig))
                return false // デコードできなかったので false を返してキャッシュの上書きは許さないことにします
            }
            
            completion(OverrideDefaultSettingForNovelSpeakerRemoteConfig(remoteConfig))
            return true
        } failedAction: { err in
            let decoder = JSONDecoder()
            guard let cachedData = NiftyUtility.GetCachedHttpGetCachedData(url: url, cacheFileName: novelSpeakerRemoteConfigCacheFileName, expireTimeinterval: nil), let cacheRemoteConfig = try? decoder.decode(NovelSpeakerRemoteConfig.self, from: cachedData) else {
                completion(defaultSetting)
                return
            }
            completion(OverrideDefaultSettingForNovelSpeakerRemoteConfig(cacheRemoteConfig))
        }
    }
#if !os(watchOS)
    private static let privacyTrackingBlockRuleListIdentifier = "NovelSpeakerPrivacyTrackingBlockRules"
    private static var cachedPrivacyTrackingBlockRuleList:WKContentRuleList? = nil
    private static var cachedPrivacyTrackingBlockTargetHostArray:[String]? = nil
    private static var isPrivacyTrackingBlockRuleListPreloadStarted = false
    private static var isPrivacyTrackingBlockRuleListRefreshRunning = false
    private static var privacyTrackingBlockRuleListRefreshTimer:Timer? = nil
    private static func NormalizePrivacyTrackingBlockTargetHostArray(_ targetHostArray:[String]) -> [String] {
        let allowedCharacterSet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
        return Array(Set(targetHostArray.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter {
            guard !$0.isEmpty else { return false }
            let normalizedHost:String
            if $0.hasPrefix("*.") {
                normalizedHost = String($0.dropFirst(2))
            }else{
                normalizedHost = $0
            }
            return !normalizedHost.isEmpty
                && !normalizedHost.hasPrefix(".")
                && !normalizedHost.hasSuffix(".")
                && normalizedHost.rangeOfCharacter(from: allowedCharacterSet.inverted) == nil
        })).sorted()
    }

    private static func GeneratePrivacyTrackingBlockRuleListJSON(targetHostArray:[String]) -> String {
        let normalizedHostArray = NormalizePrivacyTrackingBlockTargetHostArray(targetHostArray)
        let ruleArray:[[String:Any]] = normalizedHostArray.compactMap { host in
            let targetHost:String
            let isWildcard:Bool
            if host.hasPrefix("*.") {
                targetHost = String(host.dropFirst(2))
                isWildcard = true
            }else{
                targetHost = host
                isWildcard = false
            }
            let escapedHost = NSRegularExpression.escapedPattern(for: targetHost)
            let urlFilter:String
            if isWildcard {
                urlFilter = "^https?://([^/]+\\.)?\(escapedHost)/"
            }else{
                urlFilter = "^https?://\(escapedHost)/"
            }
            return [
                "trigger": [
                    "url-filter": urlFilter,
                ],
                "action": [
                    "type": "block",
                ],
            ]
        }
        guard let ruleArrayData = try? JSONSerialization.data(withJSONObject: ruleArray, options: []),
              let ruleArrayJSON = String(data: ruleArrayData, encoding: .utf8) else {
            return "[]"
        }
        return ruleArrayJSON
    }
    private static func LoadPrivacyTrackingBlockRuleList(targetHostArray:[String], completion:@escaping (WKContentRuleList?)->Void) {
        let normalizedHostArray = NormalizePrivacyTrackingBlockTargetHostArray(targetHostArray)
        if normalizedHostArray.isEmpty {
            //print("PrivacyBlockTrace: compile skipped hosts=[]")
            completion(nil)
            return
        }
        if cachedPrivacyTrackingBlockTargetHostArray == normalizedHostArray, let ruleList = cachedPrivacyTrackingBlockRuleList {
            //print("PrivacyBlockTrace: compile cache_hit hosts=\(normalizedHostArray.joined(separator: ","))")
            completion(ruleList)
            return
        }
        let ruleListJSON = GeneratePrivacyTrackingBlockRuleListJSON(targetHostArray: normalizedHostArray)
        DispatchQueue.main.async {
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: privacyTrackingBlockRuleListIdentifier, encodedContentRuleList: ruleListJSON) { ruleList, error in
                if let error = error {
                    print("PrivacyBlockTrace: compile failed hosts=\(normalizedHostArray.joined(separator: ",")) error=\(error.localizedDescription)")
                    AppInformationLogger.AddLog(message: "Failed to compile privacy tracking block rule list", appendix: ["error": error.localizedDescription], isForDebug: true)
                    completion(nil)
                    return
                }
                cachedPrivacyTrackingBlockTargetHostArray = normalizedHostArray
                cachedPrivacyTrackingBlockRuleList = ruleList
                //print("PrivacyBlockTrace: compile success hosts=\(normalizedHostArray.joined(separator: ","))")
                completion(ruleList)
            }
        }
    }
    static func RefreshPrivacyTrackingBlockRuleListIfNeeded(completion:(()->Void)? = nil) {
        if isPrivacyTrackingBlockRuleListRefreshRunning {
            completion?()
            return
        }
        isPrivacyTrackingBlockRuleListRefreshRunning = true
        GetNovelSpeakerRemoteConfig { remoteConfig in
            let targetHostArray = remoteConfig.privacyTrackingBlockTargetHostArray ?? []
            LoadPrivacyTrackingBlockRuleList(targetHostArray: targetHostArray) { _ in
                isPrivacyTrackingBlockRuleListRefreshRunning = false
                completion?()
            }
        }
    }
    static func PreloadPrivacyTrackingBlockRuleListIfNeeded() {
        if isPrivacyTrackingBlockRuleListPreloadStarted {
            return
        }
        isPrivacyTrackingBlockRuleListPreloadStarted = true
        let initialHostArray = GetNovelSpeakerRemoteConfigFromCache().privacyTrackingBlockTargetHostArray ?? []
        LoadPrivacyTrackingBlockRuleList(targetHostArray: initialHostArray) { _ in
            // キャッシュファイルからの設定(またはdefault value)で
            // cachedPrivacyTrackingBlockTargetHostArray と cachedPrivacyTrackingBlockRuleList が更新れた
            // ので、次はちゃんとキャッシュを更新するために GetNovelSpeakerRemoteConfig でもう一回 privacyTrackingBlockTargetHostArray を読み込みます
            GetNovelSpeakerRemoteConfig { remoteConfig in
                let targetHostArray = remoteConfig.privacyTrackingBlockTargetHostArray ?? []
                let normalizedInitialHostArray = NormalizePrivacyTrackingBlockTargetHostArray(initialHostArray)
                let normalizedTargetHostArray = NormalizePrivacyTrackingBlockTargetHostArray(targetHostArray)
                if normalizedInitialHostArray == normalizedTargetHostArray {
                    return
                }
                LoadPrivacyTrackingBlockRuleList(targetHostArray: targetHostArray) { _ in
                    // nothing to do.
                }
            }
        }
    }
    static func StartPrivacyTrackingBlockRuleListRefreshTimerIfNeeded() {
        NiftyUtility.DispatchSyncMainQueue {
            if privacyTrackingBlockRuleListRefreshTimer != nil {
                return
            }
            let timer = Timer.scheduledTimer(withTimeInterval: 60*60*6, repeats: true) { _ in
                RefreshPrivacyTrackingBlockRuleListIfNeeded()
            }
            RunLoop.main.add(timer, forMode: .common)
            privacyTrackingBlockRuleListRefreshTimer = timer
        }
    }
    static func ApplyPrivacyTrackingBlockRuleIfNeeded(to configuration:WKWebViewConfiguration) {
        guard let ruleList = cachedPrivacyTrackingBlockRuleList else {
            print("PrivacyBlockTrace: apply skipped reason=no_cached_rule")
            return
        }
        let hosts = cachedPrivacyTrackingBlockTargetHostArray?.joined(separator: ",") ?? ""
        NiftyUtility.DispatchSyncMainQueue {
            configuration.userContentController.add(ruleList)
        }
        //print("PrivacyBlockTrace: apply success hosts=\(hosts)")
    }
#endif

    /* AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
    static let isDisableWillSpeakRangeKey = "isDisableWillSpeakRange"
    static func GetIsDisableWillSpeakRange() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [isDisableWillSpeakRangeKey: false])
        return defaults.bool(forKey: isDisableWillSpeakRangeKey)
    }
    static func SetIsDisableWillSpeakRange(isDisable:Bool) {
        let defaults = UserDefaults.standard
        defaults.set(isDisable, forKey: isDisableWillSpeakRangeKey)
        defaults.synchronize()
    }

    static let MoreSplitTargetsMinimumCountKey = "MoreSplitTargetsMinimumCountKey"
    static func GetMoreSplitTargetsMinimumCount() -> Int {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [MoreSplitTargetsMinimumCountKey: 50])
        return defaults.integer(forKey: MoreSplitTargetsMinimumCountKey)
    }
    static func SetMoreSplitTargetsMinimumCount(newValue:Int) {
        let defaults = UserDefaults.standard
        defaults.set(newValue, forKey: MoreSplitTargetsMinimumCountKey)
        defaults.synchronize()
    }
    */
    
    static let IsCarPlayModeToVoicePromptKey = "IsCarPlayModeToVoicePromptKey"
    static func IsCarPlayModeToVoicePrompt() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsCarPlayModeToVoicePromptKey: false])
        return defaults.bool(forKey: IsCarPlayModeToVoicePromptKey)
    }
    static func SetIsCarPlayModeToVoicePrompt(IsCarPlayModeToVoicePrompt:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(IsCarPlayModeToVoicePrompt, forKey: IsCarPlayModeToVoicePromptKey)
        defaults.synchronize()
    }

    static let BarButtonItemSpacingKey = "BarButtonItemSpacingKey"
    static func GetBarButtonItemSpacing() -> Float {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [BarButtonItemSpacingKey: 8])
        return defaults.float(forKey: BarButtonItemSpacingKey)
    }
    static func SetBarButtonItemSpacing(BarButtonItemSpacing:Float){
        let defaults = UserDefaults.standard
        defaults.setValue(BarButtonItemSpacing, forKey: BarButtonItemSpacingKey)
        defaults.synchronize()
    }

    // ナビゲーションバーの安定した左右端を測り、表示できる操作を配分する。
    enum UpperButtonBarLayout {
        // controllerごとの確認状態。古いsceneや画面の値は共有しない。
        final class LeadingProbe {
            private var samples = UpperButtonBarBudget.StableLeadingMeasurement()
            private var context = ""
            private var retries = 0
            private var pending = false
            private var epoch = 0
            private var recoveryBursts = 6
            private var recovering = false
            private let scheduleRetry: (@escaping () -> Void) -> Void
            private(set) var usesFallback = false
            private(set) var diagnostic = "pending"
            private(set) var candidateRects: [CGRect] = []

            init(scheduleRetry: @escaping (@escaping () -> Void) -> Void = {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: $0)
            }) { self.scheduleRetry = scheduleRetry }

            func restartAfterExternalEvent() {
                epoch += 1; samples = UpperButtonBarBudget.StableLeadingMeasurement()
                retries = 0; pending = false; recoveryBursts = 6; recovering = false
                usesFallback = false; diagnostic = "pending"
            }

            // 生の計測と再試行状態を分離し、late valid/旧callback/有限回復を単体検証できるようにする。
            func resolve(context key: String, value: UpperButtonBarBudget.LeadingMeasurement?,
                         active: @escaping () -> Bool, retry: @escaping () -> Void) -> UpperButtonBarBudget.LeadingMeasurement? {
                guard active() else { return nil }
                if context != key { restartAfterExternalEvent(); context = key }
                if usesFallback && !recovering {
                    guard value != nil, recoveryBursts > 0 else { return nil }
                    recoveryBursts -= 1; recovering = true; retries = 0
                    samples = UpperButtonBarBudget.StableLeadingMeasurement()
                }
                if let result = samples.observe(value, context: key) {
                    retries = 0; recovering = false; usesFallback = false
                    return result
                }
                if retries >= 6 { usesFallback = true; recovering = false; return nil }
                if !pending {
                    pending = true; retries += 1
                    let savedEpoch = epoch
                    scheduleRetry { [weak self] in
                        guard let self, self.epoch == savedEpoch else { return }
                        self.pending = false
                        guard active() else { return }
                        retry()
                    }
                }
                return nil
            }

            func resolve(controller: UIViewController, stableRightEdge: CGFloat? = nil, retry: @escaping () -> Void) -> UpperButtonBarBudget.LeadingMeasurement? {
                guard let window = controller.viewIfLoaded?.window, let nav = controller.navigationController,
                      nav.topViewController === controller, nav.navigationBar.window === window else { return nil }
                let bar = nav.navigationBar
                let key = "\(ObjectIdentifier(window))|\(ObjectIdentifier(controller.navigationItem))|\(window.bounds)|\(bar.convert(bar.bounds, to: window))|\(bar.safeAreaInsets)|\(bar.layoutMargins)|\(controller.traitCollection.preferredContentSizeCategory.rawValue)|\(controller.traitCollection.horizontalSizeClass.rawValue)|\(controller.traitCollection.verticalSizeClass.rawValue)|\(controller.navigationItem.hidesBackButton)|\(String(describing: bar.backItem.map { ObjectIdentifier($0) }))|\(NovelSpeakerUtility.IsNeedOverrideTabBarTraits())|right=\(String(describing: stableRightEdge))"
                var currentCandidates: [CGRect] = []
                let measurement = leadingMeasurement(controller: controller, stableRightEdge: stableRightEdge, candidateObserver: { currentCandidates = $0 })
                candidateRects = currentCandidates
                let scale = window.screen.scale
                func rounded(_ rect: CGRect) -> CGRect { UpperButtonBarBudget.quantizedLeadingRect(rect, scale: scale) }
                let value: UpperButtonBarBudget.LeadingMeasurement? = measurement.value.map {
                    switch $0 {
                    case .noBack: return .noBack
                    case .owned(let rect): return .owned(rounded(rect))
                    case .backSameRow(let rect): return .backSameRow(rounded(rect))
                    case .backSeparateRow(let rect): return .backSeparateRow(rounded(rect))
                    case .observedOutsideRight(let rect): return .observedOutsideRight(rounded(rect))
                    }
                }
                let result = resolve(context: key, value: value, active: { [weak controller, weak window] in
                    guard let controller, let window else { return false }
                    return controller.viewIfLoaded?.window === window && controller.navigationController?.topViewController === controller
                }, retry: retry)
                diagnostic = result.map { $0.stabilityKey } ?? "fallback:\(measurement.reason):exhausted=\(usesFallback)"
                return result
            }
        }

        private static func leadingItems(_ item: UINavigationItem) -> [UIBarButtonItem] {
            var items = item.leftBarButtonItems ?? []
            if #available(iOS 16.0, *) { items += item.leadingItemGroups.flatMap { $0.barButtonItems } }
            var seen: Set<ObjectIdentifier> = []
            return items.filter { seen.insert(ObjectIdentifier($0)).inserted }
        }

        private static func completeFrame(_ view: UIView, bar: UINavigationBar, window: UIWindow) -> CGRect? {
            guard visible(view, in: window) else { return nil }
            let rect = view.convert(view.bounds, to: bar)
            guard [rect.minX, rect.minY, rect.width, rect.height].allSatisfy({ $0.isFinite }),
                  rect.width > 1, rect.height > 1 else { return nil }
            var ancestor = view.superview
            while let node = ancestor, node !== window {
                if node.clipsToBounds {
                    let clip = node.convert(node.bounds, to: bar)
                    guard rect.minX >= clip.minX - 0.5, rect.maxX <= clip.maxX + 0.5,
                          rect.minY >= clip.minY - 0.5, rect.maxY <= clip.maxY + 0.5 else { return nil }
                }
                ancestor = node.superview
            }
            return rect
        }

        static func leadingMeasurement(controller: UIViewController, preferPublicItemFrames: Bool = true, stableRightEdge: CGFloat? = nil,
                                       candidateObserver: (([CGRect]) -> Void)? = nil)
            -> (value: UpperButtonBarBudget.LeadingMeasurement?, reason: String) {
            guard let window = controller.viewIfLoaded?.window, let nav = controller.navigationController,
                  nav.topViewController === controller, nav.navigationBar.topItem === controller.navigationItem,
                  nav.navigationBar.window === window, nav.transitionCoordinator == nil,
                  controller.transitionCoordinator == nil, controller.presentedViewController == nil else { return (nil, "inactiveOrTransition") }
            let bar = nav.navigationBar
            guard visible(bar, in: window), bar.bounds.width > 1, bar.bounds.height > 1 else { return (nil, "barInvisible") }
            let ownLeft = leadingItems(controller.navigationItem)
            if !ownLeft.isEmpty {
                var frames: [CGRect] = []
                for item in ownLeft {
                    guard let custom = item.customView, let rect = completeFrame(custom, bar: bar, window: window),
                          rect.intersects(bar.bounds), rect.minX >= bar.bounds.minX - 0.5,
                          rect.maxX <= bar.bounds.maxX - max(0, bar.safeAreaInsets.right) + 0.5 else { return (nil, "ownedLeftUnavailableOrClipped") }
                    if #available(iOS 17.0, *), preferPublicItemFrames, let publicRect = item.frame(in: bar),
                       abs(publicRect.minX - rect.minX) > 0.5 || abs(publicRect.maxX - rect.maxX) > 0.5 { return (nil, "ownedLeftPublicMismatch") }
                    frames.append(rect)
                }
                return (.owned(frames.dropFirst().reduce(frames[0]) { $0.union($1) }), "owned")
            }
            // 戻るなしと取得不能は別状態。実際の前画面と公開backItemを両方確認する。
            guard let index = nav.viewControllers.firstIndex(where: { $0 === controller }) else { return (nil, "stackMismatch") }
            if index == 0 || controller.navigationItem.hidesBackButton { return (.noBack, "noBack") }
            guard let backItem = bar.backItem, backItem === nav.viewControllers[index - 1].navigationItem,
                  let right = rightBarCustomView(for: controller.navigationItem),
                  let rightRect = completeFrame(right, bar: bar, window: window), rightRect.intersects(bar.bounds) else { return (nil, "previousOrRightUnavailable") }
            guard let content = controller.viewIfLoaded, !bar.isDescendant(of: content) else { return (nil, "contentOwnsBar") }
            var owned: [UIView] = [right, content]
            var items = controller.navigationItem.rightBarButtonItems ?? []
            if #available(iOS 16.0, *) {
                items += controller.navigationItem.trailingItemGroups.flatMap { $0.barButtonItems }
                items += controller.navigationItem.pinnedTrailingGroup?.barButtonItems ?? []
            }
            owned += items.compactMap { $0.customView }
            if let title = controller.navigationItem.titleView { owned.append(title) }
            let band = CGRect(x: 0, y: 0, width: window.bounds.width,
                              height: min(window.bounds.height, bar.convert(bar.bounds, to: window).maxY + 128))
            let tabRegion = upperTabBudget(viewController: controller)?.occupied
            var visited = 0, incomplete = false
            var candidates: [CGRect] = []
            func carriesCurrentTitle(_ view: UIView) -> Bool {
                guard let title = controller.navigationItem.title, !title.isEmpty else { return false }
                var inspected = 0
                func search(_ node: UIView, depth: Int) -> Bool {
                    guard inspected < 64, depth < 12 else { return false }
                    inspected += 1
                    if node.accessibilityLabel == title || (node as? UILabel)?.text == title || (node as? UIButton)?.title(for: .normal) == title { return true }
                    return node.subviews.contains { search($0, depth: depth + 1) }
                }
                return search(view, depth: 0)
            }
            func walk(_ view: UIView, depth: Int) {
                guard visited < 2048, depth < 64 else { incomplete = true; return }
                visited += 1
                if owned.contains(where: { view === $0 || view.isDescendant(of: $0) }) { return }
                let hostsOwn = owned.contains { $0.isDescendant(of: view) }
                if view is UIControl, !hostsOwn, view.isUserInteractionEnabled, !carriesCurrentTitle(view),
                   let rect = completeFrame(view, bar: bar, window: window),
                   view.convert(view.bounds, to: window).intersects(band), UpperButtonBarBudget.isBackControlShape(rect),
                   tabRegion.map({ !$0.intersects(rect) }) ?? true {
                    // 同じ小さなwrapper領域だけを含める。大きなhost/別controlを含むancestorは使わない。
                    var occupied = rect
                    var ancestor = view.superview
                    while let node = ancestor, node !== bar, node !== window,
                          let outer = completeFrame(node, bar: bar, window: window),
                          UpperButtonBarBudget.isBackControlShape(outer), outer.contains(rect),
                          !owned.contains(where: { $0.isDescendant(of: node) }) {
                        occupied = occupied.union(outer)
                        ancestor = node.superview
                    }
                    candidates.append(occupied)
                }
                for child in view.subviews { walk(child, depth: depth + 1) }
            }
            walk(window, depth: 0)
            candidateObserver?(candidates)
            guard !incomplete else { return (nil, "incompleteTree") }
            guard let value = UpperButtonBarBudget.classifyBackRectangles(candidates, right: rightRect, complete: !incomplete, stableRightEdge: stableRightEdge) else { return (nil, "ambiguousMissingOrRow:count=\(candidates.count)") }
            switch value {
            case .backSameRow: return (value, "backSameRow")
            case .backSeparateRow: return (value, "backSeparateRow")
            case .observedOutsideRight: return (value, "observedOutsideRight")
            default: return (nil, "invalidClassification")
            }
        }

        final class RightEdgeProbe {
            private var samples = UpperButtonBarBudget.StableRightEdge()
            private var context = ""
            private var retries = 0
            private var retryPending = false
            private var epoch = 0
            private var recoveryBurstsRemaining = 6
            private var recovering = false
            private let scheduleRetry: (@escaping () -> Void) -> Void
            private(set) var usesBootstrap = false

            init(scheduleRetry: @escaping (@escaping () -> Void) -> Void = {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: $0)
            }) {
                self.scheduleRetry = scheduleRetry
            }

            // 再表示/設定変更だけで再開する。通常のlayout/assign/trimからは呼ばない。
            func restartAfterExternalEvent() {
                epoch += 1
                samples = UpperButtonBarBudget.StableRightEdge()
                retries = 0
                retryPending = false
                recoveryBurstsRemaining = 6
                recovering = false
                usesBootstrap = false
            }

            func resolve(controller: UIViewController, retry: @escaping () -> Void) -> CGFloat? {
                guard let window = controller.viewIfLoaded?.window,
                      let nav = controller.navigationController,
                      nav.topViewController === controller,
                      nav.navigationBar.window === window,
                      nav.navigationBar.topItem === controller.navigationItem else { return nil }
                let bar = nav.navigationBar
                let key = "\(ObjectIdentifier(window))|\(window.bounds)|\(bar.convert(bar.bounds, to: window))|\(bar.safeAreaInsets)|\(bar.layoutMargins)|\(controller.traitCollection.preferredContentSizeCategory.rawValue)|\(controller.traitCollection.verticalSizeClass.rawValue)|\(controller.traitCollection.horizontalSizeClass.rawValue)"
                if context != key {
                    restartAfterExternalEvent()
                    context = key
                }
                let edge = nav.transitionCoordinator == nil ? trailingRightEdge(controller: controller) : nil
                if usesBootstrap && !recovering {
                    // 退避中も後から有効になったframeは読める。nilではタイマーを追加しない。
                    // 回復→拡張→退避が自己誘発しても、同じepoch内の回復burstは有限。
                    guard edge != nil, recoveryBurstsRemaining > 0 else { return nil }
                    recoveryBurstsRemaining -= 1
                    recovering = true
                    retries = 0
                    samples = UpperButtonBarBudget.StableRightEdge()
                }
                let scale = window.screen.scale
                let stable = samples.observe(edge.map { floor($0 * scale) / scale }, context: key)
                if let stable {
                    retries = 0
                    recovering = false
                    usesBootstrap = false
                    // 安定しただけでは回復burst予算を補充しない。
                    return stable
                }
                if edge == nil && retries >= 6 && nav.transitionCoordinator == nil {
                    usesBootstrap = true
                    recovering = false
                    return nil
                }
                if !retryPending && retries < 6 {
                    retryPending = true
                    retries += 1
                    let scheduledEpoch = epoch
                    scheduleRetry { [weak self, weak controller] in
                        guard let self, self.epoch == scheduledEpoch else { return }
                        self.retryPending = false
                        guard let controller, controller.viewIfLoaded?.window != nil,
                              controller.navigationController?.topViewController === controller else { return }
                        retry()
                    }
                }
                return nil
            }
        }

        private static func visible(_ view: UIView, in window: UIWindow) -> Bool {
            guard view.window === window else { return false }
            var current: UIView? = view
            while let node = current {
                if node.isHidden || node.alpha <= 0.01 { return false }
                if node.layer.animationKeys()?.isEmpty == false { return false }
                if node === window { return true }
                current = node.superview
            }
            return false
        }

        // 自前customViewだけを対象とする。APIがnilでも可視な自前Viewなら同じ座標で測れる。
        // UIKitの内部Viewやクラス名からbar itemを探さない。
        static func trailingRightEdge(controller: UIViewController) -> CGFloat? {
            guard let window = controller.viewIfLoaded?.window,
                  let nav = controller.navigationController,
                  nav.topViewController === controller,
                  let bar = controller.navigationController?.navigationBar,
                  bar.window === window, bar.topItem === controller.navigationItem else { return nil }
            var item = controller.navigationItem.rightBarButtonItems?.last
            if #available(iOS 16.0, *), let pinned = controller.navigationItem.pinnedTrailingGroup?.barButtonItems.last {
                item = pinned
            }
            guard let item, let custom = item.customView, visible(custom, in: window),
                  visible(bar, in: window), custom.bounds.width >= 20, custom.bounds.height >= 20,
                  bar.bounds.width > 1, bar.bounds.height > 1 else { return nil }
            let own = custom.convert(custom.bounds, to: bar)
            func valid(_ frame: CGRect) -> Bool {
                [frame.minX, frame.minY, frame.width, frame.height].allSatisfy { $0.isFinite }
                    && frame.width >= 20 && frame.height >= 20 && frame.intersects(bar.bounds)
                    && frame.maxX <= bar.bounds.maxX + 0.5 && frame.maxX > bar.bounds.minX
            }
            guard valid(own) else { return nil }
            var frame = own
            if #available(iOS 17.0, *), let publicFrame = item.frame(in: bar), valid(publicFrame),
               abs(publicFrame.maxX - own.maxX) <= 0.5 {
                frame = publicFrame
            }
            // 祖先による右端のクリップは予算の根拠にしない。
            var ancestor = custom.superview
            while let node = ancestor, node !== window {
                if node.clipsToBounds {
                    let clip = node.convert(node.bounds, to: bar)
                    guard frame.maxX <= clip.maxX + 0.5, frame.intersects(clip) else { return nil }
                }
                ancestor = node.superview
            }
            return min(frame.maxX, bar.bounds.maxX - max(0, bar.safeAreaInsets.right))
        }

        static func rightBarCustomView(for navigationItem: UINavigationItem) -> UIView? {
            if let customView = navigationItem.rightBarButtonItem?.customView {
                return customView
            }
            if #available(iOS 16.0, *) {
                return navigationItem.pinnedTrailingGroup?.barButtonItems.first?.customView
            }
            return nil
        }

        // 上部タブ検出成功時だけ3画面で共用する。取得値は保存せず、サイズ/タブ変更後も再検出。
        // 外側24ptとタブとの12ptは既存の本棚配置方針。観測したタブ幅は定数にしない。
        static func upperTabBudget(viewController: UIViewController)
            -> (usable: CGRect, occupied: CGRect, spaces: UpperButtonBarBudget.TabSideSpaces, signature: String)? {
            guard case let .upper(occupied) = NovelSpeakerUtility.iPadUpperTabRegion(controller: viewController),
                  let bar = viewController.navigationController?.navigationBar else { return nil }
            let usable = bar.bounds.inset(by: bar.safeAreaInsets).insetBy(dx: 24, dy: 0)
            guard usable.width > 0, occupied.intersects(usable) else { return nil }
            let spaces = UpperButtonBarBudget.tabSideSpaces(usable: usable, occupied: occupied)
            let signature = "tree-upper usable=\(usable) occupied=\(occupied) leading=\(spaces.leading) trailing=\(spaces.trailing)"
            return (usable, occupied, spaces, signature)
        }

        // NavigationBar上で右側のcustomViewに割り当てられる幅を実測する。
        // UIScreen.main.bounds は、iPadのウインドウやDuoの開閉状態では対象Viewの
        // 座標系と一致しないため、ここではNavigationBarと同じWindow内の値だけを使う。
        static func measuredAvailableWidth(viewController: UIViewController, leadingReservedWidth: CGFloat, rightEdge: CGFloat, leadingMeasurement: UpperButtonBarBudget.LeadingMeasurement? = nil, gap: CGFloat = 4) -> (width: CGFloat, signature: String, isUpperTab: Bool)? {
            guard let view = viewController.viewIfLoaded,
                  let window = view.window,
                  let navigationBar = viewController.navigationController?.navigationBar,
                  navigationBar.window === window,
                  navigationBar.bounds.width > 1,
                  navigationBar.bounds.height > 1 else {
                return nil
            }

            if let upper = upperTabBudget(viewController: viewController) {
                let width = UpperButtonBarBudget.anchoredWidth(right: rightEdge, left: upper.occupied.maxX + 12)
                return (width, upper.signature + " right=\(rightEdge)", true)
            }
            // 検出不能/対象外では従来の公開TabBar・戻る予約による動作を維持する。
            let safeAreaRight = max(0, navigationBar.safeAreaInsets.right)
            var leftEdge = UpperButtonBarBudget.leadingEdge(leadingMeasurement, safe: navigationBar.bounds.inset(by: navigationBar.safeAreaInsets), fallbackReserve: leadingReservedWidth)

            // 検索ボタンなど、左側のcustomViewが実レイアウト済みならその右端を使う。
            // 初回レイアウト前は frame が0になるため、呼び出し側の保守的な値を残す。
            let leftBarFrames = leadingItems(viewController.navigationItem).compactMap { item -> CGRect? in
                guard let customView = item.customView, visible(customView, in: window), customView.bounds.width > 1 else { return nil }
                let frame = customView.convert(customView.bounds, to: navigationBar)
                return frame.maxX.isFinite && frame.intersects(navigationBar.bounds) ? frame : nil
            }
            if let leftBarMaxX = leftBarFrames.map(\.maxX).max() {
                leftEdge = max(leftEdge, leftBarMaxX + gap)
            }

            // iPadの上部TabBarがNavigationBar中央を占有する場合は、そこを
            // ボタン群が横切らないようにTabBarの右端を左側の境界として扱う。
            // Duoの右側縦TabBarはsafeAreaRight側にあるため、この条件から除外される。
            let tabFrame: CGRect? = {
                guard let tabBarController = viewController.tabBarController else { return nil }
                let tabBar = tabBarController.tabBar
                guard visible(tabBar, in: window) else { return nil }
                return tabBar.convert(tabBar.bounds, to: navigationBar)
            }()
            if let tabFrame,
               tabFrame.width > 1,
               tabFrame.height > 1,
               tabFrame.intersects(navigationBar.bounds),
               tabFrame.minX > leftEdge,
               tabFrame.maxX <= rightEdge + 0.5 {
                leftEdge = max(leftEdge, tabFrame.maxX + gap)
            }

            let width = max(0, rightEdge - leftEdge)
            let signature = [
                NSCoder.string(for: navigationBar.bounds),
                String(format: "safeRight=%.2f", safeAreaRight),
                String(format: "left=%.2f", leftEdge),
                leadingMeasurement?.stabilityKey ?? "leading=fallback",
                String(format: "right=%.2f", rightEdge),
                tabFrame.map { NSCoder.string(for: $0) } ?? "tab=nil",
                leftBarFrames.map { NSCoder.string(for: $0) }.joined(separator: ",")
            ].joined(separator: "|")
            return (width, signature, false)
        }

        /// 本文の描画方式に関わらず、同じ幅配分でツールバーを組み立てる。
        @MainActor
        final class ReaderBar {
            typealias Candidate = (buttons: [UIButton], playback: UIButton?, adopt: () -> Void)
            private static let buttonSize: CGFloat = 28
            private let rightProbe = RightEdgeProbe()
            private let leadingProbe = LeadingProbe()
            private var width: CGFloat = 0
            private var spacing: CGFloat = -1
            var signature: String?
            private weak var compactBackItem: UINavigationItem?
            private var savedBackDisplayMode: UINavigationItem.BackButtonDisplayMode?
            private weak var widthCap: NSLayoutConstraint?
            var needsUpdate = true

            func configureCompactBackButton(for controller: UIViewController) {
                guard compactBackItem == nil, let controllers = controller.navigationController?.viewControllers,
                      let index = controllers.firstIndex(where: { $0 === controller }), index > 0 else { return }
                let item = controllers[index - 1].navigationItem
                guard item.backBarButtonItem == nil else { return }
                compactBackItem = item
                savedBackDisplayMode = item.backButtonDisplayMode
                item.backButtonDisplayMode = .minimal
            }

            func restoreBackButtonDisplay() {
                if let item = compactBackItem, item.backButtonDisplayMode == .minimal, let mode = savedBackDisplayMode {
                    item.backButtonDisplayMode = mode
                }
                compactBackItem = nil
                savedBackDisplayMode = nil
            }

            func restartProbes() {
                rightProbe.restartAfterExternalEvent()
                leadingProbe.restartAfterExternalEvent()
            }

            func update(on controller: UIViewController, retry: @escaping () -> Void,
                        refresh: () -> Void, makeCandidate: () -> Candidate) {
                guard let window = controller.viewIfLoaded?.window, window.bounds.width > 1,
                      let bar = controller.navigationController?.navigationBar, bar.window === window else { return }
                let nowWidth = window.bounds.width
                let edge = rightProbe.resolve(controller: controller, retry: retry)
                // 初回は「…」を置いて測る。遷移中に端が取れなくなっても既存の配分を縮めない。
                guard edge != nil || signature == nil || rightProbe.usesBootstrap else { return }
                let leading = leadingProbe.resolve(controller: controller, stableRightEdge: edge, retry: retry)
                let compactHeight = controller.traitCollection.verticalSizeClass == .compact
                let reserve = UIFontMetrics(forTextStyle: .headline).scaledValue(
                    for: compactBackItem == nil ? 88 : 44, compatibleWith: controller.traitCollection)
                let leftReserve = max(16, bar.layoutMargins.left - bar.safeAreaInsets.left)
                    + reserve + 12 + (compactHeight ? 24 : 0)
                let measured = edge.flatMap {
                    measuredAvailableWidth(viewController: controller, leadingReservedWidth: leftReserve,
                                           rightEdge: $0, leadingMeasurement: leading)
                }
                let nowSignature = measured?.signature ?? "bootstrap"
                let available = max(Self.buttonSize, measured?.width ?? Self.buttonSize)
                let nowSpacing = CGFloat(NovelSpeakerUtility.GetBarButtonItemSpacing())
                let sameWidth = abs(width - nowWidth) < 0.000001
                let sameSpacing = abs(spacing - nowSpacing) < 0.000001
                if !needsUpdate && sameWidth && sameSpacing && signature == nowSignature { return }

                let candidate = makeCandidate()
                let buttons = candidate.buttons
                let selection = UpperButtonBarBudget.select(widths: Array(repeating: Self.buttonSize, count: buttons.count),
                                                            spacing: nowSpacing, available: available)
                var visible = Array(buttons[selection.visible])
                if !selection.overflow.isEmpty {
                    visible.insert(Self.moreButton(for: buttons[selection.overflow], playback: candidate.playback), at: 0)
                }
                width = nowWidth
                spacing = nowSpacing
                signature = nowSignature
                needsUpdate = false

                let item = controller.navigationItem
                if sameWidth && sameSpacing,
                   let stack = rightBarCustomView(for: item)?.subviews.first as? UIStackView {
                    let mounted = stack.arrangedSubviews.compactMap { $0 as? UIButton }
                    if mounted.count == visible.count && zip(mounted, visible).allSatisfy({ Self.haveSameActions($0.0, $0.1) }) {
                        widthCap?.constant = available
                        refresh()
                        return
                    }
                }

                candidate.adopt()
                let barItem: UIBarButtonItem?
                if visible.isEmpty {
                    barItem = nil
                    widthCap = nil
                } else {
                    let stack = UIStackView(arrangedSubviews: visible)
                    stack.axis = .horizontal
                    stack.alignment = .center
                    stack.spacing = nowSpacing
                    stack.translatesAutoresizingMaskIntoConstraints = false
                    let container = UIView()
                    container.translatesAutoresizingMaskIntoConstraints = false
                    container.addSubview(stack)
                    let cap = container.widthAnchor.constraint(lessThanOrEqualToConstant: available)
                    NSLayoutConstraint.activate([
                        cap,
                        stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                        stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                        stack.topAnchor.constraint(equalTo: container.topAnchor),
                        stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
                    ])
                    widthCap = cap
                    barItem = UIBarButtonItem(customView: container)
                }
                if #available(iOS 26.0, *) {
                    // UIKit側の「…」では customView 内の操作を扱えないので、右端に固定する。
                    item.rightBarButtonItem = nil
                    item.pinnedTrailingGroup = barItem.map { UIBarButtonItemGroup.fixedGroup(representativeItem: nil, items: [$0]) }
                } else {
                    item.rightBarButtonItem = barItem
                }
                refresh()
            }

            private static func moreButton(for buttons: ArraySlice<UIButton>, playback: UIButton?) -> UIButton {
                let actions = buttons.map { button in
                    let identifier: String
                    if button === playback { identifier = "reader.playback" }
                    else {
                        switch button.accessibilityIdentifier {
                        case "ReaderAudioColorsToggle": identifier = "reader.audioColors"
                        case "ReaderGenerationUpper": identifier = "reader.generation"
                        default: identifier = button.accessibilityIdentifier ?? UUID().uuidString
                        }
                    }
                    return UIAction(title: button.accessibilityLabel ?? "", image: button.image(for: .normal),
                                    identifier: UIAction.Identifier(identifier), attributes: button.isEnabled ? [] : [.disabled]) { _ in
                        button.sendActions(for: .touchUpInside)
                    }
                }
                let button = UIButton(type: .system)
                button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
                button.menu = UIMenu(children: actions)
                button.showsMenuAsPrimaryAction = true
                button.accessibilityLabel = NSLocalizedString("SpeechViewController_moreButton_AccessibilityLabel", comment: "隠れたメニュー項目を表示する")
                button.translatesAutoresizingMaskIntoConstraints = false
                let width = button.widthAnchor.constraint(equalToConstant: buttonSize)
                let height = button.heightAnchor.constraint(equalToConstant: buttonSize)
                width.priority = UILayoutPriority(999)
                height.priority = UILayoutPriority(999)
                NSLayoutConstraint.activate([width, height])
                return button
            }

            private static func haveSameActions(_ lhs: UIButton, _ rhs: UIButton) -> Bool {
                let event = UIControl.Event.touchUpInside
                let targets = lhs.allTargets
                return targets == rhs.allTargets
                    && targets.allSatisfy { lhs.actions(forTarget: $0, forControlEvent: event) == rhs.actions(forTarget: $0, forControlEvent: event) }
                    && lhs.menu?.children.map(\.title) == rhs.menu?.children.map(\.title)
            }
        }

    }

    // SiteInfo エディタの「スプレッドシート用にコピー」ボタンを表示するか。
    // 通常は作者しか使わないので既定 OFF。設定タブのデバッグメニューで ON にした時だけ表示する。
    static let IsSiteInfoEditorSpreadsheetCopyEnabledKey = "IsSiteInfoEditorSpreadsheetCopyEnabledKey"
    static func GetIsSiteInfoEditorSpreadsheetCopyEnabled() -> Bool {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [IsSiteInfoEditorSpreadsheetCopyEnabledKey: false])
        return defaults.bool(forKey: IsSiteInfoEditorSpreadsheetCopyEnabledKey)
    }
    static func SetIsSiteInfoEditorSpreadsheetCopyEnabled(isEnabled:Bool){
        let defaults = UserDefaults.standard
        defaults.setValue(isEnabled, forKey: IsSiteInfoEditorSpreadsheetCopyEnabledKey)
        defaults.synchronize()
    }

}

#if !os(watchOS)
// 「他の小説にこのページを追加する」「この小説を別の小説の末尾に追加する」で使う、
// 小説の末尾へページ(章)を追加する共通処理。
extension NovelSpeakerUtility {
    // 追加先小説(targetNovelID)の末尾に content/subtitle を持つ新しいページを1つ追加する。
    // 追加先が URL 型なら story.url に「追加先小説の末尾ページの URL」を引き継がせ、以降の更新確認が
    // 追加先自身のサイトで続くようにする(EditBookViewController.insertNewChapter と同じ考え方)。
    // Write transaction の外から呼ぶ(内部で RealmBlock/WriteWith する)。返り値は成否。
    @discardableResult
    static func AppendPageToNovelTail(targetNovelID: String, content: String, subtitle: String) -> Bool {
        return RealmUtil.RealmBlock { (realm) -> Bool in
            var result = false
            RealmUtil.WriteWith(realm: realm) { (realm) in
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: targetNovelID) else { return }
                let inheritedURL: String? = novel.type == .URL ? novel.lastDownloadURLWith(realm: realm) : nil
                result = appendOneStory(realm: realm, targetNovel: novel, content: content, subtitle: subtitle, inheritedURL: inheritedURL)
            }
            return result
        }
    }

    // コピー元小説(sourceNovelID)の全ページを、追加先小説(targetNovelID)の末尾へ順にコピーする。
    // 追加される全ページの url には「追加先(コピー先)小説の末尾ページの URL」を設定する(コピー元の url は引き継がない)。
    // 追加先の更新確認が追加先自身のサイトで続けられるようにするため。返り値は成否。
    @discardableResult
    static func AppendAllPagesToNovelTail(sourceNovelID: String, targetNovelID: String) -> Bool {
        return RealmUtil.RealmBlock { (realm) -> Bool in
            guard RealmNovel.SearchNovelWith(realm: realm, novelID: sourceNovelID) != nil else { return false }
            // コピー元の全ページを章順で読み出す(bulk 単位でまとめて読む)。
            var sourceStories:[Story] = []
            RealmStoryBulk.SearchAllStoryFor(realm: realm, novelID: sourceNovelID) { story in
                sourceStories.append(story)
            }
            sourceStories.sort { $0.chapterNumber < $1.chapterNumber }
            if sourceStories.isEmpty { return false }
            var result = false
            RealmUtil.WriteWith(realm: realm) { (realm) in
                guard let targetNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: targetNovelID) else { return }
                // 追加先の(追加前の)末尾ページ URL。URL 型のときのみ全ページに引き継ぐ。
                let inheritedURL: String? = targetNovel.type == .URL ? targetNovel.lastDownloadURLWith(realm: realm) : nil
                result = appendStoriesToTailBulkWise(realm: realm, targetNovel: targetNovel, sourceStories: sourceStories, inheritedURL: inheritedURL)
            }
            return result
        }
    }

    // Write transaction の中で使う。targetNovel の末尾に1ページ追加する。
    private static func appendOneStory(realm: RealmSwift.Realm, targetNovel: RealmNovel, content: String, subtitle: String, inheritedURL: String?) -> Bool {
        var story = Story()
        story.novelID = targetNovel.novelID
        story.chapterNumber = (targetNovel.lastChapterNumber ?? 0) + 1
        story.content = content
        story.subtitle = subtitle
        if let url = inheritedURL {
            story.url = url
        }
        return RealmStoryBulk.InsertStoryWith(realm: realm, story: story)
    }

    // Write transaction の中で使う。targetNovel の末尾へ、RealmStoryBulk 単位でまとめてページを追記する。
    // 1ページずつ InsertStoryWith を呼ぶと毎回 bulk の読み書きと novel 更新が走って遅いので、
    // 詰める先の bulk を確定させて bulk ごとに一度だけ書き込む。
    private static func appendStoriesToTailBulkWise(realm: RealmSwift.Realm, targetNovel: RealmNovel, sourceStories: [Story], inheritedURL: String?) -> Bool {
        let novelID = targetNovel.novelID
        var nextChapterNumber = (targetNovel.lastChapterNumber ?? 0) + 1
        var index = 0
        let count = sourceStories.count
        while index < count {
            let bulkChapterNumber = RealmStoryBulk.CalcBulkChapterNumber(chapterNumber: nextChapterNumber)
            // 末尾の未満杯 bulk があれば読み込んで追記、無ければ新規作成。
            let existingBulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: nextChapterNumber)
            var storyArray:[Story] = existingBulk?.LoadStoryArray() ?? []
            // この bulk が受け持つ章(bulkChapterNumber+1 .. bulkChapterNumber+bulkCount)まで詰める。
            while index < count, RealmStoryBulk.CalcBulkChapterNumber(chapterNumber: nextChapterNumber) == bulkChapterNumber {
                var story = Story()
                story.novelID = novelID
                story.chapterNumber = nextChapterNumber
                story.content = sourceStories[index].content
                story.subtitle = sourceStories[index].subtitle
                if let url = inheritedURL {
                    story.url = url
                }
                storyArray.append(story)
                nextChapterNumber += 1
                index += 1
            }
            let bulk = existingBulk ?? RealmStoryBulk()
            if existingBulk == nil {
                bulk.id = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: bulkChapterNumber)
                bulk.novelID = novelID
                bulk.chapterNumber = bulkChapterNumber
            }
            bulk.OverrideStoryListAsset(storyArray: storyArray)
            realm.add(bulk, update: .modified)
        }
        // 末尾章IDを更新(InsertStoryWith と同じ後処理)。
        targetNovel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: nextChapterNumber - 1)
        targetNovel.lastDownloadDate = Date(timeIntervalSinceNow: -1)
        targetNovel.lastReadDate = Date(timeIntervalSinceNow: 0)
        realm.add(targetNovel, update: .modified)
        // 変更した bulk がキャッシュに残っていると古い内容が返るので破棄しておく。
        RealmStoryBulk.bulkStoryArrayCacheID = nil
        RealmStoryBulk.bulkStoryArrayCache = nil
        return true
    }
}
#endif


#if !os(watchOS)
/// Import may finish while startup notices are still presented. Keep the result
/// until a normal foreground screen can actually present it; do not stack it on
/// a notice whose dismissal would also remove the import result.
@MainActor
enum IrodoriImportResultPresenter {
    private struct Result {
        let id = UUID()
        let title: String
        let message: String
    }
    private static var pending: [Result] = []
    private static var worker: Task<Void, Never>?

    static func readyController(_ root: UIViewController) -> UIViewController? {
        guard root.viewIfLoaded?.window != nil, root.presentedViewController == nil,
              !root.isBeingPresented, !root.isBeingDismissed, root.transitionCoordinator == nil else { return nil }
        if let tabs = root as? UITabBarController {
            return tabs.selectedViewController.flatMap { readyController($0) }
        }
        if let navigation = root as? UINavigationController {
            return navigation.visibleViewController.flatMap { readyController($0) }
        }
        return root
    }
    static func readyController(in window: UIWindow, registeredRoot: UIViewController?) -> UIViewController? {
        // Migration presents the real application root rather than replacing its window root.
        if let registeredRoot, registeredRoot.viewIfLoaded?.window === window {
            return readyController(registeredRoot)
        }
        return window.rootViewController.flatMap { readyController($0) }
    }
    static func enqueue(title: String, message: String) {
        pending.append(Result(title: title, message: message))
        guard worker == nil else { return }
        worker = Task { @MainActor in
            defer { worker = nil }
            while let result = pending.first {
                if UIApplication.shared.applicationState == .active,
                   let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive }),
                   let window = scene.windows.first(where: { $0.isKeyWindow && $0.windowLevel == .normal }),
                   let controller = readyController(in: window, registeredRoot: NiftyUtility.GetRegisterdToplevelViewController()) {
                    NiftyUtility.EasyDialogOneButton(viewController: controller, title: result.title,
                        message: result.message, buttonTitle: nil, buttonAction: nil) { _ in
                            pending.removeAll { $0.id == result.id }
                        }
                }
                // No expiry: the user may read the startup notice for several minutes.
                // Retain only the small result, never its archive or security-scoped URL.
                if !pending.isEmpty { try? await Task.sleep(nanoseconds: 250_000_000) }
            }
        }
    }
}
#endif

/// Portable crop bytes only: no originals, local ordering ledger, account IDs,
/// CloudKit metadata or deletion history. All member names derive from UUIDs.
enum ManualDialoguePortraitBackup {
    static let key="dialogue_portrait_crops_v1"
    static let totalLimit=64*1024*1024
    static let maxFiles=1024
    struct Entry {
        let id:UUID
        let crop:ManualDialogueUserImageStore.Crop
    }
    static func export(store:ManualDialogueUserImageStore,to directory:URL)throws->[[String:Any]] {
        let ids=store.ids()
        guard ids.count<=maxFiles else{throw ManualDialogueUserImageStore.Failure.tooLarge}
        guard !ids.isEmpty else{return []}
        let folder=directory.appendingPathComponent(key,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        var total=0,result:[[String:Any]]=[]
        for id in ids {
            guard let crop=try store.localCrop(id) else{continue}
            guard crop.data.count<=totalLimit-total else{throw ManualDialogueUserImageStore.Failure.tooLarge}
            total+=crop.data.count
            try crop.data.write(to:folder.appendingPathComponent(id.uuidString).appendingPathExtension(crop.ext),options:.atomic)
            result.append(["id":id.uuidString,"ext":crop.ext,"pixels":crop.pixels,"bytes":crop.data.count,"digest":crop.digest])
        }
        return result
    }
    static func preflight(_ raw:Any?,directory:URL?)throws->[Entry] {
        guard let raw else{return []}
        guard let rows=raw as? [[String:Any]],rows.count<=maxFiles else{throw ManualDialogueUserImageStore.Failure.invalidImage}
        guard !rows.isEmpty else{return []}
        guard let folder=directory?.appendingPathComponent(key,isDirectory:true) else{throw ManualDialogueUserImageStore.Failure.invalidImage}
        let root=try folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard root.isDirectory==true,root.isSymbolicLink != true else{throw ManualDialogueUserImageStore.Failure.invalidImage}
        var ids=Set<UUID>(),total=0
        return try rows.map {row in
            guard Set(row.keys)==["id","ext","pixels","bytes","digest"],
                  let raw=row["id"] as? String,let id=UUID(uuidString:raw),id.uuidString==raw,ids.insert(id).inserted,
                  let ext=row["ext"] as? String,["jpg","png"].contains(ext),
                  let pixels=row["pixels"] as? Int,(1...512).contains(pixels),
                  let bytes=row["bytes"] as? Int,(1...ManualDialogueUserImageStore.maximumTransferBytes).contains(bytes),bytes<=totalLimit-total,
                  let digest=row["digest"] as? String,digest.utf8.count==64
            else{throw ManualDialogueUserImageStore.Failure.invalidImage}
            let url=folder.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
            let file=try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard file.isRegularFile==true,file.isSymbolicLink != true,file.fileSize==bytes else{throw ManualDialogueUserImageStore.Failure.invalidImage}
            let data=try Data(contentsOf:url)
            guard data.count==bytes else{throw ManualDialogueUserImageStore.Failure.invalidImage}
            _=try ManualDialogueUserImageStore.validatedTransfer(data,ext:ext,pixels:pixels,digest:digest)
            total+=bytes
            return Entry(id:id,crop:.init(data:data,ext:ext,pixels:pixels,digest:digest))
        }
    }
    static func install(_ entries:[Entry],store:ManualDialogueUserImageStore)throws->[UUID:UUID] {
        func write()throws->[UUID:UUID] {
            var remaps:[UUID:UUID]=[:]
            for entry in entries {
                let restored=try store.restoreBackupCrop(entry.crop,id:entry.id)
                if restored != entry.id {remaps[entry.id]=restored}
            }
            return remaps
        }
        // Serialize the final file/ledger writes with the image editor and
        // sync coordinator. Do not hold the Realm transaction while waiting.
        guard !entries.isEmpty else{return [:]}
        if Thread.isMainThread {return try write()}
        return try DispatchQueue.main.sync(execute:write)
    }
}
