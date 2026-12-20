# XBB 공개 앱 벤치마크

첫 기준 앱은 Pocket Casts다. 앱 이름의 링크는 비교할 소스 커밋을 가리킨다. Pocket Casts의 독립 확장은 Xcode와 XBB로 다섯 쌍을 측정했다. 메인 앱은 Xcode가 만든 의존성을 고정하고 Swift 수정과 원복을 측정했다. 전체 앱을 처음부터 빌드하는 조건의 비교는 아직 남아 있다.

| 순서 | 기준 소스 | 비교할 빌드 | 앱 타깃 |
| --- | --- | --- | --- |
| 1 | [Pocket Casts](https://github.com/Automattic/pocket-casts-ios/tree/0e0d59bfd1eee0cc4085eb9e324a0f601aab0744) | `xcodebuild` · `podcasts.xcodeproj` · 스킴 `pocketcasts` | `podcasts` |
| 2 | [WooCommerce](https://github.com/woocommerce/woocommerce-ios/tree/61f018fcf8f434128fab28f92dd6371f42fe9e77) | `xcodebuild` · `WooCommerce.xcworkspace` · 스킴 `WooCommerce` | `WooCommerce` |
| 3 | [Telegram iOS](https://github.com/TelegramMessenger/Telegram-iOS/tree/4334a025cfdfcbf10ed5d98d5f07914797e7c19f) | Bazel · `debug_sim_arm64` | `//Telegram:Telegram` |

[WooCommerce 빌드 검토](WooCommerce.md)에 전체 앱의 Xcode 기준 측정, XBB가 지원하는 독립 알림 서비스 확장과 재현 방법을 정리했다.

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

## PodcastsIntents 독립 확장

XBB는 고정 커밋의 원본 프로젝트에서 iOS 시뮬레이터용 확장을 직접 컴파일하고 리소스와 권한을 넣어 서명한다. 메인 앱이나 준비된 DerivedData는 필요 없다. `src`에 위 커밋의 로컬 체크아웃을 지정한다.

```bash
.build/release/xbb build --project "$src/podcasts.xcodeproj" --target PodcastsIntents \
  --sdk iphonesimulator --build-dir "$HOME/Builds/PodcastsIntents"
```

[독립 확장 비교 스크립트](../Scripts/benchmark-podcasts-intents.py)는 Git에 저장된 파일만 임시 폴더에 풀고 같은 소스로 두 도구를 실행한다. Xcode의 원본 확장 스킴은 메인 앱도 함께 빌드한다. 임시 폴더에서는 확장 하나만 포함하는 빌드 스킴을 별도로 만들고, 호스트 앱까지 생성된 표본을 거부한다. 원본 프로젝트의 확장 빌드 설정은 유지한다. 아래의 `root`는 메인 앱 준비 스크립트로 만든 경로다. 비교용 Xcode에는 미리 해석해 둔 패키지가 필요하다.

```bash
python3 -B Scripts/benchmark-podcasts-intents.py --checkout "$root/pocket-casts-ios" \
  --paired-xcode --packages "$root/packages" --output "$root/extension-results" --runs 5
```

도구별로 새 출력 폴더에서 클린 → 무변경 → 수정 → 원복 순서로 빌드한다. 한 쌍을 예열한 뒤 도구 순서를 번갈아 가며 다섯 쌍을 측정한다. 수정 때는 `PlayMediaIntentHandler.swift`에서 문자열 하나를 같은 길이의 다른 문자열로 바꾼다. Xcode의 디버그 라이브러리와 XBB의 확장 실행 파일에서 각각 기대한 문자열만 나오는지 검사한다. 두 결과의 서명, 시뮬레이터 권한, 앱 정보, Siri 인텐트 정의, 15개 언어의 번역과 개인정보 매니페스트를 확인한다.

### 확장 측정 결과

Apple M4 Pro, macOS 27.3, Xcode 27.3, Swift 6.4.4, iOS 시뮬레이터 27.3에서 측정했다. [예열과 본측정 원시값](PodcastsIntents.json)에 실행 순서와 검증한 바이너리가 기록돼 있다.

| 항목 | Xcode 중앙값 | XBB 중앙값 | Xcode 시간 ÷ XBB 시간 |
| --- | ---: | ---: | ---: |
| 클린 | 11.078초 | 1.333초 | 8.31배 |
| Swift 수정 | 7.223초 | 0.646초 | 11.18배 |
| 원복 | 7.310초 | 0.643초 | 11.37배 |
| 무변경 | 6.809초 | 0.232초 | 29.34배 |

두 도구의 명령 실행부터 종료까지 측정했으므로 패키지 그래프 확인과 빌드 계획 수립도 포함된다. 확장에는 AppIntents 프레임워크 의존성이 없어 양쪽 모두 메타데이터 추출을 건너뛴다는 경고를 냈다. 이 수치는 Swift 파일 14개와 로컬 패키지 소스 1개를 컴파일하는 독립 확장의 결과다. 메인 앱의 전체 빌드나 Swift 컴파일러 자체의 가속 배수로 해석할 수 없다.

## 메인 앱의 Swift 수정과 원복

`xbb rebuild`는 위 Pocket Casts 커밋의 arm64 Debug iOS 시뮬레이터 빌드만 지원하는 실험 명령이다. 첫 준비에 Xcode 전체 빌드가 한 번 필요하다. [준비 스크립트](../Scripts/prepare-pocket-casts.py)가 새 폴더에 소스를 내려받고 외부 기여자용 빈 인증 정보와 패키지 잠금 파일을 준비한다. Xcode 빌드와 서명 검증이 끝나면 실행할 명령을 출력한다. 원본 로그에는 절대 경로와 컴파일러 옵션이 들어 있다. 직접 생성한 신뢰할 수 있는 로컬 로그만 사용한다.

```bash
swift build -c release
root="$HOME/pc-$(date +%s)"
python3 -B Scripts/prepare-pocket-casts.py "$root"
.build/release/xbb rebuild --project "$root/pocket-casts-ios/podcasts.xcodeproj" \
  --target podcasts --sdk iphonesimulator --xcode-log "$root/initial.log" \
  --build-dir "$root/rebuilt"
```

첫 실행은 깨끗한 체크아웃에서 시작한다. 이후 `podcasts/` 안에서 메인 타깃 전용으로 추적 중인 Swift 파일을 수정하고 같은 명령을 반복한다. 결과는 `$root/rebuilt/podcasts.app`이다. XBB는 원본 로그에서 Swift 드라이버와 두 링크 작업, App Intents 추출 및 학습 작업을 읽는다. 활성 도구 모음의 컴파일러와 링커를 직접 실행하고 별도 작업 폴더에서 앱을 조립한다. 변경 시 `make lint_changed`를 실행하며, 서명 검증을 통과한 경우에만 직전 성공본을 교체한다.

Swift 패키지, Objective-C 오브젝트, 생성 소스, 리소스, 확장과 Watch 앱은 준비한 Xcode 결과를 그대로 사용한다. App Clip은 Xcode 준비 폴더에서 별도로 검증한다. 함께 사용하는 Swift 파일, 의존성, 빌드 설정, 소스 목록을 바꾸거나 Xcode를 새로 설치하면 이 경로의 측정 조건을 벗어난다. 준비 폴더와 패키지 캐시를 다른 빌드에서 수정하지 않는다. 다시 준비할 때는 새 폴더에서 시작한다.

[반복 측정](../Scripts/benchmark-prepared-podcasts.py)은 깨끗한 준비 폴더에서 실행한다. 실행 중에는 체크아웃을 단독으로 사용한다. 스크립트가 접근성 식별자를 바꾸고 원복하며, 각 빌드 후 실행 파일의 문자열과 앱 구성, 서명, App Intents를 검사한다. 경과 시간과 수정 시각이 바뀐 오브젝트 수는 `results.json`에 기록한다. 첫 Swift 빌드는 한 번만 기록하고 원복을 포함한 다섯 주기의 중앙값을 집계한다.

```bash
python3 -B Scripts/benchmark-prepared-podcasts.py \
  --checkout "$root/pocket-casts-ios" --reference "$root/initial/Build/Products/Debug-iphonesimulator/podcasts.app" \
  --xcode-log "$root/initial.log" --output "$root/swift-results" --runs 5
```

### 메인 앱 재빌드 측정 결과

확장 비교와 같은 Mac과 SDK에서 별도 작업 폴더를 사용했다. 처음 Swift를 컴파일할 때는 1,068개 소스의 오브젝트를 전부 만들었다. 링크, App Intents 처리와 서명을 포함해 **44.153초**가 걸렸다. 한 번 측정한 값이며 Xcode의 전체 앱 준비 비용은 포함하지 않는다.

| 항목 | XBB 중앙값 | 매회 다시 쓴 Swift 오브젝트 |
| --- | ---: | ---: |
| 한 파일 수정 | 6.808초 | 1 / 1,068 |
| 원복 | 6.773초 | 1 / 1,068 |
| 무변경 | 0.543초 | 0 / 1,068 |

[다섯 주기의 측정값](Podcasts-Prepared.json)은 공용 빌드 잠금을 유지한 상태에서 기록했다. 약 2초마다 확인한 다른 전용 빌드 슬롯은 비어 있었다. [앞선 실행](Podcasts-Prepared-Parallel.json)은 다른 Watch 테스트와 16개 표본 중 13개가 겹쳐 표 전체에서 제외했다. 해당 파일의 시작 시각은 로그 파일 생성 시각으로 복원했다. 이후 스크립트는 프로세스를 시작하기 직전의 Unix 시각을 `started_at_unix`에 남긴다. 소요 시간은 단조 시계로 잰다.

Swift 드라이버는 부분 모듈을 병합한다. 로컬 APFS에 있는 준비된 빌드 산출물은 경로, 파일 식별자, 권한, 크기, 변경 시각과 수정 시각을 검사한다. 다른 파일 시스템에서는 내용 해시를 사용한다. Swift 소스와 빌드 명령 로그는 항상 내용 해시로 확인한다. 준비된 앱의 재빌드 경로는 일반 `xbb tune` 프로필을 사용하지 않는다.

## 프로젝트 해석 확인

위 커밋을 각각 체크아웃한 뒤 앱 저장소 루트에서 해당 명령을 실행한다. XBB는 프로젝트와 타깃을 입력으로 받는다. Pocket Casts의 앱 타깃 이름은 Xcode 스킴과 철자가 다르다. XBB 저장소의 `Fixtures/Pocket`은 별도의 소형 테스트 앱이다.

```bash
# Pocket Casts
xbb inspect --project podcasts.xcodeproj --target podcasts --configuration Debug --sdk iphonesimulator

# WooCommerce
xbb inspect --project WooCommerce/WooCommerce.xcodeproj --target WooCommerce --configuration Debug --sdk iphonesimulator
```

XBB `bcdfdd6`에서는 두 앱 모두 동기화 폴더를 기준으로 한 Debug 설정 파일 참조에서 멈췄다. 이제 `baseConfigurationReferenceAnchor`와 `baseConfigurationReferenceRelativePath`를 함께 읽는다. Pocket Casts의 설정 경로는 프로젝트 기준 `config/PocketCasts.debug.xcconfig`, WooCommerce는 `../config/WooCommerce.debug.xcconfig`다.

Pocket Casts의 `Intents.intentdefinition`과 15개 언어의 번역을 별도 테스트 앱으로 빌드했다. XBB에서 생성한 Swift 파일 5개와 컴파일한 인텐트 정의가 Xcode 산출물과 바이트 단위로 같았고, 번역은 키와 값이 모두 일치했다. 정의를 변경하고 원복했을 때도 이를 확인했다. 메인 앱의 독립 `xbb build`는 `BUILT_PRODUCTS_DIR` 기준의 `../DerivedSources` 경로 처리에서 멈춘다. WooCommerce 메인 앱은 `SwiftLint` 스크립트 단계에서 멈추며, 알림 서비스 확장은 XBB로 독립 빌드할 수 있다. 두 앱 모두 XBB 전체 빌드 시간은 측정하지 않았다.

Telegram은 [공식 빌드 절차](https://github.com/TelegramMessenger/Telegram-iOS/blob/4334a025cfdfcbf10ed5d98d5f07914797e7c19f/README.md)와 [메인 앱 빌드 정의](https://github.com/TelegramMessenger/Telegram-iOS/blob/4334a025cfdfcbf10ed5d98d5f07914797e7c19f/Telegram/BUILD#L2033)를 확인했다. 메인 Xcode 프로젝트는 Bazel에서 생성한다. 저장소에 있는 Watch 프로젝트나 데모 앱을 측정하면 메인 앱과 작업 범위가 달라진다.

## 성능 비교 조건

각 앱은 같은 소스 커밋과 의존성, SDK, arm64 Debug 시뮬레이터 조건에서 비교한다. 최초 의존성 다운로드와 프로젝트 생성 비용은 따로 기록한다. 클린 빌드는 앱 산출물과 컴파일 상태를 새로 만들고, 증분 빌드는 메인 앱 Swift 파일 한 개의 변경과 원복을 반복한다. 무변경 재빌드는 별도 집계한다.

빌드 순서를 번갈아 가며 예열 후 최소 다섯 쌍의 중앙값을 비교한다. 변경과 원복이 실행 파일에 반영됐는지 확인하고, 비교 양쪽의 앱과 확장 구성, 리소스 및 서명을 검증한 결과만 성능 수치로 사용한다. Telegram의 Bazel 비교는 다른 두 앱의 `xcodebuild` 비교와 분리한다.
