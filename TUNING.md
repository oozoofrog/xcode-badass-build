# 외부 프로젝트에서 XBB 최적화하기

일반 빌드와 측정, 결과 내보내기, 오프라인 검토가 모두 `xbb` 실행 파일 안에 있다. Mac에 설치한 Xcode 도구와 프로젝트가 원래 요구하는 도구를 사용한다. 에이전트, API 키, 네트워크 연결, Python, `eyebuild`는 XBB의 실행 조건에 포함되지 않는다. 프로젝트 자체의 스크립트나 패키지 매니페스트가 외부 프로그램을 부를 수 있으므로 신뢰하는 프로젝트를 사용한다.

## 처음 실행할 때

도구 저장소에서 `swift build -c release`를 실행하고 `.build/release/xbb`를 PATH에 넣는다. 아래 명령은 앱 저장소의 루트에서 실행하는 예다. 프로젝트 이름과 타깃, SDK는 앱에 맞게 지정한다.

```bash
args=(--project Example.xcodeproj --target Example --sdk iphonesimulator)
xbb inspect "${args[@]}" --verbose
xbb tune "${args[@]}" --rounds 5 --check-load
xbb profile "${args[@]}"
xbb build "${args[@]}" --build-dir "$HOME/Builds/Example"
```

1. `inspect`는 프로젝트에서 해석한 타깃, SDK, 의존 관계, Swift 소스 수, 변경 시험 파일과 후보를 출력한다. `--verbose`를 주면 보고서의 타깃 번호 T와 파일 번호 S에 대응하는 로컬 이름을 볼 수 있다.
2. `tune`은 프로젝트를 임시 폴더에 복사한다. 기본 설정과 후보마다 새 출력 폴더에서 선택한 제품을 빌드한다. 이어서 선택한 Swift 파일을 수정하고 빌드한 뒤, 수정 전 상태로 되돌려 한 번 더 빌드한다. 원본 저장소에는 시험 코드를 쓰지 않는다.
3. `profile`은 현재 적용할 설정과 마지막 측정 결과를 따로 보여 준다. 일반 `build`는 같은 프로젝트의 유효한 프로필을 자동으로 적용하고 `[profile]`을 출력한다. `--no-profile`, 명시적인 `--mode` 또는 `--jobs`를 사용하면 저장된 설정을 건너뛴다.
4. `export`는 마지막 측정 결과를 새 폴더에 복사한다. 공유 여부는 사용자가 정한다. XBB가 보고서를 전송하지 않는다.

프로젝트에 따라 시간이 꽤 걸릴 수 있다. 기본 후보 두 개와 기본 설정을 각각 예열 1회, 측정 5회씩 실행하면 총 54번 빌드한다. 우선 동작만 확인하려면 다음처럼 후보 한 개를 짧게 시험한다.

```bash
xbb tune "${args[@]}" --rounds 1 --candidates batch-4 --probe Sources/ExampleView.swift
```

`--probe`를 생략하면 루트 타깃에서만 쓰는 Swift 파일을 고른다. 다른 파일을 시험할 때는 `.xcodeproj` 또는 `.xcworkspace`가 있는 폴더 기준 상대 경로를 지정한다. 여러 타깃이나 SDK에서 함께 쓰는 파일, 스크립트가 생성하는 파일, 정적 라이브러리와 호스트 도구의 소스는 선택할 수 없다.

| 수정 방식 | 복사본의 클린 빌드 | 변경과 원복 |
| --- | --- | --- |
| `--probe-kind declaration` (기본) | 원래 파일 그대로 | 공개 함수를 추가했다가 제거한다. |
| `--probe-kind body` | 고정된 공개 함수와 검사용 문자열을 추가 | 함수 내부 문자열만 같은 길이의 다른 값으로 바꿨다가 되돌린다. |

두 방식 모두 변경 표식이 실행 이미지에 나타나고 사라지는지 검사한다. `body`는 두 문자열 중 매번 정확히 하나만 있어야 한다. 실험용 코드를 포함하므로 이 시간은 특정 변경 방식에 대한 후보 비교에 사용한다.

