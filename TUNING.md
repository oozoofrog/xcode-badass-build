# 외부 프로젝트에서 XBB 최적화하기

일반 빌드와 측정, 결과 내보내기, 오프라인 검토가 모두 `xbb` 실행 파일 안에 있다. Mac에 설치한 Xcode 도구와 프로젝트가 원래 요구하는 도구를 사용한다. 에이전트, API 키, 네트워크 연결, Python, `eyebuild`는 XBB의 실행 조건에 포함되지 않는다. 프로젝트 자체의 스크립트나 패키지 매니페스트가 외부 프로그램을 부를 수 있으므로 신뢰하는 프로젝트를 사용한다.

## 처음 실행할 때

도구 저장소에서 `swift build -c release`를 실행하고 `.build/release/xbb`를 PATH에 넣는다. 아래 명령은 앱 저장소의 루트에서 실행하는 예다. 프로젝트 이름과 타깃, SDK는 앱에 맞게 지정한다.

```bash
args=(--project Example.xcodeproj --target Example --sdk iphonesimulator)
xbb inspect "${args[@]}" --verbose
xbb tune "${args[@]}" --rounds 5
xbb profile "${args[@]}"
xbb build "${args[@]}" --build-dir "$HOME/Builds/Example"
```

1. `inspect`는 프로젝트에서 해석한 타깃, SDK, 의존 관계, Swift 소스 수, 변경 시험 파일과 후보를 출력한다. `--verbose`를 주면 보고서의 타깃 번호 T와 파일 번호 S에 대응하는 로컬 이름을 볼 수 있다.
2. `tune`은 프로젝트를 임시 폴더에 복사한다. 기본 설정과 후보마다 새 출력 폴더에서 선택한 제품을 빌드한다. 이어서 그 타깃에만 속한 Swift 파일에 고유한 함수를 추가하고 다시 빌드한 뒤, 원래 소스로 되돌려 한 번 더 빌드한다. 원본 저장소에는 시험 코드를 쓰지 않는다.
3. `profile`은 현재 적용할 설정과 마지막 측정 결과를 따로 보여 준다. 일반 `build`는 같은 프로젝트의 유효한 프로필을 자동으로 적용하고 `[profile]`을 출력한다. `--no-profile`, 명시적인 `--mode` 또는 `--jobs`를 사용하면 저장된 설정을 건너뛴다.
4. `export`는 마지막 측정 결과를 새 폴더에 복사한다. 공유 여부는 사용자가 정한다. XBB가 보고서를 전송하지 않는다.

프로젝트에 따라 시간이 꽤 걸릴 수 있다. 기본 후보 두 개와 기본 설정을 각각 예열 1회, 측정 5회씩 실행하면 총 54번 빌드한다. 우선 동작만 확인하려면 다음처럼 후보 한 개를 짧게 시험한다.

```bash
xbb tune "${args[@]}" --rounds 1 --candidates batch-4 --probe Sources/ExampleView.swift
```

`--probe`에는 프로젝트 루트 기준 상대 경로를 쓴다. 메인 앱과 다른 타깃에 동시에 속한 파일은 제외한다. 공유 라이브러리나 위젯을 직접 편집할 때의 성능은 별도 검증이 필요하다.

## 워크스페이스에서 독립 프레임워크 찾기

여러 프로젝트를 생성한 다음 워크스페이스가 있는 경로에서 실행한다. 스킴 이름과 타깃 이름이 다르면 타깃 이름을 사용한다. 같은 이름이 여럿이면 해당 타깃의 `.xcodeproj`를 직접 지정해 단독 빌드를 시도할 수 있다.

```bash
ws=(--workspace Example.xcworkspace --configuration 'Sandbox(Team)' --sdk iphonesimulator)
xbb inspect "${ws[@]}" --target Client > workspace.local.json
xbb inspect "${ws[@]}" --target Client --summary-only > workspace.summary.json
```

