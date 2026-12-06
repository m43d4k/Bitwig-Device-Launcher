# Bitwig Device Launcher

画像付きのカードからデバイスを選び、Bitwig Studioの選択中のトラックに挿入するmacOS用ランチャー。外部ツールからの操作にも対応する。

## 主な機能

- デバイスとプリセットの画像付きランチャー
- URLスキーム・CLIによる単体／複数デバイスの挿入
- 挿入時の折りたたみ、プラグインウィンドウの非表示
- マスタートラック上のプラグインのオン・オフ、ウィンドウ操作
- Mix Viewのデバイス一覧の表示切り替え
- Mix Viewのセンド欄とリターン用FXトラックの一括表示切り替え
- 選択範囲のデバイスをChainにまとめる

## 動作環境

- macOS 14以降（Apple Silicon）
- Bitwig Studio（Controller API 25対応）

## インストール

XcodeとJDK 21以降が必要。リポジトリのルートで実行する。

```bash
# macOSアプリとController Extensionをビルド
bash macos-app/build.sh
bash controller-extension/build.sh
```

1. `controller-extension/build/DeviceLauncherInsertionTest.bwextension` をBitwig Studioにドラッグ＆ドロップする。
2. `Settings → Controllers → Add Controller` から `Device Launcher` の `Insertion Test` を追加して有効にする。
3. アプリを起動し、初回のみBitwig Studioの `My Library` フォルダを指定する（場所は `Settings → Locations` で確認できる）。

```bash
# アプリを起動
open "macos-app/build/Device Launcher.app"
```

アプリはメニューバーに常駐する。

## 使い方

### デバイスの登録

メニューバーの `Edit Library…` からカテゴリーとサブカテゴリーを作成し、登録先を選択する。

