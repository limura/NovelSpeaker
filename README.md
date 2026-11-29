* How to build

1. install cocoapods
2. pod install
3. sh patch.sh
4. open novelspeaker.xcworkspace (not novelspeaker.xcodeproj)
5. build

## Irodori-TTS

ことせかいは [Irodori-TTS（Aratako）](https://github.com/Aratako/Irodori-TTS) を
[speech.cpp](https://github.com/nyosegawa/speech.cpp) 経由で端末内で実行します。
iOS 16以降かつApple GPU Family 7以降（A14・M1以降）が必要です。Mac CatalystとwatchOSではIrodori-TTSによる合成に対応していません。

1. 「設定」→「Irodori-TTSの設定」で、モデルの利用条件を確認してモデルを取得します。合成モデルはアプリに同梱されていません。
2. 「登録済みの声を管理」から、説明で声を作成したり、参照音声を取り込んだり、[公開の声カタログ](https://limura.github.io/NovelSpeaker-VoiceCatalog/)から声を追加したりできます。
3. 「発話設定」で読み上げエンジンとしてIrodori-TTSを選び、使う声を指定します。「人物・声」で人物に発話設定を割り当てると、セリフごとに声を変えられます。

新しい音声の生成はアプリが前面にある間に行います。バックグラウンドでは作成済みの音声を再生でき、音声が尽きた場合は設定に応じてシステム音声に切り替えるか停止します。長時間聴く場合や生成が再生に追いつかない場合は、事前生成音声を利用してください。

同梱の標準参照音声 `default.voice.gguf` の出所と利用条件（フォークへの同梱・配布を含む）は、[標準参照音声の README](NovelSpeaker/Resources/IrodoriDefaultVoice-v1/README.md) を参照してください。

### ソースからビルドする場合

アプリ本体のビルドには、Gitに含まれないVOICEVOX・speech.cppの依存ファイルも必要です。詳細は [AGENTS.md](AGENTS.md) を参照してください。

- VOICEVOXの依存ファイルは `bash scripts/fetch_voicevox_vendor.sh` で用意します。
- speech.cppは、別の開発プロジェクト `SpeechCppIOSLab` でライブラリをビルドした後、次のコマンドでXCFrameworkとMetalライブラリを取り込みます。

  ```sh
  bash scripts/prepare_speechcpp_vendor.sh /path/to/SpeechCppIOSLab
  ```

- speech.cppとggmlのライセンスは「設定」→「権利表記」で確認できます。モデルの利用条件はモデルの取得画面と配布元を参照してください。
