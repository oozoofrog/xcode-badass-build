# XBB로 Swift 앱 빌드하기

XBB는 Swift 6으로 작성한 macOS 명령줄 빌드 도구다. Xcode의 프로젝트 파일을 직접 읽고 Swift 컴파일, 링크, 리소스 처리, 앱 조립과 서명을 실행한다. `xbb build`와 `xbb rebuild`는 `xcodebuild`를 호출하지 않는다. 비교 실험과 Pocket Casts 메인 앱의 최초 준비 스크립트에서 `xcodebuild`를 사용한다. 컴파일러와 SDK, 리소스 도구는 설치된 Xcode에서 가져온다.

공개 벤치마크는 **Pocket Casts → WooCommerce → Telegram iOS** 순으로 진행한다. [공개 앱별 기준 커밋과 빌드 대상](Benchmarks/PublicApps.md)에 비교 방법과 현재 지원 범위를 정리했다.

러너스 하트의 arm64 Debug 시뮬레이터 빌드에서는 iPhone 앱 안에 Watch 앱과 iPhone 위젯을 넣고 Watch 앱 안에 Watch 위젯을 넣는다. [여섯 쌍씩 측정한 결과](Benchmarks/README.md) 클린 빌드는 17.57초에서 11.33초로, Swift 파일 한 개의 변경·원복은 5.55초에서 1.67초로 줄었다. 무변경 재빌드는 따로 측정했다.

[macOS Debug 비교 절차](Benchmarks/Native.md)는 같은 프로젝트를 XBB와 xcodebuild로 빌드해 경과 시간, CPU 시간, 메모리를 기록한다. 편집, 무변경, 원복을 나눠 측정하고 매번 앱을 실행해 결과를 검사한다.

## JSON으로 Xcode 프로젝트 만들기

`xbb project init`은 Xcode가 직접 읽는 `Example.xcodeproj/project.xcproj`를 만든다. 아래 명령은 iOS 시뮬레이터용 앱을 만들고, JSON으로 내보낸 뒤 버전 번호를 바꾼다.

```bash
xbb project init Example.xcodeproj --sdk iphonesimulator --bundle-id org.example.Example
xbb project export Example.xcodeproj --to Example.json
jq '.targets[0]["build-settings"].MARKETING_VERSION = "1.1"' Example.json | \
  xbb project apply Example.xcodeproj --from -
xbb inspect --project Example.xcodeproj --target Example --sdk iphonesimulator --preflight
xbb build --project Example.xcodeproj --target Example --sdk iphonesimulator
```

- 기본 SDK는 `macosx`다. 시뮬레이터는 `iphonesimulator`, `watchsimulator`, `appletvsimulator`, `xrsimulator` 중 하나를 지정한다.
- 기본 타깃 이름은 프로젝트 이름이다. `--target`으로 바꿀 수 있다. 같은 이름의 소스 폴더가 없으면 SwiftUI 앱을 만든다. 기존 소스를 쓰려면 프로젝트 옆 폴더를 `--sources Sources`처럼 지정한다.
- 이미 작성한 프로젝트 문서로 시작하려면 `xbb project init Example.xcodeproj --from Example.json`을 실행한다. 소스 경로는 새 프로젝트 위치를 기준으로 정한다. 이 명령은 소스 파일을 만들지 않는다.
- `export`는 주석과 서식을 제외한 JSON을 출력한다. `--to`는 새 파일만 만든다. `apply`는 문서 전체를 교체한다. XBB와 Xcode의 `xcodeproj target list`가 임시 프로젝트를 읽을 수 있어야 교체한다. 실제 빌드 가능 여부는 `--preflight`와 빌드로 확인한다.
- `project.pbxproj`를 사용하는 기존 프로젝트는 그대로 빌드할 수 있다. `project` 명령은 이 파일을 변환하거나 덮어쓰지 않는다.

## 빌드 잠금과 종료 코드

`xbb build`는 빌드할 프로젝트의 전용 잠금이나 이 Mac의 공용 잠금을 잡는다. 상위 `eyebuild lock`이나 `xbb lock`이 같은 잠금을 잡고 있으면 재사용한다. `xbb host lock status`로 상태를 확인한다. Apple 도구가 필요한 경우 `xbb xcodebuild <목적> -- …`와 `xbb swift <목적> -- …`가 각각 `xcodebuild`와 SwiftPM을 실행한다.