## 빌드 설정을 지정할 때

`project.pbxproj` 프로젝트와 워크스페이스에서는 명령 뒤에 `SETTING=value`를 붙인다. 설정은 프로젝트와 타깃의 설정을 읽은 뒤 적용한다. 값에 공백이 있으면 인자 전체를 따옴표로 감싼다. SDK는 `--sdk`로 정한다. `SDKROOT`, `PLATFORM_NAME`, `HOST_PLATFORM`, `XBB_`로 시작하는 키와 중복 키는 받지 않는다.

`EXCLUDED_SOURCE_FILE_NAMES`에 `$(FEATURE_EXCLUDED_FILES_$(BUILD_FLAVOR))`가 있다면 `BUILD_FLAVOR=ON`일 때 `FEATURE_EXCLUDED_FILES_ON`을 읽는다. 안쪽 변수가 미정이거나 비어 있으면 `FEATURE_EXCLUDED_FILES_`를 읽는다. 바깥 변수까지 미정이거나 설정에 순환 참조가 있으면 오류가 난다. 제외된 제품의 암시적 링크와 복사는 건너뛰고 명시적 타깃 의존성은 유지한다.

```bash
run=$(mktemp -d)
ws=(--workspace Example.xcworkspace --target Client --configuration 'Sandbox(Team)' --sdk iphonesimulator)
xbb inspect "${ws[@]}" --preflight --to "$run/default"
args=("${ws[@]}" BUILD_FLAVOR=ON)
xbb inspect "${args[@]}" --preflight --to "$run/on"
xbb review --report "$run/default" --compare "$run/on"
xbb tune "${args[@]}" --rounds 5 --check-load
xbb build "${args[@]}" --build-dir "$run/products"
xbb export "${args[@]}" --to "$run/tuning"
```

`tune`, `profile`, `build`, `export`에 같은 설정을 전달한다. XBB는 설정의 이름과 값으로 프로필을 구분하며 인자 순서에는 영향을 받지 않는다. 설정을 생략한 경우와 빈 값을 명시한 경우도 구분한다. 공유용 튜닝 보고서의 입력 식별자에는 설정의 해시가 반영된다. 명령행에는 비밀값을 넣지 않는다.

## 워크스페이스에서 독립 프레임워크 찾기

여러 프로젝트를 생성한 다음 워크스페이스가 있는 경로에서 실행한다. 스킴 이름과 타깃 이름이 다르면 타깃 이름을 사용한다. 같은 이름이 여럿이면 해당 타깃의 `.xcodeproj`를 직접 지정해 단독 빌드를 시도할 수 있다.

```bash
ws=(--workspace Example.xcworkspace --configuration 'Sandbox(Team)' --sdk iphonesimulator)
xbb inspect "${ws[@]}" --target Client > workspace.local.json
xbb inspect "${ws[@]}" --target Client --summary-only > workspace.summary.json
```

- 로컬 보고서의 `targets`에서 `standaloneSwiftFiles`가 있는 항목을 찾는다. 선언된 타깃 의존성이 없고 선택한 구성에서 XBB가 Swift 소스 목록을 읽은 정적 또는 동적 프레임워크다. 실제 컴파일과 링크는 다음 단계에서 검증한다.
- 독립 정적 프레임워크를 루트로 선택하면 정적 아카이브에 있는 변경 표식과 Swift 모듈을 검사한다. 앱 전체를 측정할 때 `--probe`로 선택하는 의존 타깃은 최종 앱에서 별도 제품으로 확인할 수 있어야 한다.
- `diagnostics`는 프로젝트 단독으로 해석했을 때의 오류다. 다른 프로젝트가 만든 제품에 의존하면 여기서 거부되어도 워크스페이스 빌드가 가능할 수 있다. `edges`의 `destination`은 대상의 `id`를 가리킨다. `issue`에 `unresolved`나 `ambiguous`가 있으면 해당 제품의 소유 프로젝트부터 확인한다.
- 전체 보고서에는 경로, 제품과 타깃 이름, 스크립트 단계 이름이 들어간다. 외부 검토용 `--summary-only` JSON에는 정해진 분류와 개수만 들어간다. 에러 메시지나 빌드 로그에는 경로가 남을 수 있다.
- 집계는 선언된 전체 참조를 따라간다. 플랫폼 필터와 배포 전용 단계도 집계한다. `features`의 `targets`는 해당 항목이 있는 타깃 수이고 `occurrences`는 발생 건수다. 각 항목은 서로 겹칠 수 있다.

