# Bitwig Device Launcher

よく使うデバイスを画像付きのカードに登録し、Bitwig Studioの選択中のトラックに挿入するmacOS用ランチャー。

## 動作環境

- macOS 14以降（Apple Silicon）
- Bitwig Studio（Controller API 25対応）

## インストール

### 1. ビルド

ビルドにはXcodeとJDK 21以降が必要。

リポジトリのルートで以下のコマンドを実行する。

```bash
# macOSアプリ
bash macos-app/build.sh

# Bitwig Controller Extension
bash controller-extension/build.sh
```

### 2. Bitwig Studioの設定

以下のファイルをBitwig Studioのウィンドウにドラッグ＆ドロップする。

```text
controller-extension/build/DeviceLauncherInsertionTest.bwextension
```

`Settings → Controllers → Add Controller` を開き、`Device Launcher` の `Insertion Test` を追加して有効にする。

公式ドキュメント：

- [Controller Extensionのインストール](https://www.bitwig.com/support/technical_support/how-do-i-add-a-controller-extension-or-script-17/)
- [Controllerの追加と有効化](https://www.bitwig.com/learnings/installing-activating-38/)

### 3. アプリの起動と初期設定

```bash
open "macos-app/build/Device Launcher.app"
```

初回起動時にBitwig Studioの `My Library` フォルダを指定する。

フォルダの場所はBitwig Studioの `Settings → Locations` で確認できる。

## 使い方

### デバイスの登録

メニューバーのDevice Launcherアイコンから `Edit Library…` を開く。

1. カテゴリーとサブカテゴリーを作成する。
2. カードの登録先を選択する。
3. 以下の情報を入力する。

| 項目 | 内容 |
|---|---|
| Display name | カードの表示名 |
| Format | Bitwig Native / VST3 / CLAP / VST2 / Bitwig Preset |
| Identifier | `Bitwig Preset` を選んだときだけ表示。プリセットのファイル名を入力する（例 `Warm Pad` または `Warm Pad.bwpreset`）。 |
| Device ID | デバイスのID（[取得方法](#device-idの調べ方)）。`Bitwig Preset` を選ぶとこの欄は非表示になる。 |

4. `Add Card` を押して登録する。

登録済みのカードは `Update Card` で更新できる。

プリセットのカードを押すと、ランチャーで選んだ `My Library` の配下を再帰的に検索する。ファイル名が完全一致する `.bwpreset` が1件だけ見つかった場合に挿入する。0件または複数件の場合は挿入しない。

### カード画像の追加

`Display name` と同じ名前のPNGを、カードが属するカテゴリーとサブカテゴリーのフォルダに置く。

```text
My Library/Device Launcher/Images/<カテゴリー>/<サブカテゴリー>/<Display name>.png
```

サブカテゴリーの登録時に対応するフォルダが作られる。画像はランチャーを開くと読み込まれ、画像がないカードは表示名だけで表示される。カードの名前や登録先を変えた場合は、PNGのファイル名や配置先も合わせる。

### デバイスの挿入

1. Bitwig Studioで挿入先のトラックを選択する。
2. メニューバーから `Show Launcher` を実行する。
3. 挿入したいデバイスのカードをクリックする。

`Esc` でランチャーを閉じる。

### 挿入位置の設定

エディターの `Insert position` で変更できる。

| 設定 | 挿入位置 |
|---|---|
| End（初期値） | デバイスチェーンの末尾 |
| Right | 選択中のデバイスの直後 |

`Right` でも、デバイスが選択されていない場合は末尾に挿入する。

## 外部コマンド

ランチャーの表示・非表示を切り替える。

```bash
open -g 'bitwig-device-launcher://toggle'
```

登録済みのデバイスを、選択中のトラックに挿入する。VST3の場合は `YOUR_VST3_DEVICE_ID` を登録した [Device ID](#device-idの調べ方) に置き換える。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-id=YOUR_VST3_DEVICE_ID'
```

`format` には `bitwig-native`、`vst3`、`clap`、`vst2`、`bitwig-preset` を指定できる。

挿入位置を指定するには `position=end`（末尾）または `position=right`（選択中のデバイスの右）を付ける。省略時はエディターの `Insert position` を使う。
複数のIDは `device-ids` にカンマ区切りで並べる。指定順に1件ずつ挿入を確認し、確認できなければ後続を止める。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=ID_A,ID_B,ID_C&position=end'
```

形式を混ぜる場合は、切り替わる位置で `format` を指定する。次の例ではVST3を2個、その後にBitwig Nativeを1個指定する。`VST3_ID_A`、`VST3_ID_B`、`BITWIG_UUID` は登録済みのIDに置き換える。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=VST3_ID_A,VST3_ID_B&format=bitwig-native&device-id=BITWIG_UUID&position=end'
```

CLIでは、アプリに含まれる実行ファイル `DeviceLauncher` に、`--device-id` の後ろへIDを並べて渡す。

```bash
DeviceLauncher insert --format vst3 --device-id ID_A ID_B ID_C --position end
```

URLでは、折りたたみたいデバイスの `device-id` の後ろに `&collapse` を付ける。次の例では最初のVST3だけを折りたたみ、残りはBitwigの通常の表示状態で挿入する。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-id=VST3_ID_A&collapse&format=vst3&device-id=VST3_ID_B&format=bitwig-native&device-id=BITWIG_UUID&position=end'
```

`device-ids` の後ろに付けると、そのリストの全デバイスを折りたたむ。CLIでは `--collapse` が呼び出し全体に適用される。

```bash
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=ID_A,ID_B&collapse&position=end'
```

Bitwig Nativeの `device-id` は、16進数を `8-4-4-4-12` 桁にハイフンで区切ったUUID。例のUUIDを、カードに登録した `Device ID` に置き換える。

```bash
open -g 'bitwig-device-launcher://insert?format=bitwig-native&device-id=12345678-1234-1234-1234-123456789abc'
```

プリセットの場合は `device-id` に拡張子込みのファイル名を指定する。

```bash
open -g 'bitwig-device-launcher://insert?format=bitwig-preset&device-id=Warm%20Pad.bwpreset'
```

デバイスIDやファイル名に含まれるスペース、`&`、カンマは、それぞれ `%20`、`%26`、`%2C` にする。各コマンドはBetterTouchToolなどでショートカットに割り当てられる。

## データの保存先

登録したカード、画像、設定は以下のフォルダに保存される。

```text
My Library/Device Launcher
```

バックアップや別のMacへの移行は、このフォルダをまとめてコピーする。

`My Library` の変更は、メニューバーの `Choose Bitwig My Library…` から行う。

## 補足

### Device IDの調べ方

#### IDのコピー機能を有効にする（初回のみ）

以下の場所に `config.json` を作成する。

```text
~/Library/Application Support/Bitwig/Bitwig Studio/config.json
```

以下の内容を記述する。

```json
{
  "can-copy-device-and-param-ids": true
}
```

すでにファイルが存在する場合は、既存の設定を残したまま項目を追加する。

設定後、Bitwig Studioを再起動する。

#### IDを取得する

1. 登録したいデバイスをトラックに挿入する。
2. デバイスを右クリックする。
3. `Copy Device Id to Clipboard` を選択する。

取得したIDをカードの登録時に使用する。

CLAPの場合は、`clap:com.u-he.Hive:2.1.2` のようにコピーした文字列をそのまま `Device ID` に貼り付けられる。`com.u-he.Hive` のようにプラグインIDだけを入力することもできる。

## 開発

設計・実装仕様については [SPEC.md](SPEC.md) を参照。
