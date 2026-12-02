# /// script
# requires-python = ">=3.10"
# dependencies = ["pyserial==3.5"]
# ///

import argparse
from array import array
from binascii import crc32
import json
from pathlib import Path
import sys
from time import monotonic

from serial import Serial


VERSION = "LED64/2"
CHANNELS = {"R": 16, "G": 8, "B": 0}


def load_frames(path, order):
    value = json.loads(path.read_text(encoding="utf-8"))
    frames = value.get("frames") if isinstance(value, dict) else None
    if not isinstance(frames, list) or not 2 <= len(frames) <= 96:
        raise ValueError("2〜96フレームのエディタ用JSONを指定してください。")
    first, second, third = (CHANNELS[channel] for channel in order)
    for frame in frames:
        grid = frame.get("grid") if isinstance(frame, dict) else None
        if not isinstance(grid, dict) or grid.get("width") != 64 or grid.get("height") != 64:
            raise ValueError("全フレームを64×64ドットにしてください。")
        duration = frame.get("milliseconds")
        pixels = grid.get("pixels")
        if type(duration) is not int or not 1 <= duration <= 60_000:
            raise ValueError("フレームの表示時間は1〜60000ミリ秒で指定してください。")
        if not isinstance(pixels, list) or len(pixels) != 4096 or any(
            type(pixel) is not int or not 0 <= pixel <= 0xFFFFFF for pixel in pixels
        ):
            raise ValueError("フレームのRGBデータが正しくありません。")
        packed = array("H", (
            ((pixel >> first & 255) >> 3) << 11
            | ((pixel >> second & 255) >> 2) << 5
            | (pixel >> third & 255) >> 3
            for pixel in pixels
        ))
        if sys.byteorder == "big":
            packed.byteswap()
        yield duration, packed.tobytes()


def exchange(connection, command, expected, payload=b""):
    connection.write(f"{VERSION} {command}\n".encode("ascii") + payload)
    deadline = monotonic() + 5
    while monotonic() < deadline:
        reply = connection.readline().decode("ascii", errors="replace").strip()
        if reply == f"{VERSION} {expected}":
            return
        if reply.startswith(f"{VERSION} ERROR "):
            if command == "TIMING" and reply == f"{VERSION} ERROR COMMAND":
                raise ValueError("50 ms未満を送るには、ESP32-LEDPROのファームウェアを更新してください。")
            raise ValueError(f"掲示板の応答 {reply}")
    raise ValueError(f"{command.split()[0]} の応答が掲示板から届きませんでした。")


def send_frames(connection, frames, brightness):
    deadline = monotonic() + 5
    while monotonic() < deadline:
        connection.write(f"{VERSION} PING\n".encode("ascii"))
        reply_until = monotonic() + 0.4
        while monotonic() < reply_until:
            reply = connection.readline().decode("ascii", errors="replace").strip()
            if reply.startswith(f"{VERSION} READY 64 64 "):
                break
            if reply in (f"{VERSION} ERROR PANEL", f"{VERSION} ERROR STORAGE"):
                raise ValueError(f"掲示板の応答 {reply}")
        else:
            continue
        break
    else:
        raise ValueError("掲示板から応答がありません。USBポートとファームウェアを確認してください。")
    if any(duration < 50 for duration, _ in frames):
        exchange(connection, "TIMING", "TIMING 1 60000")
    exchange(connection, f"BEGIN {len(frames)} {brightness} 0", "OPEN")
    for number, (duration, payload) in enumerate(frames, start=1):
        exchange(connection, f"FRAME {duration} {crc32(payload):08X}", f"STORED {number}", payload)
    exchange(connection, "COMMIT", f"OK {len(frames)}")


def main():
    parser = argparse.ArgumentParser(description="掲示板エディタのアニメーションをUSBで送信します。")
    parser.add_argument("project", type=Path, help="エディタもしくはPythonで作ったJSON")
    parser.add_argument("--port", required=True, help="例 /dev/cu.usbserial-120 または COM3")
    parser.add_argument("--brightness", type=int, default=64,
                        help="明るさ。8〜255（255が100%%）、既定は64。129以上は明るさ100%%に対応した受信用プログラムが要る")
    parser.add_argument("--color-order", choices=("RGB", "RBG", "GRB", "GBR", "BRG", "BGR"), default="RGB")
    args = parser.parse_args()
    if not 8 <= args.brightness <= 255:
        parser.error("--brightness は8〜255で指定してください。")
    try:
        frames = list(load_frames(args.project, args.color_order))
        with Serial(args.port, baudrate=115200, timeout=0.1, write_timeout=5) as connection:
            send_frames(connection, frames, args.brightness)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    print(f"掲示板に{len(frames)}フレームを保存しました。")


if __name__ == "__main__":
    main()
