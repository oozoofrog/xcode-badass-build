# 러너스 하트 빌드 시간

## 2026년 12월 21일

XBB `d49dd2d`의 릴리스 실행 파일로 측정했다. Swift 한 파일을 바꾼 빌드가 목표인 3배를 넘었다. **클린 빌드는 1.55배로 목표에 못 미쳤다.** 무변경 재빌드는 별도로 집계했다.

| 빌드 | 측정 쌍 | xcodebuild 중앙값 (범위) | XBB 중앙값 (범위) | 단축률 | 배수 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 클린 | 6 | 17.565초 (16.877–18.558) | 11.328초 (10.871–13.560) | 35.5% | 1.55배 |
| Swift 파일 한 개 수정·원복 | 6 | 5.546초 (5.506–6.173) | 1.673초 (1.643–1.774) | 69.8% | 3.32배 |
| 무변경 | 6 | 4.544초 (3.985–5.705) | 0.801초 (0.722–0.980) | 82.4% | 5.67배 |

[클린·무변경 기록](RunnersHeart-Balanced/RunnersHeart.json)과 [변경·원복 기록](RunnersHeart-Balanced/RunnersHeart-Incremental.json)은 같은 앱 커밋과 XBB 실행 파일을 사용했다. 앱의 원본 커밋과 파일명은 가렸다. 아래 측정 방법을 따랐으며 클린 빌드는 예열 후 여섯 쌍을 측정했다. 약 2초마다 다른 빌드 잠금과 프로세스를 확인했고 측정 구간에 겹친 빌드는 감지되지 않았다. 그 밖의 배경 작업이나 발열은 통제하지 않았다. 앞선 클린 측정 때는 빌드 폴더의 용량 조회가 겹쳐 여섯 쌍을 모두 다시 측정했다.

클린 빌드에서 두 앱의 Swift 소스를 파일 크기에 따라 배치하고 최초 모듈 생성과 오브젝트 생성을 겹쳐 실행했다. 변경과 원복 때마다 iPhone 앱의 161개 입력 중 한 개만 다시 컴파일했다. 나머지 세 타깃의 컴파일 결과를 그대로 썼다. 부분 모듈의 선언과 문서가 같고 소스 위치 정보를 갱신할 수 있을 때만 기존 Swift 모듈을 재사용한다. 위치 정보 해석이 불가능하거나 선언이 바뀌면 모듈을 다시 만든다.

### 배치 수에 따른 차이

별도의 [튜닝 기록](RunnersHeart-Balanced/report.json)에서는 XBB만 실행했다. 시험 함수의 본문을 수정한 뒤 원복하고, 다섯 설정마다 예열 한 회와 본측정 세 회를 실행했다. 클린 20회와 변경·원복 40회의 서명, 제품 구성과 실행 파일 표식을 확인했다.

| 배치 수 | 클린 중앙값 | 변경·원복 중앙값 |
| --- | ---: | ---: |
| 5개 (기본값) | 10.412초 | 1.688초 |
| 4개 | 10.219초 | 1.732초 |
| 6개 | 10.751초 | 1.762초 |
| 7개 | 10.043초 | 1.719초 |
| 8개 | 10.525초 | 1.727초 |

7개로 나눴을 때 클린 빌드가 가장 빨랐다. 네 후보 모두 증분 중앙값이 늘어 기본값을 유지했다. 이 실험의 시험 함수와 비교 대상은 위의 Xcode 비교와 다르다.

```bash
python3 Scripts/check-performance.py --directory Benchmarks/RunnersHeart-Balanced
.build/release/xbb review --report Benchmarks/RunnersHeart-Balanced
```

## 2026년 12월 19일

2026년 12월 19일 러너스 하트 3.1.0 (105)에서 측정했다. 클린 빌드와 Swift 파일 하나를 수정한 증분 빌드 모두 단축됐다. **두 경우 모두 기존 시간의 3분의 1이라는 목표에는 미달했다.** 무변경 재빌드는 별도 참고값이다.

