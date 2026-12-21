# Tuist 워크스페이스 빌드 검증

Tuist 4.184.1로 만든 작은 예제에서 프로젝트 간 링크, 리소스 복사, 서명과 증분 빌드를 검사했다. 네 프로젝트에는 각각 타깃이 하나씩 있다. `Client.app`은 `Feature.framework`를 링크하고 `Feature`는 `Core.framework`를 링크한다. 앱에는 두 프레임워크와 `Assets.bundle`이 들어간다. Swift 파일은 코드 타깃마다 한 개씩이다. `Core`에는 빌드에서 제외해야 하는 파일을 한 개 더 넣고 `#error`를 선언했다.

## 측정 결과

[회차별 측정값](Tuist.json)은 2026년 12월 21일 Apple M4 Pro, macOS 27.3, Xcode 27.3, iOS 시뮬레이터 arm64에서 XBB `1b58ff3`으로 얻었다. 두 도구 모두 최적화를 끈 `Sandbox(Team)` 구성을 사용했다. 각 대상에서 예열 한 쌍을 제외하고 실행 순서를 교대로 바꾼 다섯 쌍의 중앙값을 구했다. 별도 빌드 잠금과 실행 중인 프로세스를 약 2초 간격으로 확인하는 동안 다른 빌드는 감지되지 않았다. 비율은 반올림 전 중앙값으로 계산했다.

| 대상 | 조건 | Xcode | XBB | Xcode 시간 ÷ XBB 시간 |
| --- | --- | ---: | ---: | ---: |
| Core | 클린 | 1.457초 | 0.199초 | 7.31배 |
| Core | 한 파일 수정 | 1.197초 | 0.116초 | 10.33배 |
| Core | 원복 | 1.191초 | 0.119초 | 10.05배 |
| Core | 무변경 | 1.018초 | 0.024초 | 42.93배 |
| Client | 클린 | 3.723초 | 0.657초 | 5.67배 |
| Client | 한 파일 수정 | 1.369초 | 0.258초 | 5.31배 |
| Client | 원복 | 1.370초 | 0.260초 | 5.27배 |
| Client | 무변경 | 0.962초 | 0.032초 | 30.49배 |

매회 새 빌드 폴더를 썼다. SDK 캐시는 재사용했고 프로젝트 생성과 검증 시간은 제외했다. 시간에는 명령 시작부터 종료까지의 작업이 포함된다. Xcode는 두 경우 모두 워크스페이스의 스킴으로 실행했다. XBB는 독립 프레임워크는 프로젝트로, 전체 앱은 워크스페이스로 실행했다. XBB의 자동 프로필은 껐다. Xcode의 디버그용 동적 라이브러리와 XBB의 실행 파일 구성에는 차이가 있다. 이 수치를 개별 컴파일러의 성능이나 대형 앱의 예상 단축률로 해석할 수 없다.

## 검증 방법

- 각 대상의 Swift 문자열을 같은 길이의 다른 값으로 바꿨다가 원복했다. 매 단계에서 실행 이미지의 문자열과 서명을 확인했다. 별도 Swift 클라이언트에서도 두 도구가 만든 독립 프레임워크를 가져올 수 있는지 검사했다.
- Tuist의 기본 버전 설정을 사용했다. `Core`의 버전 문자열, 숫자 심벌과 `Core-Swift.h`를 확인했다.
- 앱은 `otool -L`로 두 링크를 확인했다. 앱에 복사한 프레임워크에서 헤더와 모듈이 제거됐는지, 리소스 번들 서명과 파일 내용이 맞는지 검사했다.
- XBB 예열 회차에서 하위 프레임워크 수정·원복과 리소스 수정·원복을 추가로 검사했다. 리소스만 바뀌면 Swift 코드 세 개를 모두 재사용해야 한다. 앱의 직접 링크 목록에 `Core`를 추가하고 제거할 때는 앱을 다시 링크하고 Swift 오브젝트를 재사용해야 한다.
- 초기 실험에서 Xcode가 하위 프레임워크 수정 후 빌드 성공을 반환했지만 앱의 서명 검사가 실패했다. 이 실험은 표에서 제외했다. 표의 앱 수정은 양쪽 모두 앱 자체의 파일을 바꾸는 조건이다. 시뮬레이터에서 앱을 실행하거나 배포 서명을 검증하지 않았다.