| 項目 | 内容 |
|---|---|
| Display name | カードの表示名 |
| Format | Bitwig Native / VST3 / CLAP / VST2 / Bitwig Preset |
| Device ID | [デバイスID](#device-idの調べ方) |
| Identifier | プリセットのファイル名（Bitwig Presetのみ。Device IDの代わりに指定） |
| Collapse | 挿入時に折りたたむ（初期値はオフ） |

`Add Card` で登録、`Update Card` で更新する。プリセットは `My Library` 内に同名の `.bwpreset` が1件だけ存在する必要がある。

### カード画像

以下の場所に `Display name` と同名のPNGを配置する。

```text
My Library/Device Launcher/Images/<カテゴリー>/<サブカテゴリー>/<Display name>.png
```

画像がない場合は表示名のみ表示する。カード名や登録先を変更した場合は画像の名前・配置先も合わせる。

### デバイスの挿入

1. Bitwig Studioでトラックを選択する。
2. メニューバーの `Show Launcher` でランチャーを開く。
3. カードをクリックする（`Esc` で閉じる）。

挿入位置はエディターの `Insert position` で設定する。

- `End`：チェーンの末尾（初期値）
- `Right`：選択中のデバイスの直後。未選択の場合は末尾。

## 外部コマンド

Karabiner-ElementsやBetterTouchToolなどからURLスキームを呼び出せる。CLIの詳細は [SPEC.md](SPEC.md) を参照。

### ランチャーの表示

```bash
# 表示／表示切り替え
open -g 'bitwig-device-launcher://show'
open -g 'bitwig-device-launcher://toggle'
```

### デバイスの直接挿入

あらかじめライブラリに登録したデバイスを指定する。

```bash
# 単体
open -g 'bitwig-device-launcher://insert?format=vst3&device-id=ID_A'

# 複数（指定順に挿入）
open -g 'bitwig-device-launcher://insert?format=vst3&device-ids=ID_A,ID_B&position=end'

# 異なる形式を混在させ、VST3だけ折りたたんでウィンドウを閉じる
open -g 'bitwig-device-launcher://insert?'\
'format=vst3&device-id=ID_A&collapse&hide-window&'\
'format=bitwig-native&device-id=UUID&'\
'position=end'

# プリセット
open -g 'bitwig-device-launcher://insert?format=bitwig-preset&device-id=Warm%20Pad.bwpreset'
```

| オプション | 動作 |
|---|---|
| `format` | `bitwig-native` / `vst3` / `clap` / `vst2` / `bitwig-preset` |
| `device-id` / `device-ids` | 単体ID / カンマ区切りのIDリスト |
| `position=end` / `position=right` | 挿入位置（省略時はエディターの設定） |
| `wait` | 挿入を確認してから結果を通知 |
| `collapse` | 直前のIDまたはIDリストを折りたたむ |
| `hide-window` | プラグインウィンドウを閉じる。最初のIDより前なら全件、IDの後ならそのIDまたはリストに適用 |

```bash
# 折りたたみとウィンドウ非表示
open -g 'bitwig-device-launcher://insert?format=vst3&device-id=ID_A&collapse&hide-window'
```

IDやファイル名のスペース、`&`、カンマは `%20`、`%26`、`%2C` に置き換える。

### マスタートラックのプラグイン操作

マスター直下のプラグインを、デバイスヘッダーの表示名で指定する。同名の対象が複数ある場合は操作しない。

```bash
# オンにして表示
open -g 'bitwig-device-launcher://device/set?track=master&name=Check%20EQ&enabled=on&window=show'

# オフにして閉じる
open -g 'bitwig-device-launcher://device/set?track=master&name=Check%20EQ&enabled=off&window=hide'

# ウィンドウの開閉状態を基準に切り替え
open -g 'bitwig-device-launcher://device/toggle?track=master&name=Check%20EQ'
```

### Mix Viewのデバイス一覧を切り替える

Bitwig StudioでMix Viewを開き、メニューバーの `Toggle Mix View Devices Section` を選ぶ。各トラックのデバイス一覧が表示中なら非表示に、非表示なら表示に切り替わる。

```bash
open -g 'bitwig-device-launcher://device/section/toggle'

# CLI
"macos-app/build/Device Launcher.app/Contents/MacOS/DeviceLauncher" device section toggle
```

### Mix Viewのセンドとリターンを一緒に切り替える

Bitwig StudioでMix Viewを開いて実行する。両方が表示中なら両方を隠し、片方でも隠れていれば両方を表示する。リターンの表示はArrange ViewのFXトラックにも反映される。

```bash
open -g 'bitwig-device-launcher://mixer/sends-returns/toggle'

# CLI
"macos-app/build/Device Launcher.app/Contents/MacOS/DeviceLauncher" mixer sends-returns toggle
```

### デバイスをChainにまとめる

先頭のデバイスを選択してコマンドを実行し、10秒以内に末尾のデバイスを選択して同じコマンドを実行する。両端を含む連続範囲がChainにまとめられる。

```bash
# 開始／確定
open -g 'bitwig-device-launcher://device/chain'

# キャンセル
open -g 'bitwig-device-launcher://device/chain/cancel'
```

### 実行結果

結果はメニューバーのアクティビティログで確認する。複数挿入が途中で失敗した場合、挿入済みのデバイスは残る。再実行前にチェーンを確認する。

スクリプトで実行結果を判定する場合はCLIを使用する。`open` の終了コードはURLの受け渡し結果であり、Bitwigでの操作結果ではない。

## データの保存先

```text
My Library/Device Launcher/
├── launcher.json
└── Images/
```

バックアップ・移行時はこのフォルダをコピーする。保存先の変更は `Choose Bitwig My Library…` から行う。

## Device IDの調べ方

`~/Library/Application Support/Bitwig/Bitwig Studio/config.json` に以下の設定を追加し、Bitwig Studioを再起動する。既存の設定は残す。

```json
{
  "can-copy-device-and-param-ids": true
}
```

対象デバイスを挿入し、右クリックメニューの `Copy Device Id to Clipboard` を選択する。

CLAPはコピーした文字列（例：`clap:com.u-he.Hive:2.1.2`）、またはプラグインID（例：`com.u-he.Hive`）で登録できる。

## 開発

設計・コマンドの詳細仕様は [SPEC.md](SPEC.md) を参照。

```bash
# 回帰テスト
bash macos-app/test.sh
bash controller-extension/test.sh
```