- 로컬 보고서의 `targets`에서 `standaloneSwiftFiles`가 있는 항목을 찾는다. 선언된 타깃 의존성이 없고 선택한 구성에서 XBB가 Swift 소스 목록을 읽은 동적 프레임워크다. 실제 컴파일과 링크는 다음 단계에서 검증한다.
- `diagnostics`는 프로젝트 단독으로 해석했을 때의 오류다. 다른 프로젝트가 만든 제품에 의존하면 여기서 거부되어도 워크스페이스 빌드가 가능할 수 있다. `edges`의 `destination`은 대상의 `id`를 가리킨다. `issue`에 `unresolved`나 `ambiguous`가 있으면 해당 제품의 소유 프로젝트부터 확인한다.
- 전체 보고서에는 경로, 제품과 타깃 이름, 스크립트 단계 이름이 들어간다. 외부 검토용 `--summary-only` JSON에는 정해진 분류와 개수만 들어간다. 에러 메시지나 빌드 로그에는 경로가 남을 수 있다.
- 집계는 선언된 전체 참조를 따라간다. 플랫폼 필터와 배포 전용 단계도 집계한다. `features`의 `targets`는 해당 항목이 있는 타깃 수이고 `occurrences`는 발생 건수다. 각 항목은 서로 겹칠 수 있다.

독립 프레임워크가 `Core`라면 아래처럼 시험한다. XBB는 격리된 복사본에서 Swift 파일을 바꾸고 원복한다. 프레임워크를 가져오는 별도 Swift 코드로 모듈과 편집 결과도 검사한다.

```bash
xbb build "${ws[@]}" --target Core --build-dir "$HOME/Builds/Example-Core"
xbb tune "${ws[@]}" --target Core --rounds 5 --candidates whole,batch-2
xbb profile "${ws[@]}" --target Core
xbb export "${ws[@]}" --target Core --to "$HOME/Builds/Core-review"
xbb review --report "$HOME/Builds/Core-review"
xbb build "${ws[@]}" --target Client --build-dir "$HOME/Builds/Example-Client"
```

앱 빌드에서는 각 독립 프레임워크의 유효한 프로필을 적용한다. 전체 워크스페이스를 하나의 튜닝 대상으로 측정하는 기능은 아직 없다. 선택한 타깃의 파일이 프로젝트 폴더 밖에 있으면 복사본에서 같은 입력을 보장할 수 없어 튜닝을 중단한다.

## 후보와 선택 기준

| 옵션 | 동작 |
| --- | --- |
| 기본 설정 | 타깃 크기와 빌드 설정을 반영해 모듈 전체 컴파일 또는 증분 컴파일을 선택한다. 모든 실험에 포함한다. |
| `whole` | 각 Swift 타깃을 모듈 단위로 컴파일한다. |
| `incremental` | 각 Swift 타깃에서 파일별 결과와 의존성 그래프를 유지한다. |
| `batch-N` | 앱과 라이브러리에 증분 컴파일을 적용하고 Swift 배치 수를 지정한다. 확장은 기존 모듈 선택 규칙을 유지한다. 실제 배치 수는 가용 작업 수로 제한한다. |
| `T3:batch-6` | 현재 프로젝트의 `inspect`에서 T3으로 표시된 타깃만 증분 컴파일로 바꾸고 배치 수를 6개로 지정한다. 다른 타깃은 기본 설정을 유지한다. |

예를 들어 `--candidates whole,incremental,batch-4`는 세 후보를 같은 앱 그래프에서 비교한다. 측정 순서는 라운드마다 바뀐다. 예열은 통계에서 제외하고, 증분 중앙값에는 변경과 원복 양쪽을 넣는다. 측정값은 XBB 빌드 함수의 경과 시간이다. 프로세스 시작, 소스 복사·전환, 결과 검사와 보고서 저장은 제외한다. 클린 빌드는 프로젝트 산출물과 XBB의 컴파일 상태를 모두 새로 만들며 SDK 모듈 캐시는 공유한다.

