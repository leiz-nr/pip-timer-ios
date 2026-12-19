# PiPタイマー

無彩色のネイティブiOSタイマー。カウントダウン／ポモドーロ／ストップウォッチを
PiPで他アプリの上に浮かべられる。サイドロード枠1つで単体インストールする想定
（LiveContainer内ではPiP・通知・バックグラウンド動作が保証できないため）。

## 機能

- タイマー: 5/10/15/25/50分プリセット＋カスタム分数
- ポモドーロ: 集中25分／休憩5分、4回ごとに長い休憩15分（ON/OFF可）、自動で次フェーズへ
- ストップウォッチ
- 一時停止／再開／リセット、状態は再起動後も保持（終了時刻ベースで復元）
- PiP: `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` に
  残り時間を描画したフレームを流す方式。無音ループ＋`audio`バックグラウンドモードで
  更新を維持。`mixWithOthers`なのでSpotify等の再生は止めない
- 終了時にローカル通知＋サウンド＋バイブ

## デザイン

無彩色のみ。システム背景＋黒/白/グレーの階層、等幅数字の大きな時刻表示、
ヘアライン区切りのリスト、カード・グラデーション・ガラス表現なし。

## ビルド

未署名IPA。署名とインストールはSideStore側で行う。

- GitHub Actions: このリポジトリをpushすると `macos-14` でXcodeビルドし
  `PiPTimer.ipa` をartifactに上げる（`.github/workflows/build.yml`）
- ローカル（Linux）: `tools/build-local.sh` がclang+ld64.lldで
  `tools/sdk-stubs` の最小スタブに対してcross-compileして同じIPAを作る

## インストール（SideStore）

1. `PiPTimer.ipa` をiPhoneに送る（AirDrop／ファイル等）
2. SideStore → My Apps → ＋ → IPAを選択（拡張機能はないのでKeep App Extensionsの確認は出ない）
3. 初回起動時に通知を許可する
4. タイマーを開始して「PiPで浮かべる」をタップ。ホームに戻っても浮いたまま更新される

- Bundle ID: `com.leiznr.piptimer`
- 最小iOS: 15.0（PiPサンプルバッファ方式の要件）
- 実機でのPiP表示・バックグラウンド更新の最終確認は実機が正本
