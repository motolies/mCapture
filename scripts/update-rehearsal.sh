#!/usr/bin/env bash
# 인앱 업데이트를 로컬 서버로 리허설할 번들·묶음·안내 파일을 준비한다. 앱과 서버는 띄우지 않고 명령만 출력한다.
# 사용법: ./scripts/update-rehearsal.sh prepare [포트]   # build/rehearsal/을 새로 만든다 (기본 포트 18765)
#         ./scripts/update-rehearsal.sh reset            # 설치 자리를 업데이트 전 버전(A)으로 되돌린다
#         ./scripts/update-rehearsal.sh clean            # 리허설 번들을 등록 해제하고 build/rehearsal/을 지운다
#
# 버전만 다른 리허설 번들 A(0.0.1)와 B(0.0.2)를 만들고, 설치 자리에 둔 A가 아래 세 안내를 읽게 한다.
#   ok       → 통일 인증서로 서명한 B. 설치 자리의 번들이 B로 교체된다
#   adhoc    → 임시 서명한 B. 받지만 설치하지 않는다
#   tampered → 서명한 뒤 번들 안의 파일을 고친 B. 받지만 설치하지 않는다
# 거부하는 두 사례에서는 설치 자리의 버전과 inode가 그대로이고, 임시 항목이 남지 않고, 앱이 계속 실행돼야 한다.
#
# 리허설 번들은 식별자·이름·실행 파일·URL Scheme이 설치본·개발 빌드와 모두 다르다. 다만 앱 코드는 production이
# 아닌 번들 ID를 모두 dev 변형으로 보므로 로그 subsystem은 개발 빌드와 같은 com.motolies.mcapture.dev이고,
# 임시 폴더·캐시 이름도 개발 빌드와 같다. 그래서 개발 빌드가 실행 중이면 준비하지 않는다.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN="$ROOT/packaging/signing-identity.json"
PLIST_BUDDY=/usr/libexec/PlistBuddy
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

DEV_APP="$ROOT/build/mCapture-dev.app"
REHEARSAL="$ROOT/build/rehearsal"
WORK="$REHEARSAL/work"
BUNDLE_ID=com.motolies.mcapture.rehearsal
NAME="mCapture Rehearsal"
EXECUTABLE=mCaptureRehearsal
SCHEME=mcapture-rehearsal
APP_NAME=mCaptureRehearsal.app
ARCHIVE=mCaptureRehearsal.app.tar.gz
VERSION_A=0.0.1
VERSION_B=0.0.2

usage() {
    echo "사용법: ./scripts/update-rehearsal.sh prepare [포트] | reset | clean" >&2
    exit 1
}

# 실행 중인 리허설 앱의 번들을 바꾸거나 지우지 않는다
require_rehearsal_stopped() {
    if pgrep -x "$EXECUTABLE" >/dev/null; then
        echo "❌ 리허설 앱이 실행 중입니다. pkill -x $EXECUTABLE 로 끈 뒤 다시 시도하세요." >&2
        exit 1
    fi
}

# 업데이터 표시가 든 개발 번들만 지운다. 평소 개발 빌드에는 표시가 없어 지우지 않는다
remove_marked_dev_app() {
    if "$PLIST_BUDDY" -c 'Print :MCaptureUpdater' "$DEV_APP/Contents/Info.plist" >/dev/null 2>&1; then
        rm -rf "$DEV_APP"
        echo "🧹 업데이터가 켜진 $DEV_APP 을 지웠습니다. 개발 빌드는 ./scripts/build-app.sh 로 다시 만드세요."
    fi
}

# 준비가 끝나거나 중간에 실패해도 작업 폴더와 업데이터가 켜진 개발 번들을 남기지 않는다
cleanup_prepare() {
    rm -rf "$WORK"
    remove_marked_dev_app
}