## 재현

저장소 루트에서 Xcode와 Tuist가 설치된 Mac으로 실행한다. 출력 경로는 새 폴더로 지정한다. 스크립트는 예제와 빌드 결과, 로그를 그 아래에 보관한다.

```bash
swift build -c release
python3 -B Scripts/verify-workspace.py --tuist "$(command -v tuist)" \
  --xbb .build/release/xbb --output "$HOME/Builds/tuist-$(date +%s)" --runs 5 > results.json
```

## C와 Objective-C 헤더 변경

같은 환경에서 [별도 Tuist 프레임워크](../Scripts/verify-clang.py)를 만들었다. C, C++, Objective-C, Objective-C++ 파일을 32개씩 넣고 Tuist의 버전 심벌용 소스 한 개를 함께 컴파일한다. 모듈 캐시가 직접 포함한 헤더의 영향을 가리지 않도록 이 예제에서 `CLANG_ENABLE_MODULES=NO`를 지정했다. 세 가지 실행 순서를 돌려 가며 예열 한 회를 제외한 [여섯 회의 중앙값](Tuist-Clang.json)을 구했다. 다른 빌드와 겹친 기록은 없었다.

| 조건 | xcodebuild | XBB `--jobs 1` | XBB 기본 | xcodebuild 시간 ÷ XBB 기본 시간 |
| --- | ---: | ---: | ---: | ---: |
| 클린 | 1.507초 | 1.710초 | 0.345초 | 4.37배 |
| 헤더 수정 | 1.126초 | 0.242초 | 0.129초 | 8.76배 |
| 원복 | 1.130초 | 0.245초 | 0.118초 | 9.55배 |
| 무변경 | 0.867초 | 0.087초 | 0.054초 | 16.08배 |

Xcode와 XBB 모두 헤더 수정과 원복 때 해당 파일을 포함하는 소스 8개만 다시 컴파일했다. XBB는 각 오브젝트의 Clang 의존성 파일을 읽고 여러 타깃이 같은 작업 큐를 사용한다. 매 단계에서 서명, 128개 함수와 버전 심벌, 바뀐 문자열을 확인했다. 예열 때는 별도의 Swift 클라이언트가 모듈을 가져오는지도 검사했다.

혼합 언어 예제는 같은 크기의 헤더를 수정하고 수정 시각까지 복원한다. Clang이 이전 모듈을 다시 읽지 않도록 XBB는 배포할 헤더 사본의 수정 시각을 구분한다. Tuist가 `-fmodule-map-file=`로 직접 지정하는 모듈 맵은 [Clang 가상 파일 시스템](../Sources/XBB/ModuleMaps.swift)에서 입력 내용에 따라 경로를 구분한다. 상대 경로는 원래 모듈 맵 폴더 기준으로 해석한다. [회귀 테스트](../Tests/XBBTests/ClangTests.swift)에서는 Swift와 Objective-C 프로그램을 실행해 중첩 헤더를 바꾼 결과까지 확인한다.

```bash
python3 -B Scripts/verify-clang.py --tuist "$(command -v tuist)" \
  --xbb .build/release/xbb --output "$HOME/Builds/clang-$(date +%s)" --runs 6
```

## 적용 범위

