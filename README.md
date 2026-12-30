# mCapture
개인용 macOS 스크린샷 캡처·주석 앱.

## 주요 기능

- ⌃⇧2로 마지막 영역 재캡처, 3·5·10초 지연 캡처, 수동 스크롤 캡처
- 화면 녹화(⌃⇧R 영역 녹화, ⌃⇧S 중지 및 저장): MP4·GIF. 녹화 영역 표시와 컨트롤 바, 프레임 속도·해상도·코덱 선택, 시스템 소리·마이크(기본 꺼짐), 클릭·키 입력 표시(기본 꺼짐), 완료 후 미리보기와 앞뒤 자르기
- 캡처 히스토리에서 최근 저장 이미지 100개를 파일명과 로컬 OCR로 검색하고 다시 열기·복사·핀·비교
- 이미지 이어붙이기, 좌우·슬라이더·픽셀 차이 비교, 편집 결과의 텍스트·QR 복사와 개인정보 후보 일괄 가리기
- 명령 팔레트(⌃⇧K), 선택형 클립보드 히스토리(⌃⇧V), 창 분할·최대화·다음 모니터 이동
- 파일 찾기에서 Quick Look(⌘Y), CPU·메모리 압력·네트워크 이상 알림(기본 꺼짐)
- 멈춘 화면 위에서 영역 선택 (확대경, 크기 표시, 다중 디스플레이), Tab으로 픽셀 색 복사
- 컬러 피커: 메뉴바·⌃⇧6으로 화면에서, 에디터 I 도구로 이미지에서 픽셀 색을 HEX(클릭)·RGB(⇧클릭)로 복사
- 픽셀 자(에디터 M 도구): 커서 아래 요소 간격 자동 표시, 드래그로 두 점 거리 측정
- 파일 찾기(⌃⇧F): Everything·Cling처럼 이름으로 즉시 검색. 퍼지·한글 초성·`ext:`·`folder:`·경로·`regex:`, ↩ 열기·⌘↩ Finder·⌘C 경로 복사. 자체 인덱스 + FSEvents
- 메뉴바 잠자기 방지 타이머와 무기한 모드 (`caffeinate -i`와 같음, 켜지면 아이콘이 초록색)
- 메뉴바 시스템 모니터: CPU 사용률·메모리 압력 두 줄 글자(임계값 넘으면 빨간색), 누르면 iStat식 상세(온도·기록·코어·프로세스·GPU 사용률·메모리·온도·로드 / 압력·내역·프로세스·스왑). 설정에서 표시·임계값
- 창 가운데로 이동(⌃⇧C): 앞 앱의 창을 마우스 커서가 있는 모니터 가운데로 옮김. 화면보다 크면 사용 영역에 맞게 줄임. 손쉬운 사용 권한 필요. 메뉴·URL·제스처로도 실행
- 외부 디스플레이 복구: TV·프로젝터가 정보를 못 읽혀 저해상도(640×480 등)로만 붙었을 때 메뉴바 › 외부 디스플레이 복구에서 골라 고해상도로 되돌림. 케이블을 다시 꽂으면 풀리므로 "연결할 때 자동으로 복구"를 켜 두면 꽂을 때마다 알아서 실행
- 창 캡처 (커서 아래 창 강조 → 클릭, 투명 배경, 그림자 선택)
- 텍스트·QR 인식 (한국어+영어, 결과를 클립보드로)
- 캡처 후 자동 복사·저장·에디터 열기
- 에디터: 크롭(핸들로 크기 조절), 사각형·타원·선·화살표·형광펜·텍스트·카운터 주석, 불투명 검정·픽셀화·블러 가리기, 실행 취소, 줌·이동
- ⌘V 이미지 붙여넣기, 범위를 끈 뒤 Delete로 범위 안 주석 한꺼번에 지우기
- 화면에 고정(핀, ⌘P), 툴바 손잡이로 다른 앱에 끌어놓기
- Finder에서 보기(⌘O): 지금 결과를 저장하고 그 파일이 선택된 Finder 창을 띄움 (에디터·핀)
- 이미지 열기(⇧⌘O, 파일 드롭, Finder에서 PNG "다음으로 열기"), 설정에서 단축키 녹화
- 자동 업데이트(0.6.14부터): 새 버전을 스스로 받아 서명을 확인한 뒤 바꿔 두고, 메뉴에서 다시 시작하면 적용. 설정에서 끌 수 있음
- 실행 중에 다시 실행하면 빈 캔버스: 이미지를 끌어다 놓거나 ⌘V로 붙여넣어 바로 편집

앱 아이콘은 `swift scripts/make-icon.swift`로 다시 만들 수 있다.

