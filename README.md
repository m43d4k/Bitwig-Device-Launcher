# Bitwig Device Launcher

よく使うデバイスを画像付きのカードから呼び出し、Bitwig Studioの選択中のトラックに挿入するmacOS用ランチャー。

URLスキームによるデバイスの直接挿入にも対応する。ショートカットから複数のデバイスをまとめて挿入できる。

## 動作環境

- macOS 14以降（Apple Silicon）
- Bitwig Studio（Controller API 25対応）

## インストール

### 1. ビルド

XcodeとJDK 21以降が必要。リポジトリのルートで実行する。

```bash
# macOSアプリ
bash macos-app/build.sh

# Controller Extension
bash controller-extension/build.sh
```

挿入処理の回帰テストは、リポジトリのルートから `bash macos-app/test.sh` と `bash controller-extension/test.sh` で実行できる。

### 2. Controller Extensionの登録

以下のファイルをBitwig Studioにドラッグ＆ドロップする。

```text
controller-extension/build/DeviceLauncherInsertionTest.bwextension
```

`Settings → Controllers → Add Controller` から `Device Launcher` の `Insertion Test` を追加して有効にする。

- [Controller Extensionのインストール](https://www.bitwig.com/support/technical_support/how-do-i-add-a-controller-extension-or-script-17/)
- [Controllerの追加と有効化](https://www.bitwig.com/learnings/installing-activating-38/)

### 3. アプリの起動

```bash
open "macos-app/build/Device Launcher.app"
```

初回起動時にBitwig Studioの `My Library` フォルダを指定する。フォルダの場所はBitwig Studioの `Settings → Locations` で確認できる。

アプリはメニューバーに常駐する。

## 使い方

### デバイスの登録

メニューバーから `Edit Library…` を開き、カテゴリーとサブカテゴリーを作成する。登録先を選択し、以下の項目を入力して `Add Card` を押す。

| 項目 | 内容 |
|---|---|
| Display name | カードの表示名 |
| Format | Bitwig Native / VST3 / CLAP / VST2 / Bitwig Preset |
| Device ID | [デバイスID](#device-idの調べ方)（プリセット以外） |
| Identifier | プリセットのファイル名（Bitwig Presetのみ） |
| Collapse | オンにすると、ランチャーからの挿入時にデバイスパネル内で折りたたむ（初期値はオフ） |

登録済みのカードは `Update Card` で更新できる。

プリセットは拡張子の有無にかかわらず登録できる。挿入時は `My Library` 配下を再帰的に検索し、ファイル名が完全一致する `.bwpreset` が1件だけ見つかった場合に挿入する。

### カード画像

`Display name` と同名のPNGを以下のフォルダに配置する。

```text
My Library/Device Launcher/Images/<カテゴリー>/<サブカテゴリー>/<Display name>.png
```

フォルダはサブカテゴリーの登録時に作成される。画像はランチャーを開くたびに読み込まれ、画像がない場合は表示名だけが表示される。カードの名前や登録先を変更した場合は画像の名前や配置先も合わせる。

### デバイスの挿入

1. Bitwig Studioで挿入先のトラックを選択する。
2. メニューバーから `Show Launcher` を実行する。
3. デバイスのカードをクリックする。

`Esc` でランチャーを閉じる。

挿入位置はエディターの `Insert position` で設定する。

| 設定 | 挿入位置 |
|---|---|
| End（初期値） | デバイスチェーンの末尾 |
| Right | 選択中のデバイスの直後 |

`Right` でデバイスが選択されていない場合は末尾に挿入する。

## 外部コマンド

URLスキーム `bitwig-device-launcher://` を使用する。アプリの実行ファイルのパスを指定する必要はない。Karabiner-ElementsやBetterTouchToolなどから呼び出せる。

### ランチャーの表示

```bash
# 表示
open -g 'bitwig-device-launcher://show'

# 表示・非表示の切り替え
open -g 'bitwig-device-launcher://toggle'
```

### デバイスの直接挿入

登録済みのデバイスを、ランチャーを開かずに挿入する。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-id=VST3_ID'
```

| パラメーター | 内容 |
|---|---|
| `format` | デバイス形式 |
| `device-id` | デバイスID（1件） |
| `device-ids` | デバイスID（カンマ区切りで複数件） |
| `position` | `end` / `right`（省略時はエディターの設定） |
| `wait` | デバイスの挿入を確認してから結果を通知する |
| `collapse` | 直前のIDまたはIDリストを折りたたむ |
| `hide-window` | 挿入完了後に対象のプラグインウィンドウを閉じる |

対応するデバイス形式：

| `format` | IDの指定方法 |
|---|---|
| `bitwig-native` | UUID |
| `vst3` | VST3デバイスID |
| `clap` | CLAPデバイスID |
| `vst2` | 32ビットの10進デバイスID |
| `bitwig-preset` | 拡張子込みのプリセットファイル名 |

### 複数デバイスの挿入

同じ形式のデバイスは `device-ids` にまとめて指定できる。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=ID_A,ID_B,ID_C&position=end'
```

異なる形式を混ぜる場合は、形式が変わる位置で `format` を指定する。

```bash
open -g 'bitwig-device-launcher://insert?'\
'format=vst3&device-ids=ID_A,ID_B&'\
'format=bitwig-native&device-id=BITWIG_UUID&'\
'position=end'
```

`position=right` では、開始時に選択したデバイスの右に指定順で挿入する。`position=end` と、トラック内でデバイスが未選択の場合は、チェーン末尾に指定順で追加する。`collapse` と `hide-window` は表示状態に適用される。

複数挿入と `hide-window` 付きの単体挿入では、全件の引数、ライブラリへの登録、プリセットの解決結果を事前に検証する。事前検証エラーでは挿入を開始しない。開始後は1件ごとに挿入と指定された表示処理を確認してから次へ進む。失敗時は後続を中止し、挿入済みデバイスは残す。

一括挿入のエラーには、失敗した対象と理由、挿入を確認できた件数（`confirmed_insertions`）が含まれる。挿入を確認したあとに表示処理が失敗したデバイスも、この件数に含まれる。挿入自体を確認できなかった場合、そのデバイスはすでに追加されていることがある。応答を取得できない場合の件数は `unknown` になる。

通常の単体挿入は要求受理時、`collapse` のみを指定した単体挿入は挿入と折りたたみを確認した時点で成功を返す。`hide-window` 付きでは、対象ウィンドウと、併用した場合は折りたたみも確認してから成功を返す。

#### 挿入が失敗したとき

アクティビティログで、失敗した段階と理由、対象、Bitwigへの挿入要求の有無（`request_sent`）、呼び出し全体の挿入確認済み件数（`confirmed_insertions`）を確認できる。確認できない値は `unknown` と表示する。

| エラー | 対象デバイスの状態 | 再実行の判断 |
|---|---|---|
| `insertion_target_unavailable` | 挿入要求前 | 挿入先を確認してから、対象を再実行できる |
| `insertion_unverified result_unknown` | 挿入結果不明 | チェーンを確認し、未挿入のデバイスだけを再実行する |
| `collapse_unverified inserted` / `window_hide_unverified inserted` | 挿入済み | 対象の挿入を省き、必要な表示操作を行う |
| 通信タイムアウト | 処理結果不明。開始済みの処理は続くことがある | 処理が落ち着いてからチェーンを確認し、未挿入のデバイスだけを再実行する |

一括挿入では、失敗対象の状態と呼び出し全体の結果をそれぞれ確認する。たとえばBが挿入要求前に失敗しても、Aがすでに挿入されている場合は、Bから再実行する。

### 挿入の完了を待つ

CLIの `--wait` またはURLの `&wait` を指定すると、単体挿入でも挿入を確認してから成功を返す。複数挿入や `collapse`・`hide-window` 付きでは、既存の確認処理を使う。

```bash
DeviceLauncher insert --wait --format vst3 --device-id ID_A
open -g 'bitwig-device-launcher://insert?format=vst3&device-id=ID_A&wait'
```

スクリプトで後続処理を制御する場合はCLIを使う。確認成功なら終了コード `0`、確認失敗や通信エラーなら `1` を返す。URLの確認結果はアクティビティログに表示される。`open` の終了コードはURLをアプリに渡せたかどうかを示す。

### 折りたたんで挿入

`&collapse` を折りたたみたい `device-id` または `device-ids` の直後に付ける。

```bash
# すべて折りたたむ
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=ID_A,ID_B&collapse&position=end'
```

```bash
# 最初のVST3だけを折りたたむ
open -g 'bitwig-device-launcher://insert?'\
'format=vst3&device-id=ID_A&collapse&'\
'device-id=ID_B&'\
'format=bitwig-native&device-id=BITWIG_UUID&'\
'position=end'
```

CLIでは、対象の `--device-id` またはIDリストの後ろに `--collapse-group` を付ける。次の例では `ID_A` と `ID_B` を折りたたむ。

```bash
DeviceLauncher insert --format vst3 --device-id ID_A ID_B --collapse-group --device-id ID_C
```

`--collapse` は呼び出し全体に適用する。`--collapse-group` と併用した場合も全件を折りたたむ。同じグループに `--hide-window` も付ける場合は、どちらを先に書いても両方が適用される。折りたたみを指定していないデバイスはBitwigの通常の表示状態で挿入される。

### 挿入後にプラグインウィンドウを閉じる

`&hide-window` を最初のIDより前に置くと呼び出し全体に適用される。`device-id` または `device-ids` の直後に置くと、そのIDまたはリストだけに適用される。`collapse` と併用できる。

```bash
# リスト全体
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=ID_A,ID_B&hide-window'

# 最初のCLAPだけ
open -g 'bitwig-device-launcher://insert?format=clap&device-id=ID_A&hide-window&device-id=ID_B'
```

CLIでは同じ位置に `--hide-window` を置く。対象デバイスの挿入を確認したあとでプラグインウィンドウを閉じ、閉じた状態を確認してから次の挿入に進む。プラグインウィンドウは挿入時に一時的に表示されることがある。

### プリセットの挿入

```bash
open -g 'bitwig-device-launcher://insert?format=bitwig-preset&device-id=Warm%20Pad.bwpreset'
```

IDやファイル名に含まれるスペース、`&`、カンマは、それぞれ `%20`、`%26`、`%2C` に置き換える。

外部コマンドの結果はメニューバーのアクティビティログで確認できる。

## データの保存先

カード、画像、設定は以下のフォルダに保存される。

```text
My Library/Device Launcher/
├── launcher.json
└── Images/
```

バックアップや別のMacへの移行時は、このフォルダをまとめてコピーする。`My Library` の変更はメニューバーの `Choose Bitwig My Library…` から行う。

## 補足

### Device IDの調べ方

初回のみ、以下の場所に `config.json` を作成する。

```text
~/Library/Application Support/Bitwig/Bitwig Studio/config.json
```

```json
{
  "can-copy-device-and-param-ids": true
}
```

既存のファイルがある場合は設定を残したまま項目を追加し、Bitwig Studioを再起動する。

1. デバイスをトラックに挿入する。
2. デバイスを右クリックする。
3. `Copy Device Id to Clipboard` を選択する。

CLAPは `clap:com.u-he.Hive:2.1.2` のようなコピーした文字列、または `com.u-he.Hive` のようなプラグインIDで登録できる。

### CLI

アプリに含まれる実行ファイル `DeviceLauncher` からも操作できる。CLIでは全件に `--collapse`、直前のIDまたはIDリストに `--collapse-group` を指定できる。詳細は [SPEC.md](SPEC.md) を参照。

## 開発

設計・実装仕様については [SPEC.md](SPEC.md) を参照。