| 빌드 | 측정 쌍 | xcodebuild 중앙값 (범위) | XBB 중앙값 (범위) | 단축률 | 3배 목표 시간 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 클린 | 5 | 18.398초 (17.672–19.014) | 12.815초 (12.236–13.315) | 30.3% | 6.133초 |
| Swift 파일 한 개 변경 | 6 | 5.684초 (5.602–5.730) | 3.307초 (3.285–3.382) | 41.8% | 1.895초 |
| 무변경 | 5 | 4.316초 (3.947–4.499) | 0.816초 (0.744–1.071) | 81.1% | 참고용 |

[클린·무변경 기록](RunnersHeart.json)과 [증분 기록](RunnersHeart-Incremental.json)에 실행 순서, 초 단위 경과 시간, 컴파일러 및 도구 식별값, SwiftLint 결과와 검증 종료 코드를 남겼다. 단축률은 각 도구의 중앙값을 구한 뒤 `100 × (1 − XBB 시간 / xcodebuild 시간)`으로 계산했다.

공개 기록에서는 비공개 앱의 커밋과 Swift 파일명을 각각 `revision-A`와 `revision-B`, `file-000`부터 시작하는 파일 번호로 대체하고 로컬 로그 폴더명을 제외했다. 측정 시간과 검증 결과는 원본과 같다.

## 측정 방법

Apple M4 Pro 12코어, 메모리 24GB, macOS 27.3, Xcode 27.3 (27C47), Apple Swift 6.4.4, iOS 및 watchOS 시뮬레이터 SDK 27.3을 사용했다. 앱은 arm64 Debug, XBB 자체는 SwiftPM의 최적화 빌드다. 비교할 두 명령은 같은 Mac에서 순서를 바꾸며 하나씩 실행했다. 외부 빌드 잠금 대기, 체크아웃 전환, 결과 검사는 시간에서 뺐다. 명령 시작, 프로젝트 해석, SwiftLint, 빌드 출처 생성, 앱 조립과 서명은 시간에 포함했다.

- 클린 빌드 전 한 쌍을 예열했다. 매회 빈 DerivedData와 빈 XBB 출력 경로에서 시작했다. 양쪽 모두 SDK 모듈 캐시는 유지했다. 새 Mac에서 처음으로 SDK를 준비하는 비용은 측정하지 않았다.
- 증분 빌드는 독립된 임시 복제본 두 개를 사용했다. `file-000` 안의 문자열 `text.page`만 `text.page.xbbProbe`로 바꾼 측정용 커밋을 복제본에 만들었다. 첫 빌드와 변경·원복 한 쌍을 제외한 뒤 변경 3회와 원복 3회를 측정했다. 두 실행 파일에서 매회 표식의 존재 또는 부재를 검사했다. 원본 저장소는 변경하지 않았다.
- 무변경 빌드는 각 클린 빌드가 끝난 경로에서 소스 수정 없이 한 번 더 실행했다. 두 앱의 빌드 ID와 시각은 매번 갱신했다.

Xcode에서 코드 커버리지, 인덱스 저장, 별도 Debug 동적 라이브러리, 명시적 모듈 생성을 껐다. 양쪽 모두 `-Onone`과 디버그 정보를 사용했다. Xcode는 현지화 추출 파일, Objective-C 호환 헤더, 직렬화한 진단 등 IDE용 파일도 생성한다. XBB는 시뮬레이터 앱 패키지에 필요한 작업에 집중한다. 이 수치는 같은 앱을 만드는 명령의 전체 경과 시간을 비교한 결과다.

## 결과 확인

비교한 모든 빌드에서 SwiftLint 0.65.1이 466개 파일을 검사했다. SwiftLint 위반과 빌드 경고, 오류는 모두 0건이었다. 원본 Swift 파일의 타깃별 소속 414건과 생성된 Swift 파일 7건을 Xcode의 소스 목록과 대조했다.

| 타깃 | 원본 소속 | 생성 파일 | Swift 파일 한 개 변경 시 동작 |
| --- | ---: | ---: | --- |
| RunnersHeart | 159 | 2 | `file-000`만 다시 컴파일, 나머지 160개 입력 생략 |
| RunnersHeartBeat Watch App | 153 | 2 | 코드 재사용 |
| RunnersWidgetExtension | 59 | 2 | 코드 재사용 |
| RunnersWatchWidgetExtension | 43 | 1 | 코드 재사용 |

