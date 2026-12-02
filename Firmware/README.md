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

プリセットとBluetoothに対応する版へ更新するときは、`0x8000` と `0x10000` の2ファイルを書き込みます。プログラム領域を1.9MBに広げ、空いていた `0x200000` からの12MBをプリセット用にします。静止画と動画の保存領域は同じ位置のまま引き継ぐので、保存済みの表示は消えません。

```sh
esptool --chip esp32 --port /dev/cu.usbserial-120 --baud 115200 write-flash   0x8000 LED64Receiver.partitions.bin   0x10000 LED64Receiver.bin
```

明るさ100%と1色8ビットの動画に対応する版へ更新するときは、既存のパーティションを使い、`0x10000` の1ファイルを書き込みます。保存済みの表示とプリセットは消えません。

```sh
esptool --chip esp32 --port /dev/cu.usbserial-120 --baud 115200 write-flash 0x10000 LED64Receiver.bin
```

アプリで2枚以上のフレームを送ると、基板は各フレームを検査し、全フレームを保存できた時点で新しい表示に切り替えます。受信が途中で途切れた場合は編集中の表示を再送できます。

再生中にUSBシリアルで `LED64/2 PERIOD` を送ると、直近一周の設定時間（ミリ秒）と基板上の計測値（マイクロ秒）が返ります。再生開始から一周するまでは `LED64/2 PERIOD WAIT` が返ります。

明るさは8〜255（255が100%）です。この範囲は `LED64/1`、`LED64/2`、`LED64/3`、`LED64/4` の命令で共通です。明るさ100%に対応する前の版は128までを受け付けます。

`LED64/2 COLOR` を送ると、1色8ビットの動画に対応した版は `LED64/2 COLOR 24 <パネルの階調のビット数>` を返します。対応していない版は `LED64/2 ERROR COMMAND` を返します。`LED64/2 BEGIN <フレーム数> <明るさ> <G/B入替> 24` のように末尾に `24` を付けると、続く各 `FRAME` の後ろにRGB888の12288バイトを送ります。末尾を省くか `16` にすると、従来どおりRGB565の8192バイトです。動画用の領域には、96フレームの1色8ビットの動画が2本は入りません。新しい動画が保存済みの動画と並べて入らないときは、`BEGIN` の時点で保存済みの動画を消し、`COMMIT` までは保存済みの静止画を表示します。

画面ミラーリングを始めると、基板はUSBから届いた映像をLEDに直接表示します。送信停止時や通信切断時はフラッシュに保存済みの表示へ戻ります。

## Bluetooth

基板はNordic UART Service（NUS）でBLEの接続を受け付けます。機器名は `LED64-` で始まります。

| 役割 | UUID |
| --- | --- |
| サービス | `6E400001-B5A3-F393-E0A9-E50E24DCCA9E` |
| PCから基板への書き込み（write、write without response） | `6E400002-B5A3-F393-E0A9-E50E24DCCA9E` |
| 基板からの応答（notify） | `6E400003-B5A3-F393-E0A9-E50E24DCCA9E` |

USBと同じ命令と応答を流します。応答は改行で終わる行で、1行が複数の通知に分かれることがあります。基板は受信用のバッファが空くまで書き込みを待たせるので、PCは応答を待ってから次の命令を送ります。一方の接続で転送している間、もう一方の接続からの命令には `ERROR BUSY` を返します（`PING` を除く）。

## プリセットの命令（LED64/4）

スロットは1〜8です。名前は、UTF-8の文字列を16進数にして送ります。名前が空のときは `-` を送ります。名前は48バイトまでです。

| PCから送る命令 | 基板の応答 |
| --- | --- |
| `LED64/4 PING` | `LED64/4 READY 64 64 8 <表示中の番号>`（0は通常の表示） |
| `LED64/4 COLOR` | `LED64/4 COLOR 24 <パネルの階調のビット数>`（1色8ビットの動画に対応した版だけ） |
| `LED64/4 LIST` | 保存済みのスロットごとに `LED64/4 SLOT <番号> <STILL または ANIM> <フレーム数> <名前>`、最後に `LED64/4 END <件数>` |
| `LED64/4 SHOW <番号>` | `LED64/4 SHOWING <番号>`。0で通常の表示に戻す |
| `LED64/4 NEXT`、`LED64/4 PREV` | `LED64/4 SHOWING <番号>` |
| `LED64/4 DELETE <番号>` | `LED64/4 DELETED <番号>` |
| `LED64/4 NAME <番号> <名前>` | `LED64/4 NAMED <番号>` |
| `LED64/4 STILL <番号> <CRC> <明るさ> <G/B入替> <名前>` の直後にRGB888の12288バイト | `LED64/4 OK <番号> <CRC>` |
| `LED64/4 BEGIN <番号> <フレーム数> <明るさ> <G/B入替> <名前> [24]` | `LED64/4 OPEN` |
| `LED64/4 FRAME <ミリ秒> <CRC>` の直後に、`BEGIN` の末尾が `24` ならRGB888の12288バイト、ないときはRGB565の8192バイト | `LED64/4 STORED <何枚目>` |
| `LED64/4 COMMIT` | `LED64/4 OK <番号> <フレーム数>` |

エラーは `LED64/4 ERROR <理由>` で返します。理由は `COMMAND`、`PANEL`、`STORAGE`、`CHECKSUM`、`TIMEOUT`、`SLOT`（番号が範囲外）、`EMPTY`（空のスロット）、`BUSY`、`LIVE`（ミラーリング中）です。CRCは `LED64/1` と同じCRC-32です。
