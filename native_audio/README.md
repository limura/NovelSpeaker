# 音声合成ライブラリの固定ソース・再生成

このディレクトリは CocoaPods のソース Pod の修正ではありません。アプリは自前 vendor のコンパイル済み XCFramework を使います。元ソースに patch を適用し、ライブラリをビルドした後に明示的に取り込む必要があります。通常の `patch.sh` は巨大なビルドや取込を開始しません。

## 固定範囲

`sources.lock.json` が upstream commit、変更前後の対象ファイル SHA256、patch SHA256、診断 overlay、ORT バイナリとツールチェーンを固定します。VOICEVOX 0.17.0 / ORT 1.23.2、speech.cpp 0.19.0 (`c659394d`) と対応 ggml (`2e032120`) を固定します。VOICEVOX / ORT の版・ソース・バイナリは変更しません。Cargo の workspace version のみ公式リリースと同じ 0.17.0 に stamp し、依存版を更新しません。

- `voicevox/vvm-fallible-reserve.patch`: VVM entry の `Vec::with_capacity` を `try_reserve_exact` に変更。確保失敗は既存の ReadZipEntry error / C API error 17 へ返します。
- `voicevox/vvm-fixed-entry-read.patch`: Fixed-length read, one-byte EOF probe, and CRC validation eliminate implicit EOF growth. Size/CRC errors retain C API error17.
- `voicevox/allocation-fault-test-only.patch`: 隔離した macOS C API 試験専用。指定サイズの確保を NULL にする allocator。製品ビルド前に必ず除去し、export を検査します。
- `irodori/diagnostic-hooks.patch`: 従来の診断 overlay を保持。
- `irodori/model-memory-mark.patch`、`metal-host-counters.patch`: モデル load/free 境界と Metal shared-owned host buffer の累積確保/API解放カウンタ。この診断 patch 自体は確保動作を変更しません。

## 適用のみ

リポジトリ root で `bash patch.sh --audio-sources voicevox /absolute/path/to/voicevox_core`。他の component は `speechcpp`、`ggml`。`--verify` と `--reverse` も使用可能です。既に適用済みは無変更、未知 revision・対象ファイル・改変 patch・symlink は失敗します。普通の `bash patch.sh` の既存 Pod patch 運用は維持します。

## 明示的なビルドと取込