다음은 자동 적용을 위한 XBB의 기본 정책이다.

- 1~2회 측정은 진단용이다. 3회 이상 측정하고 모든 단계에서 검증을 통과한 후보만 적용 대상으로 삼는다.
- 클린 또는 증분 중앙값이 기본 설정보다 늘어나면 탈락한다. 두 시간의 상대 단축률 평균이 3% 이상인 후보 중 가장 큰 개선을 선택한다. 개선이 충분하지 않으면 기본 설정을 유지한다.
- 앱 실행 파일에서 시험 함수가 처음에는 없고, 변경 뒤에 나타나고, 원복 뒤에 사라지는지 확인한다. 중첩 번들, 서명 설정, 정규화한 plist, 안정적인 리소스와 빌드 출처도 검사한다. 에셋 카탈로그와 일부 언어 모델 파일은 존재 여부와 크기만 확인한다. 앱 실행과 기능 검사는 따로 진행해야 한다.
- 빌드 실패, 검증 누락, 불완전한 비교로는 프로필을 갱신하지 않는다. 측정 폴더를 준비하다가 실패한 경우에도 가능한 범위에서 실패 상태를 남긴다.

프로필과 최신 측정 기록의 기본 위치는 `~/Library/Application Support/XBB`다. `--state-dir`로 바꿨다면 같은 경로를 이후 명령에도 지정한다. 상태 폴더는 소스 트리 밖에 둔다. 프로젝트 경로, 실제 타깃 이름, 구성, SDK를 기준으로 분리한다. XBB나 툴체인, SDK, 호스트 환경, 타깃 구성 또는 소스 목록이 달라지면 이전 설정을 적용하지 않는다. 보통의 파일 내용 변경은 프로필을 유지한다. 작업 특성이 바뀌면 `tune`을 다시 실행한다.

## 에이전트에 전달할 자료

```bash
xbb export "${args[@]}" --to "$HOME/Builds/Example-review"
xbb review --report "$HOME/Builds/Example-review"
xbb review --report "$HOME/Builds/Example-review" --compare "$HOME/Builds/Example-after"
```

`report.json`과 `review.md`만 전달하면 에이전트는 원본 앱 없이도 `xbb review`로 선택 근거를 다시 계산할 수 있다. 보고서는 버전, 익명화한 타깃과 의존 관계, 입력과 XBB의 식별값, 각 실험의 순서와 시간, 도구별 시작 시점, 재사용 이유, 오브젝트를 다시 쓴 파일 번호와 실패 단계를 담는다. 파일 번호는 증분 모드에서 오브젝트 수정 시각을 기준으로 기록한다. 컴파일러 인수, 원문 로그, 소스 내용, 앱 소스 파일명과 절대 경로는 포함하지 않는다. 허용 목록에 등록된 도구와 스크립트 이름, XBB 구현 파일명, 그래프 규모와 시간, 환경 정보, 해시는 남으므로 공유 전에 확인한다.

다음 문구와 두 파일을 함께 전달할 수 있다.

> 이 XBB 보고서에서 클린 빌드와 변경·원복 빌드의 중앙값을 다시 계산해 주세요. 병렬 도구 시간을 더하지 말고 가장 늦게 끝난 단계와 재컴파일한 타깃을 찾아 주세요. XBB 코드에서 해당 동작을 결정하는 부분을 확인하고, 같은 입력과 후보로 재측정할 수 있는 변경을 제안해 주세요. 한쪽 빌드라도 느려진 변경은 별도로 표시해 주세요.

`--compare`는 동일한 입력, 그래프, 시험 파일, Swift 및 SDK 버전, 아키텍처와 CPU 수를 가진 두 보고서에서 공통 후보의 시간 변화를 계산한다. 음수는 시간 단축을 뜻한다. 백그라운드 부하, 메모리 압박과 온도는 통제하지 않으므로 작은 차이는 원시 표본과 함께 판단한다.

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
