import UIKit
import Eureka

#if !os(watchOS)
class VoicevoxSettingsViewController: FormViewController {

    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("SettingsViewController_VoicevoxSettingsRowTitle", comment: "")
        createForm()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 音声モデルを取得・削除して戻ってきた時に、件数の表示を合わせる。
        updateVoiceModelSummary()
    }

    private func createForm() {
        form +++ Section(NSLocalizedString("VoicevoxSettings_VoiceModelSectionTitle", comment: "音声モデル"))
        // 取得済みの件数と容量をここに出す(1つ60MB前後あるので、掘らずに分かる方が良い)。
        // ButtonRow では右側に値を出せないので LabelRow を使う。
        <<< LabelRow("VoicevoxVoiceModelRow") {
            $0.title = NSLocalizedString("VoicevoxSettings_VoiceModelRowTitle", comment: "音声モデルの取得と削除")
            $0.cell.textLabel?.numberOfLines = 0
        }.cellUpdate({ (cell, row) in
            cell.accessoryType = .disclosureIndicator
            cell.editingAccessoryType = cell.accessoryType
            cell.accessibilityHint = NSLocalizedString(
                "VoicevoxSettings_VoiceModelRowHint",
                comment: "VOICEVOXの話者ごとの音声モデルを取得したり削除したりします。1つあたり60MB前後あります。")
        }).onCellSelection({ [weak self] (_, _) in
            self?.navigationController?.pushViewController(
                VoicevoxVoiceModelManageViewController(), animated: true)
        })
        <<< SwitchRow() {
            // 既定は切。1つ60MB前後あるので、黙ってモバイル通信で落とさない。
            // 切のままでも失敗はせず、Wi-Fi に繋がるまで OS が待つ。
            $0.title = NSLocalizedString("VoicevoxSettings_AllowsCellular", comment: "モバイル通信でも取得する")
            $0.value = VoicevoxVoiceModelDownloader.allowsCellularAccess
            $0.cell.textLabel?.numberOfLines = 0
        }.cellUpdate({ (cell, _) in
            cell.accessibilityHint = NSLocalizedString(
                "VoicevoxSettings_AllowsCellularHint",
                comment: "切っている間は取得を諦めずに、Wi-Fi に繋がるまで待ちます。")
        }).onChange({ row in
            VoicevoxVoiceModelDownloader.allowsCellularAccess = row.value ?? false
        })

        form +++ Section(header: NSLocalizedString("PreGeneratedAudio_Title", comment: ""), footer: NSLocalizedString("PreGeneratedAudio_Scope", comment: ""))
        <<< ButtonRow() {
            $0.title = NSLocalizedString("PreGeneratedAudio_Settings", comment: "")
        }.onCellSelection({ [weak self] _, _ in
            self?.navigationController?.pushViewController(PreGeneratedAudioSettingsViewController(), animated: true)
        })

        form +++ Section(footer: NSLocalizedString("VoicevoxSettings_CreditSectionFooter", comment: "作った音声を公開する場合はクレジット表記が必要です。"))
        <<< ButtonRow() {
            $0.title = NSLocalizedString("VoicevoxSettings_CreditRowTitle", comment: "クレジット表記")
            $0.cell.textLabel?.numberOfLines = 0
            $0.presentationMode = .show(controllerProvider: ControllerProvider.callback(builder: {
                return VoicevoxCreditViewController()
            }), onDismiss: nil)
        }.cellUpdate({ (cell, _) in
            cell.textLabel?.textAlignment = .left
            cell.accessoryType = .disclosureIndicator
            cell.editingAccessoryType = cell.accessoryType
            cell.textLabel?.textColor = nil
        })

        updateVoiceModelSummary()
    }

    /// 音声モデルの行に「何件・何MB」を出す。
    private func updateVoiceModelSummary() {
        guard let row = form.rowBy(tag: "VoicevoxVoiceModelRow") as? LabelRow else { return }
        let formats = VoicevoxVoiceModelCatalogLoader.readableVvmFormatVersions
        let store = VoicevoxVoiceModelStore.shared
        let count = store.storedModelIDs(readableFormats: formats).count
        let bytes = store.totalBytes(readableFormats: formats)
        row.value = count == 0
            ? NSLocalizedString("VoicevoxSettings_NoVoiceModelValue", comment: "0件")
            : String(format: NSLocalizedString("VoicevoxSettings_VoiceModelCountFormat", comment: "%1$d件 %2$@"), count, VoicevoxVoiceModelManageListBuilder.megabytesText(bytes))
        row.updateCell()
    }
}

/// VOICEVOXとIrodori-TTSが共用する既存の保存設定。キーと保存先は維持する。
class PreGeneratedAudioSettingsViewController: FormViewController {
    /// 「貯金の下限」の選択肢(分)。0 は「続けない」。
    /// ステッパーだと桁の大きい値まで押し続ける事になり、
    /// 文字も重なるので、選ぶ形にしてある。
    private static let keepGeneratingChoices = [0, 5, 15, 30, 60, 120, 180]