`--preflight`는 워크스페이스의 빌드 계획을 검사한다. Xcode에서 컴파일러와 SDK 경로를 조회하고 제품을 해석한다. 기본 검사에서는 패키지 매니페스트와 프로젝트 스크립트를 실행하지 않는다. 스크립트의 입출력 선언은 검사한다.

```bash
xbb inspect "${ws[@]}" --target Client --preflight > plan.local.json
xbb inspect "${ws[@]}" --target Client --preflight --summary-only > plan.share.json
xbb review --report plan.share.json
```

패키지 때문에 `packages` 단계에서 멈췄다면 프로젝트와 패키지를 신뢰할 수 있는지 확인한다. `--evaluate-packages`를 추가하면 XBB가 `swift-package dump-package`로 매니페스트를 실행한다. 원격 패키지는 `Package.resolved`의 커밋을 임시 폴더에 받아 검사하고, 검사가 끝나면 지운다. 이 검사는 앱을 컴파일하거나 프로젝트 스크립트를 실행하지 않는다.

```bash
xbb inspect "${ws[@]}" --target Client --preflight --evaluate-packages
```

사전 검사 결과에는 Xcode 타깃과 SDK 조합별로 한 행이 나온다. 패키지 모듈은 일반 `xbb inspect --project`의 빌드 순서와 `xbb build --report`의 타깃 목록에서 확인한다. 빌드 보고서에서 패키지 모듈에는 `workspaceID`가 없다.

첫 오류부터 외부 검토가 필요하면 `--preflight --to`로 새 폴더에 한 번에 내보낸다. 이때 `--summary-only`가 자동으로 적용된다. 컴파일이나 프로젝트 스크립트를 실행할 필요가 없다.

```bash
run=$(mktemp -d)
xbb inspect "${ws[@]}" --target Client --preflight --to "$run/plan"
xbb review --report "$run/plan"
```

`plan` 폴더에는 익명 검사 기록 `report.json`과 읽기용 `review.md`가 들어간다. 그래프를 읽을 수 있으면 `review.md`에 제품 종류와 설정별 타깃 수 및 발생 건수를 표로 표시하고 `inventory.json`에 같은 집계를 남긴다. 이 폴더만 전달하면 앱이 없는 Mac에서도 검토할 수 있다. 기존 폴더를 덮어쓰지 않는다.

예를 들어 `crossProject.link`가 115개 타깃에서 510건이면 115개 타깃이 다른 프로젝트의 제품을 모두 510번 참조한다. `standalonePlanRejected`는 개별 프로젝트로 해석할 때 거부된 타깃 수다. 다른 프로젝트의 의존성을 찾은 뒤 통과할 수도 있으므로 워크스페이스 빌드의 장애 건수는 `report.json`에서 확인한다.

계획을 완성하지 못하면 보고서를 남기고 종료 코드 1을 반환한다. 워크스페이스를 열거나 대상 타깃을 선택하지 못하면 `setupFailure`에 사유를 분류하며 `checks`는 비어 있다. 타깃별 검사에 들어가면 `checks`에 인벤토리의 `id`와 SDK가 함께 표시된다. 명령 인수나 출력 경로가 잘못된 경우에는 파일을 만들지 못할 수 있다.

