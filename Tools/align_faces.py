# /// script
# requires-python = ">=3.10,<3.13"
# dependencies = ["certifi", "mediapipe==0.10.21", "numpy>=1.26,<2", "Pillow>=11,<13"]
# ///

import argparse
import base64
import importlib.util
import io
import json
import os
import re
import ssl
import sys
import tempfile
from pathlib import Path
from urllib.request import urlopen

if __name__ == "__main__" and sys.argv[1:] == ["--check-runtime"]:
    modules = ("certifi", "mediapipe", "numpy", "PIL")
    available = (3, 10) <= sys.version_info[:2] < (3, 13) and all(
        importlib.util.find_spec(name) is not None for name in modules
    )
    raise SystemExit(0 if available else 1)

import certifi
import mediapipe as mp
import numpy as np
from PIL import Image, ImageOps


MODEL_URL = (
    "https://storage.googleapis.com/mediapipe-models/"
    "face_landmarker/face_landmarker/float16/1/face_landmarker.task"
)
PANEL_SIZE = 64
RENDER_SIZE = 256
FACE_SOURCE_SIZE = 256
MIN_FACE_ZOOM = 25
MAX_FRAMES = 96


def write_atomic(path, data):
    file = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    temporary = Path(file.name)
    try:
        with file:
            file.write(data)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def model_path(override):
    if override is not None:
        return override
    if cache_home := os.environ.get("XDG_CACHE_HOME"):
        cache = Path(cache_home)
    elif sys.platform == "darwin":
        cache = Path.home() / "Library" / "Caches"
    elif os.name == "nt" and (app_data := os.environ.get("LOCALAPPDATA")):
        cache = Path(app_data)
    else:
        cache = Path.home() / ".cache"
    path = cache / "led-board-editor" / "face_landmarker-v1.task"
    if not path.is_file():
        print("顔の特徴点モデルを取得中…", file=sys.stderr)
        try:
            context = ssl.create_default_context()
            context.load_verify_locations(certifi.where())
            with urlopen(MODEL_URL, timeout=30, context=context) as response:
                data = response.read()
            path.parent.mkdir(parents=True, exist_ok=True)
            write_atomic(path, data)
        except OSError as error:
            raise ValueError(f"顔の特徴点モデルを取得できませんでした。{error}") from error
    return path


def load_photo(path):
    with Image.open(path) as source:
        if getattr(source, "n_frames", 1) != 1:
            raise ValueError(f"{path.name} は複数フレームです。顔ごとに静止画を1枚用意してください。")
        upright = ImageOps.exif_transpose(source)
        if "A" in upright.getbands() or "transparency" in upright.info:
            transparent = upright.convert("RGBA")
            photo = Image.new("RGB", upright.size)
            photo.paste(transparent, mask=transparent.getchannel("A"))
            return photo
        return upright.convert("RGB")


def detect_eyes(detector, photo, label):
    longest = max(photo.size)
    scale = min(1600, max(320, longest)) / longest
    resized = photo.resize(tuple(max(1, round(side * scale)) for side in photo.size), Image.Resampling.LANCZOS)
    image = mp.Image(image_format=mp.ImageFormat.SRGB, data=np.asarray(resized))
    faces = detector.detect(image).face_landmarks
    if len(faces) != 1:
        if not faces:
            raise ValueError(f"{label} で顔を検出できませんでした。両目が見える元画像を使ってください。")
        raise ValueError(f"{label} に複数の顔があります。対象の顔だけに切り抜いてください。")
    landmarks = faces[0]
    corners = np.array([(landmarks[index].x, landmarks[index].y) for index in (33, 133, 362, 263)])
    eyes = (corners[::2] + corners[1::2]) * np.asarray(photo.size) / 2
    return eyes[np.argsort(eyes[:, 0])]


def align_photo(photo, eyes, zoom_percent=100, output_size=PANEL_SIZE):
    # Each column maps one output pixel to a step in the input image.
    render_size = max(RENDER_SIZE, output_size * 2)
    target_eye_distance = render_size * 0.375 * zoom_percent / 100
    horizontal = (eyes[1] - eyes[0]) / target_eye_distance
    if not np.isfinite(horizontal).all() or np.linalg.norm(eyes[1] - eyes[0]) < 1:
        raise ValueError("両目の位置を特定できませんでした。")
    vertical = (-horizontal[1], horizontal[0])
    basis = np.column_stack((horizontal, vertical))
    offset = eyes.mean(axis=0) - basis @ (render_size * 0.5, render_size * 0.4)
    inverse_transform = np.column_stack((basis, offset)).ravel()
    return photo.transform(
        (render_size, render_size), Image.Transform.AFFINE, tuple(inverse_transform),
        resample=Image.Resampling.BICUBIC, fillcolor=(0, 0, 0),
    ).resize((output_size, output_size), Image.Resampling.LANCZOS)