Xcode 27.1 (27A9275)、arm64 CMake 4.2.3、Rust 1.96.0 を用意してください。専用作業先を絶対パスで指定します。スクリプトはグローバルの Rust / xcode-select を変更しません。作業先の `toolchain/cargo` と `toolchain/rustup` に Rust を準備し、aarch64-apple-ios、aarch64-apple-ios-sim、x86_64-apple-ios targets を追加します。ネットワーク取得は固定 commit と検証済み host ORT archive に限定します。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 -B scripts/rebuild_audio_libraries.py prepare --work /absolute/isolated/work
python3 -B scripts/rebuild_audio_libraries.py test-voicevox --work /absolute/isolated/work --cmake /absolute/path/to/cmake
python3 -B scripts/rebuild_audio_libraries.py build-voicevox --work /absolute/isolated/work --cmake /absolute/path/to/cmake
python3 -B scripts/rebuild_audio_libraries.py build-speechcpp --work /absolute/isolated/work --cmake /absolute/path/to/cmake
python3 -B scripts/rebuild_audio_libraries.py vendor --work /absolute/isolated/work
```

`test-voicevox` は既存 test VVM / OpenJTalk 辞書を使い、制御した一確保だけを失敗させます。修正前 SIGABRT、修正後3回 error17、handleのclose/reopen・retry合成、正常 WAV の一致を検査します。無制限のメモリ圧迫ではありません。テストのみの patch は finally で除去します。

製品は iOS arm64、VOICEVOX Simulator arm64+x86_64、speech.cpp Simulator arm64 を生成します。VOICEVOX の macOS slice は元のまま保持します（今回の iOS アプリでは使用しません）。ORT XCFramework は変更しません。Rust の最適化/LTO/panic=abort は維持し、Xcode 27.1 linker が Rust strip の LINKEDIT を拒否するため strip=false / debug=1 としています。これは音声処理の変更ではなく symbol 保持です。

vendor は red-green 証拠・source-lock・VOICEVOX artifact SHA・speech公開headerを確認し、旧ライブラリを作業先 original-vendor に保全します。失敗時はライブラリを戻します。元の SpeechCppIOSLab は編集せず、専用 work 内だけをビルドします。ライセンスは既存の取り込み処理で維持します。source-lock と framework は同時に扱ってください。ABI / header / architecture とアプリ回帰、Release を再検証してから配備します。バイト単位の再ビルド一致は保証していません（ビルドパス・署名等が含まれます）。

## speech.cpp の単独更新

`build-speechcpp` は speech.cpp / ggml だけを準備・ビルドし、VOICEVOX や旧作業場を変更しません。
iOS 向け静的ライブラリのビルド下限はアプリと同じ 15.0 です。Irodori-TTS の利用条件は変わりません。
組み込み時に iOS 15 にない Objective-C の retain/release シンボルへの参照を検査します。
診断 hooks / model memory mark / Metal host counters は適用・リンクしません。残る patch は
`metal-partial-allocation-cleanup.patch` のみで、上流で未修正の所有バッファ生成失敗と residency set 初期化失敗の2経路だけを後始末します。成功時の処理は変えず、失敗時は従来どおり NULL を返します。
過去の診断 patch / overlay は履歴資料として残していますが、現在の lock の overlays は空です。
アプリ側の process / VM / Metal の点計測は引き続き使用可能です。native allocation counter は出力しません。

```sh
python3 -B scripts/rebuild_audio_libraries.py build-speechcpp --work /absolute/new/work --cmake /absolute/path/to/cmake
python3 -B native_audio/irodori/test-metal-partial-cleanup.py /absolute/new/work/speech-lab/Vendor/speech.cpp/ggml /absolute/test-output
# 公開 header の変更を確認して NovelSpeaker/IrodoriSpeech.h と揃えた後に実行:
python3 -B scripts/rebuild_audio_libraries.py vendor-speechcpp --work /absolute/new/work
```

`vendor-speechcpp` は source lock、version、commit、両アーキテクチャの artifact SHA256 と header を検証し、旧成果物を `original-speech-vendor` に保全します。モデル・声ファイル・同意・配信先には変更を加えません。
0.19.0 では v5 Small PDD4 / PDD2（Q8_0、w384-48k）を追加し、GPU の文分割・続き生成は upstream のままです。A13 は PDD4 / PDD2、GPU 対応機は通常版 Q4_K も新規取得候補にします。既存の MF と v4.1 のファイル・設定は削除しません。カタログの runtime / commit と個別 artifact の固定照合は維持します。音声キャッシュには runtime と PDD の decoder を含め、以前のファイルは削除しません。

## 0.8.10 時点の診断と限界（履歴）

以下の native 診断説明・host counter テストは旧 runtime の記録です。0.11.0 のビルドには含めません。

Xcode console の `[IrodoriFlow]` で絞ります。DEBUG 定義に依存しません。モデル切替全体を採取し、`allocation.memory` の unload前後・VM内訳、`allocation.native` の load/free、`voicevox.vvm_open_*` / `voicevox.vvm_load_*` を時刻で照合してください。本文、URL、ファイル名は出力しません。

host_scope=ggml_metal_owned_shared は Metal 共有かつライブラリ所有の host buffer だけです。`freed_api_bytes` は free API の実行量であり OS の即時回収保証ではありません。CPU backend / ORT / その他 heap は含まず、VM / footprint と併読します。Simulator CPU 試験は実機 Metal の残留原因の証明ではありません。

The ZIP entry buffer now uses fallible initial reservation and fixed-length read with EOF/CRC validation. Other Rust, ONNX and error-formatting allocations remain outside this fix. Audio semantics, model, public ABI, runtime version and cache identity remain unchanged; normal WAV output is bit-identical.

## host 確保失敗の追加診断 (host-memory-v2)

`posix_memalign` 失敗時だけ `allocation.host_failure` 一行を出します。`result` は関数の戻り値であり errno ではありません。要求/丸め後サイズ、実alignment/ページサイズ、alignmentのべき2・ポインタ幅倍数、丸めoverflowの有無を記録します。allocationの実行方法・丸め・再試行は変更しません。成功カウンタ0はこの対象の成功確保がないことだけを示し、他のリーク全般を否定しません。

固定ggmlソースから実関数を抽出した小確保fixture:
`python3 -B native_audio/irodori/test-host-failure.py /absolute/work/speech-lab/Vendor/speech.cpp/ggml /absolute/test-output`

通常の小容量確保、注入した ENOMEM(12)/EINVAL(22)、丸めoverflow診断を確認します。注入はfixtureのwrapperだけで、製品には含みません。巨大確保は行いません。同じ生成Cをarm64-apple-ios16.0-simulator向けにcompile/signし、専用Simulatorのsimctl spawnでも実行できます。

## システム VM の失敗時観測（Swift 側のみ）

アプリのモデル読込／合成が `SPEECH_ERROR_OUT_OF_MEMORY` を返した場合だけ、公開 `host_statistics64(HOST_VM_INFO64)` と `host_page_size` で `allocation.system_vm` 一行を追加します。音声合成ライブラリの patch / source-lock / framework は変更せず、通常の Xcode build で反映されます。DEBUG 定義は不要です。

値はページ数です。`host_free_pages` はその時点のfreeページ数（speculativeを含む）であり、実効的に確保できる空き容量ではありません。active / inactive / wired / speculative / purgeable / compressor storage / internal / external は分類の重複があるため単純加算しません。compressor storageは圧縮データの保管に使うページ数で、圧縮前サイズではありません。query失敗／古い返却構造で不足した項目はunknownとし、API結果と返却countを記録します。ホストportは取得後に解放します。

既存 `available_bytes` は `os_proc_available_memory()` の値で、端末全体の空きRAMではなく、このプロセスの現在のdirty-memory上限までの残量です。`available_bytes_scope=process_dirty_limit_remaining` を明示します。システムVM値と合わせても一確保の成功保証や単一の『実効空き』には換算しません。確保方法・モデル・runtime/cache identityは変更しません。

## Fixed ZIP entry read regression

Run `python3 -B native_audio/voicevox/test-fixed-entry-read.py /absolute/work/voicevox_core /absolute/test-output` with the dedicated cargo1.96.0 environment. Nine cases extract the actual product read_file: stored/deflated/empty, declared size too long/short, CRC mismatch, initial allocation failure/retry, no EOF growth, and near-EOF I/O failure/retry.

The previous initial-reservation test missed normal EOF growth. The updated test-voicevox command now saves both pre-fix aborts, checks three initial failure/error17 returns, verifies that the former EOF growth allocation is never requested, and checks invalid entry error17/retry with identical normal WAV output. Other Rust/ONNX/error-format allocations remain outside this fix.


## Metal 部分確保失敗の後始末

`irodori/metal-partial-allocation-cleanup.patch` は `ggml_metal_buffer_init` の Metal buffer / residency set 初期化失敗の2経路で、構造体だけの free を既存の完全な buffer cleanup に置き換えます。確保済みの owned host 領域、Metal buffer、residency set を解放し、旧版では既存カウンタにも反映しました（0.11.0 はカウンタを含みません）。正常な確保・音声処理・cache identity は変更しません。先頭の posix_memalign ENOMEM の原因対策や全 allocation failure の保証ではありません。

小規模 fixture（各1MiB、実際のiOS側 host/init/free 関数を抽出し、Metal APIだけを代役化。実GPUや実機OOM試験ではありません）:

```sh
python3 -B native_audio/irodori/test-metal-partial-cleanup.py /absolute/work/speech-lab/Vendor/speech.cpp/ggml /absolute/test-output
```

0.11.0 の fixture は上流ソースを git show から読み、未解放ゼロの期待で red を検証します。修正後は host / Metal / residency 失敗と各3回再試行、private Metal / residency 失敗、shared/private 正常解放の10件が通り、失敗時 NULL の返却も検証します。適用・再ビルド・vendorは上記の明示コマンドを使用してください。通常のXcodeビルドで巨大なライブラリビルドは始まりません。

外部から互換モデルを追加する手順: [Irodori-TTS の署名付き追加カタログ](irodori-signed-model-additions.md)。
