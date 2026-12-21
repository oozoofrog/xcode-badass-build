# 이슈 #1의 워크스페이스 빌드 검증

[이슈 #1](https://github.com/oozoofrog/xcode-badass-build/issues/1)에 나온 다섯 조건을 [공개 예제 생성기](../Scripts/verify-mixed-workspace.py)에 넣었다. 같은 워크스페이스에서 [v0.1.0](https://github.com/oozoofrog/xcode-badass-build/releases/tag/v0.1.0)은 타깃과 SDK 조합 333개 중 59개를 계획했다. 수정 후 333개를 모두 계획하고 앱을 빌드했다. 제보자가 비공개 프로젝트에서 기록한 55/333과는 입력이 다르다.

## 무엇을 확인했나

| 조건 | 확인한 동작 |
| --- | --- |
| 중첩 빌드 설정 | 128개 타깃에서 `$(FEATURE_EXCLUDED_FILES_$(BUILD_FLAVOR))`를 해석했다. 별도 앱에서 설정을 바꾸며 계획, `otool -L`의 동적 링크, 서명한 앱 안의 파일을 대조했다. |
| 정적 프레임워크 | 271개 프레임워크 중 60개를 정적 아카이브로 만들었다. 앱에는 동적 프레임워크 211개만 넣었다. |
| 설치 전용 복사 | 72개 `Dependencies` 단계에 리소스 번들과 정적 프레임워크를 함께 넣었다. 일반 빌드에서는 모듈과 헤더를 준비하고, 설치 전용 단계에만 있는 정적 제품은 앱에 복사하지 않았다. |
| 매크로 호스트 | macOS 실행 파일 두 개와 이들이 사용하는 프레임워크 11개를 빌드했다. 같은 11개를 iOS 시뮬레이터용으로도 빌드하고, 앱의 실행 파일에서 두 매크로의 확장 결과를 확인했다. |
| XCFramework | Google의 서명된 정적 SDK를 연결했다. 별도로 검증한 SDK의 서명자와 파일 변경 검사는 아래에 정리했다. |

138개 프로젝트의 타깃 322개를 iOS 시뮬레이터 319개, Watch 시뮬레이터 1개, macOS 13개 조합으로 빌드했다. 리소스 번들 38개를 제외한 295개 조합에 컴파일 기록이 있다. SwiftLint를 포함한 스크립트 137개는 입력과 출력을 선언했고 첫 빌드에서 모두 실행됐다.

| 같은 폴더에서 실행한 순서 | 컴파일 | 링크만 실행 | 코드 재사용 | XBB 기록 시간 |
| --- | ---: | ---: | ---: | ---: |
| 클린 빌드 | 295 | 0 | 0 | 8.73초 |
| 무변경 | 0 | 0 | 295 | 0.65초 |
| 정적 프레임워크 구현 수정 | 1 | 54 | 240 | 2.51초 |
| 원복 | 1 | 54 | 240 | 2.49초 |

`Kit115`의 문자열을 같은 길이로 바꾸고 파일의 수정 시각을 되돌렸다. 이를 사용하는 동적 프레임워크 53개와 앱을 다시 링크했다. 53개 실행 이미지에서 이전 값이 사라지고 새 값이 들어갔는지 확인했다. 매 단계에서 `codesign --verify --deep --strict`를 실행했다. 링크 입력 기록을 읽지 못하면 XBB는 간접 프레임워크까지 포함한 전체 링크 입력을 비교한다.

Apple M4 Pro, macOS 27.3, Xcode 27.3 (27C47), Swift 6.4.4, SwiftLint 0.65.1에서 릴리스 실행 파일을 사용했다. 표는 기능 검증 중 한 번 기록한 `wallMs`를 초 단위로 반올림한 값이다. 다른 작업의 부하를 통제하지 않았고 `xcodebuild`와의 속도 비교나 상용 앱의 예상 시간으로 사용할 수 없다.

## 같은 검사를 실행하려면

저장소 루트에서 새 출력 폴더를 지정한다. 기본 검사는 외부 SDK와 SwiftLint 없이 실행된다.

```bash
swift build -c release
xbb="$PWD/.build/release/xbb"
run=$(mktemp -d)
python3 -B Scripts/verify-mixed-workspace.py --xbb "$xbb" --output "$run/mixed"
"$xbb" review --report "$run/mixed/plan"
"$xbb" review --report "$run/mixed/clean.json" --compare "$run/mixed/edit.json"
```

표의 서명과 스크립트 조건을 포함하려면 [Google 패키지 매니페스트](https://github.com/googleads/swift-package-manager-google-user-messaging-platform/blob/13b248eaa73b7826f0efb1bcf455e251d65ecb1b/Package.swift)에 있는 User Messaging Platform 3.1.0 바이너리를 사용한다. 아래 명령은 압축 파일의 해시를 먼저 검사한다.

```bash
(
  set -eu
  curl -fLSs https://dl.google.com/googleadmobadssdk/90fe6bf3b0f4ce0d/googleusermessagingplatformios-spm-3.1.0.zip -o "$run/ump.zip"
  (cd "$run" && echo '90fe6bf3b0f4ce0d0199628c0871de58b6f673375148b98d52348aecc86db231  ump.zip' | shasum -a 256 -c -)
  ditto -x -k "$run/ump.zip" "$run/ump"
  python3 -B Scripts/verify-mixed-workspace.py --xbb "$xbb" --output "$run/signed" \
    --swiftlint --signed-xcframework "$run/ump/UserMessagingPlatform.xcframework" \
    --expected-signature 'AppleDeveloperProgram:EQHXZ8M8AV:Google LLC'
)
```

이전에 사용한 XBB 실행 파일의 경로를 `old_xbb`에 지정하면 같은 입력에서 사전 검사 결과를 비교할 수 있다. 이전 버전은 계획을 완성하지 못해 종료 코드 1을 반환한다.

```bash
args=(--workspace "$run/signed/Generated.xcworkspace" --target Client \
      --configuration 'Sandbox(Team)' --sdk iphonesimulator)
"$old_xbb" inspect "${args[@]}" --preflight --to "$run/before" || test -s "$run/before/report.json"
"$xbb" review --report "$run/before" --compare "$run/signed/plan"
```

## 실제 SwiftSyntax로 매크로 빌드하기

별도 검사에서 Tuist 4.184.1과 [SwiftSyntax 604.0.0](https://github.com/swiftlang/swift-syntax/tree/050f1a346fbbac0ca2cfb15a95274f7bd1cf0ccf)을 사용했다. 생성기가 `swift package dump-package`로 로컬 매니페스트를 읽고 필요한 Swift 모듈 19개와 C 지원 라이브러리를 Tuist 타깃으로 만든다. 신뢰하는 체크아웃만 사용한다.

```bash
git clone --depth 1 --branch 604.0.0 https://github.com/swiftlang/swift-syntax.git "$run/swift-syntax"
python3 -B Scripts/verify-macros.py --tuist "$(command -v tuist)" --xbb "$xbb" \
  --helper staticFramework --swift-syntax "$run/swift-syntax" --output "$run/macros"
```

예제 타깃 4개를 포함해 24개를 빌드했다. 무변경 재빌드에서는 24개를 모두 재사용했다. 보조 모듈 변경 시 SwiftSyntax 의존성 20개를 재사용하고 매크로 실행 파일만 다시 링크했다. 앱과 API 프레임워크를 다시 컴파일한 뒤 두 이미지에서 바뀐 매크로 확장 결과를 확인했다. 플러그인 컴파일과 확장을 각각 실패시켜 이전에 서명한 앱이 보존되는지도 확인했다.

## 서명과 잘못된 입력

`expectedSignature`가 있으면 [XCFramework 검사 코드](../Sources/XBB/XCFramework.swift)가 슬라이스 선택 전에 전체 컨테이너를 검증한다. `AppleDeveloperProgram`은 Apple 서명 요건과 팀 ID를, `SelfSigned`는 인증서의 SHA-256 지문을 확인한다. 이 필드가 없으면 특정 서명자와의 일치 여부를 검사하지 않는다. 심볼릭 링크를 포함하는 버전형 프레임워크는 빌드할 수 있어도 `tune`의 격리 복사에서 거부될 수 있다.

- Google SDK의 팀 ID를 잘못 지정하거나, 선택하지 않은 기기용 바이너리·개인정보 매니페스트·헤더를 각각 변경했다. 사전 검사와 실제 빌드가 모두 거부했고 원본을 복원하자 코드를 재사용했다.
- [Tuist의 macOS 예제](https://github.com/tuist/tuist/tree/ac4dd84420e0f6fb58d4d88cbba8cb84611c0800/examples/xcode/generated_app_with_signed_xcframework_dependencies/App/XCFrameworks) 두 개에서 개발자 서명과 자체 서명을 확인했다. 서명 방식이나 식별자가 다르거나 Swift 인터페이스가 바뀌면 실패했다.
- 초기 조사에서 사용한 오류 재현 입력은 별도로 유지했다. 수정 후에도 macOS에서 iOS 전용 SDK 경로를 쓰는 11개, 서명이 일치하지 않는 1개, 정적 프레임워크를 일반 임베드하는 1개를 거부했다. 317개를 계획했고 3개가 의존성 오류로 보류됐다.
