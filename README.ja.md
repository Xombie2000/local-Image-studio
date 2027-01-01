# Local Image Studio

[English](README.md) | [日本語](README.ja.md)

Local Image Studioは、Apple Silicon向けに開発したネイティブmacOS画像生成ワークスペースです。ライブラリとジョブはSwiftで管理し、[MFLUX](https://github.com/filipstrand/mflux)とAppleの[MLX](https://github.com/ml-explore/mlx)を使用するローカル推論を実行します。画像生成、プロンプト改善、メタデータ、画像保存はMac上で完結し、クラウド画像生成サービスを必要としません。

![画像ライブラリ、エディタ、ローカルモデル操作を表示するLocal Image Studio](docs/verification/macos-polish/residency.png)

> **開発者プレビュー:** 現在はarm64専用、アドホック署名、未公証です。ローカルPython環境とモデルキャッシュを設定できる開発者を対象としています。

## 主な機能

- MFLUX/MLXを使用したFLUX.2 Klein 4B、FLUX.2 Klein 9B、Krea 2 Turboのローカル画像生成
- 画像生成、FLUX参照画像編集、バリエーション、再生成、書き出し、LoRAの再利用
- SeedVR2 7B FP16による2倍・4倍アップスケール
- 履歴、生成系統、メタデータ、アーカイブ、復元を備えたプロジェクト形式の画像ライブラリ
- LM StudioまたはoMLXで配信するローカルモデルを使った任意のプロンプト改善
- 英語・日本語のインターフェース

## アーキテクチャ

```text
SwiftUI → Swift（SQLite、プロジェクト、モデル検出、ジョブ管理）
          ├── oMLX（日本語翻訳とプロンプト改善）
          ├── MFLUX（FLUX、Krea、SeedVR2）
          └── LTX、FFmpeg（動画処理）
```

アプリは起動時にPythonバックエンドを起動しません。Swiftがデータベースの移行、生成ジョブの進捗とキャンセル、結果の保存を担当します。Python環境は画像と動画の推論時に使用します。oMLXを選択するとSwiftが起動を確認し、必要に応じて自動起動します。Kreaに送る日本語プロンプトは改善機能がオフでも翻訳されます。

## 動画機能

LTX-2.5でテキストや画像から動画を生成できます。既存のLTX環境を`~/LTX25-MLX`に用意するか、`LIS_LTX_ROOT`で場所を指定してください。動画の2倍拡大にはFFmpegのLanczos補間を使います。SeedVR2は静止画専用です。

## 動作要件

- macOS 13以降を搭載したApple Silicon Mac
- 相互に互換性のあるSwiftコンパイラとmacOS SDKを含むApple Command Line ToolsまたはXcode
- ビルド時の依存関係（Homebrew） `brew install libarchive libpng webp`
- Python 3.10以降
- MFLUX 0.19.1およびMLX 0.32.2（既定の実行ファイルは`~/.local/share/uv/tools/mflux/bin/python`）
- 使用する各生成モデルのローカルキャッシュ

MFLUXのPython実行ファイルが別の場所にある場合は、起動前に`LIS_MFLUX_PYTHON`を設定してください。互換性のあるSwiftコンパイラが`/usr/bin/swiftc`ではない場合は、`LIS_SWIFTC`を設定してください。

モデルの重みは同梱していません。FLUXおよびKreaの重みを生成時に自動ダウンロードすることもありません。唯一の例外として、SeedVR2はモデル画面に明示的な**SeedVR2 7Bをインストール（約14 GB）**操作を用意し、ユーザーが選択した場合に限りチェックポイントをダウンロードします。

## クリーンクローンからのビルド

```sh
git clone https://github.com/Xombie2000/local-Image-studio.git
cd local-Image-studio
brew install libarchive libpng webp
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export LIS_SWIFTC="$(xcrun --find swiftc)"
./build_v2_app.sh --build-only
```

ビルドのみのコマンドは`~/Applications`を変更せず、`build/Local Image Studio.app`を作成します。ローカルにビルドしてインストールする場合は次を実行します。

```sh
./build_v2_app.sh --install
```

インストールコマンドは、既存アプリを初めて置き換える際に`~/Applications/Local Image Studio v1.app`として保存し、`~/Applications/Local Image Studio.app`をインストールします。このプレビューはDeveloper ID署名およびAppleの公証を受けていないため、初回起動時に「システム設定」で許可が必要になる場合があります。

## テスト

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements-dev.txt
.venv/bin/python -m unittest discover -s tests -p 'test_*.py'
export LIS_MFLUX_PYTHON="$PWD/.venv/bin/python"
./tests/run_swift_state_tests.sh
./tests/run_native_backend_tests.sh
./tests/run_inference_pipe_tests.sh
```

通常のユニットテストは一時ストレージと偽のワーカーを使用するため、モデルデータを読み込んだりダウンロードしたりしません。`tests/`内の推論・テレメトリスクリプトは任意の統合チェックであり、設定済みのMFLUX環境とローカルモデルキャッシュが必要です。

## データとプライバシー

- 生成画像: `~/Pictures/Local Image Studio/`
- メタデータ: `~/Library/Application Support/Local Image Studio/history.sqlite3`
- LoRA: `~/Library/Application Support/Local Image Studio/LoRAs/`
- モデルの重み: 共有ローカルHugging Faceキャッシュ

使用中のプロジェクトは`.lisproject`パッケージです。アーカイブ時は可逆圧縮WebPをZIPコンテナに保存し、復元時は記録済みのパスにPNGを再作成します。このリポジトリにモデルの重み、生成画像ライブラリ、ユーザーデータベースは含まれていません。

## リポジトリ構成

- `macos/` — SwiftUIアプリケーション、モデル、ストア、ローカライズ、プロパティリスト
- `backend_v2.py` — 互換性テスト用の旧HTTPサービス（アプリには同梱しません）
- `mflux_worker.py` — 常駐MFLUX生成・SeedVR2ワーカー
- `build_v2_app.sh` — コマンドラインでのビルド、バンドル、アイコン生成、署名、任意インストール
- `tests/` — Python回帰テスト、Swift状態テスト、任意のローカル推論チェック
- `docs/` — 実装メモ、互換性パッチ、検証記録

## モデルと依存関係のライセンス

このリポジトリのソースコードはMITライセンスですが、第三者モデルの重みに対する権利を付与するものではありません。特にFLUX.2 Klein 9BにはFLUX Non-Commercial License、Krea 2 TurboにはKrea 2 Community Licenseが適用されます。ダウンロードや利用の前に、特に商用・本番利用の場合は該当する条件を確認してください。上流リンクとライセンス概要は[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)にあります。

## リリース状態

現在は`v2.0.0-preview.2`のような開発者プレビューを想定しています。一般ユーザー向けリリースには、Developer ID署名、Appleの公証、配布・更新手順の文書化も必要です。

## ライセンス

Local Image Studioのソースコードは[MIT License](LICENSE)で提供します。MFLUX由来の互換性ファイルには、[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)に記載した上流のMITライセンス表示が引き続き適用されます。
