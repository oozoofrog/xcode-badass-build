# WooCommerce iOS 빌드 검토

[WooCommerce iOS 기준 커밋](https://github.com/woocommerce/woocommerce-ios/tree/61f018fcf8f434128fab28f92dd6371f42fe9e77)의 Debug arm64 시뮬레이터 빌드를 검토했다. 저장소는 Xcode 27.2를 지정하며, 이 측정에서는 설치된 Xcode 27.3 (27C47)과 Swift 6.4.4를 양쪽에 사용했다. 장비는 Apple M4 Pro, macOS 27.3이다.

## 프로젝트 구조

`xbb inspect --inventory`는 기존 `project.pbxproj`의 타깃과 명시적 타깃 의존성, Swift 패키지 제품 이름, 빌드 단계를 JSON으로 출력한다. 스크립트나 패키지 매니페스트를 실행하지 않는다. `--target`을 생략하면 테스트까지 포함한 전체 타깃이 나온다. `explicitFileCount`는 해당 단계에 명시된 파일 수다. 동기화 폴더로 들어오는 파일과 컴파일러가 생성한 파일은 실제 빌드의 Swift 입력 목록에서 확인한다.

| 프로젝트 타깃 | Xcode의 Swift 입력 수 | XBB 검토 결과 |
| --- | ---: | --- |
| WooCommerce | 2,017 | SwiftLint, 지역화 검사, 인증 파일 생성, 프레임워크와 하위 번들 포함 처리가 필요하다. |
| WordPressAuthenticator | 178 | 동적 프레임워크와 패키지 제품을 링크한다. |
| StoreWidgetsExtension | 52 | 외부 패키지와 프레임워크 복사 단계를 선언한다. |
| Woo Watch App | 40 | 별도 인증 파일과 watchOS 위젯이 필요하다. |
| NotificationExtension | 10 | 외부 의존성이 있는 로컬 패키지 제품을 링크한다. |
| WatchWidgetsExtension | 7 | watchOS용 확장과 공유 소스가 있다. |
| NotificationServiceExtension | 4 | 원본 프로젝트에서 XBB로 독립 빌드하고 서명할 수 있다. |

Xcode가 패키지까지 해석한 전체 그래프에는 타깃 160개가 있었다. 위 표는 앱 프로젝트 안에서 만드는 제품 7개만 집계했다. 여러 타깃이 공유하는 파일은 각각의 목록에 들어간다. 일반 `xbb inspect`와 `xbb build`는 메인 앱의 SwiftLint 빌드 단계에서 지원 범위를 벗어난다고 알린다. `--inventory`로 목록을 얻더라도 빌드 가능 여부는 별도 검증이 필요하다.

## 알림 서비스 확장 비교

[원시 측정값](WooCommerce-Service.json)과 [측정 스크립트](../Scripts/benchmark-woocommerce-service.py)를 함께 제공한다. Xcode에서 호스트 앱을 포함하지 않도록 고정 커밋을 임시로 풀고 알림 서비스 타깃 하나만 빌드하는 스킴을 추가했다. 프로젝트 설정과 앱 소스는 두 도구에서 같다. 패키지는 측정 전 준비했고 매회 새 빌드 폴더를 사용했다. 예열 1쌍을 제외하고 도구 순서를 번갈아 가며 5쌍을 측정했다.

| 조건 | Xcode 중앙값 | XBB 중앙값 | Xcode 시간 ÷ XBB 시간 |
| --- | ---: | ---: | ---: |
| 클린 | 13.541초 | 0.599초 | 22.60배 |
| 한 파일 수정 | 9.989초 | 0.562초 | 17.76배 |
| 원복 | 10.108초 | 0.546초 | 18.51배 |
| 무변경 | 9.526초 | 0.030초 | 314.85배 |

클린 빌드는 Xcode 11.405~19.064초, XBB 0.516~0.682초로 편차가 있었다. 별도 빌드 경로에서 공용 빌드 잠금을 유지하고 약 3초 간격으로 병행 빌드용 시트를 확인했다. 다른 시트의 사용은 감지되지 않았다. 시스템의 다른 부하까지 통제하지는 않았다.

수정 단계에서는 `NotificationService.swift`의 디스패치 큐 이름을 같은 길이의 다른 문자열로 바꿨다. XBB는 이 작은 타깃에서 수정할 때마다 Swift 파일 4개를 한 모듈로 다시 컴파일했다. 무변경 때는 기존 코드를 재사용했는지 로그로 검증했다. Xcode는 실행할 때마다 워크스페이스의 패키지 그래프도 확인했다. 따라서 이 비율은 명령 시작부터 종료까지의 시간에만 적용된다. 메인 앱이나 개별 Swift 파일의 컴파일 성능으로 일반화할 수 없다.

두 도구의 입력 목록에서 확장 파일 1개와 `Classes`의 공유 파일 3개를 확인했다. 공유 파일은 `Dictionary+Woo.swift`, `PushNotificationRegistrationState.swift`, `PushNotificationSharedConstants.swift`다. 매번 결과물에서 기대한 문자열이 반영됐는지 확인하고, 앱 정보 23개 항목, Mach-O 플랫폼, 시뮬레이터 권한, 서명 권한을 대조했다. 이 확장은 AppIntents 프레임워크에 의존하지 않아 양쪽 도구에서 메타데이터 추출을 건너뛴다는 경고가 나왔다.

## 메인 앱 진단

[전체 앱의 Xcode 측정 기록](WooCommerce-Control.json)은 각 상황을 한 번 관찰한 값이다. 패키지 다운로드를 마친 뒤 새 DerivedData에서 빌드했다. SDK 캐시와 패키지 체크아웃은 공유했다. 확장 단독 실험에서 같은 패키지 캐시를 사용한 뒤 메인 앱의 무변경, 수정, 원복을 측정했다. 메인 앱의 XBB 대비 개선율을 산출하지 않았다.

| Xcode 명령 | 경과 시간 | 생성하거나 다시 쓴 메인 Swift 오브젝트 |
| --- | ---: | ---: |
| 최초 앱 빌드 | 177.070초 | 2,017개 |
| 무변경 | 27.743초 | 0개 |
| 대시보드 한 파일 수정 | 42.119초 | 1개 |
| 원복 | 41.927초 | 1개 |

`WooCommerce/Classes/ViewRelated/Dashboard/StoreDashboardView.swift`의 접근성 식별자 `dashboard-analytics-hub-button`을 같은 길이의 `xbb-probe-analytics-hub-button`으로 바꿨다가 원복했다. 각 단계에서 서명과 `WooCommerce.debug.dylib`의 문자열을 검증했다. 오브젝트는 메인 타깃 arm64 디렉터리에서 수정 시각이 바뀐 파일을 셌다.

수정 때 Swift 파일 컴파일은 1.469초, 모듈 생성은 14.854초, Swift 드라이버는 6.370초였다. 원복 때도 모듈 생성에 14.759초가 걸렸다. 다음 실험에서는 같은 입력으로 부분 모듈 병합과 전체 모듈 생성을 비교할 가치가 있다. 클린 빌드 비용도 함께 비교해야 한다. 무변경에서도 패키지 그래프 확인, 번들 검증과 서명이 실행됐다. Xcode 단계별 시간은 병렬로 겹칠 수 있어 합계와 경과 시간이 다르다. 최초 빌드 로그의 경고 239줄에는 Swift 동시성 및 사용 중단 API 경고가 중복 포함돼 있다.

## 재현 방법

XBB 저장소 루트에서 시작한다. 소스와 패키지를 신뢰할 수 있는 환경에서 실행한다. 아래 명령은 공백 없는 새 경로에 고정 커밋을 내려받고 패키지 버전을 `Modules/Package.resolved`의 43개 리비전으로 제한한다. 워크스페이스에는 별도 잠금 파일을 복사하지 않는다.

```bash
set -e
swift build -c release
xbb="$PWD/.build/release/xbb"
root="$(mktemp -d /tmp/woo-xbb.XXXXXXXX)"
root="$(cd "$root" && pwd -P)"
src="$root/woocommerce-ios"
git init -q "$src"
git -C "$src" fetch -q --no-tags --depth 1 https://github.com/woocommerce/woocommerce-ios.git 61f018fcf8f434128fab28f92dd6371f42fe9e77
git -C "$src" checkout -q --detach FETCH_HEAD
project="$src/WooCommerce/WooCommerce.xcodeproj"
"$xbb" inspect --inventory --project "$project" --target WooCommerce
"$xbb" build --project "$project" --target NotificationServiceExtension \
  --sdk iphonesimulator --build-dir "$root/service"

mkdir -p "$root/public-home" "$root/cache"
xcodebuild -workspace "$src/WooCommerce.xcworkspace" -scheme WooCommerce \
  -clonedSourcePackagesDirPath "$root/packages" -onlyUsePackageVersionsFromResolvedFile \
  -skipPackageUpdates -derivedDataPath "$root/resolve" -resolvePackageDependencies
python3 -B Scripts/benchmark-woocommerce-service.py --checkout "$src" \
  --packages "$root/packages" --output "$root/pairs" --xbb "$xbb" --runs 5
```

### 전체 앱 기준 빌드

Xcode가 iOS와 watchOS SDK를 각 타깃에 맞게 선택하도록 목적지만 지정한다. 아래 CI 설정은 앱의 SwiftLint 단계를 건너뛴다. 지역화 검사와 앱·Watch의 인증 파일 생성은 실행한다. 빈 홈 경로를 빌드 설정에 전달해 공개 템플릿을 사용한다.

```bash
CI=1 xcodebuild -workspace "$src/WooCommerce.xcworkspace" -scheme WooCommerce \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -clonedSourcePackagesDirPath "$root/packages" -onlyUsePackageVersionsFromResolvedFile \
  -skipPackageUpdates -derivedDataPath "$root/main" -showBuildTimingSummary \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO ENABLE_CODE_COVERAGE=NO \
  "MODULE_CACHE_DIR=$root/cache/ModuleCache.noindex" "SDK_STAT_CACHE_DIR=$root/cache" \
  "HOME=$root/public-home" CI=1 build
python3 -B Scripts/verify-woocommerce.py --checkout "$src" --derived-data "$root/main"
```

[전체 앱 검증기](../Scripts/verify-woocommerce.py)는 7개 제품의 Mach-O 아키텍처와 플랫폼, Swift 입력 목록, 번들 서명, 대시보드 접근성 식별자를 검사한다. 앱과 Watch가 각각 컴파일한 인증 파일도 공개 템플릿과 바이트 단위로 비교한다. 시뮬레이터 실행, 로그인과 실제 알림 수신은 검사하지 않는다.