## 요구 사항
| 항목 | 버전 |
|---|---|
| macOS | 15 이상 |
| Swift | 6.0 이상 (Command Line Tools로 충분, Xcode 불필요) |
| Node.js | 서명 도구와 릴리스 스크립트의 `npm run` 명령, `npm run test:signing`·`npm run test:release` 실행용. 의존성이 없어 `npm install`은 필요 없음 (24.14.1에서 확인) |
| GitHub CLI (`gh`) | `npm run release:publish`로 게시할 때만 필요. `gh auth login`으로 로그인해 둔다 |

## 시작하기

```bash
npm run signing:import -- --bundle ~/.ssh/motolies-apps   # Mac마다 1회: 백업해 둔 서명 인증서 가져오기
./scripts/build-app.sh                                    # build/mCapture-dev.app 생성 (개발 빌드)
open build/mCapture-dev.app
```

첫 캡처 때 화면 기록 권한을 허용한다. 기본 단축키는 영역 ⌃⇧4, 재캡처 ⌃⇧2, 전체 화면 ⌃⇧1, 창 ⌃⇧3, 텍스트 인식 ⌃⇧5, 컬러 피커 ⌃⇧6, 파일 찾기 ⌃⇧F, 창 가운데로 이동 ⌃⇧C, 명령 팔레트 ⌃⇧K, 클립보드 히스토리 ⌃⇧V, 영역 녹화 ⌃⇧R, 녹화 중지 및 저장 ⌃⇧S(개발 빌드는 ⌃⌥⇧ + 같은 키). 파일 찾기 인덱스를 처음 만들 때 데스크탑·문서·다운로드 폴더 접근을 허용한다. 창 가운데로 이동은 처음 누를 때 손쉬운 사용 권한을 묻는다. 마이크 녹음을 켜면 처음 녹화할 때 마이크 권한을 묻는다.

### 개발 빌드와 사용 중인 앱

