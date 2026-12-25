#!/usr/bin/env bash
# mCapture 앱 번들을 조립하고 서명한다.
# 사용법: [MCAPTURE_VARIANT=dev|production] ./scripts/build-app.sh [debug|release]
#
# MCAPTURE_VARIANT (기본 dev)
#   dev        → build/mCapture-dev.app (com.motolies.mcapture.dev, mcapture-dev://)
#                사용 중인 mCapture와 설정·단축키·URL·저장 폴더가 겹치지 않아 함께 띄워 둘 수 있다
#   production → build/mCapture.app (com.motolies.mcapture). 배포용, make-dmg.sh가 쓴다
#
# MCAPTURE_BUILD_UPDATER (기본 비어 있음)
#   1이면 번들에 공식 릴리스 빌드 표시(MCaptureUpdater)를 넣어 인앱 업데이터를 켠다.
#   release.mjs와 update-rehearsal.sh만 준다. 직접 빌드할 때는 주지 않는다
set -euo pipefail

CONFIG="${1:-debug}"
VARIANT="${MCAPTURE_VARIANT:-dev}"
BUILD_UPDATER="${MCAPTURE_BUILD_UPDATER:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN="$ROOT/packaging/signing-identity.json"
PLIST_BUDDY=/usr/libexec/PlistBuddy

# 변형별 값. Swift 쪽 AppVariant(Sources/MCaptureCore/Support/AppVariant.swift)와 같아야 한다
case "$VARIANT" in
    dev)
        APP="$ROOT/build/mCapture-dev.app"
        BUNDLE_ID=com.motolies.mcapture.dev
        NAME="mCapture Dev"
        EXECUTABLE=mCaptureDev
        SCHEME=mcapture-dev
        ;;
    production)
        APP="$ROOT/build/mCapture.app"
        BUNDLE_ID=com.motolies.mcapture
        NAME=mCapture
        EXECUTABLE=mCapture
        SCHEME=mcapture
        ;;
    *)
        echo "❌ MCAPTURE_VARIANT는 dev 또는 production이어야 합니다: $VARIANT" >&2
        exit 1
        ;;
esac

if [ -n "$BUILD_UPDATER" ] && [ "$BUILD_UPDATER" != 1 ]; then
    echo "❌ MCAPTURE_BUILD_UPDATER는 비우거나 1이어야 합니다: $BUILD_UPDATER" >&2
    exit 1
fi

# 여러 앱이 함께 쓰는 통일 인증서를 지문으로 고른다.
# codesign --sign <이름>은 이름에 그 글자가 들어간 다른 인증서를 고를 수 있어 이름으로 서명하지 않는다
if ! SIGN_SHA1="$(/usr/bin/plutil -extract sha1 raw -o - "$PIN")"; then
    echo "❌ 서명 인증서 지문을 읽지 못했습니다: $PIN" >&2
    exit 1
fi

# -v는 만료됐거나 신뢰하지 않는 인증서를 빼고 보여 준다.
# pipefail에서 grep -q가 일찍 끝나면 security가 SIGPIPE로 실패할 수 있어 출력을 먼저 받아 둔다
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if grep -qF "$SIGN_SHA1" <<<"$IDENTITIES"; then
    HAS_IDENTITY=1
else
    HAS_IDENTITY=0
fi

# 배포본은 임시 서명으로 만들지 않는다. 서명 안 된 앱이 남지 않도록 빌드하기 전에 멈춘다
if [ "$VARIANT" = production ] && [ "$HAS_IDENTITY" = 0 ]; then
    echo "❌ 서명 인증서($SIGN_SHA1)를 쓸 수 없어 배포용 앱을 만들지 않습니다." >&2
    echo "   npm run signing:import -- --bundle signing/motolies-apps 로 인증서를 가져온 뒤 다시 시도하세요." >&2
    exit 1
fi

cd "$ROOT"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# 실행 파일 이름을 나눠 두면 pkill -x로 한쪽만 끌 수 있다
cp "$BIN_DIR/mCapture" "$APP/Contents/MacOS/$EXECUTABLE"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
# 아이콘을 바꾸려면 scripts/make-icon.swift를 고친 뒤 swift scripts/make-icon.swift 로 다시 생성한다
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# Resources/Info.plist는 production 값이다. 변형 값으로 덮어쓴다 (production이면 같은 값이라 그대로)
"$PLIST_BUDDY" \
    -c "Set :CFBundleIdentifier $BUNDLE_ID" \
    -c "Set :CFBundleName $NAME" \
    -c "Set :CFBundleDisplayName $NAME" \
    -c "Set :CFBundleExecutable $EXECUTABLE" \
    -c "Set :CFBundleURLTypes:0:CFBundleURLName $BUNDLE_ID" \
    -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 $SCHEME" \
    "$APP/Contents/Info.plist"

# 빌드한 커밋을 남겨 설정 창·메뉴바 툴팁에 보인다 (예: 0.1.1 (344637f)). git 밖에서 빌드하면 넣지 않는다
# CFBundleVersion은 macOS가 버전 비교에 쓰는 정수 값이라 해시는 따로 둔다
if COMMIT="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null)"; then
    # 커밋하지 않은 변경으로 빌드하면 같은 해시의 다른 빌드와 구분되게 표시한다
    if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
        COMMIT="$COMMIT-dirty"
    fi
    "$PLIST_BUDDY" -c "Add :MCaptureGitCommit string $COMMIT" "$APP/Contents/Info.plist"
fi

# 앱은 이 키가 불리언 true일 때만 업데이터를 켠다. 개발 실행이나 일반 빌드가 스스로 릴리스판으로
# 바뀌면 안 되므로 공식 릴리스 빌드에서만 넣는다
if [ "$BUILD_UPDATER" = 1 ]; then
    "$PLIST_BUDDY" -c "Add :MCaptureUpdater bool true" "$APP/Contents/Info.plist"
fi

# 같은 인증서로 서명해야 화면 기록 권한이 재빌드 후에도 유지된다
if [ "$HAS_IDENTITY" = 1 ]; then
    codesign --force --sign "$SIGN_SHA1" --identifier "$BUNDLE_ID" "$APP"
    echo "✅ 서명: $SIGN_SHA1"
else
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
    echo "⚠️  서명 인증서($SIGN_SHA1)를 쓸 수 없어 임시 서명했습니다. 재빌드마다 화면 기록 권한을 다시 허용해야 합니다."
    echo "    npm run signing:import -- --bundle signing/motolies-apps 로 인증서를 가져오세요."
fi

echo "📦 $APP ($VARIANT, $CONFIG)"
