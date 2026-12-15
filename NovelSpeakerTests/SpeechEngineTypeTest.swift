//
//  SpeechEngineTypeTest.swift
//  NovelSpeakerTests
//
//  「この読み替えをどの音声合成に適用するか」の判定。
//
//  ★ここを間違えると被害が大きい。
//  標準の読み替え辞書(5000件超)は AVSpeechSynthesizer の癖を避けるために
//  作られたものが多く(「実際」→「"実際"」と引用符で囲う等)、VOICEVOX に
//  当てると余計な記号が読まれて不自然になる。
//  逆に厳しくし過ぎると、読み替えが丸ごと効かなくなる。
//

import XCTest
@testable import NovelSpeaker

class SpeechEngineTypeTest: XCTestCase {

    // NovelSpeakerUtility.SpeechModSetting(JSON用)と名前が同じなので、明示して区別する。
    private func mod(_ types: [SpeechEngineType]) -> NovelSpeaker.SpeechModSetting {
        return NovelSpeaker.SpeechModSetting(before: "橋", after: "ハシ", isUseRegularExpression: false,
                                             targetSpeechEngineTypeArray: types)
    }

    // 未指定(これまでのバージョンで作られたデータは全部これ)は、どこにでも適用する。
    // ここを「どこにも適用しない」と読むと、更新した瞬間に全員の読み替えが死ぬ。
    func testEmptyMeansEveryEngine() {
        XCTAssertTrue(mod([]).isAppliedTo(speechEngineType: "AVSpeechSynthesizer"))
        XCTAssertTrue(mod([]).isAppliedTo(speechEngineType: "VOICEVOX"))
    }

    // 明示的な「すべて」も同じく全部に適用する。
    func testAnyMeansEveryEngine() {
        XCTAssertTrue(mod([.any]).isAppliedTo(speechEngineType: "AVSpeechSynthesizer"))
        XCTAssertTrue(mod([.any]).isAppliedTo(speechEngineType: "VOICEVOX"))
    }

    // ★本題。端末の音声専用の読み替えを VOICEVOX に当ててはいけない。
    func testAVSpeechOnlyIsNotAppliedToVoicevox() {
        XCTAssertTrue(mod([.avSpeechSynthesizer]).isAppliedTo(speechEngineType: "AVSpeechSynthesizer"))
        XCTAssertFalse(mod([.avSpeechSynthesizer]).isAppliedTo(speechEngineType: "VOICEVOX"))
    }

    func testVoicevoxOnlyIsNotAppliedToAVSpeech() {
        XCTAssertTrue(mod([.voicevox]).isAppliedTo(speechEngineType: "VOICEVOX"))
        XCTAssertFalse(mod([.voicevox]).isAppliedTo(speechEngineType: "AVSpeechSynthesizer"))
    }

    // 知らないエンジンには適用する側に倒す。
    // 落とす側に倒すと、エンジンが増えた時にそのエンジンでだけ読み替えが
    // 全部効かなくなり、利用者からは原因の分からない不具合に見える。
    func testUnknownEngineIsTreatedAsApplicable() {
        XCTAssertTrue(mod([.avSpeechSynthesizer]).isAppliedTo(speechEngineType: "SomeFutureEngine"))
    }

    // MARK: - 文字列との対応

    // 話者設定の type に入っている文字列と往復できる事。
    // ここがずれると、読み替えが誰にも適用されなくなる。
    func testTypeStringRoundTrip() {
        for type in SpeechEngineType.selectableTypes {
            guard let text = type.typeString else {
                XCTFail("選べるエンジンには必ず type 文字列がある")
                continue
            }
            XCTAssertEqual(SpeechEngineType(typeString: text), type)
        }
        XCTAssertNil(SpeechEngineType.any.typeString, "「すべて」は特定のエンジンを指さない")
        XCTAssertNil(SpeechEngineType(typeString: "AVSpeechSynthesiser"), "綴り違いを受け付けてはいけない")
    }