# 개발 번들을 복사해 버전만 다른 리허설 번들을 만들고 통일 인증서로 다시 서명한다: make_bundle <번들> <버전>
make_bundle() {
    local app="$1" version="$2"
    mkdir -p "$(dirname "$app")"
    ditto "$DEV_APP" "$app"
    mv "$app/Contents/MacOS/mCaptureDev" "$app/Contents/MacOS/$EXECUTABLE"
    "$PLIST_BUDDY" \
        -c "Set :CFBundleIdentifier $BUNDLE_ID" \
        -c "Set :CFBundleName $NAME" \
        -c "Set :CFBundleDisplayName $NAME" \
        -c "Set :CFBundleExecutable $EXECUTABLE" \
        -c "Set :CFBundleURLTypes:0:CFBundleURLName $BUNDLE_ID" \
        -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 $SCHEME" \
        -c "Set :CFBundleShortVersionString $version" \
        "$app/Contents/Info.plist"
    codesign --force --sign "$SIGN_SHA1" --identifier "$BUNDLE_ID" "$app"
    codesign --verify --deep --strict "$app"
}

# 번들을 묶고 그 묶음에 맞는 안내를 쓴다: make_case <사례> <번들>
# 해시와 크기가 사례의 묶음과 맞아야 서명 검증까지 간다
make_case() {
    local directory="$REHEARSAL/serve/$1" app="$2" hash size
    mkdir -p "$directory"
    # 인자는 release.mjs의 createUpdaterArchive와 같아야 한다
    /usr/bin/tar --no-mac-metadata --no-xattrs --no-acls --numeric-owner \
        -czf "$directory/$ARCHIVE" -C "$(dirname "$app")" "$APP_NAME"
    hash="$(shasum -a 256 "$directory/$ARCHIVE" | cut -d ' ' -f 1)"
    size="$(stat -f %z "$directory/$ARCHIVE")"
    cat >"$directory/latest.json" <<EOF
{
  "schemaVersion": 1,
  "version": "$VERSION_B",
  "notes": "- update rehearsal: $1",
  "pub_date": "2026-01-01T00:00:00.000Z",
  "platforms": {
    "darwin-aarch64": {
      "url": "http://127.0.0.1:$PORT/$1/$ARCHIVE",
      "sha256": "$hash",
      "size": $size
    }
  }
}
EOF
}

# 설치 자리를 A의 새 사본으로 바꾼다. 남은 임시 항목도 함께 지운다
install_a() {
    rm -rf "$REHEARSAL/install"
    mkdir -p "$REHEARSAL/install"
    ditto "$REHEARSAL/a/$APP_NAME" "$REHEARSAL/install/$APP_NAME"
}

# 이어서 실행할 명령을 출력한다
print_steps() {
    cat <<EOF

✅ 리허설 준비 완료: $REHEARSAL (A $VERSION_A → B $VERSION_B)
아래 명령은 저장소 루트($ROOT)에서 실행합니다.

1. 서버 (다른 터미널)
   python3 -m http.server $PORT --bind 127.0.0.1 --directory build/rehearsal/serve

2. 실행 (사례마다 하나씩)
EOF
    local name
    for name in ok adhoc tampered; do
        cat <<EOF
   # $name
   open -n -g --env MCAPTURE_UPDATER_ENDPOINT=http://127.0.0.1:$PORT/$name/latest.json build/rehearsal/install/$APP_NAME --args -findFileEnabled NO -gestureEnabled NO -monitorCPUVisible NO -monitorMemoryVisible NO -monitorNetworkVisible NO
EOF
    done
    cat <<EOF

3. 확인 (버전·inode는 실행 전에도 적어 두고 비교)
   $PLIST_BUDDY -c 'Print :CFBundleShortVersionString' build/rehearsal/install/$APP_NAME/Contents/Info.plist
   stat -f %i build/rehearsal/install/$APP_NAME
   codesign --verify --deep --strict build/rehearsal/install/$APP_NAME
   ls -A build/rehearsal/install | grep '^\.app-update-'   # 아무것도 나오지 않아야 한다
   pgrep -x $EXECUTABLE
   /usr/bin/log show --last 5m --predicate 'subsystem == "com.motolies.mcapture.dev" AND category == "update"'   # zsh의 log는 내장 명령이라 경로를 붙인다

   기대 결과: ok → 버전 $VERSION_B, inode 바뀜 / adhoc·tampered → 버전 $VERSION_A, inode 그대로, 앱은 계속 실행

4. 종료와 다음 사례
   pkill -x $EXECUTABLE
   ./scripts/update-rehearsal.sh reset

5. 모두 끝나면
   ./scripts/update-rehearsal.sh clean
EOF
}