    /// 「聴いた所を残しておく時間」の選択肢(分)。0 は「残さない」。
    private static let keepBehindChoices = [0, 5, 10, 20, 30, 60]

    private static func keepGeneratingText(minutes: Int) -> String {
        return durationText(minutes: minutes,
                            zeroText: NSLocalizedString("VoicevoxSettings_KeepGeneratingNever", comment: "続けない"))
    }

    private static func keepBehindText(minutes: Int) -> String {
        return durationText(minutes: minutes,
                            zeroText: NSLocalizedString("VoicevoxSettings_KeepBehindNever", comment: "残さない"))
    }

    private static func durationText(minutes: Int, zeroText: String) -> String {
        if minutes <= 0 { return zeroText }
        if minutes >= 60 && minutes % 60 == 0 { return String(format: NSLocalizedString("VoicevoxSettings_HoursFormat", comment: "%d時間"), minutes / 60) }
        return String(format: NSLocalizedString("VoicevoxSettings_MinutesFormat", comment: "%d分"), minutes)
    }

    /// 容量の選択肢(MB)。
    /// StepperRow だと題目と数値が同じ行で重なって読めなくなったので、選択式にする
    ///(0.5GB刻みで64GBまで押し続ける、という操作もつらい)。
    ///
    /// 上限は 512GB まで用意する。音声1時間ぶんで約15MBなので 512GB は3万時間以上に相当し、
    /// 「足りない」と言われる事はまず無いはず。
    /// 空き容量の下限は 4TB まで。Catalyst で Mac 上で動く時は
    /// 桁違いのストレージが見えるため。
    private static let totalLimitChoices: [Int] = [
        0, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288,
    ]
    private static let freeSpaceChoices: [Int] = [
        0, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288, 1048576, 2097152, 4194304,
    ]

    private static func capacityText(megabytes: Int, zeroText: String) -> String {
        if megabytes <= 0 { return zeroText }
        if megabytes >= 1024 * 1024 {
            let terabytes = Double(megabytes) / 1024 / 1024
            return terabytes == terabytes.rounded() ? "\(Int(terabytes))TB" : String(format: "%.1fTB", terabytes)
        }
        if megabytes >= 1024 {
            let gigabytes = Double(megabytes) / 1024
            return gigabytes == gigabytes.rounded() ? "\(Int(gigabytes))GB" : String(format: "%.1fGB", gigabytes)
        }
        return "\(megabytes)MB"
    }

    private func limitSection() -> Section {
        let unlimitedText = NSLocalizedString("VoicevoxCacheManage_Unlimited", comment: "無制限")
        let doNotStopText = NSLocalizedString("VoicevoxCacheManage_DoNotStop", comment: "止めない")
        let section = Section(NSLocalizedString("VoicevoxCacheManage_LimitSectionTitle", comment: "使ってよい容量"))
        section <<< PickerInputRow<String>() {
            $0.title = NSLocalizedString("VoicevoxCacheManage_TotalLimitRowTitle", comment: "音声の合計の上限")
            $0.options = Self.totalLimitChoices.map { Self.capacityText(megabytes: $0, zeroText: unlimitedText) }
            $0.value = Self.capacityText(megabytes: VoicevoxCacheLimits.maximumTotalMegabytes, zeroText: unlimitedText)
            $0.cell.textLabel?.numberOfLines = 0
        }.onChange({ row in
            guard let value = row.value,
                  let megabytes = Self.totalLimitChoices.first(where: { Self.capacityText(megabytes: $0, zeroText: unlimitedText) == value }) else { return }
            VoicevoxCacheLimits.maximumTotalMegabytes = megabytes
        })
        section <<< PickerInputRow<String>() {
            $0.title = NSLocalizedString("VoicevoxCacheManage_FreeSpaceLimitRowTitle", comment: "空き容量がこれを切ったら止める")
            $0.options = Self.freeSpaceChoices.map { Self.capacityText(megabytes: $0, zeroText: doNotStopText) }
            $0.value = Self.capacityText(megabytes: VoicevoxCacheLimits.minimumFreeMegabytes, zeroText: doNotStopText)
            $0.cell.textLabel?.numberOfLines = 0
        }.onChange({ row in
            guard let value = row.value,
                  let megabytes = Self.freeSpaceChoices.first(where: { Self.capacityText(megabytes: $0, zeroText: doNotStopText) == value }) else { return }
            VoicevoxCacheLimits.minimumFreeMegabytes = megabytes
        })
        section <<< SwitchRow() {
            $0.title = NSLocalizedString("VoicevoxCacheManage_StoresWhilePlayingRowTitle", comment: "読み上げ中に合成した分も貯める")
            $0.value = VoicevoxCacheLimits.storesWhilePlaying
            $0.cell.textLabel?.numberOfLines = 0
        }.onChange({ row in
            VoicevoxCacheLimits.storesWhilePlaying = row.value ?? true
        })
        return section
    }


    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("PreGeneratedAudio_Settings", comment: "")
        form +++ Section(footer: NSLocalizedString("PreGeneratedAudio_Scope", comment: "共通の対象"))
        form +++ Section(NSLocalizedString("VoicevoxSettings_GeneratedAudioSectionTitle", comment: "事前生成音声"))
        <<< ButtonRow() {
            $0.title = NSLocalizedString("VoicevoxSettings_CacheManageRowTitle", comment: "事前生成音声の確認と削除")
            $0.cell.textLabel?.numberOfLines = 0
            $0.presentationMode = .show(controllerProvider: ControllerProvider.callback(builder: {
                return VoicevoxCacheManageViewController()
            }), onDismiss: nil)
        }.cellUpdate({ (cell, _) in
            cell.textLabel?.textAlignment = .left
            cell.accessoryType = .disclosureIndicator
            cell.editingAccessoryType = cell.accessoryType
            cell.textLabel?.textColor = nil
        })

