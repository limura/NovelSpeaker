//
//  BugReportViewController.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2018/02/26.
//  Copyright © 2018年 IIMURA Takuji. All rights reserved.
//

import UIKit
import MessageUI
import Eureka

struct NovelTitle2ID: Hashable, CustomStringConvertible {
    let title:String
    let novelID:String
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(novelID)
    }
    
    var description:String
    {
        get {
            return title
        }
    }
}

struct BugReportViewInputData {
    var TimeOfOccurence = Date.init(timeIntervalSinceNow: 60*60*24) // 1日後にしておく(DatePickerで日付を一回戻すだけでいいので)
    var DescriptionOfTheProblem = ""
    var ProblemOccurenceProcedure = ""
    var IsNeedResponse = NSLocalizedString("BugReportViewController_IsNeedResponse_Maybe", comment: "あっても良い")
    var DescriptionOfNewFeature = ""
    var IsEnabledLogSend = false
    var IsEnabledBackupFileSend = false
    var TargetNovelNameSet:Set<NovelTitle2ID> = Set<NovelTitle2ID>()
    var IsAppendTargetNovelStoryText = false
    var IsNeedAppLog = false
}

/// One table row keeps the toggle and its explanatory text together.
final class BugReportAIDiagnosticsCell:Cell<Bool>,CellType {
    let optionLabel=UILabel()
    let recordingHelpLabel=UILabel()
    let toggle=UISwitch()

    override func setup() {
        super.setup()
        selectionStyle = .none
        optionLabel.numberOfLines=0
        optionLabel.font=UIFont.preferredFont(forTextStyle:.body)
        optionLabel.adjustsFontForContentSizeCategory=true
        optionLabel.isAccessibilityElement=false
        recordingHelpLabel.numberOfLines=0
        recordingHelpLabel.font=UIFont.preferredFont(forTextStyle:.footnote)
        recordingHelpLabel.adjustsFontForContentSizeCategory=true
        recordingHelpLabel.textColor = .label
        recordingHelpLabel.text=NSLocalizedString("BugReport_AIDiagnosticsRecordingHelp",
            value:"To attach AI diagnostic logs, there must be logs saved on this device. To record request text and replies, go to Settings → AI Connections, choose a connection, and turn on Save AI responses on this device. Successful responses have a separate recording option.",comment:"")
        recordingHelpLabel.isAccessibilityElement=true
        recordingHelpLabel.accessibilityIdentifier="BugReportAIDiagnosticsHelp"
        toggle.accessibilityIdentifier="BugReportAIDiagnostics"
        toggle.setContentHuggingPriority(.required,for:.horizontal)
        toggle.setContentCompressionResistancePriority(.required,for:.horizontal)
        toggle.addTarget(self,action:#selector(toggleChanged),for:.valueChanged)
        let header=UIStackView(arrangedSubviews:[optionLabel,toggle])
        header.alignment = .center
        header.spacing=12
        let fields=UIStackView(arrangedSubviews:[header,recordingHelpLabel])
        fields.axis = .vertical
        fields.spacing=8
        fields.translatesAutoresizingMaskIntoConstraints=false
        contentView.addSubview(fields)
        let margins=contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            fields.leadingAnchor.constraint(equalTo:margins.leadingAnchor),
            fields.trailingAnchor.constraint(equalTo:margins.trailingAnchor),
            fields.topAnchor.constraint(equalTo:contentView.topAnchor,constant:12),
            fields.bottomAnchor.constraint(equalTo:contentView.bottomAnchor,constant:-12)
        ])
        accessibilityElements=[toggle,recordingHelpLabel]
    }

    override func update() {
        optionLabel.text=row.title
        optionLabel.textColor=row.isDisabled ? .secondaryLabel : .label
        toggle.accessibilityLabel=row.title
        toggle.isOn=row.value ?? false
        toggle.isEnabled = !row.isDisabled
    }

    @objc private func toggleChanged() {row.value=toggle.isOn}
}

final class BugReportAIDiagnosticsRow:Row<BugReportAIDiagnosticsCell>,RowType {}

class BugReportViewController: FormViewController, MFMailComposeViewControllerDelegate, MultipleNovelIDSelectorDelegate {
    var additionalHintString:String? = nil
    
    static var value = BugReportViewInputData();
    // Consent belongs to this report screen, never to the retained form
    // input, device preferences, or the AI recording settings.
    private var includeAIDiagnostics = false

    enum AIDiagnosticLogAvailability:Equatable {
        case none, recent, outdated(Date)

        init(_ logs:[AIResponseLog],now:Date=Date(),calendar:Calendar = .autoupdatingCurrent) {
            guard let latest=logs.map(\.date).max() else {self = .none;return}
            let cutoff=calendar.date(byAdding:.day,value:-7,to:now) ?? now.addingTimeInterval(-7*24*60*60)
            self=latest<cutoff ? .outdated(latest) : .recent
        }
    }

    private func refreshAIDiagnosticAttachmentAvailability()->AIDiagnosticLogAvailability {
        let availability=AIDiagnosticLogAvailability((try? AIResponseLogStore.shared.load()) ?? [])
        setAIDiagnosticAttachmentAvailability(availability)
        return availability
    }

    func setAIDiagnosticAttachmentAvailability(_ availability:AIDiagnosticLogAvailability) {
        guard let row=form.rowBy(tag:"BugReportAIDiagnostics") as? BugReportAIDiagnosticsRow else{return}
        if availability == .none {resetAIDiagnosticAttachment()}
        row.disabled=availability == .none ? true : false
        row.evaluateDisabled()
        row.updateCell()
    }

    private func acceptAIDiagnosticAttachment(_ row:BugReportAIDiagnosticsRow) {
        includeAIDiagnostics=true
        row.value=true
        row.updateCell()
    }

