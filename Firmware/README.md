# ESP32-LEDPRO用ファームウェア

MicroFan ESP32-LEDPROの16MBモデルと、P3 64×64 / 1/32スキャンのHUB75Eパネル1枚が対象です。

## 初回の書き込み

Arduino IDEのボードマネージャーかPythonパッケージでEspressifの `esptool` 5を用意します。パネルに合った制御基板のUSBポート名に置き換え、先にフラッシュ全体をバックアップします。バックアップファイルはローカルで保管します。
Windowsでは下の `/dev/cu.usbserial-120` を、デバイスマネージャーに表示される `COM3` などの名前に置き換えます。

```sh
esptool --chip esp32 --port /dev/cu.usbserial-120 --baud 115200 read-flash 0 ALL original-flash.bin
```

リリースのファームウェアZIPを展開し、3つのバイナリがあるフォルダで書き込みます。

```sh
esptool --chip esp32 --port /dev/cu.usbserial-120 --baud 115200 write-flash \
  --flash-mode dio --flash-freq 40m --flash-size 16MB \
  0x1000 LED64Receiver.bootloader.bin \
  0x8000 LED64Receiver.partitions.bin \
  0x10000 LED64Receiver.bin
```

このエディタの旧版が動いている基板では、ブートローダーの書き込みを省き、`0x8000` と `0x10000` の2ファイルで更新できます。CSVでは旧版の静止画保存領域を引き継ぎ、動画用の領域を追加します。全フラッシュ消去は不要です。

動画・点滅に対応済みのファームウェアから、ミラーリングや50ミリ秒未満のフレームに対応する版へ更新するときは、既存のパーティションを使います。

```sh
esptool --chip esp32 --port /dev/cu.usbserial-120 --baud 115200 write-flash 0x10000 LED64Receiver.bin
```

アプリで2枚以上のフレームを送ると、基板は各フレームを検査し、全フレームを保存できた時点で新しい表示に切り替えます。受信が途中で途切れた場合は編集中の表示を再送できます。

再生中にUSBシリアルで `LED64/2 PERIOD` を送ると、直近一周の設定時間（ミリ秒）と基板上の計測値（マイクロ秒）が返ります。再生開始から一周するまでは `LED64/2 PERIOD WAIT` が返ります。

画面ミラーリングを始めると、基板はUSBから届いた映像をLEDに直接表示します。送信停止時や通信切断時はフラッシュに保存済みの表示へ戻ります。