`xbb --version`은 소스 커밋을 출력한다. `Scripts/build-tool.sh --committed`로 빌드하면 현재 HEAD의 커밋이 들어간다. 작업 폴더에서 직접 빌드한 바이너리는 `commit=development`로 표시한다.

기존 `eyebuild`와 동작을 비교하는 테스트에서는 `XBB_TEST_EYEBUILD`에 원본 실행 파일의 절대 경로를 지정할 수 있다. 원본이 없거나 경로가 XBB를 가리키면 원본 비교 테스트만 건너뛴다.

자동화에서는 `xbb inspect --preflight`와 `xbb build`에 `--diagnostics`를 추가한다. 표준 출력 형식은 유지된다. 표준 오류의 마지막 줄에 `engine=xbb commit=… result=built reason=none` 형식으로 결과가 나온다. 옵션을 생략하면 기존처럼 성공 시 0, 실패 시 1을 반환한다.

| 종료 코드 | 의미 | 처리 |
| --- | --- | --- |
| 0 | 계획 가능 또는 빌드 성공 | 다음 단계로 진행한다. |
| 64 | `reason=destination` | 선택한 타깃의 지원 플랫폼을 확인하고 `--sdk`를 바꾼다. |
| 64 | 옵션, 타깃 또는 구성 오류 | 호출 인자를 확인한다. |
| 65 | 프로젝트, 컴파일 또는 스크립트 오류 | 진단과 원본 로그를 확인한다. |
| 69 | `reason=package-consent` | 매니페스트를 검토하고 신뢰할 수 있을 때만 `--evaluate-packages`로 다시 확인한다. |
| 69 | `reason=script-consent` | 먼저 `--preflight`로 지원 여부를 확인한다. 표시된 스크립트와 호출하는 파일을 검토하고 신뢰할 때만 빌드에 `--allow-scripts`를 붙인다. |
| 69 | `reason=package-resolution` | `Package.resolved`가 없거나 필요한 항목이 빠졌거나 버전 조건이 맞지 않는다. 신뢰한 프로젝트에서 패키지 버전을 다시 결정하고 변경 내역을 검토한 뒤 사전 검사를 반복한다. |
| 69 | XBB 미지원 | 같은 구성으로 Apple 도구를 사용한다. |
| 70 | 내부 오류 또는 분류하지 못한 도구 실패 | 명령, 버전, 로그를 보존하고 Apple 도구로 비교한다. |

스크립트 실행 동의 요청은 그 스크립트를 XBB가 지원한다는 보장이 아니다. 패키지 저장소 주소가 다르거나 잠금 파일을 읽을 수 없으면 먼저 원인을 확인한다. `script-consent`와 `package-resolution`은 표준 오류의 마지막 줄에서 확인한다. 이전 버전과 호환되도록 표준 출력의 JSON과 `--to`로 저장한 보고서에서는 두 값을 생략한다.

## 빌드 전에 프로젝트 구조 확인하기

`xbb inspect --inventory --project App.xcodeproj --target App`은 프로젝트에 선언한 의존성과 빌드 단계를 JSON으로 출력한다. `project.pbxproj`와 `project.xcproj`를 모두 읽는다. `--target`을 생략하면 전체 타깃을 표시한다. 이 명령은 패키지 매니페스트나 빌드 스크립트를 실행하지 않는다. [WooCommerce 검토와 재현 절차](Benchmarks/WooCommerce.md)에 실제 프로젝트의 예가 있다.

Swift 패키지가 필요하면 기본 `--preflight`는 해당 타깃의 `packages` 단계에서 멈춘다. **`Package.swift`는 실행 가능한 코드다.** 프로젝트와 참조한 패키지를 신뢰할 때만 다음 명령을 실행한다.

```bash
app=(--project App.xcodeproj --target App --sdk iphonesimulator)
xbb inspect "${app[@]}" --preflight --evaluate-packages
xbb inspect "${app[@]}"
xbb build "${app[@]}"
```

첫 명령은 패키지 제품과 의존성을 확인한다. 두 번째 명령은 빌드 순서와 타깃별 입력 수를 출력한다. 마지막 명령은 앱을 빌드한다. 세 명령 모두 매니페스트를 평가할 수 있다. 프로젝트의 셸 스크립트 실행 권한은 빌드할 때 `--allow-scripts`로 별도 지정한다.

