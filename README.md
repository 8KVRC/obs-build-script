# カスタムビルド ポータブル OBS Studio 自動構築スクリプト

このツールは、fdk-aacのコンパイルから「576kbps上限解放」「20kHzカットオフ適用」、さらに各種プラグインの同梱やポータブル化までを**1クリックで全自動構築**するスクリプトです。
カスタム出力 (FFmpeg) で Apple の AAC エンコーダー (`aac_at`) も使えるようにします。

> 以前の「obs-deps で FFmpeg をビルド → OBS をビルド」する 2 段階のスクリプトは [`legacy/`](legacy/) に残しています。

## 概要

以下の作業を自動で行います。

1. **fdk-aac の自動ビルド**
2. **OBS Studio ソースコードの取得とパッチ適用**
   * 取得するバージョンは指定できます (省略時は最新の安定版)
   * オーディオビットレート上限を `576kbps` に解放
   * fdk-aac の帯域制限を `20000Hz` に拡張
3. **aac_at 入り FFmpeg のビルド** (カスタム出力用、省略可)
   * その OBS が使う obs-deps と同じ版で FFmpeg を作り直し、[AudioToolboxWrapper](https://github.com/maz-1/AudioToolboxWrapper) を組み込みます
4. **OBS Studio の自動ビルド**
5. **ポータブル環境の構築**
   * 必要なランタイム（VC++、GStreamerなど）の自動収集と配置
   * 3. で作った FFmpeg の DLL を、OBS に同梱される FFmpeg と差し替え
   * 外部プラグインの自動ダウンロードと配置 (Spout2, DistroAV, GStreamer)
   * ローカルZIPからの追加プラグイン自動抽出
6. **専用ランチャー・ショートカットの生成**

## 事前準備（初回のみ）

このスクリプトを実行するには、Visual Studio などの開発環境が必要です。
環境が構築されていない場合は、管理者権限でコマンドプロンプトを開き、以下のコマンドを実行してください。

```cmd
setup_env.bat
```

`setup_env.bat` は Visual Studio、GStreamer、NDI ランタイム、PowerShell 7、Meson を入れます。

* OBS は、版ごとに決まった MSVC のツールセットでビルドします (例: OBS 33.0.3 は Visual Studio 2026 の中の「MSVC v143 ビルド ツール (v14.44)」)。足りないときは、時間のかかるビルドを始める前に止まって、入れるべき部品を表示します。`setup_env.bat` は OBS 33.0.3 に必要な部品を入れます。

### aac_at を使う場合

* **PowerShell 7 (pwsh)** が必要です (FFmpeg のビルドに使う obs-deps が要求します)。`setup_env.bat` で入ります。
* Visual Studio に **「Windows 用 C++ Clang コンパイラ」と「LLVM (clang-cl) ツールセットの MSBuild サポート」** が必要です (AV1 エンコーダー aom のビルドに使います)。`setup_env.bat` で入ります。足りないときは、ビルドの前に止まって知らせます。
  * 古い OBS (32.x など) は、FFmpeg を Visual Studio 2022 でビルドします。その場合は Visual Studio 2022 にこの 2 つが必要です (`setup_env.bat` は Visual Studio 2026 にだけ入れます)。どの Visual Studio が使われるかは [docs/AAC_AT.md](docs/AAC_AT.md) の「事前の確認」を見てください。
* **MSYS2・7-Zip・Meson** も必要ですが、無ければビルド中に obs-deps が winget で自動的に入れます。
* **iTunes (64 ビット、Apple のサイトから入れるデスクトップ版)** を入れてください。aac_at は実行時に iTunes の `CoreAudioToolbox.dll` を読み込みます。
  * Microsoft Store 版の iTunes では動かないという報告があります。
  * iTunes が無くても OBS は起動しますが、aac_at でのエンコードは失敗します。
  * Apple の DLL は再配布できないため、このスクリプトは DLL を同梱しません。

aac_at が要らない場合は `-SkipAacAt` を付けると、この工程を丸ごと飛ばします (OBS 公式と同じ FFmpeg のままになります)。

## インストール手順

1. 任意の作業フォルダを作成し、本スクリプト群を展開します。
2. 追加したいプラグインの ZIP ファイルがあれば、同じ作業フォルダに配置します。
3. **`install.bat`** をダブルクリックして実行します。
4. 黒い画面（PowerShell）が開き、自動でビルドが開始されます。完了までしばらくお待ちください。
   * aac_at 入り FFmpeg のビルドがあるため、初回は 1 時間以上かかることがあります。

### オプション

コマンドプロンプトから `install.bat` に引数を付けて実行すると、動作を変えられます。

| オプション | 内容 |
|---|---|
| `-ObsVersion <タグ>` | 取得する OBS Studio のバージョン (Git のタグ) を指定します。例: `32.0.2`。省略時は最新の安定版 (beta / rc を除く) |
| `-SkipAacAt` | aac_at 入り FFmpeg のビルドを省きます |

```cmd
install.bat -ObsVersion 32.0.2
install.bat -SkipAacAt
install.bat -ObsVersion 32.0.2 -SkipAacAt
```

* 存在しないタグを指定すると、最近のタグの一覧を表示して止まります。
* aac_at 用の FFmpeg は、指定した版の OBS が使う obs-deps の版 (`CMakePresets.json` に書かれている版) に自動で合わせます。
* `cmake --preset windows-x64` を使うため、プリセットの無い古い版はビルドできません。動作を確かめているのは 33.0.3 と 32.1.2 です (どちらも aac_at での録画まで)。

## 起動方法

ビルドが完了すると、作業フォルダに **`OBS Studio (Portable).lnk`** が作成されます。
今後はこのショートカットから起動することで、カスタマイズ済みのポータブル OBS が利用できます。

## aac_at の使い方 (カスタム出力)

1. **設定** → **出力** → 出力モードを **詳細** にする
2. **録画** タブの **種別** で **カスタム出力 (FFmpeg)** を選ぶ
3. **音声エンコーダ** で **aac_at** を選ぶ
4. **音声ビットレート** を指定する (Apple AAC はステレオで 320kbps 程度が上限です)
5. 必要なら **音声エンコーダ設定** に `key=value` 形式でオプションを書く

| オプション | 値 | 内容 |
|---|---|---|
| `aac_at_mode` | `cbr` / `abr` / `cvbr` / `vbr` | ビットレートの制御方式 (既定は CBR) |
| `aac_at_quality` | `0`〜`2` | 符号化の手間 (速さと品質の兼ね合い) |

例: `aac_at_mode=cvbr aac_at_quality=2`

## フォルダ構成

```text
作業フォルダ
 ├── install.bat                 # 実行用バッチファイル
 ├── build_obs_custom.ps1        # メインビルドスクリプト
 ├── setup_env.bat               # 開発環境自動構築バッチ
 ├── legacy\                     # 以前の 2 段階ビルドスクリプト (バックアップ)
 └── (任意のZIPファイル).zip     # 追加したいプラグインのZIP
```

ビルド中に、作業フォルダに次のフォルダが作られます。

```text
 ├── fdk-aac\ / fdk-aac-install\ # fdk-aac のソースとビルド結果
 ├── obs-studio\                 # OBS Studio のソースとビルド結果 (build_x64\rundir\Release)
 ├── obs-deps\                   # aac_at 入り FFmpeg のビルド (windows\obs-ffmpeg-x64)
 └── plugins_temp\               # プラグインの一時展開先
```

## 注意事項

* スクリプトの実行中、一時的にファイルが作成・削除されることがあります。
* ローカルに追加するプラグインの ZIP 内部構造によっては、手動でリパッケージが必要な場合があります（例：Inno Setup形式などのインストーラーを含む場合）。
* 上記の場合、data、obs-plugins等のフォルダを一括で ZIP 形式で圧縮し、作業フォルダに任意のZIPファイルとして格納してから作業を開始してください。
* 作業フォルダ直下のサブフォルダは追加プラグインとして読み込まれます。上のフォルダ構成にあるもの以外のフォルダを置かないでください。
* 作業フォルダを別の場所に移動したときは、`OBS Studio (Portable).lnk` が古い場所を指したままになります (`run_obs.bat` はそのまま使えます)。`install.bat` をもう一度実行すると、ショートカットも作り直されます。移動前のビルドの設定 (CMake のキャッシュ) は、自動で作り直します。

## ライセンスと配布について (法律の助言ではありません)

* **fdk-aac** は非フリーのライセンスです。ビルドしたものの再配布には注意してください。
* **aac_at** は iTunes の Apple の DLL を実行時に読み込みます。DLL は同梱していません。GPL の FFmpeg と、OS の一部ではない Apple の DLL を組み合わせたものになるため、**aac_at 入りのビルドは個人で使う範囲にとどめ、再配布しないでください。**

## 仕組み (aac_at)

詳しい内容と、ビルドの途中で見つかった問題と対策は [docs/AAC_AT.md](docs/AAC_AT.md) にまとめています。

FFmpeg の `aac_at` は macOS の AudioToolbox を呼ぶエンコーダーです。Windows では iTunes の `CoreAudioToolbox.dll` が同じ API を持っているので、AudioToolboxWrapper (静的ライブラリ) が実行時にこの DLL を読み込んで橋渡しします。

* FFmpeg の `configure` は AudioToolbox を Apple のフレームワークとしてしか探さず、その確認に Objective-C のコンパイルを使います。OBS の FFmpeg は MSVC でビルドするためこの確認が通りません。そこで、ラッパーへの普通の C のリンク確認を代わりに使うよう `configure` を 1 行書き換えています。
* ラッパーには、複数のスレッドが同時に初めて使うと、2 つ目以降が DLL の読み込みを待たずに失敗する不具合があります (16 スレッド同時で毎回 15 スレッドが失敗)。ビルド時に 1 行直しています。カスタム出力の録画と配信を同時に始めた場合などに効きます。
* 録画中に aac_at の符号化が失敗しても、OBS はログに警告を出してその音声フレームを捨てるだけで、録画 (映像) は止まりません。
* ラッパーは `CoreAudioToolbox.dll` を次の順に探します。悪意のある DLL を読まないよう、通常の DLL の探し方 (exe のフォルダ・今いるフォルダ・PATH) は使いません。
  1. レジストリ (`HKLM\SOFTWARE\Apple Inc.\Apple Application Support` と `HKLM\SOFTWARE\Apple Computer, Inc.\iTunes` の `InstallDir`)
  2. `Program Files\iTunes` と `Program Files\Common Files\Apple\Apple Application Support`
  3. `obs64.exe` の隣の `QTfiles64`。ただし、フォルダの中の DLL が 1 つ残らず Apple か Microsoft の正しい署名のときだけ使います
  * `CoreAudioToolbox.dll` が一緒に読む DLL は、そのフォルダと Windows のシステムのフォルダからだけ読みます。