    // 保存される数値。既存データを読み違えないよう、値を固定しておく。
    func testRawValuesAreStable() {
        XCTAssertEqual(SpeechEngineType.any.rawValue, 0)
        XCTAssertEqual(SpeechEngineType.avSpeechSynthesizer.rawValue, 1)
        XCTAssertEqual(SpeechEngineType.voicevox.rawValue, 2)
    }

    func testGeneratedAudioControlsRequireAnAvailableOptionalEngine() {
        XCTAssertFalse(SpeechLanguageEngineCatalog.offersGeneratedAudioSettings(
            voicevox: false, irodori: false, allowsOptionalFeatures: true))
        XCTAssertTrue(SpeechLanguageEngineCatalog.offersGeneratedAudioSettings(
            voicevox: true, irodori: false, allowsOptionalFeatures: true))
        XCTAssertTrue(SpeechLanguageEngineCatalog.offersGeneratedAudioSettings(
            voicevox: false, irodori: true, allowsOptionalFeatures: true))
        XCTAssertFalse(SpeechLanguageEngineCatalog.offersGeneratedAudioSettings(
            voicevox: true, irodori: true, allowsOptionalFeatures: false))
    }

    func testSpeakerSubtitleUsesTheSystemVoiceDisplayNameNotAnImplementationName() {
        let expected = SpeechEngineType.avSpeechSynthesizer.localizedName
        XCTAssertNotEqual(expected, "AVSpeechSynthesizer")
        XCTAssertEqual(SpeakerSettingsSummary.engineDisplayName(forStoredType: "AVSpeechSynthesizer"), expected)
        XCTAssertEqual(SpeakerSettingsSummary.engineDisplayName(forStoredType: "AVSpeechSynthesizer "), expected)
        XCTAssertEqual(SpeakerSettingsSummary.engineDisplayName(forStoredType: "IRODORI"), "Irodori-TTS")
    }

    // MARK: - 保存する形への正規化

    // 「今ある全部」を並べて保存すると、将来エンジンが増えた時に
    // その新しいエンジンだけ除外された状態になってしまう。
    func testSelectingEverythingIsStoredAsAny() {
        let normalized = CreateSpeechModSettingViewControllerSwift.normalizeForStorage(SpeechEngineType.selectableTypes)
        XCTAssertEqual(normalized, [.any])
    }

    func testSelectingOneIsStoredAsItself() {
        XCTAssertEqual(CreateSpeechModSettingViewControllerSwift.normalizeForStorage([.voicevox]), [.voicevox])
    }

    func testAnyStaysAny() {
        XCTAssertEqual(CreateSpeechModSettingViewControllerSwift.normalizeForStorage([.any, .voicevox]), [.any])
    }

    // MARK: - 標準の読み替え辞書のJSON

    func testJSONTagIsDecoded() {
        let json = """
        [{"before":"魔石","after":"ませき","targetSpeechEngineTypeArray":["AVSpeechSynthesizer"]},
         {"before":"黒剣","after":"コッケン","targetSpeechEngineTypeArray":["any"]},
         {"before":"未確認","after":"みかくにん"}]
        """
        guard let decoded = try? JSONDecoder().decode([NovelSpeakerUtility.SpeechModSetting].self,
                                                      from: Data(json.utf8)) else {
            XCTFail("読めなかった")
            return
        }
        XCTAssertEqual(decoded[0].speechEngineTypes, [.avSpeechSynthesizer])
        XCTAssertEqual(decoded[1].speechEngineTypes, [.any])
        // ★未指定は「まだ確認していない」。空のままにして、従来どおりの推測に任せる。
        // ここを「すべて」と読むと、まだ聞いて確かめていない2000件以上が
        // 一斉に VOICEVOX へ適用されてしまう。
        XCTAssertEqual(decoded[2].speechEngineTypes, [])
    }

    func testUnknownJSONTagIsIgnored() {
        let json = """
        [{"before":"あ","after":"い","targetSpeechEngineTypeArray":["SomeFutureEngine","VOICEVOX"]}]
        """
        guard let decoded = try? JSONDecoder().decode([NovelSpeakerUtility.SpeechModSetting].self,
                                                      from: Data(json.utf8)) else {
            XCTFail("読めなかった")
            return
        }
        XCTAssertEqual(decoded[0].speechEngineTypes, [.voicevox])
    }
    // MARK: - 指定が無い時に何が効くか