빌드 후 같은 폴더에서 `--preflight --evaluate-packages`를 실행하면 저장한 매니페스트를 읽을 수 있다. 빌드에 `--build-dir`를 썼다면 검사에도 같은 경로를 지정한다. XBB는 도구와 매니페스트 경로, 파일 이름, 내용을 대조한다. 원격 패키지는 `Package.resolved`의 조건과 커밋, 체크아웃의 변경 여부도 확인한다.

이미 빌드 중이거나 입력이 달라졌으면 임시 폴더에서 평가한다. 검사가 이전 빌드의 패키지를 읽는 동안 같은 폴더에 새 빌드를 시작하면 검사가 끝날 때까지 기다린다. 이때 정리 명령은 해당 폴더를 남겨 둔다.

`project.xcproj`에서 패키지 이름을 생략하면 XBB는 프로젝트가 선언한 로컬 패키지와 원격 패키지 중 한 곳에서만 해당 제품을 찾을 수 있어야 한다. 같은 제품을 제공하는 패키지가 둘 이상이면 `package-product-members`에 `package`를 명시한다. 같은 이름의 로컬 패키지와 원격 패키지를 함께 선언하면 Xcode와 XBB 모두 제품을 구분하지 못할 수 있다. XBB는 선택한 제품에서 도달하는 Swift 라이브러리를 정적으로 링크한다. 다른 패키지를 참조하는 경우에도 SDK와 구성에 맞는 의존성만 따라간다.

앱과 앱이 링크하는 프레임워크가 같은 패키지를 쓰면 XBB는 프레임워크에만 패키지를 넣는다. 앱은 그 안의 코드를 쓴다. 한 프로세스에 같은 타입이 두 벌 생기지 않게 하기 위해서다. 앱이 링크하는 두 프레임워크가 같은 패키지를 각각 담는 구성처럼 한 벌로 합칠 수 없으면 빌드하지 않고 멈춘다.

원격 패키지는 Xcode가 확정한 `Package.resolved`의 커밋으로 빌드한다. XBB는 버전을 선택하거나 파일을 수정하지 않는다. SwiftPM의 공용 캐시(`~/Library/Caches/org.swift.swiftpm`)에서 커밋을 먼저 찾고, 없으면 파일에 적힌 주소에서 받는다. 받은 소스는 빌드 폴더 안에 둔다.

- 워크스페이스로 빌드하면 워크스페이스의 버전 파일이 우선한다. 프로젝트로 빌드하면 프로젝트 안의 `project.xcworkspace`에서 찾는다.
- Xcode가 앱을 포함한 패키지 루트에만 버전 파일을 두는 경우가 있다. `project.xcproj`가 로컬 제품만 참조하고 앱을 포함한 패키지 경로가 하나로 정해지면, 해당 패키지가 직접 선언한 원격 의존성의 주소와 버전을 확인한 뒤 그 파일을 쓴다. 서로 다른 파일의 버전은 합치지 않는다.
- 버전 파일이 없거나 요구 조건과 다르면 Xcode에서 의존성을 다시 확인한다. 예를 들어 `xbb xcodebuild resolve -- -project App.xcodeproj -scheme App -resolvePackageDependencies`를 실행한 뒤 같은 사전 검사를 반복한다. 이때 Xcode가 버전 파일을 쓸 수 있다.