[검증 스크립트](../Scripts/verify-runners-heart.py)는 네 번들의 구성, 서명, Mach-O 플랫폼과 최소 OS 및 SDK, 시뮬레이터 권한, Info.plist, 세 언어의 문자열, 에셋, 개인정보 처리 명세, MateClips.pack, App Intents 및 Git 출처를 비교한다. 빌드 ID, 시각, 학습 시각과 로케일 순서 등 빌드마다 달라지는 값은 분리한다. 실행 파일의 바이트는 서로 다르다. 설치, 실행, UI, 운동 기록, 실기기 연동과 모든 코드 변경 패턴은 검증하지 않았다.

첫 클린 측정에서 Xcode는 SwiftCompile 작업 48개에 합계 107.53초를 기록했다. 병렬 작업 시간을 더한 값이므로 표의 경과 시간과 직접 비교할 수 없다. XBB는 앱 두 개의 Swift 작업을 동시에 실행했고 각각 11.78초와 11.88초가 걸렸다. 증분 측정에서도 iPhone 타깃의 Swift 모듈 생성과 링크 비용이 남았다.

## 재현

도구 저장소에서 실행한다. `eyebuild`가 외장 볼륨에 측정용 복제본과 로그를 만든다. 예시에서는 기존 기록을 보존하려고 새로운 폴더에 결과를 저장한다.

```bash
Scripts/build-tool.sh
root="$PWD"
report="$root/.audit/repeat"
cd "$HOME/develop/apps/RunnersHeart"
eyebuild run xbb-full -- python3 "$root/Scripts/benchmark-runners-heart.py" \
  --xbb "$root/.build/release/xbb" --runs 6 --evidence "$report/RunnersHeart.json"
eyebuild run xbb-edit -- python3 "$root/Scripts/benchmark-incremental.py" \
  --xbb "$root/.build/release/xbb" --runs 6 --evidence "$report/RunnersHeart-Incremental.json"
python3 "$root/Scripts/check-performance.py" --directory "$report"
```

[성능 검사](../Scripts/check-performance.py)는 두 시나리오 모두 3배 이상이면 0, 목표 미달이면 1, 증거가 불완전하면 2를 반환한다. 제공된 측정 기록의 기본 검사 결과는 1이다. `--require-speedup 1`은 두 경우 모두 기존보다 빨라졌는지만 판정한다.

## XBB 자체의 자동 튜닝 결과

위 표는 자동 튜닝을 추가하기 전에 측정한 Xcode와 XBB의 비교다. 도구 변경 후에는 [새 XBB의 에이전트 검토 자료](RunnersHeart-XBB/review.md)와 [측정 원본](RunnersHeart-XBB/report.json)을 별도로 만들었다. 2026년 12월 20일 같은 러너스 하트 커밋에서 XBB의 기본 설정과 6개 배치 설정을 비교했다. 이 실험은 Swift 파일의 끝에 시험 함수를 추가한 뒤 원복한다. 앞의 문자열 변경 실험과 측정 구간 및 변경 내용이 다르므로 두 표의 시간을 직접 비교하지 않는다.

| 설정 | 클린 중앙값 | 변경·원복 중앙값 | 판정 |
| --- | ---: | ---: | --- |
| 기본 | 12.096초 | 4.264초 | 유지 |
| 배치 6개 | 13.854초 | 4.250초 | 클린 시간이 늘어 탈락 |

예열 한 라운드와 본시험 세 라운드에서 각 후보로 클린, 변경, 원복을 실행했다. 24회 모두 서명과 시험 함수 검사를 통과했고 SwiftLint 위반과 빌드 경고가 없었다. 프로필 적용 뒤 별도 빌드로 만든 네 번들도 기존 Xcode 결과와 대조했다. [재현 방법](../TUNING.md)을 참고한다.

## 에이전트 검토 뒤 타깃별로 재측정한 결과

첫 [검토 자료](RunnersHeart-XBB/review.md)를 읽은 별도 에이전트가 Watch 앱(T1)의 Swift 컴파일 시간이 길어진 점을 확인했다. 이 제안에 따라 XBB에 타깃별 배치 옵션을 추가하고, Watch 앱은 5개로 유지한 채 iPhone 앱(T3)만 6개로 바꿨다. 두 위젯은 계속 모듈 단위로 컴파일했다. 시험 파일은 두 실험 모두 메인 앱의 S31이다.

