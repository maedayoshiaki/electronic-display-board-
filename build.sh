#!/bin/zsh
set -euo pipefail

project_dir=${0:a:h}
staging_dir=$(mktemp -d)
trap 'rm -rf -- "$staging_dir"' EXIT

app_name="電光掲示板エディタ.app"
contents="$staging_dir/$app_name/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$project_dir/Info.plist" "$contents/Info.plist"
cp "$project_dir/Tools/align_faces.py" "$contents/Resources/"
if command -v uv >/dev/null; then
    cp -L "$(command -v uv)" "$contents/Resources/"
fi

/usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
    -module-cache-path "$staging_dir/modules" "$@" \
    "$project_dir"/Sources/*.swift -o "$contents/MacOS/LEDBoardEditor"
/usr/bin/codesign --force --sign - "$staging_dir/$app_name"
mkdir -p "$project_dir/build"
/usr/bin/ditto "$staging_dir/$app_name" "$project_dir/build/$app_name"
print -r -- "$project_dir/build/$app_name"
