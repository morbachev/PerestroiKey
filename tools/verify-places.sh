#!/bin/bash
set -Eeuo pipefail
stage=準備
trap 'rc=$?; echo "検証停止 $stage 行 $LINENO (終了 $rc)" >&2; exit "$rc"' ERR
cd "$(dirname "$0")/.."
for exe in swift swiftlint xcodebuild; do
  command -v "$exe" || { echo "$exe が見つかりません"; exit 1; }
done
stage=SwiftLint
swiftlint --quiet --strict
stage=Coreテスト
swift test --package-path Core
stage=Releaseビルド
out="$PWD/build/PlaceCheck"
xcodebuild -project azooKeyMac.xcodeproj -scheme azooKeyMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$out" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' -quiet build
stage=アプリ内辞書照合
python3 - "$out/Build/Products/Release" <<'PY'
import sys, filecmp
from pathlib import Path
base = Path('Core/Sources/Core/PlaceDictionary')
copies = list(Path(sys.argv[1]).glob('*.app/Contents/Resources/**/PlaceDictionary'))
if len(copies)!=1:
    sys.exit('アプリ内の辞書を一意に特定できません '+str(copies))
for src in base.rglob('*'):
    if src.is_file() and not src.name.startswith('.') and not filecmp.cmp(src,copies[0]/src.relative_to(base),shallow=False):
        sys.exit('辞書の不一致 '+str(src))
print('PASS Release内の辞書照合',copies[0])
PY
echo "検証完了。未インストール、未コミット"