- `planned`는 계획을 세운 항목이며 `scripts`는 빌드할 때 실행 권한이 필요한 단계 수다. 스크립트 입출력 경로에 변수를 대입해 보지만 선행 단계가 만들 수 있는 파일 목록은 실행 시점에 읽는다.
- `blocked`는 의존 타깃 오류로 보류한 항목이다. 그 외 오류는 해당 타깃에서 직접 확인했다. `stage`로 설정, 헤더, 소스, 스크립트, 동기화 그룹, 링크, 임베드 등 어느 단계에서 멈췄는지 구분한다. 파일이나 의존성에 해석할 수 없는 플랫폼 필터가 있으면 해당 참조를 따라가지 않고 다른 경로를 계속 검사한다. 필터가 있는 타깃은 실패로 표시하고 실제 빌드에서도 거부한다.
- 타깃 이름과 첫 오류의 상세 메시지는 로컬 파일에만 남긴다. 공유용 파일에는 번호, SDK, 상태, 실패 단계 분류, 스크립트 수와 보류 원인이 된 타깃 번호·SDK가 들어간다. 검사를 통과해도 실제 컴파일과 서명이 실패할 수 있다.

사전 검사, 실제 빌드와 튜닝에서 XBB가 프로젝트나 빌드 오류를 직접 보고한 경우 `origin`에 XBB 소스 파일과 줄 번호가 남는다. 예를 들어 `Project:635`라면 해당 실행 파일을 빌드한 리비전의 `Sources/XBB/Project.swift` 635번째 줄을 확인한다. `xbbID`는 실행 파일의 SHA-256이다. 빌드한 커밋도 따로 기록해 두면 버전에 맞는 소스를 찾기 쉽다. 시스템 오류에는 위치가 없을 수 있다. 외부 도구가 실패하면 XBB가 실패를 감지한 위치가 표시되므로 앱 자체의 오류는 로컬 로그에서 확인한다.

`xbb review`는 보류된 타깃과 SDK 조합에 영향을 많이 준 오류부터 보여 준다. `blockedBy`에는 해당 조합이 기다리는 직접 오류가 들어간다. 여러 경로로 같은 오류에 닿아도 한 번만 센다. 한 타깃이 두 오류에 동시에 막힐 수 있으므로 `blocks`를 합치면 전체 보류 수보다 클 수 있다. 자체 오류가 있는 타깃은 우선 그 오류로 분류한다.

수정 전후에 같은 타깃과 구성으로 저장한 두 계획은 아래와 같이 비교한다. 생성 도구가 타깃 번호를 바꿀 수 있어 전체 타깃 수와 상태·단계별 개수만 비교한다.

```bash
xbb review --report plan.share.json --compare plan.after.json
```

독립 프레임워크가 `Core`라면 아래처럼 시험한다. XBB는 격리된 복사본에서 Swift 파일을 바꾸고 원복한다. 프레임워크를 가져오는 별도 Swift 코드로 모듈과 편집 결과도 검사한다.

```bash
xbb build "${ws[@]}" --target Core --build-dir "$HOME/Builds/Example-Core"
xbb tune "${ws[@]}" --target Core --rounds 5 --candidates whole,batch-2
xbb profile "${ws[@]}" --target Core
xbb export "${ws[@]}" --target Core --to "$HOME/Builds/Core-review"
xbb review --report "$HOME/Builds/Core-review"
xbb build "${ws[@]}" --target Client --build-dir "$HOME/Builds/Example-Client"
```

## 전체 워크스페이스에서 병렬 작업 수 고르기

앱 타깃을 고르면 다른 프로젝트의 의존 제품, 확장과 Watch 앱까지 함께 빌드한다. 다음 예제는 같은 복사본에서 기본 설정과 동시 실행 타깃 수 두 가지를 비교한다. `--rounds 3`이면 예열을 포함해 클린, 수정, 원복 빌드를 모두 36번 실행한다.

```bash
app=(--workspace Example.xcworkspace --target Client --configuration 'Sandbox(Team)' --sdk iphonesimulator)
state="$HOME/Library/Application Support/XBB"
run=$(mktemp -d)
xbb profile "${app[@]}" --verbose --state-dir "$state"
xbb tune "${app[@]}" --rounds 3 --candidates targets-6,targets-16 --state-dir "$state"
xbb profile "${app[@]}" --verbose --state-dir "$state"
xbb build "${app[@]}" --build-dir "$run/products" --state-dir "$state"
xbb export "${app[@]}" --state-dir "$state" --to "$run/review"
xbb review --report "$run/review"
```