| 설정 | 클린 중앙값 | 변경·원복 중앙값 | 판정 |
| --- | ---: | ---: | --- |
| 기본 설정 | 11.906초 | 4.340초 | 유지 |
| `T3:batch-6` | 12.993초 | 4.353초 | 두 중앙값 모두 증가해 탈락 |

[재측정 원본](RunnersHeart-Scoped/report.json)과 [검토 요약](RunnersHeart-Scoped/review.md)에 예열을 포함한 24회 기록이 있다. 첫 예열의 기본 클린 빌드는 45.797초였다. 두 후보 모두 예열 한 라운드를 제외하고 본시험 세 라운드를 사용했다. 24회 모두 검증을 통과했고 SwiftLint 위반과 빌드 경고는 없었다. 이 실험에서 iPhone 앱만 바꿨을 때 클린 빌드 중앙값이 기본 설정보다 1.087초 길어졌고 변경·원복 차이는 0.013초였다. 작은 차이는 측정 환경의 영향을 받을 수 있다.

두 실험은 앱 입력과 시험 파일이 같고 XBB 실행 파일은 다르다. 공통으로 측정한 기본 설정의 클린 빌드 시간은 1.57% 줄고 증분 시간은 1.78% 늘었다. 이 차이만으로 도구 변경의 효과를 판단하지 않는다. 각 실험에서 함께 측정한 기본 설정을 기준으로 후보를 판정했다.

```bash
.build/release/xbb review --report Benchmarks/RunnersHeart-Scoped
.build/release/xbb review --report Benchmarks/RunnersHeart-XBB --compare Benchmarks/RunnersHeart-Scoped
```

### 다음 검토 항목

두 번째 보고서를 독립적으로 검토한 에이전트도 같은 중앙값을 계산하고 기본 설정을 선택했다. 타깃별 배치 수를 바꾼 실험에서 Watch 앱의 클린 빌드 `swiftc` 시간 중앙값이 10.877초에서 11.966초로 늘었다. Watch 앱 자체의 설정은 그대로였다. 동시에 실행되는 iPhone과 Watch 컴파일이 자원을 두고 경쟁했을 가능성이 있다. 원인을 확인하려면 [ModernBuild.swift](../Sources/XBB/ModernBuild.swift)에서 두 작업을 함께 시작할 때 [Compiler.swift](../Sources/XBB/Compiler.swift)가 각각 전달하는 `-j`의 합을 제한한 후보를 같은 조건에서 비교한다. 이번 실험으로 자원 경쟁이 원인이라고 단정할 수는 없다.

## 프로젝트 분석 최적화 전후

같은 러너스 하트 커밋에서 XBB 실행 파일을 번갈아 실행했다. 프로필을 저장하지 않은 별도 상태 폴더를 사용했다. 각 명령에서 예열 두 쌍을 제외하고 프로세스 시작부터 종료까지 20쌍을 측정했다. `inspect` 중앙값은 48.24ms에서 41.74ms로, `profile`은 41.40ms에서 35.99ms로 줄었다. 두 버전의 타깃과 소스 목록은 같았다.

[이전 측정](RunnersHeart-Scoped/report.json)과 [변경 후 측정](RunnersHeart-Optimized/report.json)에서 빌드마다 Swift 컴파일러를 찾는 횟수는 2회에서 1회로 줄었다. SDK 경로는 각각 조회했다. 각 실행 파일로 예열 한 라운드와 본시험 세 라운드를 진행했다.

| 기본 설정 | 클린 중앙값 | 변경·원복 중앙값 |
| --- | ---: | ---: |
| 변경 전 | 11.906초 | 4.340초 |
| 변경 후 | 11.870초 | 4.280초 |

두 버전의 앱 빌드는 따로 측정했다. Swift 컴파일 시간도 달라져 전체 빌드 시간 차이를 이 변경의 효과로 단정하기 어렵다.

```bash
.build/release/xbb review --report Benchmarks/RunnersHeart-Scoped --compare Benchmarks/RunnersHeart-Optimized
```