[워크스페이스 분석기](../Sources/XBB/WorkspaceGraph.swift)는 `contents.xcworkspacedata`에 나열된 프로젝트의 `project.pbxproj`를 읽는다. 명시한 타깃과 제품 프록시는 프로젝트 경로와 PBX ID로 찾는다. `BUILT_PRODUCTS_DIR`의 제품 이름만 주어진 경우 소유자가 한 명이어야 한다. [진단과 독립 타깃 튜닝 방법](../TUNING.md#워크스페이스에서-독립-프레임워크-찾기)에서 명령을 확인할 수 있다.

[워크스페이스 빌드](../Sources/XBB/WorkspaceBuild.swift)는 제품과 SDK 조합별로 의존성을 정렬한다. 먼저 준비가 끝난 타깃부터 실행한다. 같은 라이브러리를 iPhone, Watch, macOS 도구에서 함께 쓰면 각 플랫폼용으로 따로 컴파일한다. 제품 소유자가 불분명하거나 의존성이 순환할 때, 필수 임베드나 실행 경로가 빠졌을 때는 빌드를 중단한다.

| 입력 | 시뮬레이터 빌드 동작 |
| --- | --- |
| Swift와 Clang | 정적 라이브러리, 정적·동적 프레임워크, C와 Objective-C 소스, 브리징 헤더, 모듈 맵, Swift 호환 헤더를 처리한다. Clang 의존성 파일로 바뀐 헤더의 영향을 추적한다. 모듈과 헤더가 동일하고 링크 입력만 달라지면 앱과 확장도 기존 Swift 오브젝트를 사용한다. |
| 미리 빌드한 바이너리 | SDK 프레임워크와 필수 시스템 라이브러리를 링크한다. XCFramework에 `expectedSignature`가 있으면 컨테이너 서명과 지정된 발급자를 먼저 확인한다. 대상 플랫폼과 아키텍처에 맞는 조각을 골라 정적 제품을 링크하고 동적 제품을 앱에 복사해 서명한다. 맞는 조각이 없으면 실패한다. |
| 복사와 서명 | 리소스 번들, iOS 확장, Watch 앱과 WatchKit 확장을 대상 폴더에 넣는다. 앱에 포함한 동적 프레임워크는 서명된 복사본까지 확인한 뒤 재사용한다. |
| 소스와 리소스 | 제외할 파일 패턴과 지원하는 플랫폼 필터를 반영한다. 소스 단계의 문서 카탈로그는 건너뛰고 에셋 카탈로그를 리소스로 처리한다. iOS의 Swift 앱, 확장, 프레임워크에서 지원하는 Siri 인텐트 정의를 코드로 변환한다. |
| 동기화 폴더 | 타깃별 파일 포함·제외와 빌드 단계별 추가 파일을 구분한다. Siri 인텐트의 `codegen` 속성, 헤더 공개 범위, Clang 파일별 플래그와 플랫폼 필터를 반영한다. |
| Swift 매크로 | `$(HOST_PLATFORM)`을 `macosx`로 해석하고 호스트용 정적 라이브러리와 정적·동적 프레임워크를 따로 빌드한다. 플러그인 실행 파일이나 실행 중 읽는 라이브러리가 바뀌면 매크로를 사용하는 소스를 다시 컴파일한다. |
| 제품 버전 | `VERSIONING_SYSTEM=apple-generic`이면 제품 이름과 `CURRENT_PROJECT_VERSION`으로 C 버전 문자열과 숫자 심벌을 만든다. 접두사와 접미사도 반영한다. |

Tuist가 `MACH_O_TYPE=staticlib`로 만든 프레임워크는 모듈과 헤더를 제공한다. 구현은 이 프레임워크를 링크한 앱이나 동적 프레임워크에 들어간다. 설치 전용 `Dependencies` 단계는 제품 폴더를 가리키고 경로가 비어 있으면 정적 제품과 리소스 번들의 빌드 순서를 정한다. 일반 임베드 단계에 정적 프레임워크를 넣으면 오류가 난다.

매크로는 프로젝트가 제공한 [SwiftCompilerPlugin](https://github.com/swiftlang/swift-syntax/blob/main/Sources/SwiftCompilerPlugin/CompilerPlugin.swift)을 우선 사용한다. 프로젝트에 SwiftSyntax와 SwiftCompilerPlugin이 모두 없으면 선택한 툴체인의 SwiftSyntax 라이브러리와 [호환 코드](../Sources/XBB/CompilerPlugin.swift.txt)를 사용한다. 프로젝트에서 SwiftSyntax를 빌드하면 해당 구현과 짝이 맞는 SwiftCompilerPlugin도 제공해야 한다. [컴파일러 메시지 형식](https://github.com/swiftlang/swift-syntax/blob/main/Sources/SwiftCompilerPluginMessageHandling/PluginMessages.swift)이 바뀌면 재검증이 필요하다. 원격 Swift 패키지 해석, 사용자 정의 `VERSION_INFO_STRING`과 임의의 C 선언, 기기 배포는 지원하지 않는다.

[이슈 #1 검증 기록](Issue-1.md)에 실제 SwiftSyntax로 매크로를 빌드하는 방법, 서명 검사 범위, 정적 프레임워크 변경 후 다시 링크한 제품 수를 정리했다.

## 셸 단계와 실행 조건

신뢰하는 소스에만 `--allow-scripts`를 사용한다. 이 옵션은 사용자의 권한으로 셸 스크립트를 실행한다. Xcode의 사용자 스크립트 샌드박스를 구성하지 않는다. 복사본에서 실행해도 절대 경로나 네트워크를 사용하는 스크립트는 원본이나 외부 서비스에 영향을 줄 수 있다.

첫 소스 또는 리소스 단계 앞의 스크립트는 컴파일 전에 실행하고, 그 뒤의 스크립트는 임시 제품을 조립한 후 서명 전에 실행한다. 선행 단계는 선언한 입력과 출력이 모두 같을 때만 생략한다. 파일 목록도 읽는다. 입력이나 출력이 없는 SwiftLint와 매번 실행하도록 지정한 단계는 매번 실행한다. 설치 전용 스크립트는 시뮬레이터 빌드에서 제외한다. 임의의 단계 순서, 사용자 정의 실행 마스크, 스크립트 의존성 파일과 모든 Xcode 환경 변수를 재현하지는 않는다.

## 기능별 재현

[동기화 폴더 예제](../Scripts/verify-synchronized.py)는 일반 리소스로 추론한 텍스트를 복사 단계에서 하위 폴더에 한 번 더 넣는다. XBB는 내용과 목적지 중 하나가 바뀌면 복사와 서명을 다시 하고 Swift 코드는 재사용한다. 파일이 겹치거나 목적지가 번들 밖으로 나가면 이전 제품을 보존하고 실패한다. 이 경로는 리소스 영역(`dstSubfolderSpec=7`)에 넣는 `txt`, `json`, `dat`, `data`, `bin` 파일에 적용된다.

```bash
python3 -B Scripts/verify-synchronized.py --xbb .build/release/xbb \
  --output "$HOME/Builds/synchronized-$(date +%s)"
```

같은 저장소 루트에서 새 출력 폴더를 사용한다. 매크로 예제는 실제 표현식과 멤버 확장을 컴파일한다. XCFramework 예제는 Xcode 도구로 테스트용 바이너리를 만든다. 정적·동적 프레임워크와 정적 라이브러리의 헤더를 크기와 수정 시각이 같도록 바꾸고, Swift와 Objective-C가 모두 새 값을 사용하는지 확인한다. XBB는 헤더 내용에 따라 Clang 모듈 맵의 가상 경로를 바꾼다. 원본 라이브러리의 파일과 수정 시각은 그대로 유지한다. 호환성 예제의 튜닝 검증에는 여러 번의 빌드가 필요하다.

```bash
python3 -B Scripts/verify-static-frameworks.py --tuist "$(command -v tuist)" \
  --xbb .build/release/xbb --output "$HOME/Builds/static-$(date +%s)"
for test in macros xcframework compatibility; do
  extra=()
  if [[ "$test" == compatibility ]]; then extra=(--check-tuning); fi
  python3 -B "Scripts/verify-$test.py" --tuist "$(command -v tuist)" \
    --xbb .build/release/xbb --output "$HOME/Builds/$test-$(date +%s)" "${extra[@]}"
done
```