셸 단계가 있다면 먼저 내용을 검토한다. 신뢰하는 프로젝트에서만 `profile`, `tune`, `build`에 `--allow-scripts`를 추가한다. XBB는 스크립트를 현재 사용자 권한으로 여러 번 실행할 수 있다. 복사본 안의 명령도 절대 경로나 외부 서비스에 접근할 수 있다. [셸 단계 실행 조건](Benchmarks/Tuist.md#셸-단계와-실행-조건)을 확인한다.

상태와 출력 경로는 복제할 소스 트리 밖에 둔다. 복사본에서 똑같은 입력을 보장할 수 없는 외부 파일은 튜닝에서 거부한다. `profile --verbose`의 T 번호는 빌드 순서 기준이다. `inspect --workspace`의 원본 타깃 ID와 다를 수 있다. 독립 프레임워크를 따로 측정한 경우 일반 앱 빌드에서도 유효한 프로필을 사용할 수 있다.

### 앱에 들어가는 의존 타깃 수정하기

워크스페이스에서는 앱에 포함한 동적 프레임워크, 확장 또는 Watch 앱의 Swift 파일을 지정할 수 있다. 예를 들어 [Tuist 예제](Benchmarks/Tuist.md)의 `Core`를 바꿨을 때 앱 조립까지 얼마나 걸리는지 보려면 앱을 빌드 대상으로 유지하고 `--probe`만 바꾼다. 원래 앱의 측정 기록은 새 실험을 시작하기 전에 내보낸다.

```bash
xbb tune "${app[@]}" --probe Core/Sources/Source.swift --probe-kind body --rounds 3 \
  --candidates targets-2,targets-6 --state-dir "$state"
xbb export "${app[@]}" --state-dir "$state" --to "$run/core-edit"
xbb review --report "$run/core-edit"
```

XBB는 선택한 타깃의 오브젝트가 갱신됐는지, 최종 앱 속 해당 제품의 실행 이미지에 시험 표식이 정확히 반영됐는지 확인한다. 보고서 버전 2의 `probeTarget`, `probeIndex`, `probeKind`는 타깃 번호, 그 안의 Swift 파일 번호와 수정 방식이다. 버전 1은 루트 타깃과 공개 선언 추가 방식을 사용한다. 타깃, 소스, 수정 방식이 다른 실험은 `--compare`로 비교할 수 없다.

## 후보와 선택 기준

| 옵션 | 동작 |
| --- | --- |
| 기본 설정 | 타깃 크기와 빌드 설정을 반영해 모듈 전체 컴파일 또는 증분 컴파일을 선택한다. 모든 실험에 포함한다. |
| `whole` | 각 Swift 타깃을 모듈 단위로 컴파일한다. |
| `incremental` | 각 Swift 타깃에서 파일별 결과와 의존성 그래프를 유지한다. |
| `batch-N` | 앱과 라이브러리에 증분 컴파일을 적용하고 Swift 배치 수를 지정한다. 확장은 기존 모듈 선택 규칙을 유지한다. 실제 배치 수는 가용 작업 수로 제한한다. |
| `balanced-N` | 모듈 전체 컴파일을 선택한 타깃은 유지한다. 증분 타깃은 N개 배치에 분산할 때 가장 큰 배치의 소스 바이트 수가 5% 넘게 줄어들면 Swift 드라이버에 배치용 시드를 전달한다. N은 2에서 128까지다. |
| `T3:batch-6` | `profile --verbose`에서 T3으로 표시된 타깃만 증분 컴파일로 바꾸고 배치 수를 6개로 지정한다. 다른 타깃은 기본 설정을 유지한다. |
| `targets-N` | 의존성이 있는 워크스페이스에서 준비된 타깃을 최대 N개까지 동시에 실행한다. 타깃 내부의 Swift 배치 수는 따로 정한다. |

`--mode balanced`는 최대 다섯 개 배치로 시험한다. 자동 모드는 파일별 모듈을 추적하는 App Intents 앱에도 이 정책을 쓴다. 파일 크기는 실제 컴파일 비용의 추정값이다. [Swift 드라이버의 배치 계획](https://github.com/swiftlang/swift-driver/blob/main/Sources/SwiftDriver/Jobs/Planning.swift)을 예측해 최대 128개 시드를 검토한다. 파일 입력 순서를 바꾸지 않으며 같은 증분 그래프에서는 시드를 다시 고르지 않는다. 적용한 값은 보고서의 `compilation[].batchSeed`에 기록한다.

예를 들어 `--candidates whole,incremental,batch-4,balanced-4`는 네 후보를 같은 앱 그래프에서 비교한다. 측정 순서는 라운드마다 바뀐다. 예열은 통계에서 제외하고, 증분 중앙값에는 변경과 원복 양쪽을 넣는다. 측정값은 XBB 빌드 함수의 경과 시간이다. 프로세스 시작, 소스 복사·전환, 결과 검사와 보고서 저장은 제외한다. 클린 빌드는 프로젝트 산출물과 XBB의 컴파일 상태를 모두 새로 만들며 SDK 모듈 캐시는 공유한다.

다른 작업과 병행할 때는 `xbb tune`에 `--check-load`를 추가한다. 각 빌드가 시작할 때와 끝날 때, 실행 중에는 약 1초마다 macOS에서 같은 사용자의 Xcode, Swift, Clang, Bazel, XBB 빌드 프로세스를 확인한다. 현재 XBB와 그 자식 프로세스는 제외한다. 짧은 작업은 놓칠 수 있고 대기 중인 컴파일러도 감지될 수 있다. CPU 사용량이나 발열을 측정하지는 않는다.

`samples[].activity`에는 `noMatch`, `detected`, `unavailable` 중 하나만 남기며 프로세스 이름이나 ID는 저장하지 않는다. 한 후보의 한 단계에서라도 다른 빌드를 감지했거나 확인에 실패하면 모든 후보에서 그 회차를 통째로 뺀다. 빌드나 서명 검증 실패는 그대로 판정에 반영한다. `review`는 제외한 회차와 원인을 표시하며, `--compare`는 두 보고서 각각에 남은 회차 수나 검사 여부도 보여 준다. 이 옵션을 생략하면 프로세스 목록을 읽지 않는다.

다음은 자동 적용을 위한 XBB의 기본 정책이다.

- 유효한 측정이 3회 미만이면 진단 결과만 남기고 기존 프로필을 유지한다. 유효한 측정이 3회 이상이고 모든 단계에서 검증을 통과한 후보만 적용 대상으로 삼는다.
- 클린 빌드, 수정, 원복, 수정과 원복을 합친 증분 빌드의 중앙값을 각각 기본 설정과 비교한다. 하나라도 느려지면 후보에서 제외한다. 수정이 20% 느려지고 원복이 30% 빨라져도 탈락한다.
- 남은 후보의 클린 빌드와 증분 빌드 상대 단축률을 평균해 3% 이상인 후보 중 가장 큰 개선을 선택한다. 개선이 충분하지 않으면 기본 설정을 유지한다. 이전 보고서(버전 1과 2)는 당시의 클린 빌드와 증분 빌드 기준으로 검증한다.
- 수정 대상으로 고른 제품의 실행 파일에서 변경 표식이 처음에는 없고, 변경 뒤에 나타나고, 원복 뒤에 사라지는지 확인한다. 중첩 번들, 서명 설정, 정규화한 plist, 안정적인 리소스와 빌드 출처도 검사한다. 에셋 카탈로그와 일부 언어 모델 파일은 존재 여부와 크기만 확인한다. 앱 실행과 기능 검사는 따로 진행해야 한다.
- 빌드 실패, 검증 누락, 불완전한 비교로는 프로필을 갱신하지 않는다. 측정 폴더를 준비하다가 실패한 경우에도 가능한 범위에서 실패 상태를 남긴다.

프로필과 최신 측정 기록의 기본 위치는 `~/Library/Application Support/XBB`다. `--state-dir`로 바꿨다면 같은 경로를 이후 명령에도 지정한다. 상태 폴더는 소스 트리 밖에 둔다. 프로젝트 경로, 실제 타깃 이름, 구성, SDK를 기준으로 분리한다. XBB나 툴체인, SDK, 호스트 환경, 타깃 구성 또는 소스 목록이 달라지면 이전 설정을 적용하지 않는다. 보통의 파일 내용 변경은 프로필을 유지한다. 작업 특성이 바뀌면 `tune`을 다시 실행한다.

## 실제 빌드 한 번을 기록하기

`tune`을 돌리지 않아도 `build --report`로 평소 빌드와 실패한 빌드의 기록을 남길 수 있다. 보고서는 기존 파일을 덮어쓰지 않는다. 아래 명령의 `app` 배열은 위의 워크스페이스 예제와 같다. 두 번째 명령을 실행하기 전 실제 작업 중인 파일을 수정하면 변경 빌드를 측정할 수 있다.

```bash
run=$(mktemp -d)
xbb build "${app[@]}" --build-dir "$run/products" --report "$run/initial.json"
xbb build "${app[@]}" --build-dir "$run/products" --report "$run/next.json"
xbb review --report "$run/initial.json" --compare "$run/next.json"
```

실패한 명령도 보고서를 쓸 수 있으면 JSON을 남기고 실패 코드로 종료한다. `xbb review --report "$run/initial.json"`으로 마지막으로 실행한 도구와 종료 코드, 타깃별 시간, 다시 컴파일한 이유를 확인한다. 실행 계획을 만들기 전에 실패하면 타깃 정보는 없을 수 있다. 상세 오류는 빌드한 Mac의 로그에서 확인한다. 빌드 두 번을 비교할 때는 성공한 기록과 같은 타깃 구성이 필요하다. 소스 버전, 머신 부하, 캐시 상태와 수정 내용은 따로 기록한다.

`xbb review`는 같은 도구를 동시에 여럿 실행했을 때 겹친 시간을 한 번만 세어 `active`로 보여 준다. 그중 다른 종류의 도구가 기록되지 않은 구간은 `alone`, 개별 호출 시간의 합은 `cumulative`다. 예를 들어 Swift 컴파일 두 건이 각 4초씩 완전히 겹치면 `active`는 4초, `cumulative`는 8초다. 파일 처리나 프로세스 대기도 포함될 수 있으므로 `alone`은 해당 도구를 없앴을 때 절약되는 시간을 보장하지 않는다.

워크스페이스 빌드가 성공하고 타깃 실행 시간이 모두 기록됐으면 앱부터 마지막으로 종료한 의존 타깃을 거슬러 올라간다. 이 경로의 실행 시간과 타깃이 준비된 뒤 실제로 시작하기까지 걸린 시간을 분리한다. 합계는 전체 경로를 포함하며 세부 정보는 앱 쪽 최대 8개를 표시한다. `ready gaps`가 길면 `targets-N` 후보를 시험하고, 특정 타깃의 컴파일이 오래 걸리면 해당 타깃에서 배치 수를 바꿔 비교할 수 있다.

## 에이전트에 전달할 자료

```bash
xbb export "${args[@]}" --to "$HOME/Builds/Example-review"
xbb review --report "$HOME/Builds/Example-review"
xbb review --report "$HOME/Builds/Example-review" --compare "$HOME/Builds/Example-after"
```

`report.json`과 `review.md`만 전달하면 에이전트는 원본 앱 없이도 `xbb review`로 선택 근거를 다시 계산할 수 있다. 보고서는 버전, 익명화한 타깃과 의존 관계, 입력과 XBB의 식별값, 각 실험의 순서와 시간, 도구별 시작 시점, 재사용 이유, 오브젝트를 다시 쓴 파일 번호와 실패 단계를 담는다. 파일 번호는 증분 모드에서 오브젝트 수정 시각을 기준으로 기록한다. 컴파일러 인수, 원문 로그, 소스 내용, 앱 소스 파일명과 절대 경로는 포함하지 않는다. 허용 목록에 등록된 도구와 스크립트 이름, XBB 구현 파일명, 그래프 규모와 시간, 환경 정보, 해시는 남으므로 공유 전에 확인한다.

다음 문구와 두 파일을 함께 전달할 수 있다.

> 이 XBB 보고서에서 클린 빌드와 변경·원복 빌드의 중앙값을 다시 계산해 주세요. 병렬 도구 시간을 더하지 말고 가장 늦게 끝난 단계와 재컴파일한 타깃을 찾아 주세요. XBB 코드에서 해당 동작을 결정하는 부분을 확인하고, 같은 입력과 후보로 재측정할 수 있는 변경을 제안해 주세요. 한쪽 빌드라도 느려진 변경은 별도로 표시해 주세요.

튜닝 보고서의 `--compare`는 동일한 입력, 그래프, 시험 파일, Swift 및 SDK 버전, 아키텍처와 CPU 수를 가진 두 보고서에서 공통 후보의 시간 변화를 계산한다. 음수는 시간 단축을 뜻한다. 백그라운드 부하, 메모리 압박과 온도는 통제하지 않으므로 작은 차이는 원시 표본과 함께 판단한다.

## 검토 결과로 다음 후보 시험하기

러너스 하트에서는 에이전트가 두 파일을 검토한 뒤 Watch 앱(T1)의 컴파일 시간이 늘어난 점을 발견했다. Watch 앱은 기본 배치 수를 유지하고 iPhone 앱(T3)만 변경하는 후보를 다음과 같이 시험할 수 있다. 다른 프로젝트에서는 `inspect`로 번호를 다시 확인한다. 먼저 이전 결과를 내보낸 다음 동일한 시험 파일로 실행한다. 아래 예시에서는 앞서 사용한 Swift 파일의 상대 경로를 `probe`에 넣는다.

```bash
probe=Sources/ExampleView.swift
xbb tune "${args[@]}" --rounds 3 --candidates T3:batch-6 --probe "$probe"
xbb export "${args[@]}" --to "$HOME/Builds/Example-after"
xbb review --report "$HOME/Builds/Example-after"
xbb review --report "$HOME/Builds/Example-review" --compare "$HOME/Builds/Example-after"
```

두 실험의 후보가 다르면 `--compare`에 공통 기본 설정만 나타날 수 있다. 새 후보의 채택 여부는 같은 실험에서 측정한 기본 설정과 비교해 결정한다.

검토 자료 압축 파일을 푼 폴더에서는 아래 명령으로 실제 실험을 확인할 수 있다. 소스 패키지에서는 `Benchmarks` 폴더에서 실행한다.

```bash
xbb review --report RunnersHeart-XBB
xbb review --report RunnersHeart-Scoped
xbb review --report RunnersHeart-XBB --compare RunnersHeart-Scoped
```

## 러너스 하트에서 재현

이 Mac의 저장소 규칙에 맞춘 실행 예다. Git 출처나 SwiftLint 단계가 있는 프로젝트에서는 깨끗한 Git 저장소를 별도로 복제하고 복제본에서만 시험 커밋을 만든다. 임시 커밋은 외부로 전송하지 않는다.

```bash
app="$HOME/develop/apps/RunnersHeart"
Scripts/build-runners-heart.sh "$app" inspect --verbose
probe=$(git -C "$app" grep -lF '"text.page"' -- '*.swift')
Scripts/build-runners-heart.sh "$app" tune --rounds 3 --candidates batch-6 \
    --probe "$probe"
Scripts/build-runners-heart.sh "$app" profile
Scripts/build-runners-heart.sh "$app"
Scripts/build-runners-heart.sh "$app" export --to "$PWD/new-review"
.build/release/xbb review --report "$PWD/new-review"
```

자동 측정은 Debug 구성과 모든 타깃에 `SWIFT_OPTIMIZATION_LEVEL = -Onone`이 명시된 사용자 정의 구성을 지원한다. XBB에서 지원하지 않는 빌드 단계, 복사본 밖의 소스, 심볼릭 링크나 Git 서브모듈이 있는 입력, 선택한 타깃에만 속한 Swift 파일이 없는 프로젝트는 측정에 실패할 수 있다. 이전 프로필을 우회한 일반 빌드와 `inspect`로 먼저 지원 여부를 확인한다.
