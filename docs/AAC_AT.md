# OBS のカスタム出力で aac_at (Apple の AAC エンコーダー) を使うための対策

この資料は、`build_obs_custom.ps1` が OBS で `aac_at` を使えるようにするために行っていることと、
その途中で見つかった問題と対策をまとめたものです。

- 書いた日: 2026-12-18
- 確かめた環境 (Windows 11):
  - OBS 33.0.3・obs-deps `2026-10-23` (FFmpeg 8.1.2)・Visual Studio 2026 (18.13.1)
  - OBS 32.1.2・obs-deps `2025-08-23` (FFmpeg 7.1.1)・Visual Studio 2022 (17.14)
  - どちらも、通しビルドが成功し、OBS のカスタム出力の音声エンコーダの一覧に `aac_at` が出て、録画できた
- 確かめていないこと:
  - Visual Studio 2022 が入っていない PC

---

## 1. しくみ

### なぜ公式の OBS では使えないのか

- `aac_at` は FFmpeg のエンコーダーで、macOS の AudioToolbox を呼びます。
- OBS が使う FFmpeg (obs-deps) は Windows 向けなので、`aac_at` が入っていません。
- ただし、Windows 版 iTunes の `CoreAudioToolbox.dll` は同じ API を持っています。

### やっていること