    // ★ここを間違えると被害が大きいので、実データで確かめる。
    //
    // 対象エンジンをデータで持つ前に作られた読み替えは全部「指定なし」になる。
    // その時に何が効くかは、標準の読み替え辞書のタグと読み替え後の中身で決まる。

    private func effectiveTypes(before: String, after: String, isRegexp: Bool = false,
                                stored: [SpeechEngineType] = []) -> [SpeechEngineType] {
        let setting = RealmSpeechModSetting()
        setting.before = before
        setting.after = after
        setting.isUseRegularExpression = isRegexp
        setting.targetSpeechEngineTypeArray.append(objectsIn: stored.map({ $0.rawValue }))
        return NovelSpeakerUtility.EffectiveSpeechEngineTypes(of: setting)
    }

    // 自分で選んだ指定が最優先。推測に上書きされてはいけない。
    func testStoredValueWins() {
        XCTAssertEqual(effectiveTypes(before: "実際", after: "\"実際\"", stored: [.any]), [.any])
        XCTAssertEqual(effectiveTypes(before: "橋", after: "ハシ", stored: [.voicevox]), [.voicevox])
    }

    // ★利用者が自分で足した読み替えでも、引用符で囲う細工が入っていたら
    // VOICEVOX には当てない。標準辞書と同じ細工をしている可能性が高く、
    // そのまま渡すと引用符が読まれてしまう。
    func testQuotedReplacementIsKeptAwayFromVoicevox() {
        XCTAssertEqual(effectiveTypes(before: "ほげ", after: "\"ほげ\""), [.avSpeechSynthesizer])
    }

    // 普通の読み替えは今までどおり全部に適用する(空 = 未指定 = すべて)。
    func testPlainUserReplacementAppliesToEveryEngine() {
        XCTAssertEqual(effectiveTypes(before: "ほげ", after: "ホゲ"), [])
    }

    // 標準の読み替え辞書に同じ内容がある場合。
    // タグが付いていなければ「まだ VOICEVOX で確かめていない」ので端末の音声だけ。
    func testUntaggedDefaultEntryStaysOnAVSpeechSynthesizer() {
        // バンドルの JSON にある、VOICEVOX の確認がまだ済んでいない物。
        // 「黒剣」は現在 VOICEVOX 対象としてタグ付けされているため、別の未確認項目を使う。
        XCTAssertEqual(effectiveTypes(before: "鶏ガラ", after: "トリガラ"), [.avSpeechSynthesizer])
    }
    // MARK: - 一度だけの書き込み