`project.xcproj`에서 `SwiftLintBuildToolPlugin`을 사용하면 XBB가 코드 캐시를 재사용하더라도 린트를 실행한다. [SwiftLintPlugins](https://github.com/SimplyDanny/SwiftLintPlugins)의 0.65.1 커밋과 SwiftPM 캐시에 있는 배포 파일, 실행 파일의 SHA-256을 검사한다. 사전 검사에서는 린트를 실행하지 않는다. 실행 파일이 없거나 다른 버전이면 Xcode로 빌드한다. 패키지 매니페스트와 린트 설정을 검토한 뒤 빌드에 `--allow-scripts`를 지정한다. 이 권한은 같은 프로젝트의 다른 지원 스크립트에도 적용된다.

Debug 빌드에서는 `include/` 바로 아래에 공개 헤더를 둔 독립 C·Objective-C 패키지 타깃도 정적 라이브러리로 링크한다. 직접 작성한 모듈 맵, Swift와 C가 섞인 타깃, 별도 소스 목록이나 리소스가 있는 C 타깃은 지원하지 않는다.

XBB는 `.process`와 `.copy`로 지정한 리소스를 모듈별 번들에 넣는다. 에셋 카탈로그, 지역화 폴더, Core Data 모델은 별도 선언 없이도 인식한다. 앱과 확장이 같은 모듈을 링크하면 양쪽에서 `Bundle.module`로 읽을 수 있다. macOS 앱에 포함한 실행 도구는 앱의 `Contents/Resources`에서 패키지 번들을 읽는다. 독립 실행 파일만 만드는 PBX 호스트 도구는 패키지 리소스를 지원하지 않는다.

## Tuist 워크스페이스

생성된 `.xcworkspace`에서 시작한다. 아래 명령은 지정한 타깃부터 다른 프로젝트의 명시적 의존성과 제품 링크, 리소스, 복사 단계를 따라간다. `--summary-only`를 빼면 각 타깃의 파일 경로와 진단, 독립적으로 빌드해 볼 수 있는 Swift 프레임워크 후보가 나온다.

```bash
xbb inspect --workspace Example.xcworkspace --target Client \
  --configuration 'Sandbox(Team)' --sdk iphonesimulator --summary-only
```

`--preflight`를 주면 빌드에 쓰는 SDK별 계획을 확인한다. 첫 오류 뒤에도 독립적인 의존성을 계속 검사한다. 아래 예제는 이름과 경로를 뺀 계획과 검토 문서를 새 폴더에 저장한다. 타깃 선택이나 워크스페이스 읽기에 실패해도 이 폴더로 원인을 검토할 수 있다. 계획을 확인한 다음 실제 빌드 시간을 기록한다.

```bash
app=(--workspace Example.xcworkspace --target Client --configuration 'Sandbox(Team)' --sdk iphonesimulator)
run=$(mktemp -d)
xbb inspect "${app[@]}" --preflight --to "$run/plan"
xbb review --report "$run/plan"
xbb build "${app[@]}" --build-dir "$run/products" --report "$run/build.json"
xbb review --report "$run/build.json"
```

셸 단계는 내용을 검토하고 신뢰할 수 있을 때만 `build`에 `--allow-scripts`를 추가해 실행한다. 이 권한으로 실행하는 스크립트는 빌드 폴더 밖의 파일에도 접근할 수 있다.

`project.pbxproj`의 조건부 설정은 `xbb build "${app[@]}" BUILD_FLAVOR=ON`처럼 전달한다. `inspect --preflight`에도 같은 값을 주면 제외한 제품이 빌드 계획에서 빠졌는지 확인할 수 있다. [설정에 따른 빌드와 튜닝](TUNING.md#빌드-설정을-지정할-때)에 예가 있다.

`project.pbxproj` 워크스페이스에서 Swift와 Clang, 정적 라이브러리, 정적·동적 프레임워크, 리소스 번들, XCFramework, 호스트 매크로, iOS 확장과 Watch 앱을 함께 처리한다. [구체적인 지원 조건과 검증 방법](Benchmarks/Tuist.md), [전체 워크스페이스 튜닝](TUNING.md#전체-워크스페이스에서-병렬-작업-수-고르기)을 참고한다.

[이슈 #1 재현 예제](Benchmarks/Issue-1.md)에서는 정적 프레임워크 60개, 호스트 매크로 두 개와 서명된 외부 SDK를 함께 빌드했다. 322개 타깃 중 11개는 iOS 시뮬레이터와 macOS 양쪽에서 사용해 타깃과 SDK 조합이 총 333개다.

[138개 프로젝트와 322개 타깃을 생성한 예제](Benchmarks/Scale.md)에서는 클린 빌드가 27.83초에서 8.27초로, 앱 파일 변경은 7.43초에서 1.97초로 줄었다. 작은 소스 파일로 의존성과 패키징 비용을 측정한 결과다.

## Pocket Casts 빌드

iOS 시뮬레이터용 `PodcastsIntents` 확장은 `xbb build`로 직접 빌드한다. 메인 앱의 `xbb rebuild`는 고정된 커밋과 준비된 Xcode 결과를 사용해 메인 타깃 전용 Swift 소스의 변경을 컴파일한다. [준비 절차와 측정 범위](Benchmarks/PublicApps.md)를 먼저 확인한다.

## 정적 라이브러리와 프레임워크를 수정할 때

같은 빌드 폴더를 사용하면 `xbb build`가 Swift 모듈, Clang 헤더와 모듈 맵, 정적 아카이브를 따로 비교한다. 컴파일 입력이 그대로이고 링크 입력만 바뀌면 `[relink]`가 표시된다. 앱의 오브젝트를 재사용하고 실행 파일을 다시 링크한 뒤 앱을 조립하고 서명한다. 별도 설정은 필요 없다.

Swift 모듈을 사용하는 앱과 확장, 동적 프레임워크에서 동작한다. Clang이 브리징 헤더의 의존성을 확인할 수 있으면 C나 Objective-C 구현만 바뀔 때도 기존 Swift 오브젝트를 재사용한다. 직간접 의존 모듈이나 헤더가 바뀌거나 오브젝트가 손상되면 호출부를 다시 컴파일한다. 추적할 수 없는 외부 입력이 있으면 기존 빌드 경로를 사용한다. [WeatherDesk 실험](Benchmarks/Relink.md)과 [혼합 언어 및 XCFramework 통합 검사](Benchmarks/Scale.md#매크로와-바이너리를-함께-검증하기)에서 재현 방법을 확인할 수 있다.

외부 Swift 정적 라이브러리를 쓰는 Debug 앱은 조건이 맞으면 변경 없는 빌드에서 실행 파일 전체를 재사용한다. `SWIFT_INCLUDE_PATHS`와 `LIBRARY_SEARCH_PATHS`가 로컬 APFS의 같은 폴더 하나를 가리켜야 한다. 이 폴더에는 일반 정적 아카이브 하나와 바이너리 Swift 모듈만 있어야 한다. XBB는 컴파일러와 링커의 의존성 기록을 모두 확인한다.

검색 경로를 추가하는 환경 변수(`CPATH`, `C_INCLUDE_PATH`, `CPLUS_INCLUDE_PATH`, `OBJC_INCLUDE_PATH`, `LIBRARY_PATH`)가 설정되면 이 최적화를 적용하지 않는다. 예를 들어 `xcrun`은 실행 환경에 검색 경로를 추가할 수 있다.

입력을 수정하면 앱을 다시 컴파일한다. 모듈 폴더의 내용이나 파일 메타데이터가 빌드 도중 바뀌면 빌드가 중단된다. 라이브러리를 생성하는 작업이 끝난 뒤 같은 명령을 다시 실행한다. 프로젝트 밖의 라이브러리는 격리된 사본에서 튜닝할 수 없다.

iOS 시뮬레이터용 Swift 앱의 Debug 빌드에서 `OTHER_LDFLAGS`가 `-lc++` 하나라면 SDK의 C++ 런타임을 사용했는지 확인한다. 링커 기록에 SDK의 `libc++.tbd`가 있고 링커가 먼저 검색한 경로에 새 라이브러리가 없을 때만 이전 빌드를 재사용할 수 있다. 별도 라이브러리 검색 경로가 있으면 다시 빌드한다.

iOS 시뮬레이터용 Swift 앱과 앱 확장의 Debug 빌드에서 `OTHER_LDFLAGS`에 `-framework 이름` 한 쌍만 지정한 경우도 확인한다. 모듈 전체를 한 번에 컴파일했고 입력과 출력이 그대로라면 링커 기록에서 해당 프레임워크의 SDK 스텁(`.tbd`)과 앞선 검색 경로를 확인해 실행 파일을 재사용한다. 별도 검색 경로가 있거나 링커 기록을 확인할 수 없으면 다시 컴파일한다.

## 프로젝트별 자동 최적화

[외부 프로젝트 사용법과 에이전트 검토 절차](TUNING.md)에 설치, 측정 조건, 프로필 선택 기준과 결과 공유 방법을 정리했다. `xbb inspect`로 타깃을 확인하고 `xbb tune`으로 후보를 비교한다. 이후 `xbb build`가 검증된 프로필을 자동 적용한다. `xbb export`로 내보낸 자료는 앱 소스 없이 `xbb review`에서 다시 검토할 수 있다. 검토 후 `--candidates T3:batch-6`처럼 특정 타깃만 바꾸는 후보를 지정해 다시 측정할 수 있다.

## 예제 앱 빌드

macOS에서 Xcode를 설치하고 저장소 루트에서 실행한다.

```bash
swift build -c release
.build/release/xbb build --project Fixtures/Pocket/Pocket.xcodeproj \
  --sdk iphonesimulator --build-dir "$HOME/Builds/Pocket"
```

## 러너스 하트 빌드

러너스 하트 앱 소스는 공개 저장소에 포함하지 않았다. 아래 스크립트는 앱 저장소와 `eyebuild`, 앱이 지정한 SwiftLint가 있는 환경에서 사용한다. 앱의 작업 트리가 깨끗한지 확인한 다음 실행한다.

```bash
Scripts/build-tool.sh
Scripts/build-runners-heart.sh "$HOME/develop/apps/RunnersHeart"
```

두 번째 명령은 앱의 Git 커밋을 출력하고 서명과 커밋 정보를 검사한다. 결과는 앱 저장소에서 `eyebuild dir xbb-runners-heart`로 확인한 폴더의 `Products/RunnersHeart.app`에 있다. 같은 경로로 다시 빌드하면 증분 상태를 사용한다. 완전히 새로운 빌드는 사용한 적 없는 용도 이름으로 시작한다.

```bash
XBB_USAGE="xbb-clean-$(date +%s)" Scripts/build-runners-heart.sh
```

다른 환경에서는 `swift build -c release`로 도구를 생성할 수 있다. 직접 실행할 때도 출력은 저장소 밖에 둔다. `--verbose`로 컴파일러와 각 도구에 전달한 인수, 소요 시간, 재사용한 타깃을 확인할 수 있다.

```bash
.build/release/xbb build \
  --project "$HOME/develop/apps/RunnersHeart/RunnersHeart.xcodeproj" \
  --target RunnersHeart --configuration Debug --sdk iphonesimulator \
  --build-dir "$HOME/Builds/RunnersHeart/Debug" --verbose
```

## 빌드 순서를 정하는 방법

- [ModernProject.swift](Sources/XBB/ModernProject.swift)가 Xcode 27의 `project.xcproj`를 읽는다. 타깃별 파일 소속과 예외, SDK, 구성별 설정, 위젯과 Watch 앱의 포함 관계를 해석한다.
- [ModernBuild.swift](Sources/XBB/ModernBuild.swift)가 네 타깃의 컴파일과 리소스 작업을 겹쳐 실행한다. 94개 클립은 한 번 압축해 양쪽 앱에 복사한다. 위젯 서명이 끝나면 해당 앱에 넣는다. SwiftLint와 두 앱의 빌드 출처 기록은 매번 실행한다.
- [Compiler.swift](Sources/XBB/Compiler.swift)가 기본 설정에서 두 앱에 타깃당 최대 다섯 개의 Swift 배치를 사용한다. [BatchLayout.swift](Sources/XBB/BatchLayout.swift)는 파일 크기 합계가 가장 큰 배치의 부하를 줄일 수 있는 배치를 찾는다. 첫 컴파일에서 고른 배치 설정은 같은 증분 그래프에서 유지한다. 작은 위젯은 모듈 전체를 한 번에 컴파일한다. `--mode incremental`, `--mode balanced`와 `--mode whole`로 전략을 지정할 수 있다.
- [AppModuleJob.swift](Sources/XBB/AppModuleJob.swift)는 자동 모드에서 단독 Swift 앱의 파일별 모듈과 문서를 비교한다. 증분 컴파일을 쓰는 65개 파일 이상의 `-Onone` 앱이 대상이다. 선언과 문서가 같고 [소스 위치 정보](Sources/XBB/SwiftSourceInfo.swift)를 검증할 수 있을 때만 기존 디버그 모듈을 유지한다. 그 외에는 전체 모듈을 다시 만든다. `--mode incremental`로 Swift 드라이버의 기본 모듈 생성을 선택할 수 있다.
- [IntentMetadata.swift](Sources/XBB/IntentMetadata.swift)가 시뮬레이터 권한을 실행 파일에 넣고 App Intents를 처리한다. 실행 파일 변경 후 메타데이터를 다시 추출한다. 추출 결과와 리소스, plist, 하위 번들의 동작 목록이 모두 같고 저장한 제품이 온전하면 언어 모델을 재사용한다.
- [Cache.swift](Sources/XBB/Cache.swift)가 입력과 출력 내용, 컴파일러와 SDK 식별 정보로 재사용 여부를 판단한다. 컴파일 도중 실패했거나 출력이 손상됐으면 영향을 받는 타깃을 다시 만든다. 같은 출력 폴더는 잠금으로 보호하고 모든 작업이 성공한 뒤 앱을 교체한다.

## 지원 범위

`project.xcproj`에서 구성 이름과 `{name, file}` 형식을 모두 읽는다. 설정은 프로젝트의 xcconfig, 프로젝트 내부 설정, 타깃의 xcconfig, 타깃 내부 설정 순서로 적용한다. 구성과 SDK 조건을 함께 쓸 때는 `[config=Debug*][sdk=iphonesimulator*]`처럼 조건마다 대괄호를 쓴다.

복사 단계는 대상 폴더와 제품 종류를 확인한다. `project.xcproj`의 macOS 앱에는 실행 도구와 동적 프레임워크를 넣을 수 있다. 확장과 Watch 앱을 복사할 때는 각 제품의 서명과 권한을 유지한다. XBB가 지원하지 않는 스크립트 단계가 있으면 오류를 보고한다.

프로젝트가 참조하는 Swift 파일과 에셋 카탈로그 안의 파일은 같은 체크아웃 안에서 상대 심볼릭 링크를 쓸 수 있다. XBB는 링크 경로와 최종 파일 내용을 모두 확인한다. 링크 경로가 디렉터리 링크를 거치거나 체크아웃을 벗어나면 중단한다. 일반 파일의 상위 경로에는 기존 프로젝트 경로 해석 규칙이 적용된다. SwiftLint가 프로젝트 바깥의 소스를 검사해야 하면 Apple 도구를 사용한다.

`project.xcproj`의 앱은 맨 앞에 리소스를 만드는 `/bin/sh` 스크립트 하나를 둘 수 있다. 리소스 단계가 있고 스크립트 샌드박스가 꺼진 프로젝트에서만 지원한다. 스크립트와 호출하는 파일을 검토한 뒤 `--allow-scripts`로 실행한다.

- `input-paths`에 `$(SRCROOT)` 아래의 입력 파일을 모두 선언한다. 스크립트가 호출하는 파일도 입력에 포함한다.
- `output-paths`에는 `$(DERIVED_FILE_DIR)` 바로 아래의 중간 산출물과 `$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)` 바로 아래의 앱 리소스를 선언한다. 앱 리소스로는 `.mlmodelc` 폴더와 `.json`, `.txt`, `.dat`, `.bin` 파일을 지원한다. 선언한 산출물이 없거나 선언하지 않은 앱 리소스가 생기면 빌드가 실패한다.

단일 앱 타깃을 `project.xcproj`로 구성해 iOS 시뮬레이터용 Debug 빌드를 만들 때 Swift 패키지의 일반 라이브러리 타깃이 정적 XCFramework를 참조할 수 있다. 로컬 패키지 내부의 XCFramework 또는 SwiftPM 캐시에 있고 매니페스트의 체크섬과 일치하는 ZIP을 사용한다. 시뮬레이터용 프레임워크에 `Info.plist`와 `PrivacyInfo.xcprivacy`가 있어야 한다. XBB는 정적 코드를 앱에 링크하고 두 파일을 서명한 리소스용 프레임워크에 넣는다. 추가 리소스, 동적 바이너리와 심볼릭 링크가 있는 ZIP은 지원하지 않는다.

패키지 레지스트리, Git 서브모듈, 동적 라이브러리 패키지 제품과 위에 명시하지 않은 플러그인은 지원하지 않는다. 원격 패키지를 쓰는 앱은 `xbb tune`으로 측정할 수 없다. 실기기용 프로비저닝, 배포 서명과 아카이브는 Apple 도구를 사용한다. 빌드 시간 비교로 앱의 런타임 동작을 판단할 수는 없다.