def make_frame(photo, duration):
    rgb = np.asarray(photo, dtype=np.uint32).reshape(-1, 3)
    pixels = (rgb[:, 0] << 16) | (rgb[:, 1] << 8) | rgb[:, 2]
    return {
        "grid": {"width": photo.width, "height": photo.height, "pixels": pixels.tolist()},
        "milliseconds": duration,
    }


def numbered_filename(path):
    parts = re.split(r"([0-9]+)", path.name.casefold())
    return tuple(int(part) if index % 2 else part for index, part in enumerate(parts))


def main():
    parser = argparse.ArgumentParser(description="顔画像を一括で位置合わせし、掲示板エディタ用のJSONに変換します。")
    parser.add_argument("photos", type=Path, nargs="*", metavar="画像")
    parser.add_argument("--inputs-file", type=Path, help="画像パスの配列を含むJSON")
    parser.add_argument("--sort-by-name", action="store_true", help="画像をファイル名順に並べる")
    parser.add_argument("-o", "--output", type=Path, default=Path("face-aligned.json"), help="出力するJSON")
    parser.add_argument("--duration-ms", type=int, default=500, help="1枚の表示時間。既定は500ミリ秒")
    parser.add_argument("--zoom-percent", type=int, default=100, help="顔の倍率（25〜100%%）。既定は100%%")
    parser.add_argument("--model", type=Path, help="取得済みの face_landmarker.task を使う")
    args = parser.parse_args()
    if not 1 <= args.duration_ms <= 60_000:
        parser.error("--duration-ms は1〜60000の範囲で指定してください。")
    if not MIN_FACE_ZOOM <= args.zoom_percent <= 100:
        parser.error("--zoom-percent は25〜100の範囲で指定してください。")
    if args.output.suffix.lower() != ".json":
        parser.error("拡張子が .json のファイルを出力先に指定してください。")
    if args.photos and args.inputs_file:
        parser.error("画像の指定と --inputs-file は同時に使えません。")

    try:
        paths = args.photos
        if args.inputs_file:
            paths = json.loads(args.inputs_file.read_text(encoding="utf-8"))
            if not isinstance(paths, list) or not all(isinstance(path, str) and path for path in paths):
                raise ValueError("画像の一覧が正しくありません。")
            paths = [Path(path) for path in paths]
        if not 2 <= len(paths) <= MAX_FRAMES:
            raise ValueError(f"顔画像を2〜{MAX_FRAMES}枚指定してください。")
        if args.sort_by_name:
            paths = sorted(paths, key=numbered_filename)
        inputs = [*paths, args.model, args.inputs_file]
        if args.output.resolve() in {path.resolve() for path in inputs if path is not None}:
            raise ValueError("入力ファイルとは別のファイル名を出力先に指定してください。")

        options = mp.tasks.vision.FaceLandmarkerOptions(
            base_options=mp.tasks.BaseOptions(model_asset_path=str(model_path(args.model))),
            running_mode=mp.tasks.vision.RunningMode.IMAGE,
            num_faces=2,
        )
        with mp.tasks.vision.FaceLandmarker.create_from_options(options) as detector:
            frames = []
            for path in paths:
                photo = load_photo(path)
                eyes = detect_eyes(detector, photo, path.name)
                aligned = align_photo(photo, eyes, args.zoom_percent)
                source = io.BytesIO()
                wide = align_photo(photo, eyes, MIN_FACE_ZOOM, FACE_SOURCE_SIZE)
                wide.info.clear()
                wide.save(source, format="PNG")
                item = make_frame(aligned, args.duration_ms)
                item["face"] = {
                    "source": base64.b64encode(source.getvalue()).decode("ascii"),
                    "zoomPercent": args.zoom_percent,
                    "overrides": {},
                }
                frames.append(item)
        data = json.dumps({"frames": frames}, separators=(",", ":")).encode("utf-8")
        write_atomic(args.output, data)
    except (ValueError, OSError, RuntimeError) as error:
        parser.exit(1, f"{error}\n")

    print(f"{args.output} に保存しました。掲示板エディタの「開く」から読み込めます。")


if __name__ == "__main__":
    main()