    private func confirmAIDiagnosticAttachment(_ row:BugReportAIDiagnosticsRow) {
        guard row.value == true else {includeAIDiagnostics=false;return}
        guard !includeAIDiagnostics else{return}
        row.value=false
        row.updateCell()
        guard presentedViewController==nil,refreshAIDiagnosticAttachmentAvailability() != .none else{return}
        let alert=UIAlertController(
            title:NSLocalizedString("BugReport_AIDiagnosticsWarningTitle",value:"Attach AI diagnostic logs?",comment:""),
            message:NSLocalizedString("BugReport_AIDiagnosticsWarning",value:"Saved logs of successful and failed requests may contain novel text, data sent to the AI, and its replies. Logs may include other novels and connections. Leave this off if you cannot share that information with the developer.",comment:""),
            preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:NSLocalizedString("Cancel_button",comment:"Cancel"),style:.cancel))
        alert.addAction(UIAlertAction(title:NSLocalizedString("BugReport_AIDiagnosticsAllow",value:"Attach logs",comment:""),style:.default){[weak self,weak row,weak alert] _ in
            guard let self,let row else{return}
            switch self.refreshAIDiagnosticAttachmentAvailability() {
            case .none:
                return
            case .recent:
                self.acceptAIDiagnosticAttachment(row)
            case .outdated(let latest):
                let show={[weak self,weak row] in
                    guard let self,let row else{return}
                    self.confirmOutdatedAIDiagnosticAttachment(row,latest:latest)
                }
                if let alert,alert.presentingViewController != nil {
                    alert.dismiss(animated:true,completion:show)
                } else {show()}
            }
        })
        present(alert,animated:true)
    }

    private func confirmOutdatedAIDiagnosticAttachment(_ row:BugReportAIDiagnosticsRow,latest:Date) {
        let formatter=DateFormatter()
        if let language=Bundle.main.preferredLocalizations.first {formatter.locale=Locale(identifier:language)}
        formatter.dateStyle = .long
        let message=String(format:NSLocalizedString("BugReport_AIDiagnosticsOldMessage",
            value:"No AI request logs were saved in the past week. The latest log is from %@. Attach the older logs anyway?",comment:""),
            formatter.string(from:latest))
        let alert=UIAlertController(
            title:NSLocalizedString("BugReport_AIDiagnosticsOldTitle",value:"Attach older AI logs?",comment:""),
            message:message,preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:NSLocalizedString("Cancel_button",comment:"Cancel"),style:.cancel))
        alert.addAction(UIAlertAction(title:NSLocalizedString("BugReport_AIDiagnosticsAllow",value:"Attach logs",comment:""),style:.default){[weak self,weak row] _ in
            guard let self,let row,self.refreshAIDiagnosticAttachmentAvailability() != .none else{return}
            self.acceptAIDiagnosticAttachment(row)
        })
        present(alert,animated:true)
    }

    private func resetAIDiagnosticAttachment() {
        includeAIDiagnostics=false
        if let row=form.rowBy(tag:"BugReportAIDiagnostics") as? BugReportAIDiagnosticsRow {
            row.value=false
            row.updateCell()
        }
    }

    private func createStringSelectorRow(tag: String? = nil, title: String, selectorTitle: String, options: [String], value: String, onChange: @escaping (RowOf<String>) -> Void) -> BaseRow {
        #if targetEnvironment(macCatalyst)
        let row = PushRow<String>(tag)
        ConfigureCatalystSingleSelectionPushRow(row)
        #else
        let row = AlertRow<String>(tag)
        #endif
        row.title = title
        row.selectorTitle = selectorTitle
        row.options = options
        row.value = value
        row.onChange(onChange)
        return row
    }

    private func htmlEscaped(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private func htmlBody(fromPlainText text: String) -> String {
        return htmlEscaped(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "<br>")
    }
    
    /// 最新のプライバシーポリシーを読んだことがあるか否かを判定して、読んだことがなければ表示して同意を求めます
    func CheckAndDisplayPrivacyPolicy(){
        if let privacyPolicyUrl = NovelSpeakerUtility.privacyPolicyURL {
            NiftyUtility.cashedHTTPGet(url: privacyPolicyUrl, delay: 60*60, successAction: { (data, encoding) in
                guard let currentPrivacyPolicy = String(data: data, encoding: encoding ?? .utf8) else {
                    return
                }
                let readedPrivacyPolicy = NovelSpeakerUtility.GetReadedPrivacyPolicy()
                if currentPrivacyPolicy == readedPrivacyPolicy {
                    return
                }
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogBuilder(self)
                    .text(content: NSLocalizedString("BugReportViewController_PrivacyPolicyAgreementNeeded", comment: "ことせかい のプライバシーポリシーについての同意が必要です"))
                    .textView(content: currentPrivacyPolicy, heightMultiplier: 0.5)
                    .addButton(title: NSLocalizedString("Disagree_Button", comment:"同意しない"), callback: { dialog in
                        DispatchQueue.main.async {
                            dialog.dismiss(animated: false)
                            self.navigationController?.popViewController(animated: true)
                        }
                    })
                    .addButton(title: NSLocalizedString("Agree_Button", comment:"同意する"), callback: {dialog in
                        DispatchQueue.main.async {
                            NovelSpeakerUtility.SetPrivacyPolicyIsReaded(readedText: currentPrivacyPolicy)
                            dialog.dismiss(animated: true, completion: nil)
                        }
                    })
                    .build(isForMessageDialog: true).show()
                }
            }, failedAction: nil)
        }
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        _ = refreshAIDiagnosticAttachmentAvailability()
        CheckAndDisplayPrivacyPolicy()
    }
    
    func checkCanSendEmailWithMFMailComposeViewController(){
        print("checkCanSendEmailWithMFMailComposeViewController")
        if MFMailComposeViewController.canSendMail() {
            print("can send mail")
            return
        }
        print("can not send mail")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NiftyUtility.EasyDialogBuilder(self)
            .title(title: NSLocalizedString("BugReportViewController_NoEMailApp_Title", comment: "メールが送信できません"))
            .textView(content: NSLocalizedString("BugReportViewController_NoEMailApp_Message", comment: "メールを送信する事ができないようです。\nメールアプリにメールアドレスを設定していないか、メールアプリが削除されていると思われます。\nことせかい へのお問い合わせにはe-mailをご利用頂く事が必要となりますので適切に設定して頂けますようお願い致します。"), heightMultiplier: 0.65)
            .addButton(title: NSLocalizedString("OK_button", comment: "OK")) { (dialog) in
                dialog.dismiss(animated: false, completion: {
                    _ = self.navigationController?.popViewController(animated: true)
                })
            }
            .build().show()
        }
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        checkCanSendEmailWithMFMailComposeViewController()
        BehaviorLogger.AddLog(description: "BugReportViewController viewDidLoad", data: [:])

        // 日付は LOGGER_ENABLED であれば ViewDidLoad のたびに上書きで不正な値にしておきます。
        if BehaviorLogger.LOGGER_ENABLED {
            BugReportViewController.value.TimeOfOccurence = Date.init(timeIntervalSinceNow: 60*60*24) // 1日後にしておく(DatePickerで日付を一回戻すだけでいいので)
        }else{
            BugReportViewController.value.TimeOfOccurence = Date.init(timeIntervalSinceNow: 0) // 今
        }

        configureReportForm()
        checkSupportNotices()
    }

    func configureReportForm() {
        let isUserSupportDisabled = false
        form
            +++ Section({ (section) in
                section.tag = "Section_BugReportDisabled"
                section.hidden = isUserSupportDisabled ? false : true
            })
            <<< LabelRow("BugReportDisabledLabelRow") {
                $0.title = NSLocalizedString("BugReportViewController_BugReportIsDisabledNowLabel", comment: "ことせかい ユーザサポート停止中のお知らせ\n\nことせかい は現在ユーザサポートを停止しています。\nこれは、ユーザサポートへの対応業務にかかる時間を捻出するのが大変というのもさることながら、開発者側がお問い合わせ(ユーザ側で発生している何らかの問題)を認識してしまうと、そのお問い合わせに書かれている問題を解決しないと心が休まらないために、「お問い合わせを無視する」という対応が取れない事が問題で、お問い合わせを受ける事だけで心の負担が大きいためです。\nそのため、お問い合わせを受け付けること自体が問題となっており、これを排除するという対応を取ることにしました。\n酷い言い方をしますと、ユーザ様側で何らかの問題が発生していたとしましても、開発者の側で認識されなければ上記の問題を発生させませんため、そのユーザ様側で発生している問題を開発者側に伝える手段を止める、という対応になります。\nこの対応により、ことせかい で発生している不都合が直る頻度が激減する事が予想されるなど、ご不便をおかけすることになるかと思いますが、ご理解いただけますと幸いです。\nなお、ここで書いても読まれないかとは思いながら書きますが、AppStoreのレビュー欄にてお問い合わせを書かれましても、(少なくともユーザサポート停止中の間は、)開発者はAppStoreのレビュー欄を確認致しませんので対応はされない事をご理解下さい。(なお、ことせかい においてはAppStoreのレビュー欄にお問い合わせを書かれる事は、元々非推奨とさせていただいています)")
                $0.cell.textLabel?.numberOfLines = 0
            }
            +++ Section(NSLocalizedString("BugReportViewController_HiddenImportantInformationSectionHeader", comment: "お知らせ")) {
                $0.hidden = true
                $0.tag = "HiddenImportantInformationSectionHeader"
            }
            <<< LabelRow("HiddenUpdateVersionAliveLabelRow") {
                $0.title = ""
                $0.hidden = true
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(legibilityWeight: .bold))
            }
            <<< LabelRow("HiddenImportantInformationLabelRow") {
                $0.title = ""
                $0.hidden = true
                $0.cell.textLabel?.numberOfLines = 0
            }
            +++ Section({ (section) in
                section.tag = "Section_Type"
                section.hidden = isUserSupportDisabled ? true : false
            })
            <<< createStringSelectorRow(
                title: NSLocalizedString("BugReportViewController_TypeSelectTitle", comment: "お問い合わせの種類"),
                selectorTitle: NSLocalizedString("BugReportViewController_TypeSelectTitle", comment: "お問い合わせの種類"),
                options: [
                    NSLocalizedString("BugReportViewController_TypeSelect_NewFeature", comment: "新機能等のご提案"),
                    NSLocalizedString("BugReportViewController_TypeSelect_BugReport", comment: "不都合報告")
                ],
                value: NSLocalizedString("BugReportViewController_TypeSelect_BugReport", comment: "不都合報告")
            ) { row in
                    if let value = row.value {
                        if value == NSLocalizedString("BugReportViewController_TypeSelect_BugReport", comment: "不都合報告") {
                            let bugReportSection = self.form.sectionBy(tag: "Section_BugReport")
                            let newFeatureSection = self.form.sectionBy(tag: "Section_NewFeature")
                            bugReportSection?.hidden = false
                            bugReportSection?.evaluateHidden()
                            newFeatureSection?.hidden = true
                            newFeatureSection?.evaluateHidden()
                        }else if value == NSLocalizedString("BugReportViewController_TypeSelect_NewFeature", comment: "新機能等のご提案") {
                            self.resetAIDiagnosticAttachment()
                            let bugReportSection = self.form.sectionBy(tag: "Section_BugReport")
                            let newFeatureSection = self.form.sectionBy(tag: "Section_NewFeature")
                            bugReportSection?.hidden = true
                            bugReportSection?.evaluateHidden()
                            newFeatureSection?.hidden = false
                            newFeatureSection?.evaluateHidden()
                        }
                    }
                }
            +++ Section(NSLocalizedString("BugReportViewController_NewFeatureSectionHeader", comment: "新機能等のご提案")) {
                $0.tag = "Section_NewFeature"
                $0.hidden = true
            }
            <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_InformationForNewFeatureSending", comment: "ことせかい は個人開発のアプリになりますので、開発力はとても低いです。提案された機能で簡単に実装できるものは実装されることが多いですが、実装しないと判断されるものも多くあります。それらについては以下のURL(サポートサイトの下部にリンクがあります)にて解説しておりますので、新機能をご提案なされる前に一度目を通しておいていただければ幸いです。")
                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                $0.cell.textLabel?.numberOfLines = 0
            }
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_GoToSupportSite", comment: "サポートサイトを開く")
                }.onCellSelection({ (buttonCellof, buttonRow) in
                    if let url = URL(string: "https://limura.github.io/NovelSpeaker/") {
                        UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            })
            <<< TextAreaRow(){
                $0.add(rule: RuleRequired())
                $0.placeholder = NSLocalizedString("BugReportViewController_NewFeatureTextArePlaceHolder", comment: "既存の機能の改善案や新機能のご提案など、不都合以外のお問い合わせを書いてください。")
                $0.value = BugReportViewController.value.DescriptionOfNewFeature
                $0.textAreaHeight = .dynamic(initialTextViewHeight: 110)
                }.onChange({ (row) in
                    if let value = row.value {
                        BugReportViewController.value.DescriptionOfNewFeature = value
                    }
                })
            <<< createStringSelectorRow(
                title: NSLocalizedString("BugReportViewController_IsNeedResponse", comment: "報告への返事"),
                selectorTitle: NSLocalizedString("BugReportViewController_IsNeedResponse", comment: "報告への返事"),
                options: [
                    NSLocalizedString("BugReportViewController_IsNeedResponse_Maybe", comment: "あっても良い"),
                    NSLocalizedString("BugReportViewController_IsNeedResponse_Must", comment: "必ず欲しい"),
                    NSLocalizedString("BugReportViewController_IsNeedResponse_Never", comment: "必要無い")
                ],
                value: BugReportViewController.value.IsNeedResponse
            ) { row in
                    if let value = row.value {
                        BugReportViewController.value.IsNeedResponse = value
                    }
                }
            <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_InformationForIsNeedResponse", comment: "返事が欲しいと設定されている場合には開発者から送信元のメールアドレスへ返信を行います。返信は遅くなる可能性があります。また、@gmail.com からのメールを受け取れるようにしていない場合など、返信が届かない場合があります。")
                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .caption2)
                $0.cell.textLabel?.numberOfLines = 0
            }
            <<< ButtonRow() {
                $0.title = NSLocalizedString("BugReportViewController_SendNewFeatureButtonTitle",   comment: "ご提案mailを作成する")
            }.onCellSelection({ (butonCellof, buttonRow) in
                let description = BugReportViewController.value.DescriptionOfNewFeature
                let needResponse = BugReportViewController.value.IsNeedResponse
                if BugReportViewController.value.DescriptionOfNewFeature == "" {
                    NiftyUtility.EasyDialogBuilder(self)
                        .title(title: NSLocalizedString("BugReportViewController_ErrorDialog", comment: "問題のある入力項目があります"))
                        .label(text: NSLocalizedString("BugReportViewController_NoDescriptionOfTheNewFeature", comment: "ご提案の内容が空になっています"), textAlignment: .left)
                        .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: false, completion: nil)
                            }
                        })
                        .build().show()
                    return;
                }
                self.sendNewFeatureMail(description: description, needResponse: needResponse)
            })
            +++ Section(NSLocalizedString("BugReportViewController_SectionHeader", comment: "不都合の報告")){
                $0.tag = "Section_BugReport"
                $0.hidden = isUserSupportDisabled ? true : false
            }
            <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_BugReportTitle", comment:"不都合がある場合にはこのフォームから入力して報告できます。")
                $0.cell.textLabel?.numberOfLines = 0
            } <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_InformationOfTheTime", comment: "不都合の発生日時はできるだけ正確に入力してください。単に1日前にずらしただけの情報では何の意味もありませんが、そのような値での報告が大変多く寄せられております。特に、操作ログを添付して頂ける場合には操作ログの該当の日時辺りのログを参照する事で確認作業が捗りますため、なるべく近い日時を入力してくださいますようお願い致します。")
                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .caption2)
                $0.cell.textLabel?.numberOfLines = 0

            } <<< DateTimeRow() {
                $0.title = NSLocalizedString("BugReportViewController_TimeOfOccurrence", comment: "問題発生日時")
                $0.value = BugReportViewController.value.TimeOfOccurence
            }.onChange({ (row) in
                if let value = row.value {
                    BugReportViewController.value.TimeOfOccurence = value
                }
            })
            <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_DescriptionOfTheProblem", comment: "問題の説明")
            } <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_InformationOfTheProblemWriting", comment: "不都合の再現手順についてはご自身でもう一度アプリを起動したところから同じ操作をして不都合が発生することをお確かめの上、ご報告ください。ご報告頂いた不都合再現手順では再現しない不都合報告が大変多く寄せられております。開発者の手元で再現できないご報告は誠に残念ですが対応できかねます。不都合の再現手順に自信が無い場合は「この報告への返事が欲しい」をONにして送信して頂けますと、後ほど開発者の側から詳しいヒアリングのお返事をさしあげられるため、おすすめです。ただ、開発者側としましては返信を認めるのにも結構な時間を取られてしまっております。返信の要が減るだけでもとても助かりますので、以下の「問題の説明」の入力欄に「不都合が再現しなかった場合のみメールでの返信を希望します」と書き添えておいて頂けると助かります。")
                $0.cell.textLabel?.font = .preferredFont(forTextStyle: .caption2)
                $0.cell.textLabel?.numberOfLines = 0
            } <<< TextAreaRow() {
                $0.add(rule: RuleRequired())
                $0.placeholder = NSLocalizedString("BugReportViewController_DescriptionOfTheProblemPlaceHolder", comment: "起こっている問題を説明してください")
                $0.value = BugReportViewController.value.DescriptionOfTheProblem
                $0.textAreaHeight = .dynamic(initialTextViewHeight: 110)
            }.onChange({ (row) in
                if let value = row.value {
                    BugReportViewController.value.DescriptionOfTheProblem = value
                }
            })
            <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_ProblemOccurrenceProcedure", comment: "問題発生手順")
            } <<< TextAreaRow() {
                $0.placeholder = NSLocalizedString("BugReportViewController_ProblemOccurrenceProcedurePlaceHolder", comment: "問題が発生するまでの操作手順を書いてください")
                $0.value = BugReportViewController.value.ProblemOccurenceProcedure
                $0.textAreaHeight = .dynamic(initialTextViewHeight: 110)
            }.onChange({ (row) in
                if let value = row.value {
                    BugReportViewController.value.ProblemOccurenceProcedure = value
                }
            })
            <<< ButtonRow("TargetNovelAlertRow") { (row) in
                row.title = self.targetNovelButtonTitle()
                row.cell.textLabel?.numberOfLines = 0
            }.cellUpdate({ [weak self] cell, row in
                cell.textLabel?.textAlignment = .left
                row.title = self?.targetNovelButtonTitle()
            }).onCellSelection({ [weak self] _, _ in
                self?.showTargetNovelSelector()
            })
            <<< SwitchRow("IsEnableBackupFileSend") {
                $0.title = NSLocalizedString("BugReportViewController_IsEnableBackupFileSend", comment: "軽量バックアップファイルを添付する")
                $0.value = BugReportViewController.value.IsEnabledBackupFileSend
                $0.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                let judge = row.value
                if judge! {
                    NiftyUtility.EasyDialogBuilder(self)
                        .title(title: NSLocalizedString("BugReportViewController_ConfirmEnableBackupFileSend_title", comment:"確認"))
                        .textView(content: NSLocalizedString("BugReportViewController_ConfirmEnableBackupFileSend", comment:"ことせかい の軽量バックアップファイルを不都合報告mailに添付しますか？\n\n軽量バックアップファイルにはダウンロードされた小説の詳細(URL等)が含まれるため、開発者に公開されてしまっては困るような情報を ことせかい に含めてしまっている場合にはOFFのままにしておく必要があります。\nなお、軽量バックアップファイルが添付されておりませんと、開発者側で状況の再現が取りにくくなるため、対応がしにくくなる可能性があります。(添付して頂いても対応できない場合もあります)"), heightMultiplier: 0.6)
                        .addButton(title: NSLocalizedString("Cancel_button", comment: "cancel"), callback: { dialog in
                            row.value = false
                            BugReportViewController.value.IsEnabledBackupFileSend = false
                            row.updateCell()
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true, completion: nil)
                            }
                        })
                        .addButton(title: NSLocalizedString("OK_button", comment:"OK"), callback: {dialog in
                            BugReportViewController.value.IsEnabledBackupFileSend = true
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true)
                            }
                        })
                        .build().show()
                }else{
                    BugReportViewController.value.IsEnabledBackupFileSend = false
                }
            })
            <<< SwitchRow("IsAppendTargetNovelStoryText") { (row) in
                row.title = NSLocalizedString("BugReportViewController_IsAppendTargetNovelStoryText_Title", comment: "問題が発生する小説の本文も添付する")
                row.value = BugReportViewController.value.IsAppendTargetNovelStoryText
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                row.hidden = .function(["IsEnableBackupFileSend", "TargetNovelAlertRow"], { form -> Bool in
                    if let isBackupFileSend = (form.rowBy(tag: "IsEnableBackupFileSend") as? RowOf<Bool>)?.value {
                        if isBackupFileSend == false || BugReportViewController.value.TargetNovelNameSet.isEmpty {
                            return true
                        }
                    }
                    return false
                })
            }.onChange({ (row) in
                if let judge = row.value {
                    BugReportViewController.value.IsAppendTargetNovelStoryText = judge
                }
            })
            <<< SwitchRow("IsEnableLogSend") {
                $0.title = NSLocalizedString("BugReportViewController_IsEnableLogSend", comment: "内部に保存されている操作ログを添付する")
                $0.value = BugReportViewController.value.IsEnabledLogSend
                $0.cell.textLabel?.numberOfLines = 0
                }.onChange({ (row) in
                    let judge = row.value
                    if judge! {
                        NiftyUtility.EasyDialogBuilder(self)
                            .title(title: NSLocalizedString("BugReportViewController_ConfirmEnableLogSend_title", comment:"確認"))
                            .textView(content: NSLocalizedString("BugReportViewController_ConfirmEnableLogSend", comment:"ことせかい 内部に保存されている操作ログを不都合報告mailに添付しますか？\n\n操作ログにはダウンロードされた小説の詳細(URL等)が含まれるため、開発者に公開されてしまっては困るような情報を ことせかい に含めてしまっている場合にはOFFのままにしておく必要があります。\nなお、操作ログが添付されておりませんと、開発者側で状況の再現が取りにくくなるため、対応がしにくくなる可能性があります。(添付して頂いても対応できない場合もあります)"), heightMultiplier: 0.6)
                            .addButton(title: NSLocalizedString("Cancel_button", comment: "cancel"), callback: { dialog in
                                row.value = false
                                BugReportViewController.value.IsEnabledLogSend = false
                                row.updateCell()
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: true, completion: nil)
                                }
                            })
                            .addButton(title: NSLocalizedString("OK_button", comment:"OK"), callback: {dialog in
                                BugReportViewController.value.IsEnabledLogSend = true
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: true)
                                }
                            })
                            .build().show()
                    }else{
                        BugReportViewController.value.IsEnabledLogSend = false
                    }
                })
            <<< SwitchRow("IsNeedAppLog") {
                $0.title = NSLocalizedString("BugReportViewController_IsNeedAppLog", comment: "「アプリ内エラーのお知らせ」の内容を添付する")
                $0.value = BugReportViewController.value.IsNeedAppLog
                $0.cell.textLabel?.numberOfLines = 0
                }.onChange({ (row) in
                    if let isEnable = row.value {
                        BugReportViewController.value.IsNeedAppLog = isEnable
                    }
                })
            <<< BugReportAIDiagnosticsRow("BugReportAIDiagnostics") {
                $0.title=NSLocalizedString("BugReport_AIDiagnosticsSwitch",value:"Attach AI diagnostic logs",comment:"")
                $0.value=false
                $0.disabled=true
            }.onChange({[weak self] row in
                guard let row=row as? BugReportAIDiagnosticsRow else{return}
                self?.confirmAIDiagnosticAttachment(row)
            })
            <<< createStringSelectorRow(
                title: NSLocalizedString("BugReportViewController_IsNeedResponse", comment: "報告への返事"),
                selectorTitle: NSLocalizedString("BugReportViewController_IsNeedResponse", comment: "報告への返事"),
                options: [
                    NSLocalizedString("BugReportViewController_IsNeedResponse_Maybe", comment: "あっても良い"),
                    NSLocalizedString("BugReportViewController_IsNeedResponse_Must", comment: "必ず欲しい"),
                    NSLocalizedString("BugReportViewController_IsNeedResponse_Never", comment: "必要無い")
                ],
                value: BugReportViewController.value.IsNeedResponse
            ) { row in
                if let value = row.value {
                    BugReportViewController.value.IsNeedResponse = value
                }
            }
            <<< LabelRow() {
                $0.title = NSLocalizedString("BugReportViewController_InformationForIsNeedResponse", comment: "返事が許可されている場合には開発者から送信元のメールアドレスへ返信を行います。返信は遅くなる可能性があります。また、@gmail.com からのメールを受け取れるようにしていない場合など、返信が届かない場合があります。")
                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .caption2)
                $0.cell.textLabel?.numberOfLines = 0
            } <<< ButtonRow() {
            $0.title = NSLocalizedString("BugReportViewController_SendBugReportButtonTitle", comment: "不都合報告mailを作成する")
            }.onCellSelection({ (butonCellof, buttonRow) in
                var warningMessage = ""
                if BugReportViewController.value.TimeOfOccurence > Date.init(timeIntervalSinceNow: 0) {
                    warningMessage += NSLocalizedString("BugReportViewController_InvalidTimeOfOccurence", comment: "できるだけ正確な日時を指定してください。なお、未来の日時は指定できません。")
                }
                if BugReportViewController.value.DescriptionOfTheProblem == "" {
                    if warningMessage.count > 0 {
                        warningMessage += "\r\n"
                    }
                    warningMessage += NSLocalizedString("BugReportViewController_NoDescriptonOfTheProblem", comment: "問題の説明欄が空欄になっています。")
                }
                if warningMessage.count > 0 {
                    NiftyUtility.EasyDialogBuilder(self)
                        .title(title: NSLocalizedString("BugReportViewController_ErrorDialog", comment: "問題のある入力項目があります"))
                        .label(text: warningMessage, textAlignment: .left)
                        .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: false, completion: nil)
                            }
                        })
                        .build().show()
                    return;
                }
                if BehaviorLogger.LOGGER_ENABLED {
                    NiftyUtility.EasyDialogBuilder(self)
                        .label(text: NSLocalizedString("BugReportViewController_AddBehaviourLogAnnounce", comment: "ことせかい 内部に保存されている操作ログを不都合報告mailに添付しますか？\n\n操作ログにはダウンロードされた小説の詳細(URL等)が含まれるため、開発者に公開されてしまっては困るような情報を ことせかい に含めてしまっている場合には「いいえ」を選択する必要があります。\nまた、操作ログが添付されておりませんと、開発者側で状況の再現が取りにくくなるため、対応がしにくくなる可能性があります。(添付して頂いても対応できない場合もあります)"), textAlignment: .left)
                        .addButton(title: NSLocalizedString("BugReportViewController_NO", comment: "いいえ"), callback: { (dialog) in
                            self.sendBugReportMail(log: nil, description: BugReportViewController.value.DescriptionOfTheProblem, procedure: BugReportViewController.value.ProblemOccurenceProcedure, date: BugReportViewController.value.TimeOfOccurence, needResponse: BugReportViewController.value.IsNeedResponse, targetNovelSet: BugReportViewController.value.TargetNovelNameSet, isNeedBackupFile: BugReportViewController.value.IsEnabledBackupFileSend, isAppendTargetNovelStoryText: BugReportViewController.value.IsAppendTargetNovelStoryText, isNeedAppLog: BugReportViewController.value.IsNeedAppLog, completion: {
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: nil)
                                }
                            })
                        })
                        .addButton(title: NSLocalizedString("BugReportViewController_YES", comment: "はい"), callback: { (dialog) in
                            self.sendBugReportMail(log: BehaviorLogger.LoadLog(), description: BugReportViewController.value.DescriptionOfTheProblem, procedure: BugReportViewController.value.ProblemOccurenceProcedure, date: BugReportViewController.value.TimeOfOccurence, needResponse: BugReportViewController.value.IsNeedResponse, targetNovelSet: BugReportViewController.value.TargetNovelNameSet, isNeedBackupFile: BugReportViewController.value.IsEnabledBackupFileSend, isAppendTargetNovelStoryText: BugReportViewController.value.IsAppendTargetNovelStoryText, isNeedAppLog: BugReportViewController.value.IsNeedAppLog, completion: {
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: nil)
                                }
                            })
                        })
                    .build().show()
                }else{
                    if BugReportViewController.value.IsEnabledLogSend {
                        self.sendBugReportMail(log: NiftyUtility.getLogText(searchString: nil), description: BugReportViewController.value.DescriptionOfTheProblem, procedure: BugReportViewController.value.ProblemOccurenceProcedure, date: BugReportViewController.value.TimeOfOccurence, needResponse: BugReportViewController.value.IsNeedResponse, targetNovelSet: BugReportViewController.value.TargetNovelNameSet, isNeedBackupFile: BugReportViewController.value.IsEnabledBackupFileSend, isAppendTargetNovelStoryText: BugReportViewController.value.IsAppendTargetNovelStoryText, isNeedAppLog: BugReportViewController.value.IsNeedAppLog)
                    }else{
                        self.sendBugReportMail(log: nil, description: BugReportViewController.value.DescriptionOfTheProblem, procedure: BugReportViewController.value.ProblemOccurenceProcedure, date: BugReportViewController.value.TimeOfOccurence, needResponse: BugReportViewController.value.IsNeedResponse, targetNovelSet: BugReportViewController.value.TargetNovelNameSet, isNeedBackupFile: BugReportViewController.value.IsEnabledBackupFileSend, isAppendTargetNovelStoryText: BugReportViewController.value.IsAppendTargetNovelStoryText, isNeedAppLog: BugReportViewController.value.IsNeedAppLog)
                    }
                }
            })
    }

    private func checkSupportNotices() {
        if let url = URL(string: "https://limura.github.io/NovelSpeaker/ImportantInformation.txt") {
            NiftyUtility.cashedHTTPGet(url: url, delay: 60*60,
                successAction: { (data, encoding) in
                    if let str = String(data: data, encoding: encoding ?? .utf8) {
                        var text = ""
                        str.enumerateLines(invoking: { (line, inOut) in
                            if line.count > 0 && line[line.startIndex] != "#" {
                                text += line + "\r\n"
                            }
                        })
                        if text == "" {
                            return
                        }
                        text = String(text.prefix(text.count - 1))
                        DispatchQueue.main.async {
                            if let labelRow = self.form.rowBy(tag: "HiddenImportantInformationLabelRow") as? LabelRow {
                                labelRow.title = text
                                labelRow.hidden = false
                                labelRow.evaluateHidden()
                                if let section = self.form.sectionBy(tag: "HiddenImportantInformationSectionHeader") {
                                    section.hidden = false
                                    section.evaluateHidden()
                                }
                            }
                        }
                    }
            }, failedAction: nil)
        }
        NovelSpeakerUtility.GetAppStoreAppVersionInfo { date, version, err in
            if let latestVersion = version,
               let infoDictionary = Bundle.main.infoDictionary,
               let shortVersion = infoDictionary["CFBundleShortVersionString"] as? String,
               latestVersion != shortVersion {
                DispatchQueue.main.async {
                    if let labelRow = self.form.rowBy(tag: "HiddenUpdateVersionAliveLabelRow") as? LabelRow {
                        labelRow.title = NSLocalizedString(
                            "BugReportViewController_UpdateVersionAlivedMessage",
                            comment: "ことせかい の更新されたバージョンがあるようです。お問い合わせをされる前に、AppStoreアプリから ことせかい をアップデートし、それでも問題が発生するかどうかをご確認の上お問い合わせいただけますと助かります。"
                        )
                        labelRow.hidden = false
                        labelRow.evaluateHidden()
                        if let section = self.form.sectionBy(tag: "HiddenImportantInformationSectionHeader") {
                            section.hidden = false
                            section.evaluateHidden()
                        }
                    }
                }
            }
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Dispose of any resources that can be recreated.
    }
    
    @objc func multipleSelectorDone(_ item:UIBarButtonItem) {
        _ = navigationController?.popViewController(animated: true)
    }

    // 「問題が発生する小説」選択ボタンのタイトル(選択件数を付ける)。
    func targetNovelButtonTitle() -> String {
        let base = NSLocalizedString("BugReportViewController_TargetNovelName", comment: "問題が発生する小説(もしあれば)")
        let count = BugReportViewController.value.TargetNovelNameSet.count
        if count > 0 {
            return base + " (\(count))"
        }
        return base
    }

    // 検索・並び替えのできる小説選択画面(共通部品)を開く。
    func showTargetNovelSelector() {
        let selector = MultipleNovelIDSelectorViewController()
        selector.IsUseAnyNovelID = false
        selector.OverrideTitle = NSLocalizedString("BugReportViewController_TargetNovelName_SelectorTitle", comment: "問題が発生する小説")
        selector.SelectedNovelIDSet = Set(BugReportViewController.value.TargetNovelNameSet.map({ $0.novelID }))
        selector.delegate = self
        self.navigationController?.pushViewController(selector, animated: true)
    }

    // MARK: - MultipleNovelIDSelectorDelegate
    func MultipleNovelIDSelectorSelected(selectedNovelIDSet: Set<String>, hint: String) {
        let newSet = RealmUtil.RealmBlock { (realm) -> Set<NovelTitle2ID> in
            var s = Set<NovelTitle2ID>()
            for novelID in selectedNovelIDSet {
                if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                    s.insert(NovelTitle2ID(title: novel.title, novelID: novelID))
                }
            }
            return s
        }
        BugReportViewController.value.TargetNovelNameSet = newSet
        DispatchQueue.main.async {
            if let row = self.form.rowBy(tag: "TargetNovelAlertRow") as? ButtonRow {
                row.title = self.targetNovelButtonTitle()
                row.updateCell()
            }
            self.form.rowBy(tag: "IsAppendTargetNovelStoryText")?.evaluateHidden()
        }
    }

    /*
    // MARK: - Navigation

    // In a storyboard-based application, you will often want to do a little preparation before navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        // Get the new view controller using segue.destinationViewController.
        // Pass the selected object to the new view controller.
    }
    */
    
    @discardableResult
    func sendNewFeatureMail(description:String, needResponse:String) -> Bool {
        if !MFMailComposeViewController.canSendMail() {
            return false;
        }
        let appVersionString = NiftyUtility.GetAppVersionString()
        let (isBackgroundFetchEnabled, preferredSiteInfoURLList, novelSpeakerSiteInfoURL, autopagerizeSiteInfoURL) = RealmUtil.RealmBlock { (realm) -> (Bool, [String], String, String) in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                var p:[String] = []
                p.append(contentsOf: globalState.preferredSiteInfoURLList)
                return (globalState.isBackgroundNovelFetchEnabled, p, globalState.novelSpeakerSiteInfoURL, globalState.autopagerizeSiteInfoURL)
            }
            return (false, [], "", "")
        }
        let additionalHint:String
        if let hint = self.additionalHintString {
            additionalHint = "\r\n\(hint)"
        }else{
            additionalHint = ""
        }
        let picker = MFMailComposeViewController()
        picker.mailComposeDelegate = self
        if UIDevice.current.userInterfaceIdiom == .pad {
            picker.modalPresentationStyle = .automatic
        }
        picker.setSubject(NSLocalizedString("BugReportViewController_SendNewFeatureMailSubject", comment:"ことせかい 新機能等の提案"))
        picker.setToRecipients(["limuraproducts@gmail.com"])
        let messageBody =
            description
            + NSLocalizedString("BugReportViewController_SendNewFeatureMailInformation", comment: "\n\n===============\nここより下の行は編集しないでください。\n\n")
            + NSLocalizedString("BugReportViewController_SendBugReport_IsNeedResponse", comment: "返信") + ": " + needResponse
            + "\r\niOS version: " + UIDevice.current.systemVersion
            + "\r\nmodel: " + UIDevice.modelName
            + "\r\nApp version:" + appVersionString
            + "\r\nuse iCloud sync: \(RealmUtil.IsUseCloudRealm())"
            + "\r\nAutomatic updates for novels: \(isBackgroundFetchEnabled)"
            + "\r\npreferredSiteInfoURLList: \(preferredSiteInfoURLList)"
            + "\r\nnovelSpeakerSiteInfoURL: \(novelSpeakerSiteInfoURL)"
            + "\r\nautopagerizeSiteInfoURL: \(autopagerizeSiteInfoURL)"
            + additionalHint
        picker.setMessageBody(htmlBody(fromPlainText: messageBody), isHTML: true)
        present(picker, animated: true, completion: nil)
        return true;

    }

    /// The ordinary report attachment includes debug metadata, but never reads
    /// the separate opt-in response store.
    static func applicationLogAttachmentData() -> Data? {
        AppInformationLogger.LoadLogString(isIncludeDebugLog: true).data(using: .utf8)
    }

    static func aiDiagnosticAttachmentData(enabled:Bool,load:()throws->[AIResponseLog])throws->Data? {
        guard enabled else{return nil}
        let records=try load()
        guard !records.isEmpty else{return nil}
        return try JSONEncoder().encode(records)
    }

    @discardableResult
    func sendBugReportMail(log:String?, description:String, procedure:String, date:Date, needResponse:String, targetNovelSet:Set<NovelTitle2ID>, isNeedBackupFile:Bool, isAppendTargetNovelStoryText:Bool, isNeedAppLog:Bool, completion:(() -> Void)? = nil) -> Bool {
        if !MFMailComposeViewController.canSendMail() {
            return false;
        }
        let aiDiagnosticAttachment:Data?
        do {
            aiDiagnosticAttachment=try Self.aiDiagnosticAttachmentData(enabled:includeAIDiagnostics){try AIResponseLogStore.shared.load()}
        } catch {
            showAIDiagnosticAttachmentUnavailable(empty:false)
            return false
        }
        if includeAIDiagnostics && aiDiagnosticAttachment==nil {
            showAIDiagnosticAttachmentUnavailable(empty:true)
            return false
        }
        var appVersionString = "*"
        if let infoDictionary = Bundle.main.infoDictionary, let bundleVersion = infoDictionary["CFBundleVersion"] as? String, let shortVersion = infoDictionary["CFBundleShortVersionString"] as? String {
            appVersionString = String.init(format: "%@(%@)", shortVersion, bundleVersion)
        }
        let novelData = targetNovelSet.map { (content) -> String in
            return content.title + "\r\n" + content.novelID
        }.joined(separator: "\r\n---\r\n")
        let (isBackgroundFetchEnabled, preferredSiteInfoURLList, novelSpeakerSiteInfoURL, autopagerizeSiteInfoURL) = RealmUtil.RealmBlock { (realm) -> (Bool, [String], String, String) in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                var p:[String] = []
                p.append(contentsOf: globalState.preferredSiteInfoURLList)
                return (globalState.isBackgroundNovelFetchEnabled, p, globalState.novelSpeakerSiteInfoURL, globalState.autopagerizeSiteInfoURL)
            }
            return (false, [], "", "")
        }
        let additionalHint:String
        if let hint = self.additionalHintString {
            additionalHint = "\r\n\(hint)"
        }else{
            additionalHint = ""
        }
        
        let picker = MFMailComposeViewController()
        picker.mailComposeDelegate = self
        if UIDevice.current.userInterfaceIdiom == .pad {
            picker.modalPresentationStyle = .automatic
        }
        picker.setSubject(NSLocalizedString("BugReportViewController_SendBugReportMailSubject", comment:"ことせかい 不都合報告"))
        picker.setToRecipients(["limuraproducts@gmail.com"])
        let messageBody =
            NSLocalizedString("BugReportViewController_SendBugReportMailInformation", comment: "\n\n===============\nここより下の行は編集しないでください。\nなお、問題の発生している場面のスクリーンショットなどを添付して頂けると、より対応しやすくなるかと思われます。")
            + "\r\n"
            + "\r\n" + NSLocalizedString("BugReportViewController_SendBugReport_IsNeedResponse", comment: "返信を希望する") + ": " + needResponse
            + "\r\niOS version: " + ProcessInfo.processInfo.operatingSystemVersionString
            + "\r\nmodel: " + UIDevice.modelName
            + "\r\nApp version:" + appVersionString
            + "\r\nuse iCloud sync: \(RealmUtil.IsUseCloudRealm())"
            + "\r\nAutomatic updates for novels: \(isBackgroundFetchEnabled)"
            + "\r\npreferredSiteInfoURLList: \(preferredSiteInfoURLList)"
            + "\r\nnovelSpeakerSiteInfoURL: \(novelSpeakerSiteInfoURL)"
            + "\r\nautopagerizeSiteInfoURL: \(autopagerizeSiteInfoURL)"
            + additionalHint
            + "\r\n" + NSLocalizedString("BugReportViewController_TimeOfOccurrence", comment: "問題発生日時") + ": " + date.description(with: Locale.init(identifier: "ja_JP"))
            + "\r\n-----\r\n" + NSLocalizedString("BugReportViewController_SendBugReport_Description", comment: "不都合の概要") + ":\r\n" + description
            + "\r\n-----\r\n" + NSLocalizedString("BugReportViewController_SendBugReport_Procedure", comment: "不都合の再現方法") + ":\r\n" + procedure
            + "\r\n-----\r\n" + NSLocalizedString("BugReportViewController_SendBugReport_TargetNovelNameList", comment: "問題の起こった小説:") + "\r\n\r\n" + novelData
        picker.setMessageBody(htmlBody(fromPlainText: messageBody), isHTML: true)
        if let log = log {
            if let data = log.data(using: .utf8) {
                picker.addAttachmentData(data, mimeType: "text/plain", fileName: "operation_log.txt")
            }
        }
        if isNeedAppLog, let log = Self.applicationLogAttachmentData() {
            picker.addAttachmentData(log, mimeType: "text/plain", fileName: "application_log.txt")
        }
        if let aiDiagnosticAttachment {
            picker.addAttachmentData(aiDiagnosticAttachment,mimeType:"application/json",fileName:"ai_diagnostic_logs.json")
        }
        if isNeedBackupFile == true {
            DispatchQueue.main.async {
                let labelTag = 100
                let allNovelIDArray = RealmUtil.RealmBlock { (realm) -> [String] in
                    if let novelArray = RealmNovel.GetAllObjectsWith(realm: realm) {
                        return novelArray.map({$0.novelID})
                    }
                    return []
                }
                let dialog = NiftyUtility.EasyDialogBuilder(self)
                    .label(text: NSLocalizedString("SettingsViewController_CreatingBackupData", comment: "バックアップデータ作成中です。\r\nしばらくお待ち下さい……"), textAlignment: NSTextAlignment.center, tag: labelTag)
                    .build()
                dialog.show()
                DispatchQueue.global(qos: .userInitiated).async {
                    let targetNovelIDArray:[String]
                    if isAppendTargetNovelStoryText && targetNovelSet.count > 0 {
                        targetNovelIDArray = targetNovelSet.map({$0.novelID})
                    }else{
                        targetNovelIDArray = []
                    }
                    if let backupDataURL = NovelSpeakerUtility.CreateBackupData(forNovelIDArray: allNovelIDArray, forStorySaveNovelIDArray: targetNovelIDArray, progress: { (description) in
                        DispatchQueue.main.async {
                            if let label = dialog.view.viewWithTag(labelTag) as? UILabel {
                                label.text = NSLocalizedString("SettingsViewController_CreatingBackupData", comment: "バックアップデータ作成中です。\r\nしばらくお待ち下さい……") + "\r\n"
                                    + description
                            }
                        }
                    }), let backupData = try? Data(contentsOf: backupDataURL) {
                        let mimeType:String
                        if backupDataURL.pathExtension == "novelspeaker-backup-json" {
                            mimeType = "application/json; charset=utf-8"
                        }else{
                            mimeType = "application/zip"
                        }
                        picker.addAttachmentData(backupData, mimeType: mimeType, fileName: backupDataURL.lastPathComponent)
                    }
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: false) {
                            DispatchQueue.main.async {
                                self.present(picker, animated: true, completion: completion)
                            }
                        }
                    }
                }
            }
        }else{
            present(picker, animated: true, completion: completion)
        }
        return true;
    }
    private func showAIDiagnosticAttachmentUnavailable(empty:Bool) {
        resetAIDiagnosticAttachment()
        let title=NSLocalizedString("BugReport_AIDiagnosticsUnavailableTitle",value:"AI logs were not attached",comment:"")
        let message=empty
            ? NSLocalizedString("BugReport_AIDiagnosticsEmpty",value:"No AI diagnostic logs have been saved on this device. You can create the email again without them.",comment:"")
            : NSLocalizedString("BugReport_AIDiagnosticsReadFailed",value:"Saved AI diagnostic logs could not be read. You can create the email again without them.",comment:"")
        let alert=UIAlertController(title:title,message:message,preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:NSLocalizedString("OK_button",comment:"OK"),style:.default))
        if let presentedViewController {
            presentedViewController.dismiss(animated:true){[weak self] in self?.present(alert,animated:true)}
        }else{present(alert,animated:true)}
    }

    // MFMailComposeViewController でmailアプリ終了時に呼び出されるのでこのタイミングで viewController を取り戻します
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        resetAIDiagnosticAttachment()
        dismiss(animated: true, completion: nil)
    }
    
}