        // 「先へどれだけ作るか」「後ろへどれだけ残すか」を並べ、その結果の量を最後に出す。
        // 3つとも読み上げ中に作られる音声の話なので、1つの節にまとめる。
        // 量を2つの設定の後に置くのは、「この2つで決まる量」だと読めるようにするため。
        form +++ Section(header: NSLocalizedString("VoicevoxSettings_TemporarySectionTitle", comment: "読み上げ中に作られる音声"),
                         footer: NSLocalizedString("VoicevoxSettings_TemporarySectionFooter",
                                                   comment: "読み上げ中に足りなくなって作った音声は一時的に保存され、聴き終わった所から順に消えます。別の小説を読み始めると、前の小説の分は消えます。"))
        <<< PickerInputRow<String>() {
            $0.title = NSLocalizedString("VoicevoxSettings_KeepGeneratingRowTitle", comment: "読み上げ中に作り足す下限")
            $0.options = Self.keepGeneratingChoices.map { Self.keepGeneratingText(minutes: $0) }
            $0.value = Self.keepGeneratingText(minutes: VoicevoxCacheLead.keepGeneratingBelowMinutes)
            $0.cell.textLabel?.numberOfLines = 0
        }.cellUpdate({ (cell, _) in
            cell.accessibilityHint = NSLocalizedString(
                "VoicevoxSettings_KeepGeneratingRowHint",
                comment: "先に作ってある音声の残りがこの時間より短くなったら、読み上げながら続きを作ります。")
        }).onChange({ row in
            guard let value = row.value,
                  let minutes = Self.keepGeneratingChoices.first(where: {
                      Self.keepGeneratingText(minutes: $0) == value
                  }) else { return }
            VoicevoxCacheLead.keepGeneratingBelowMinutes = minutes
        })
        <<< PickerInputRow<String>() {
            $0.title = NSLocalizedString("VoicevoxSettings_KeepBehindRowTitle", comment: "聴いた所を残しておく時間")
            $0.options = Self.keepBehindChoices.map { Self.keepBehindText(minutes: $0) }
            $0.value = Self.keepBehindText(minutes: VoicevoxTemporaryAudio.keepBehindMinutes)
            $0.cell.textLabel?.numberOfLines = 0
        }.cellUpdate({ (cell, _) in
            cell.accessibilityHint = NSLocalizedString(
                "VoicevoxSettings_KeepBehindRowHint",
                comment: "少し戻って聴き直す時に作り直さずに済む長さです。長くすると、その分だけ一時的に使う容量が増えます。")
        }).onChange({ row in
            guard let value = row.value,
                  let minutes = Self.keepBehindChoices.first(where: {
                      Self.keepBehindText(minutes: $0) == value
                  }) else { return }
            VoicevoxTemporaryAudio.keepBehindMinutes = minutes
        })
        <<< LabelRow("VoicevoxTemporaryRow") {
            $0.title = NSLocalizedString("VoicevoxSettings_TemporaryRowTitle", comment: "一時保存の音声")
            $0.cell.textLabel?.numberOfLines = 0
        }


        form +++ limitSection()
        updateTemporarySummary()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateTemporarySummary()
    }
    /// 一時分の容量。断りなく使っている物なので、量が見えている事が大事。
    private func updateTemporarySummary() {
        guard let row = form.rowBy(tag: "VoicevoxTemporaryRow") as? LabelRow else { return }
        let summary = VoicevoxDiskCacheStore.shared.temporaryTotalSummary()
        row.value = VoicevoxVoiceModelManageListBuilder.megabytesText(Int64(summary.byteCount))
        row.updateCell()
    }

}
#endif