prepare() {
    PORT="${1:-18765}"
    if ! [[ "$PORT" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$PORT" -gt 65535 ]; then
        echo "❌ 포트는 1~65535의 숫자여야 합니다: $PORT" >&2
        exit 1
    fi
    if pgrep -x mCaptureDev >/dev/null; then
        echo "❌ 개발 빌드(mCaptureDev)가 실행 중입니다. 임시 폴더와 캐시가 섞이지 않도록 끈 뒤 다시 시도하세요." >&2
        exit 1
    fi
    require_rehearsal_stopped

    if ! SIGN_SHA1="$(/usr/bin/plutil -extract sha1 raw -o - "$PIN")"; then
        echo "❌ 서명 인증서 지문을 읽지 못했습니다: $PIN" >&2
        exit 1
    fi
    # pipefail에서 grep -q가 일찍 끝나면 security가 SIGPIPE로 실패할 수 있어 출력을 먼저 받아 둔다
    local identities
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if ! grep -qF "$SIGN_SHA1" <<<"$identities"; then
        echo "❌ 서명 인증서($SIGN_SHA1)를 쓸 수 없어 리허설을 준비하지 않습니다." >&2
        echo "   npm run signing:import -- --bundle signing/motolies-apps 로 인증서를 가져온 뒤 다시 시도하세요." >&2
        exit 1
    fi

    trap cleanup_prepare EXIT
    MCAPTURE_BUILD_UPDATER=1 MCAPTURE_VARIANT=dev "$ROOT/scripts/build-app.sh" release

    rm -rf "$REHEARSAL"
    make_bundle "$REHEARSAL/a/$APP_NAME" "$VERSION_A"
    make_bundle "$WORK/ok/$APP_NAME" "$VERSION_B"
    remove_marked_dev_app

    mkdir -p "$WORK/adhoc" "$WORK/tampered"
    ditto "$WORK/ok/$APP_NAME" "$WORK/adhoc/$APP_NAME"
    codesign --force --deep --sign - "$WORK/adhoc/$APP_NAME"
    ditto "$WORK/ok/$APP_NAME" "$WORK/tampered/$APP_NAME"
    printf 'tampered' >>"$WORK/tampered/$APP_NAME/Contents/Resources/AppIcon.icns"
    # 고친 번들이 서명 검증을 통과하면 거부 사례가 아니다
    if codesign --verify --deep --strict "$WORK/tampered/$APP_NAME" 2>/dev/null; then
        echo "❌ 고친 번들이 서명 검증을 통과해 거부 사례로 쓸 수 없습니다." >&2
        exit 1
    fi

    make_case ok "$WORK/ok/$APP_NAME"
    make_case adhoc "$WORK/adhoc/$APP_NAME"
    make_case tampered "$WORK/tampered/$APP_NAME"
    install_a
    print_steps
}

reset() {
    require_rehearsal_stopped
    if [ ! -d "$REHEARSAL/a/$APP_NAME" ]; then
        echo "❌ 되돌릴 번들이 없습니다. ./scripts/update-rehearsal.sh prepare 를 먼저 실행하세요." >&2
        exit 1
    fi
    install_a
    echo "↩️  설치 자리를 $VERSION_A 로 되돌렸습니다: $REHEARSAL/install/$APP_NAME"
}

clean() {
    require_rehearsal_stopped
    local app
    for app in "$REHEARSAL/install/$APP_NAME" "$REHEARSAL/a/$APP_NAME"; do
        # 등록된 적이 없는 번들이면 실패하지만 지우는 데는 문제가 없다
        if [ -d "$app" ]; then
            "$LSREGISTER" -u "$app" >/dev/null 2>&1 || true
        fi
    done
    rm -rf "$REHEARSAL"
    echo "🧹 $REHEARSAL 을 지웠습니다."
}

case "${1:-}" in
    prepare)
        [ $# -le 2 ] || usage
        prepare "${2:-18765}"
        ;;
    reset | clean)
        [ $# -eq 1 ] || usage
        "$1"
        ;;
    *) usage ;;
esac