1. 指定した OBS の `CMakePresets.json` から、その OBS が使う obs-deps の版を読む (OBS 33.0.3 なら `2026-10-23`)
2. 同じ版の obs-deps に、次の 2 つを足して FFmpeg を作り直す
   - [AudioToolboxWrapper](https://github.com/maz-1/AudioToolboxWrapper) (コミット `d230323` に固定) を静的ライブラリとしてビルドする工程
   - FFmpeg の `configure` に `--enable-audiotoolbox` を足し、AudioToolbox の確認方法を 1 行書き換える (下の 2-1)
3. 作り直した FFmpeg に `aac_at` が入っていることを `ffmpeg -h encoder=aac_at` で確かめる
4. OBS をビルドしたあと、OBS に同梱される FFmpeg (と、FFmpeg が使うコーデックの DLL) を、作り直したものに差し替える
   - obs-deps の版が同じなので、DLL の名前と中身の作り (ABI) が一致する
5. 実行時は、ラッパーが `CoreAudioToolbox.dll` を次の順に探して読み込む (2-3 で、元のラッパーの探し方から変えている)
   1. レジストリ (`HKLM\SOFTWARE\Apple Inc.\Apple Application Support` と `HKLM\SOFTWARE\Apple Computer, Inc.\iTunes` の `InstallDir`)
   2. `Program Files\iTunes` と `Program Files\Common Files\Apple\Apple Application Support`
   3. `obs64.exe` の隣の `QTfiles64` (フォルダの中の DLL が全部 Apple か Microsoft の正しい署名のときだけ)

Apple の DLL は同梱しません。利用者が iTunes (64 ビット、Apple のサイトから入れるデスクトップ版) を入れて使います。

---

## 2. 問題と対策

### 2-1. `--enable-audiotoolbox` だけでは有効にならない

| | |
|---|---|
| 症状 | `configure` が AudioToolbox を見つけられず、`aac_at` が入らない |
| 原因 | FFmpeg の `configure` は AudioToolbox を Apple のフレームワークとしてしか探さず、その確認に Objective-C のコンパイルを使う。OBS の FFmpeg は MSVC でビルドするので、この確認が必ず失敗する |
| 対策 | 確認が失敗したときは、ラッパーへの普通の C のリンク確認 (`check_lib ... AudioConverterNew -lAudioToolboxWrapper`) で代わりに確かめるよう、`configure` を 1 行書き換える |
| 確認 | FFmpeg 7.1.1 と 8.1.2 で `CONFIG_AAC_AT_ENCODER 1` になり、iTunes の DLL で AAC-LC を作れた |

### 2-2. ラッパーの DLL の読み込みが、同時に使うと失敗する (ラッパーの不具合)

| | |
|---|---|
| 症状 | 複数のスレッドが同時に初めて `aac_at` を使うと、2 つ目以降が「読み込みエラー」(3587) で失敗する |
| 原因 | `PrepareLazyLoad` の待ち合わせが `while(!preparing)` になっていて、ほかのスレッドが読み込み中でも待たずに戻る。正しくは `while(preparing)` |
| 起きる場面 | カスタム出力の録画と配信を同時に始めるなど、`aac_at` を使う出力が同時に始まったとき |
| 対策 | ビルド時にこの 1 行を直す |
| 確認 | 16 スレッド同時の試験を 30 回: 直す前は毎回 15 スレッドが失敗 (計 450 回)、直した後は 0 回。OBS の `avcodec-62.dll` で 8 スレッド同時に `aac_at` を開いて符号化: 10 回とも失敗 0 |

この不具合は maz-1 のフォーク (`d230323`) にあります。元の dantmnf 版にも同じコードがあります。

### 2-3. ラッパーが悪意のある DLL を読み込めてしまう (ラッパーの弱点)

| | |
|---|---|
| 症状 | `CoreAudioToolbox.dll` という名前の DLL を、`obs64.exe` のフォルダ・今いるフォルダ・PATH のどこかに置くと、OBS がそれを読み込む |
| 原因 | 元のラッパーは、まず `LoadLibraryW("CoreAudioToolbox.dll")` (Windows の通常の探し方) で探す。ポータブル版の OBS のフォルダや、利用者が書き込める PATH のフォルダ (`.cargo\bin` など) も対象になる。`QTfiles64` も確認なしで使う |
| 対策 | 探し方を次のように変える (下の表)。通常の探し方は使わない |
| 確認 | 偽の `CoreAudioToolbox.dll` を exe の隣・今いるフォルダ・PATH のフォルダに置いた試験で、元のラッパーは 3 か所とも偽物を読み込み、直したラッパーは 3 か所とも iTunes の本物を読み込んだ |

| 順番 | 場所 | 悪意のある DLL を読まないための対策 |
|---|---|---|
| 1 | レジストリ (`HKLM\SOFTWARE\Apple Inc.\Apple Application Support` と `HKLM\SOFTWARE\Apple Computer, Inc.\iTunes` の `InstallDir`) | 管理者しか書き込めないので、そのまま読む。いまの iTunes (12.13) は後者だけを作る |
| 2 | `Program Files\iTunes` と `Program Files\Common Files\Apple\Apple Application Support` | 管理者しか書き込めないので、そのまま読む |
| 3 | `obs64.exe` の隣の `QTfiles64` | 誰でも書き込める場所なので、フォルダの中の DLL が 1 つ残らず Apple Inc. か Microsoft Corporation の正しい署名 (Authenticode、署名者の組織名 O= で判定) のときだけ使う。署名のない DLL が 1 つでも混ざっていれば使わない |
| - | `CoreAudioToolbox.dll` が一緒に読む DLL | その DLL のフォルダと Windows のシステムのフォルダからだけ読む (`LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR` と `LOAD_LIBRARY_SEARCH_SYSTEM32`) |

`QTfiles64` の判定の確認:

| フォルダの中身 | 結果 |
|---|---|
| iTunes の 8 個の DLL | 使う。`CoreFoundation.dll` などもこのフォルダから読まれた |
| 8 個 + 署名のない DLL 1 個 | 使わない |
| 8 個のうち `CoreAudioToolbox.dll` の 1 バイトを書き換えたもの | 使わない |
| 偽の `CoreAudioToolbox.dll` だけ | 使わない |
| 空 | 使わない |

注意:

- 署名の失効 (revocation) は確かめない。OBS が出力を始めるときに、ネットワークへの問い合わせで待たされないようにするため。
- iTunes のフォルダには Gracenote の署名の DLL も 4 個ある。iTunes のフォルダを丸ごと `QTfiles64` にすると、この規則で使われない。必要な 8 個だけを入れる。
- 署名を確かめてから読み込むまでの間に、ファイルを差し替えられる可能性はある (確かめた時点と読み込む時点がずれるため)。`QTfiles64` を使わず、iTunes を入れる形をおすすめする。
- 2-2 の修正と合わせて、16 スレッド同時の試験 (30 回) でも失敗は 0。

### 2-4. obs-deps が MSYS2 の `git` / `cmake` を使ってしまう

obs-deps は `C:\msys64\usr\bin` を PATH の先頭に置きます。MSYS2 に `git` や `cmake` が入っている PC では、そちらが使われます。

| 道具 | 起きたこと | 対策 |
|---|---|---|
| `git` | パッチ用の `patch.exe` を `C:\msys64\usr\usr\bin` に探して失敗。2 回目以降のビルドで、`<hash>^{commit}` の `{...}` が MSYS2 によって書き換えられ、コミットが見つからず失敗 | obs-deps の中では Git for Windows を使う (PowerShell の別名で固定)。パッチ用の `patch.exe` の探し方も直す |
| `cmake` | MSYS2 の cmake には Visual Studio 用の出力がなく、`Visual Studio 18 2026` を作れない | obs-deps の中では Visual Studio 付属の CMake を使う (別名で固定) |

### 2-5. obs-deps のパッチが当たらない (改行コード)

| | |
|---|---|
| 症状 | zlib などのパッチが `different line endings` で失敗 |
| 原因 | obs-deps の Windows 用のパッチは CRLF。依存ライブラリのソースも CRLF で取得する前提になっている |
| 対策 | obs-deps のビルドの中だけ `core.autocrlf=true` にする (環境変数 `GIT_CONFIG_*` を使うので、利用者の git の設定は変えない) |
| 補足 | FFmpeg の `configure` は bash で動くが、MSYS2 の bash は CRLF のスクリプトを問題なく実行できることを確かめた |

### 2-6. libvpx のアセンブラが見つからない

libvpx は、Visual Studio のプロジェクトの中で、アセンブラを名前で (`cmd.exe` 経由で) 呼びます。

| 症状 | 原因 | 対策 |
|---|---|---|
| `'yasm' は ... 認識されていません` | MSYS2 に yasm があると、`configure` が nasm より yasm を選ぶ。Visual Studio からは MSYS2 の yasm が見えない | `--as=nasm` で nasm に固定 |
| `'nasm' は ... 認識されていません` | MSBuild は、ビルド手順に渡す PATH に元の PATH を 2 回入れる。合計が 8191 文字を超えると、`cmd.exe` は PATH を丸ごと無視する (今いるフォルダも探さない) | nasm をフルパス (`C:/msys64/usr/bin/nasm.exe`) で渡す (`make AS=...`) |
| libvpx のリンクで `LNK1136` (ファイルが壊れている)。アセンブラの出力が 0 バイト | nasm 3.x は、`x86_abi_support.asm` の `.rodata` に対して、デバッグ情報 (`-gcv8`、Debug の構成) を付けると空のファイルを書き、成功 (終了コード 0) を返す。古い obs-deps (`2025-08-23`) には、この対策が入っていない | libvpx 本家の修正 (win32/win64 では `.rdata` を使う。obs-deps は 2026-10-22 に取り込み済み) を、入っていないときだけ同じように当てる。obs-deps に libvpx の Patch の工程が無いときは、工程ごと足す |

0 バイトの確認: 同じ nasm 3.02・同じ `-gcv8` で、修正前のソースは 0 バイト、修正後は 5,282 バイトになった。obs-deps `2025-08-23` で libvpx だけをビルドし直すと、アセンブラの出力 128 個に空のものは無く、`vpx.lib` ができた。

### 2-7. FFmpeg のリンクで失敗する (コンパイラの版の違い)

| | |
|---|---|
| 症状 | `avcodec-62.dll` のリンクで `C1047` / `LNK1257` |
| 原因 | libvpx だけが VS 2022 のツールセット (`v143`、14.44) で作られ、ほかは VS 2026 のコンパイラ (14.52) で作られた。リンク時のコード生成 (`/GL`・`/LTCG`) は、全部が同じ版のコンパイラで作られている必要がある |
| 対策 | libvpx のプロジェクトを作るスクリプトを書き換え、obs-deps が使う Visual Studio のツールセット (VS 2026 なら `v145`) を使う。obs-deps が VS 2022 を使うとき (古い obs-deps) は、もともと `v143` で揃っているので変えない |
| 副次的な効果 | VS 2026 だけの PC でも、libvpx のために VS 2022 のツールセットを入れる必要がなくなる |

### 2-8. librist が VS 2026 のコンパイラでエラーになる

| | |
|---|---|
| 症状 | `compat/msvc/stdatomic.h` で `C7780` (`__has_include_next` が未定義) |
| 原因 | `#if defined(__clang__) && __has_include_next(<stdatomic.h>)` という行がある。以前の MSVC は警告だけだったが、VS 2026 のコンパイラはエラーにする |
| 対策 | clang でないときは、その行の前で `__has_include_next(x)` を `0` と定義する |
| 確認 | 元のヘッダーは VS 2026 で同じエラーになり、直したヘッダーは通る |

### 2-9. aom が nasm 3.x を受け付けない (古い obs-deps)

| | |
|---|---|
| 症状 | aom の設定で `Unsupported nasm: multipass optimization not supported.` |
| 原因 | 古い obs-deps (`2025-08-23`) の aom 3.12.0 は、nasm の `-Ox` オプションを `nasm -hf` の説明の中に探す。nasm 3.x では `-Ox` は `nasm -hO` の説明に移った |
| 対策 | aom 本家の修正 (obs-deps は 2025-10-20 に取り込み済み) を、入っていないときだけ同じように当てる: `-Ox` は `nasm -hO` で確かめ、そのあと出力形式の確認のために `nasm -hf` を取り直す |
| 確認 | 修正後のファイルは、本家のパッチを当てたものと同じになった。obs-deps `2025-08-23`・VS 2022 で aom だけをビルドし直すと成功し、`aom.lib` ができた |

obs-deps の `2025-08-23` から `2026-10-23` までの変更のうち、nasm 3.x のための修正は aom と libvpx (2-6) の 2 つだけでした。
古い obs-deps のほかのライブラリ (SVT-AV1 など) は、nasm 3.02 でそのままビルドできました。FFmpeg 7.1.1 の `configure` が使う nasm の機能の確かめ方も、nasm 3.02 で通ります。

### 2-10. 作業フォルダが G ドライブ以降にあると FFmpeg の設定が失敗する

| | |
|---|---|
| 症状 | FFmpeg の設定で `ERROR: aom >= 2.0.0 not found using pkg-config` (aom はビルドできていて、`aom.pc` も正しい) |
| 原因 | obs-deps は、Windows のパス (`C:\...`) を MSYS2 のパス (`/C/...`) に直すときに `([A-Fa-f]):` という形で探す。A〜F のドライブしか直らず、`Z:/claude/...` のまま渡る。MSYS2 の `pkg-config` は `PKG_CONFIG_LIBDIR` を `:` で区切るので、`Z` と `/claude/...` に分かれて見つからない |
| 対策 | obs-deps の各ライブラリのスクリプトで、この形を `([A-Za-z]):` (すべてのドライブ) に直す |
| 確認 | MSYS2 の `pkg-config` で、`Z:/...` の形は見つからず、`/Z/...` の形は見つかった |

調べるときの注意: PATH に GStreamer がある PC では、MSYS2 の外から `pkg-config` を呼ぶと GStreamer の (Windows 用の) `pkg-config.exe` が使われ、どちらの形でも見つかってしまう。MSYS2 の `pkg-config` は `/usr/bin/pkg-config` とフルパスで呼んで確かめる。

### 2-11. 作業フォルダを移動すると、2 回目のビルドが最初で止まる

| | |
|---|---|
| 症状 | 作業フォルダを別の場所に移してから `install.bat` を実行すると、fdk-aac の設定 (CMake) で止まる |
| 原因 | CMake のキャッシュ (`CMakeCache.txt`) には、作ったときのフォルダが記録されていて、別の場所では使えない。ショートカット (`.lnk`) も古い場所を指したままになる |
| 対策 | fdk-aac と OBS のビルドの前に、キャッシュに記録された場所と今の場所を比べ、違えばキャッシュを消して設定をやり直す。ショートカットは `install.bat` を実行するたびに作り直される |

### 2-12. 補足: obs-deps の各工程に修正を足すときの注意

- obs-deps は、依存ライブラリの場所 (`$Path`) を `librist` のような相対パスで持っていて、修正を足す Patch の工程は、すでにその中に移動しています。`Join-Path $Path ...` と書くと存在しない場所を指し、修正が黙って飛ばされます。今いる場所 (`(Get-Location).ProviderPath`) を基準にします。
- 修正は、必ず Patch の工程 (ソースの取得の後、設定の前) の最後に足します。古い obs-deps では、libvpx と aom に Patch の工程が無く、aom はパッチを Fixup の工程 (ビルドの後) で当てています。「パッチを当てる行の後ろ」を目印にすると、Fixup に入ってしまい、修正が間に合いません。Patch の工程が無いときは、工程ごと足します。

---

## 3. OBS 本体のビルドで必要になったこと

aac_at とは別に、同じ PC で OBS 33.0.3 をビルドするときに必要だったことです。

| 問題 | 対策 |
|---|---|
| PATH にある CMake 4.1 は `Visual Studio 18 2026` を作れない | Visual Studio 付属の CMake (4.3) を優先して使う |
| OBS 33.0.3 は VS 2026 の中の MSVC 14.44 (`v143,version=14.44`) を指定している。VS 2026 はこれを `14.44.17.14` というフォルダに入れるため、CMake が見つけられない | 正式な版を `-T v143,version=14.44.17.14` で渡す (プリセットの指定を上書き) |
| VC++ ランタイムのコピーが一度も動いていなかった (VS 2026 を `...\2026` で探していた / DLL の入っていない `v143` フォルダを選んでいた) | vswhere で探し、実際の版番号が一番新しいもの (14.52) をコピーする。作り直した FFmpeg は 14.52 でビルドしているので、ここは大事 |
| ビルドの後に MSBuild のプロセスが残り、Visual Studio Installer が止まる | `MSBUILDDISABLENODEREUSE=1` で残さない |
| 利用者が vcpkg を PC 全体に組み込んでいる (`vcpkg integrate install`) と、Visual Studio のプロジェクトで作るライブラリ (libvpx) のコンパイルに vcpkg のフォルダが足され、vcpkg 側の同じ名前のライブラリを使ってしまうおそれがある | このビルドの中だけ `VcpkgEnabled=false` にする。libvpx のプロジェクトで、vcpkg のフォルダが足されなくなることを確かめた |

---

## 4. 事前の確認

時間のかかるビルドの途中で止まらないよう、足りないものは最初に確かめて、理由を表示して止まります。

使う Visual Studio は、OBS の版によって違います。スクリプトは、OBS と obs-deps がそれぞれ使う Visual Studio を、同じ決まりで選んでから確かめます。

| OBS | OBS 本体のビルド (`CMakePresets.json` の generator) | FFmpeg のビルド (obs-deps の `Setup-Target.ps1` の範囲) |
|---|---|---|
| 33.0.3 | Visual Studio 2026 | obs-deps `2026-10-23`: `[17.0,19.0)` の最新 = Visual Studio 2026 |
| 32.1.2 | Visual Studio 2022 | obs-deps `2025-08-23`: `[16.0,18.0)` の最新 = Visual Studio 2022 |

| 確認すること | 足りないとき |
|---|---|
| PowerShell 7 (`pwsh`) | `setup_env.bat` か `winget install Microsoft.PowerShell` |
| OBS の generator の Visual Studio が入っていること | その Visual Studio を「C++ によるデスクトップ開発」付きで入れる |
| obs-deps が使う Visual Studio に、「Windows 用 C++ Clang コンパイラ」と「LLVM (clang-cl) ツールセットの MSBuild サポート」(aom のビルドに使う) | その Visual Studio に Visual Studio Installer で追加する (`setup_env.bat` は Visual Studio 2026 にだけ入れる) |
| Meson が、obs-deps が使う Visual Studio の出力 (`vs2026` など) に対応していること (librist のビルドに使う。1.9.1 は `vs2026` に非対応、1.12.1 は対応) | `winget upgrade --id mesonbuild.meson` か `setup_env.bat` |
| OBS が指定する MSVC のツールセット (OBS 33.0.3 なら 14.44) | Visual Studio Installer で「MSVC v143 ... ビルド ツール (v14.44)」と、その「C++ ATL」を追加するか `setup_env.bat` |
| PowerShell の VSSetup モジュール (obs-deps が使う) | 確認の質問なしで自動で入れる |

obs-deps は毎回 `-Clean` (各ライブラリのビルド用のフォルダを消してから作る) で動かします。失敗した回の壊れたファイル (たとえば 0 バイトのオブジェクト) が、次の回に「作成済み」と見なされないようにするためです。

---

## 5. 録画中に aac_at が失敗した場合

OBS のカスタム出力 (`plugins/obs-ffmpeg/obs-ffmpeg-output.c` の `encode_audio`) は、音声の符号化に失敗すると、ログに警告を出してその音声フレームを捨てるだけです。

- 録画 (映像) は止まりません。その間の音声は抜けます。
- OBS の中の CoreAudio はファイルを読み書きしないので、「一時ファイルの書き込み待ちで止まる」ような原因はありません。
- iTunes が入っていない (DLL が見つからない) 場合は、出力の開始時にエンコーダーを開けず、録画が始まりません。

---

## 6. 使い方

1. **設定** → **出力** → 出力モードを **詳細** にする
2. **録画** タブの **種別** で **カスタム出力 (FFmpeg)** を選ぶ
3. **音声エンコーダ** で **aac_at** を選ぶ
4. **音声ビットレート** を指定する (ステレオで 320kbps 程度が上限)
5. 必要なら **音声エンコーダ設定** に `key=value` 形式で書く

| オプション | 値 | 内容 |
|---|---|---|
| `aac_at_mode` | `cbr` / `abr` / `cvbr` / `vbr` | ビットレートの制御方式 (既定は CBR) |
| `aac_at_quality` | `0`〜`2` | 符号化の手間 |

---

## 7. 配布について (法律の助言ではありません)

- Apple の DLL は再配布してよいという文書が見つからないため、同梱しません。
- GPL の FFmpeg と、OS の一部ではない Apple の DLL を組み合わせたものになります。aac_at 入りのビルドは個人で使う範囲にとどめ、再配布しないでください。
- fdk-aac も非フリーのライセンスです。

---

## 参考にしたもの

- [maz-1/AudioToolboxWrapper](https://github.com/maz-1/AudioToolboxWrapper) (`d23032360c0c6e99d2160fb833751bb36151156b`)
- [obsproject/obs-deps](https://github.com/obsproject/obs-deps) (`2026-10-23`)
- [obsproject/obs-studio](https://github.com/obsproject/obs-studio) (`33.0.3`): `CMakePresets.json`、`plugins/obs-ffmpeg/obs-ffmpeg-output.c`
- FFmpeg (`38b88335f99e76ed89ff3c93f877fdefce736c13`、8.1.2): `configure`、`libavcodec/audiotoolboxenc.c`