`build-app.sh`는 DMG로 설치해 쓰는 mCapture와 겹치지 않는 **mCapture Dev**를 만든다. 번들 ID(`com.motolies.mcapture.dev`), 설정, URL Scheme(`mcapture-dev://`), 단축키, 저장 폴더(`~/Pictures/mCapture-dev`), 프로세스 이름(`mCaptureDev`)이 모두 달라 두 앱을 함께 띄워 둘 수 있다. 개발 빌드만 끌 때는 `pkill -x mCaptureDev`를 쓴다. 화면 기록 권한은 mCapture Dev에도 한 번 따로 허용한다. 자세한 비교는 [개발 스펙의 개발 빌드 분리](claudedocs/mcapture-개발-스펙.md#개발-빌드-분리)에 있다.

## 테스트

```bash
./scripts/test.sh
```

Command Line Tools 환경에서 `swift test`를 바로 실행하면 Testing 매크로 플러그인 경로가 빠져 성공·실패가 번갈아 나온다. 스크립트가 경로를 보정한다.

### 제스처 진단 도구

```bash
swift run gesturelab          # 매직마우스 제스처 이벤트 출력 (--raw 기록, --replay 재생, --help)
```

비공개 MultitouchSupport로 매직마우스·내장 트랙패드·외장 Apple Magic Trackpad의 2·3·4손가락 탭·스와이프·클릭을 인식하는 코어(`Sources/MCaptureCore/Gesture`)를 실기기로 확인하는 터미널 도구다. 앱 번들에는 들어가지 않는다. 앱에서는 설정 › 제스처 탭에서 제스처 추가 → 직접 입력(또는 수동 선택) → 동작 선택 → 저장 순서로 설정한다([사용 설명서 9절](claudedocs/USAGE.md#9-제스처)). 설계는 [제스처 입력 설계](claudedocs/제스처-입력-설계.md).

## 배포

버전을 올려 빌드·검증하고 GitHub Releases에 올리는 일은 `scripts/release.mjs`가 맡는다. Apple Silicon Mac의 `master` 브랜치에서 순서대로 실행한다.

```bash
# 1. 구현을 커밋한 뒤 버전을 올린다 (Resources/Info.plist의 버전만 바뀐다)
npm run release:prepare 0.6.14
git diff                              # 버전만 바뀌었는지 확인
git add Resources/Info.plist
git commit --amend --no-edit          # 아직 push하지 않은 커밋에만. 이미 push했으면 버전만 올린 별도 커밋

# 2. 태그를 만들고 릴리스 폴더를 만든다 (여기까지는 원격을 바꾸지 않는다)
npm run release:tag                   # HEAD에 annotated tag 생성. push하지 않음
npm run release:check                 # 작업 트리·태그·서명 인증서 확인
npm run release:macos                 # 빌드 → 앱·DMG 검증 → release/<태그>/

# 3. 게시한다
npm run release:publish -- --dry-run  # 할 일만 확인 (아무것도 바꾸지 않음)
npm run release:publish
```

`release:publish`는 `master`와 태그 push, 초안 만들기, 파일 업로드, 올라간 파일 대조, 게시, 받는 쪽 다운로드 확인을 한 번에 한다. 중간에 실패하면 같은 명령을 다시 실행한다. 원격 상태를 읽어 끝난 일은 건너뛰고 이어진다. 원격이 로컬과 어긋나면 고치지 않고 멈춘다.

게시하면 설치된 앱(0.6.14 이상)이 스스로 받아 간다. 업데이트 과정은 게시하기 전에 `./scripts/update-rehearsal.sh prepare`로 로컬 서버에서 리허설할 수 있다([인앱 업데이트](claudedocs/mcapture-개발-스펙.md#인앱-업데이트)).

결과 폴더 `release/<태그>/`(git 제외)의 구성:

| 파일 | 내용 | 게시 |
|---|---|---|
| `mCapture-<버전>.dmg` | 앱, Applications 바로가기, [설치 안내](docs/설치-안내.md) | O |
| `mCapture.app.tar.gz` | 설치된 앱이 업데이트할 때 받는 묶음 | O |
| `latest.json` | 설치된 앱이 읽는 업데이트 안내 (버전·변경 내용·묶음의 주소와 해시) | O |
| `manifest.json` | 버전·커밋·서명 인증서 지문·실행 파일과 DMG·업데이트 묶음의 해시 | O |
| `SHA256SUMS` | 위 파일과 앱 실행 파일의 SHA-256 | O |
| `mCapture.app` | 검증한 앱의 사본 | X |
| `published.json` | 게시와 다운로드 확인까지 끝난 뒤 남기는 기록 | X |

`./scripts/make-dmg.sh`를 직접 실행하면 릴리스 검증을 거치지 않은 `build/mCapture-<버전>.dmg`만 나오고, 그 앱은 인앱 업데이트가 꺼져 있다. Apple 공증 없이 배포하므로 받는 사람은 설치 안내의 첫 실행 절차를 거친다.

배포를 시작한 뒤에는 서명 인증서를 바꾸지 않는다. 화면 기록 같은 권한은 인증서 지문에 묶여 있어서, 인증서가 바뀌면 받는 사람 모두 권한을 다시 허용해야 한다. 여러 앱이 함께 쓰는 통일 인증서 `motolies`로 서명하며, 지문은 `packaging/signing-identity.json`에 있다. 배포하는 컴퓨터는 모두 이 인증서를 가져와 쓰고, 이 저장소에서 새 인증서를 만들지 않는다.

```bash
npm run signing:status                                           # 인증서 상태 확인 (ready면 정상)
npm run signing:import -- --bundle ~/.ssh/motolies-apps          # 다른 컴퓨터에 백업 묶음 가져오기
npm run signing:export                                           # 인증서 + 개인 키를 새 백업 묶음으로 저장 (signing/, git 제외)
npm run signing:verify-backup -- --bundle ~/.ssh/motolies-apps   # 백업 묶음으로 복원·서명이 되는지 확인
```

백업 묶음에는 개인 키와 암호가 함께 들어 있다. 여러 앱이 함께 쓰는 인증서라 한 저장소의 폴더에 두지 않고 저장소 밖 `~/.ssh/motolies-apps/`에 보관한다. `signing:export`가 `signing/`에 만든 새 묶음도 그 위치로 옮긴다. 다른 Mac에 가져오기·권한 다시 허용·문제 해결은 [서명 인증서 관리](claudedocs/서명-인증서-관리.md)에 있다.

### 버전

- 버전은 `Resources/Info.plist`의 `CFBundleShortVersionString`에만 적고 `npm run release:prepare X.Y.Z`로 올린다.
- 버전 변경은 아직 push하지 않은 작업 커밋에 `git commit --amend`로 합친다. 합칠 커밋이 이미 push됐으면 버전만 올린 별도 커밋을 만든다.
- 태그는 버전과 같은 이름(`v` 없음, 예: `0.6.14`)의 annotated tag다. amend를 마친 최종 `master` 커밋에 `npm run release:tag`로 만든다.
- 게시한 버전 번호는 다시 만들지 않는다. 게시한 뒤 고칠 것이 있으면 다음 버전을 올린다.

## 문서
- [사용 설명서](claudedocs/USAGE.md) — 기능별 사용법과 단축키
- [개발 스펙](claudedocs/mcapture-개발-스펙.md)
- [서명 인증서 관리](claudedocs/서명-인증서-관리.md) — 통일 인증서·상태 확인·가져오기·백업·문제 해결
