# XBB 공개 앱 벤치마크

첫 기준 앱은 Pocket Casts다. 앱 이름의 링크는 비교할 소스 커밋을 가리킨다. Pocket Casts는 `xcodebuild`로 예열과 본측정 한 라운드를 마친 뒤 두 번째 라운드에서 측정을 중단했다. 아직 다섯 쌍의 비교 결과는 없다.

| 순서 | 기준 소스 | 비교할 빌드 | 앱 타깃 |
| --- | --- | --- | --- |
| 1 | [Pocket Casts](https://github.com/Automattic/pocket-casts-ios/tree/0e0d59bfd1eee0cc4085eb9e324a0f601aab0744) | `xcodebuild` · `podcasts.xcodeproj` · 스킴 `pocketcasts` | `podcasts` |
| 2 | [WooCommerce](https://github.com/woocommerce/woocommerce-ios/tree/61f018fcf8f434128fab28f92dd6371f42fe9e77) | `xcodebuild` · `WooCommerce.xcworkspace` · 스킴 `WooCommerce` | `WooCommerce` |
| 3 | [Telegram iOS](https://github.com/TelegramMessenger/Telegram-iOS/tree/4334a025cfdfcbf10ed5d98d5f07914797e7c19f) | Bazel · `debug_sim_arm64` | `//Telegram:Telegram` |

## Pocket Casts 측정 방법

[측정 스크립트](../Scripts/benchmark-pocket-casts.py)는 출력 폴더 아래에 고정 커밋을 임시로 체크아웃한다. 기존 앱 작업 폴더는 건드리지 않는다. Xcode와 iOS·watchOS 시뮬레이터 SDK, Python 3.9 이상, Git, Make, Ruby와 `csv`가 필요하다. 앱과 패키지의 빌드 스크립트를 실행하므로 신뢰하는 환경에서 실행한다. 출력 경로에는 공백이 없어야 한다.

```bash
python3 Scripts/benchmark-pocket-casts.py --output "$HOME/Builds/pc-$(date +%s)" --runs 5
```

- 앱의 `make external_contributor`로 빈 인증 정보를 생성한다. `BuildTools`의 잠금 파일로 도구를 준비하고 `Modules/Package.resolved`를 Xcode에 적용한다. 최초 다운로드와 해석은 측정 전에 끝낸다. 잠금 파일이 바뀌면 결과를 거부한다.
- 매 라운드에서 새 DerivedData를 사용하고 앱이 생성하는 Swift 파일 3개를 지운다. SDK 캐시와 패키지 소스, BuildTools 다운로드는 공유한다. 네트워크에서 처음 내려받는 시간까지 포함한 콜드 빌드와 구분한다.
- `xcodebuild` 프로세스의 시작부터 종료까지 측정한다. 인덱싱과 커버리지 수집은 끄고 앱의 SwiftLint 단계는 켠다. 각 라운드에서 클린 → 무변경 → Swift 파일 변경 → 원복 순으로 실행한다. 첫 라운드는 예열로만 사용한다.
- `podcasts/AppearanceViewController.swift`의 접근성 식별자 한 곳을 길이가 같은 문자열로 바꾼다. 매번 앱의 실행 파일 또는 실행 파일이 로드하는 `podcasts.debug.dylib`에 기대한 문자열만 존재하는지 검사한다.
- 메인 앱과 확장 6개, Watch 앱, 별도 App Clip의 실행 파일과 플랫폼을 확인한다. 메인 앱과 App Clip에 `codesign --verify --deep --strict`를 실행하고 메인 앱의 에셋과 Siri 인텐트 정의, 15개 언어의 문자열 리소스를 확인한다. 검증 시간은 빌드 시간에서 제외한다.

결과 폴더의 `results.json`은 한 라운드의 네 검사가 모두 끝날 때 갱신한다. `runs_requested`와 예열을 제외한 라운드 수가 일치하는지 먼저 확인한다. `seconds`는 경과 시간이고, `tasks`에는 Xcode의 단계별 작업 수와 작업 시간 합계가 들어 있다. 병렬 작업의 시간은 겹칠 수 있다. `warning_lines`는 경고가 나타난 로그 줄 수로 중복이 포함될 수 있다. 원본 로그에는 로컬 경로와 빌드 환경이 포함될 수 있으므로 공유 전에 검토한다.

## 프로젝트 해석 확인

위 커밋을 각각 체크아웃한 뒤 앱 저장소 루트에서 해당 명령을 실행한다. XBB는 프로젝트와 타깃을 입력으로 받는다. Pocket Casts의 앱 타깃 이름은 Xcode 스킴과 철자가 다르다. XBB 저장소의 `Fixtures/Pocket`은 별도의 소형 테스트 앱이다.

```bash
# Pocket Casts
xbb inspect --project podcasts.xcodeproj --target podcasts --configuration Debug --sdk iphonesimulator

# WooCommerce
xbb inspect --project WooCommerce/WooCommerce.xcodeproj --target WooCommerce --configuration Debug --sdk iphonesimulator
```

XBB `bcdfdd6`에서는 두 앱 모두 동기화 폴더를 기준으로 한 Debug 설정 파일 참조에서 멈췄다. 이제 `baseConfigurationReferenceAnchor`와 `baseConfigurationReferenceRelativePath`를 함께 읽는다. Pocket Casts의 설정 경로는 프로젝트 기준 `config/PocketCasts.debug.xcconfig`, WooCommerce는 `../config/WooCommerce.debug.xcconfig`다.

Pocket Casts의 `Intents.intentdefinition`과 15개 언어의 번역을 별도 테스트 앱으로 빌드했다. XBB에서 생성한 Swift 파일 5개와 컴파일한 인텐트 정의가 Xcode 산출물과 바이트 단위로 같았고, 번역은 키와 값이 모두 일치했다. 정의를 변경하고 원복했을 때도 이를 확인했다. 전체 앱은 `BUILT_PRODUCTS_DIR` 기준의 `../DerivedSources` 경로 처리에서 멈춘다. WooCommerce는 `SwiftLint` 스크립트 단계에서 멈춘다. 두 앱 모두 XBB 전체 빌드 시간은 측정하지 않았다.

Telegram은 [공식 빌드 절차](https://github.com/TelegramMessenger/Telegram-iOS/blob/4334a025cfdfcbf10ed5d98d5f07914797e7c19f/README.md)와 [메인 앱 빌드 정의](https://github.com/TelegramMessenger/Telegram-iOS/blob/4334a025cfdfcbf10ed5d98d5f07914797e7c19f/Telegram/BUILD#L2033)를 확인했다. 메인 Xcode 프로젝트는 Bazel에서 생성한다. 저장소에 있는 Watch 프로젝트나 데모 앱을 측정하면 메인 앱과 작업 범위가 달라진다.

## 성능 비교 조건

각 앱은 같은 소스 커밋과 의존성, SDK, arm64 Debug 시뮬레이터 조건에서 비교한다. 최초 의존성 다운로드와 프로젝트 생성 비용은 따로 기록한다. 클린 빌드는 앱 산출물과 컴파일 상태를 새로 만들고, 증분 빌드는 메인 앱 Swift 파일 한 개의 변경과 원복을 반복한다. 무변경 재빌드는 별도 집계한다.

빌드 순서를 번갈아 가며 예열 후 최소 다섯 쌍의 중앙값을 비교한다. 변경과 원복이 실행 파일에 반영됐는지 확인하고, 비교 양쪽의 앱과 확장 구성, 리소스 및 서명을 검증한 결과만 성능 수치로 사용한다. Telegram의 Bazel 비교는 다른 두 앱의 `xcodebuild` 비교와 분리한다.
