# Irodori-TTS の標準参照音声 / Bundled Irodori-TTS reference voice

`default.voice.gguf` は、ことせかい で Irodori-TTS の声を指定していないときに使う標準の参照音声データです。[Irodori-TTS（Aratako）](https://github.com/Aratako/Irodori-TTS) で説明文だけから生成した音声を、[speech.cpp](https://github.com/nyosegawa/speech.cpp) で変換しました。元の音声を生成する際に別の参照音声は使っておらず、特定の実在人物の声を再現する意図もありません。生成に使ったモデルの版は未記録です。元の WAV と合成モデル本体は、このフォルダには含まれません。

このファイルは、[ことせかい 声カタログ](https://limura.github.io/NovelSpeaker-VoiceCatalog/)の「男性 アナウンサー1」と同一の参照音声データです。本ファイルにはソースコードの MIT ライセンスではなく、以下の利用条件が適用されます。

- 試聴し、ことせかい およびそのフォークで読み上げに使用できます。
- この利用条件と出所表示を維持することを条件に、`default.voice.gguf` を改変せず、ことせかい のフォークのソースリポジトリおよびビルド済みアプリに同梱して配布できます。
- 実在の人物へのなりすましや、聞き手を誤認させる用途には使わないでください。
- この同梱・配布の許可は、元の WAV や合成モデルには適用されません。

## English

`default.voice.gguf` is the default reference voice used when no Irodori-TTS voice is selected in NovelSpeaker. The audio was generated from a text description alone with [Irodori-TTS (Aratako)](https://github.com/Aratako/Irodori-TTS) and converted with [speech.cpp](https://github.com/nyosegawa/speech.cpp). No other reference recording was used to generate the audio, and it was not intended to imitate any real person. The exact model version was not recorded. Neither the original WAV nor the synthesis model is included in this folder.

The file is identical to the reference voice data for “男性 アナウンサー1” in the [NovelSpeaker Voice Catalog](https://limura.github.io/NovelSpeaker-VoiceCatalog/). The following terms apply to this file instead of the source code's MIT License:

- You may preview the voice and use it for reading aloud in NovelSpeaker and its forks.
- You may distribute the unmodified `default.voice.gguf` bundled with a NovelSpeaker fork, both in its source repository and in its built app, provided you retain these terms and the attribution above.
- Do not use the voice to impersonate real people or mislead listeners.
- This permission to bundle and distribute does not extend to the original WAV or synthesis model.
