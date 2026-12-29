# PerestroiKey

[azooKey for macOS](https://github.com/azooKey/azooKey-Desktop) をベースにした、個人利用向けの非公式フォークです。

基準: [v0.1.5](https://github.com/azooKey/azooKey-Desktop/tree/v0.1.5) / [`e849861`](https://github.com/azooKey/azooKey-Desktop/commit/e849861b628a5c742129c2d939775d4c2a10cd6e)。

## 主な変更

- 日本語入力中に Shift＋英字で一時英字入力を開始し、Enter で確定すると日本語に復帰します。半角スペースにも対応します。
- 既存の入力用 N-gram モデルを利用して、通常の変換候補に誤入力の訂正候補を最大1件追加します。元の候補は維持し、入力を強制置換しません。ライブ変換OFFでも利用できます。訂正機能・モデルの設定が必要です。
- ライブ変換OFFでも最初の Space で候補選択を開始し、次の Space で次候補へ進みます。Tab で受理した予測候補は Enter でそのまま確定できます。
- Space で全文を変換し、左右キーで文節を移動、Shift＋左右で文節の長さを調整し、Enter で全文を確定できます。変換候補の選択後や Tab 受理後は次の入力でも確定し、日本語の句読点では文章本体を変換・確定し、句読点だけを未確定にします。次の入力または Enter で句読点を確定できます。

- 入力訂正が有効な場合、標準ローマ字入力で文中に孤立した子音が残ると、Space または句読点による変換時に削除・母音補完案を辞書スコアで比較します。十分な差がある案だけ第一候補にし、元の入力・候補を保持します。複数英字、変数と紛らわしい入力、直接英字入力、カスタム入力表は対象外です。訂正案は全文単位で選択し、未確定中の原文は変更しません。

- F6〜F10でひらがな・全角カタカナ・半角カタカナ・全角英数・半角英数へ未確定のまま切り替えます。F9/F10は小文字・大文字・先頭大文字を循環し、変換中の文節だけに適用できます。Enterで確定、Escで元の入力に戻ります。

変換エンジン・辞書・学習機能などの本家由来の機能を利用しています。独自の言語モデルは配布しません。入力訂正はローカルで行います。本家の任意の外部AI連携機能は別機能です。

## ローカルビルド

開発環境は macOS、Xcode 27.3、Git LFS、SwiftLint です。個人用 Apple Development 署名を使用します。有料の Developer ID 署名や公証は本フォークの対象外です。

フォークのリポジトリを clone した後、そのディレクトリで以下を実行します。

```bash
brew install git-lfs swiftlint
git lfs install
git submodule update --init --recursive
git -C azooKeyMac/Resources/gguf lfs pull
git -C azooKeyMac/Resources/base_n5_lm lfs pull
```

モデルは本家が指定するサブモジュールから取得します。GGUF の実体が取得されていることを確認してください。誤入力訂正用の追加モデルはアプリの既存の設定画面から取得します。モデル・辞書の利用条件は各配布元を確認してください。

- [zenz-v3.2-small-gguf](https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf)（配布ページの表示: Apache-2.0）
- [input_n5_lm_v1](https://huggingface.co/Miwa-Keita/input_n5_lm_v1)（配布ページの表示: Apache-2.0）
- [base_n5_lm](https://huggingface.co/Miwa-Keita/base_n5_lm)（配布ページ上でライセンス明示を確認できないため、本フォークでは重みを再配布しません）

いずれも本家指定の取得先を利用し、モデル本体をこのフォークへ追加しません。外部AI連携は既定でOFFです。OpenAI APIキーのKeychain項目は独自版のBundle IDで分離し、公式版から自動移行しません。

### 個人用署名設定

Xcode で自身の Apple Development 証明書を用意し、`security find-identity -v -p codesigning` で有効な署名IDを確認します。`build/PerestroiKey.local.xcconfig` を作成し、次の例の値を自分のものに変更してください（このファイルは Git 管理外です）。

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PK_BUNDLE_ID = dev.yourname.inputmethod.PerestroiKey
PK_APP_GROUP = YOUR_TEAM_ID.com.perestroikey.mac
```

公式版の識別子・App Group は使用しないでください。既に独自版を使っている場合は、その識別子・App Group を維持することでデータ領域を変更せずに更新できます。

```bash
swiftlint --quiet --strict
swift test --package-path Core
xcodebuild -project azooKeyMac.xcodeproj -scheme azooKeyMac \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/azooKey-custom-signing \
  -xcconfig build/PerestroiKey.local.xcconfig \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='Apple Development' \
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES REGISTER_APP_GROUPS=NO \
  PROVISIONING_PROFILE_SPECIFIER='' PROVISIONING_PROFILE='' build
```

署名済み成果物は `build/azooKey-custom-signing/Build/Products/Release/PerestroiKey.app` に生成されます。`codesign --verify --deep --strict` で検証してください。初回インストールでは `/Library/Input Methods/PerestroiKey.app` が存在しないことを確認してから `sudo ditto` で配置し、ログアウト・再ログイン後にシステム設定の入力ソースから PerestroiKey を追加します。更新時は別の入力ソースへ切り替えて独自版を終了し、旧独自版を入力ソースのディレクトリ外に退避してから配置します。公式版の `azooKeyMac.app` は削除・上書きしないでください。

このフォークでは配布用インストーラー、公証スクリプト、ビルド済みアプリ、モデルの独自配布を行いません。継続的な更新やサポートも保証しません。

## ライセンス・クレジット

本家の [MIT License](LICENSE) と著作権表記を維持しています。依存ライブラリ・辞書・モデル・第三者資産のライセンスはそれぞれの配布元に従います。

- 本家 [azooKey-Desktop](https://github.com/azooKey/azooKey-Desktop) と [AzooKeyKanaKanjiConverter](https://github.com/azooKey/AzooKeyKanaKanjiConverter) の開発者・コントリビューターに感謝します。
- Shift 英字入力の参考実装: [thr3a のコミット](https://github.com/thr3a/azooKey-Desktop/commit/aa9b8ab891107e30f6ca40360b80766beb263139) / [解説記事](https://blog.turai.work/entry/20260214/1771077781)。
- 本家の誤入力訂正に関する関連PR: [#294](https://github.com/azooKey/azooKey-Desktop/pull/294)、[#297](https://github.com/azooKey/azooKey-Desktop/pull/297)、[#301](https://github.com/azooKey/azooKey-Desktop/pull/301)。
- 本家の開発資料・コミュニティ情報は [基準版README](https://github.com/azooKey/azooKey-Desktop/blob/e849861b628a5c742129c2d939775d4c2a10cd6e/README.md) を参照してください。

以下は本家READMEから引き継いだ参考資料・謝辞です。

## Community Forks

### [fcitx5-hazkey](https://github.com/7ka-Hiira/fcitx5-hazkey)
@7ka-Hiira さんによるLinux系OS向けのクライアント実装です。

### [azooKey-Windows](https://github.com/fkunn1326/azooKey-Windows)
@fkunn1326 さんによるWindows向けクライアント実装です。

### [azoo-key-skkserv](https://github.com/gitusp/azoo-key-skkserv)
@gitusp さんによるSKKクライアント向けのSKKサーバ実装です。macOS向けGUIアプリケーションを含みます。

## Reference

Thanks to authors!!

* https://mzp.hatenablog.com/entry/2017/09/17/220320
* https://www.logcg.com/en/archives/2078.html
* https://stackoverflow.com/questions/27813151/how-to-develop-a-simple-input-method-for-mac-os-x-in-swift
* https://mzp.booth.pm/items/809262

## Acknowledgement
本プロジェクトは情報処理推進機構(IPA)による[2024年度未踏IT人材発掘・育成事業](https://www.ipa.go.jp/jinzai/mitou/it/2024/koubokekka.html)の支援を受けて開発を行いました。

## 全国地名辞書

Core の PlaceDictionary は azooKey_dictionary_storage (b96b7835) を基に、日本郵便 utf_ken_all.csv の都道府県、市区町村、町域を読みと表記の組で補完した静的辞書です。生成済みのため通常のビルドに CSV や Python は不要です。アプリは SwiftPM リソースから読み込みます。元の接続表、個人辞書、学習先は維持します。

更新は Python 3.9 以上で以下を実行し、出力を確認してから PlaceDictionary ディレクトリを丸ごと置き換えます。標準辞書の対象は固定版です。エンジン更新時は形式、文字 ID、品詞、意味 ID、登録数を再確認してください。

```bash
python3 tools/places.py /path/to/azooKey_dictionary_storage/Dictionary /path/to/utf_ken_all.zip /tmp/NewPlaces
# 生成先を確認し、差し替えた後
python3 -B tools/check_places.py /path/to/utf_ken_all.zip
bash tools/verify-places.sh
```

注記付き町域は対応する全角括弧の前までを採用します。住所範囲や数字を含むもの、1文字読み、同一表記のカタカナなどは除外します。指定都市の市と区は原データの連結表記を使います。辞書スコアは3文字以下の読みで -14、それ以外は -12 の初期値です。出典は辞書内 NOTICE.txt、件数と入力 ZIP の SHA-256 は stats.json を参照してください。