    // ★利用者が自分で選んだ指定を潰してはいけない。
    func testMigrationDoesNotTouchExplicitChoices() {
        let before = "移行テスト用-自分で選んだ-\(UUID().uuidString)"
        RealmUtil.Write { realm in
            let setting = RealmSpeechModSetting()
            setting.before = before
            setting.after = "\"かっこつき\""   // 判定なら端末の音声だけになる内容
            setting.setSpeechEngineTypes([.voicevox])
            realm.add(setting, update: .modified)
        }
        defer { deleteSetting(before: before) }

        UserDefaults.standard.set(0, forKey: NovelSpeakerUtility.speechModEngineTypeMigrationVersionKey)
        NovelSpeakerUtility.MigrateSpeechModEngineTypesIfNeeded()

        RealmUtil.RealmBlock { realm in
            guard let setting = RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before) else {
                XCTFail("消えている")
                return
            }
            XCTAssertEqual(setting.speechEngineTypes, [.voicevox], "自分で選んだ指定が上書きされている")
        }
    }

    // 指定の無い物には、判定した結果が書き込まれる。
    // 「すべて」の時も空のままにしない(空だと次も照合してしまう)。
    func testMigrationWritesTheInferredValue() {
        let plain = "移行テスト用-ふつう-\(UUID().uuidString)"
        let quoted = "移行テスト用-かっこ-\(UUID().uuidString)"
        RealmUtil.Write { realm in
            let a = RealmSpeechModSetting()
            a.before = plain
            a.after = "フツウ"
            realm.add(a, update: .modified)
            let b = RealmSpeechModSetting()
            b.before = quoted
            b.after = "\"かっこつき\""
            realm.add(b, update: .modified)
        }
        defer {
            deleteSetting(before: plain)
            deleteSetting(before: quoted)
        }

        UserDefaults.standard.set(0, forKey: NovelSpeakerUtility.speechModEngineTypeMigrationVersionKey)
        NovelSpeakerUtility.MigrateSpeechModEngineTypesIfNeeded()

        RealmUtil.RealmBlock { realm in
            XCTAssertEqual(RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: plain)?.speechEngineTypes,
                           [.any], "「すべて」も明示的に書かれるべき")
            XCTAssertEqual(RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: quoted)?.speechEngineTypes,
                           [.avSpeechSynthesizer], "引用符入りは端末の音声だけになるべき")
        }
    }

    // 一度走ったら二度と走らない。
    func testMigrationRunsOnlyOnce() {
        UserDefaults.standard.set(0, forKey: NovelSpeakerUtility.speechModEngineTypeMigrationVersionKey)
        NovelSpeakerUtility.MigrateSpeechModEngineTypesIfNeeded()
        XCTAssertEqual(UserDefaults.standard.integer(forKey: NovelSpeakerUtility.speechModEngineTypeMigrationVersionKey),
                       NovelSpeakerUtility.speechModEngineTypeMigrationVersion)

        let before = "移行テスト用-二度目-\(UUID().uuidString)"
        RealmUtil.Write { realm in
            let setting = RealmSpeechModSetting()
            setting.before = before
            setting.after = "フツウ"
            realm.add(setting, update: .modified)
        }
        defer { deleteSetting(before: before) }
        NovelSpeakerUtility.MigrateSpeechModEngineTypesIfNeeded()
        RealmUtil.RealmBlock { realm in
            XCTAssertTrue(RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before)?.speechEngineTypes.isEmpty ?? false,
                          "済んでいるのにもう一度書き込んでいる")
        }
    }

    // 既に VOICEVOX 対応版で移行済みなら、標準辞書の再解釈をしない。
    func testMigrationDoesNotReinterpretStoredStandardChoice() {
        let before = "あいつ等"
        deleteSetting(before: before)
        RealmUtil.Write { realm in
            let setting = RealmSpeechModSetting()
            setting.before = before
            setting.after = "アイツラ"
            setting.setSpeechEngineTypes([.avSpeechSynthesizer])
            realm.add(setting, update: .modified)
        }
        defer { deleteSetting(before: before) }

        UserDefaults.standard.set(NovelSpeakerUtility.speechModEngineTypeMigrationVersion,
                                  forKey: NovelSpeakerUtility.speechModEngineTypeMigrationVersionKey)
        NovelSpeakerUtility.MigrateSpeechModEngineTypesIfNeeded()

        RealmUtil.RealmBlock { realm in
            XCTAssertEqual(RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before)?.speechEngineTypes,
                           [.avSpeechSynthesizer])
        }
    }

    // 実際の標準辞書全件について、初期登録・旧形式・移行後のいずれも削除できる。
    func testDefaultRemovalIncludesFreshLegacyAndMigratedEntries() {
        let defaults = Array(NovelSpeakerUtility.GetBundledDefaultSpeechModSettings().values)
        XCTAssertFalse(defaults.isEmpty)
        for mode in 0..<3 {
            let settings = defaults.map { entry -> RealmSpeechModSetting in
                let setting = RealmSpeechModSetting()
                setting.before = entry.before
                setting.after = entry.after
                setting.isUseRegularExpression = entry.isRegexp ?? false
                if mode != 0 {
                    let types = entry.speechEngineTypes
                    setting.setSpeechEngineTypes(mode == 2 && types.isEmpty ? [.avSpeechSynthesizer] : types)
                    setting.voicevoxPronunciation = entry.voicevoxPronunciation ?? ""
                    setting.voicevoxAccentType = entry.voicevoxAccentType ?? 0
                    setting.voicevoxWordPriority = entry.voicevoxWordPriority ?? VoicevoxUserDictionaryEntry.defaultPriority
                    setting.voicevoxWordType = entry.voicevoxWordType.map {
                        VoicevoxUserDictionaryWordType(jsonName: $0).rawValue
                    } ?? VoicevoxUserDictionaryWordType.properNoun.rawValue
                }
                return setting
            }
            XCTAssertEqual(NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
                settings, defaultSettings: defaults).count, settings.count, "登録状態: \(mode)")
        }
    }

    func testDefaultRemovalPreservesEditedSettings() throws {
        let defaults = Array(NovelSpeakerUtility.GetBundledDefaultSpeechModSettings().values)
        let entry = try XCTUnwrap(defaults.first { $0.before == "鶏ガラ" })
        let edits: [(RealmSpeechModSetting) -> Void] = [
            { $0.setSpeechEngineTypes([.voicevox]) },
            { $0.setSpeechEngineTypes([.any]) },
            { $0.voicevoxPronunciation = "トリガラ" },
            { $0.voicevoxAccentType = 1 },
            { $0.voicevoxWordPriority = 10 },
            { $0.voicevoxWordType = VoicevoxUserDictionaryWordType.commonNoun.rawValue },
            { $0.after = "別の読み" },
            { $0.isUseRegularExpression = true },
        ]
        for edit in edits {
            let setting = RealmSpeechModSetting()
            setting.before = entry.before
            setting.after = entry.after
            setting.setSpeechEngineTypes([.avSpeechSynthesizer])
            edit(setting)
            XCTAssertTrue(NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
                [setting], defaultSettings: defaults).isEmpty)
        }
    }

    // エンジンを明示した標準項目でも、VOICEVOX の設定を変更した行は消さない。
    func testDefaultRemovalPreservesEditedVoicevoxMetadataOnTaggedEntry() throws {
        let defaults = Array(NovelSpeakerUtility.GetBundledDefaultSpeechModSettings().values)
        let entry = try XCTUnwrap(defaults.first { $0.before == "黒剣" })
        let setting = RealmSpeechModSetting()
        setting.before = entry.before
        setting.after = entry.after
        setting.setSpeechEngineTypes(Array(entry.speechEngineTypes.reversed()))
        setting.voicevoxPronunciation = entry.voicevoxPronunciation ?? ""
        setting.voicevoxAccentType = entry.voicevoxAccentType ?? 0
        setting.voicevoxWordPriority = entry.voicevoxWordPriority ?? VoicevoxUserDictionaryEntry.defaultPriority
        setting.voicevoxWordType = entry.voicevoxWordType.map {
            VoicevoxUserDictionaryWordType(jsonName: $0).rawValue
        } ?? VoicevoxUserDictionaryWordType.properNoun.rawValue
        XCTAssertEqual(NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
            [setting], defaultSettings: defaults).count, 1)
        setting.voicevoxAccentType += 1
        XCTAssertTrue(NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
            [setting], defaultSettings: defaults).isEmpty)
    }

    // Irodori は独立した読み替えメタデータを持たず、対象エンジンで区別する。
    // 未指定の標準値と移行後の端末音声指定は削除し、Irodori を含む編集は保護する。
    func testDefaultRemovalDistinguishesAllIrodoriEngineSelections() throws {
        let defaults = Array(NovelSpeakerUtility.GetBundledDefaultSpeechModSettings().values)
        let entry = try XCTUnwrap(defaults.first { $0.before == "鶏ガラ" })
        let engines: [SpeechEngineType] = [.avSpeechSynthesizer, .voicevox, .irodori]
        var selections: [[SpeechEngineType]] = [[] , [.any]]
        for mask in 1..<8 {
            selections.append(engines.enumerated().compactMap { index, engine in
                mask & (1 << index) != 0 ? engine : nil
            })
        }
        for selection in selections {
            let setting = RealmSpeechModSetting()
            setting.before = entry.before
            setting.after = entry.after
            setting.setSpeechEngineTypes(selection)
            let removed = NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
                [setting], defaultSettings: defaults).count == 1
            XCTAssertEqual(removed, selection.isEmpty || selection == [.avSpeechSynthesizer],
                           "対象エンジン: \(selection)")
            let effective = NovelSpeakerUtility.EffectiveSpeechEngineTypes(of: setting)
            let runtime = NovelSpeaker.SpeechModSetting(from: setting, targetSpeechEngineTypeArray: effective)
            XCTAssertEqual(runtime.isAppliedTo(speechEngineType: "IRODORI"),
                           selection.contains(.irodori) || selection.contains(.any))
        }
    }

    // 配信辞書が Irodori 対応になっても、同値の行を残し続けない。
    func testDefaultRemovalMatchesIrodoriJSONAndPreservesMetadataEdits() throws {
        let json = """
        [{"before":"橋","after":"ハシ","targetSpeechEngineTypeArray":["IRODORI","VOICEVOX"],
          "voicevoxPronunciation":"ハシ","voicevoxAccentType":1,"voicevoxWordPriority":7,"voicevoxWordType":"一般名詞"}]
        """
        let defaults = try JSONDecoder().decode([NovelSpeakerUtility.SpeechModSetting].self, from: Data(json.utf8))
        let entry = try XCTUnwrap(defaults.first)
        XCTAssertEqual(entry.speechEngineTypes, [.irodori, .voicevox])
        func setting() -> RealmSpeechModSetting {
            let value = RealmSpeechModSetting()
            value.before = entry.before; value.after = entry.after
            value.setSpeechEngineTypes([.voicevox, .irodori]) // 順序は意味を持たない。
            value.voicevoxPronunciation = entry.voicevoxPronunciation!
            value.voicevoxAccentType = entry.voicevoxAccentType!
            value.voicevoxWordPriority = entry.voicevoxWordPriority!
            value.voicevoxWordType = VoicevoxUserDictionaryWordType(jsonName: entry.voicevoxWordType!).rawValue
            return value
        }
        XCTAssertEqual(NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
            [setting()], defaultSettings: defaults).count, 1)
        let edits: [(RealmSpeechModSetting) -> Void] = [
            { $0.setSpeechEngineTypes([.voicevox]) },
            { $0.setSpeechEngineTypes([.irodori]) },
            { $0.setSpeechEngineTypes([.any]) },
            { $0.voicevoxPronunciation = "バシ" },
            { $0.voicevoxAccentType += 1 },
            { $0.voicevoxWordPriority += 1 },
            { $0.voicevoxWordType = VoicevoxUserDictionaryWordType.properNoun.rawValue },
            { $0.after = "別の読み" },
            { $0.isUseRegularExpression = true },
        ]
        for edit in edits {
            let value = setting(); edit(value)
            XCTAssertTrue(NovelSpeakerUtility.DefaultSpeechModSettingsRemovalTargets(
                [value], defaultSettings: defaults).isEmpty)
        }
        let runtime = NovelSpeaker.SpeechModSetting(from: setting(), targetSpeechEngineTypeArray: [.voicevox, .irodori])
        XCTAssertFalse(runtime.isAppliedTo(speechEngineType: "VOICEVOX"), "VOICEVOX は専用辞書を使う")
        XCTAssertTrue(runtime.isAppliedTo(speechEngineType: "IRODORI"), "Irodori の文字置換は抑止しない")
    }

    func testIrodoriSelectionDoesNotBecomeAllEngines() {
        XCTAssertEqual(CreateSpeechModSettingViewControllerSwift.normalizeForStorage([.irodori]), [.irodori])
        XCTAssertEqual(CreateSpeechModSettingViewControllerSwift.normalizeForStorage([.voicevox, .irodori]),
                       [.voicevox, .irodori])
        XCTAssertEqual(SpeechEngineType.irodori.rawValue, 3)
        XCTAssertEqual(SpeechEngineType(typeString: "IRODORI"), .irodori)
    }

    private func deleteSetting(before: String) {
        RealmUtil.Write { realm in
            guard let setting = RealmSpeechModSetting.SearchFromWith(realm: realm, beforeString: before) else { return }
            realm.delete(setting)
        }
    }
}
