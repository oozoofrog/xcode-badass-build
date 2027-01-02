# XBB와 xcodebuild의 macOS Debug 빌드 비교

[compare-native.py](../Scripts/compare-native.py)는 한 프로젝트를 여러 도구로 빌드한다. 각 단계에서 앱 서명과 번들 ID, 실행 결과, 리소스 내용을 검사한다. 비교 대상은 터미널에서 실행하는 `xbb build`와 `xcodebuild`다. `--baseline`으로 기존 XBB를 함께 측정할 수 있다.

## 재현 방법

Xcode가 선택된 Mac에서 저장소 루트를 작업 폴더로 쓴다. 다음 예에서는 두 도구의 작업 수를 1로 제한한다. `--output`은 새 경로여야 한다.

```bash
Scripts/build-tool.sh --committed
work=$(eyebuild dir native-benchmark)
eyebuild lock native-sampler -- xcrun swiftc -O Scripts/proctree-sampler.swift -o "$work/sampler"
eyebuild lock native-self-test -- "$work/sampler" --self-test
eyebuild lock native-compare -- python3 Scripts/compare-native.py \
  --xbb .build/release/xbb --sampler "$work/sampler" --output "$work/plain" \
  --jobs 1 --rounds 6 --files 32 --check-load
```

`--packages`를 추가하면 임시 Git 저장소 하나에 Swift 패키지를 만들고 커밋을 고정한다. 앱이 같은 패키지의 제품 세 개를 함께 링크한다. 이 경우에도 `--output`은 새 경로로 지정한다. 원격 저장소에 접속할 필요가 없다.

## 측정과 검증

- 수집기는 기본 10ms 간격으로 프로세스 트리를 읽는다. 짧은 빌드에서 CPU 시간 누락이 잦으면 `--interval-ms 2`로 간격을 줄일 수 있다. 간격이 짧을수록 측정 자체의 부하가 커진다. 비교할 때는 같은 간격을 쓰고 `results.json`의 `interval_ms`를 확인한다.
- `xbb project init`, `export`, `apply`로 프로젝트를 준비한다. 준비 시간과 실행 결과 검사는 측정에서 제외한다. 두 도구 모두 같은 아키텍처와 Debug 설정을 쓴다. 인덱스 저장과 디버그 전용 동적 라이브러리는 끈다.
- 첫 회는 예열한다. 두 도구라면 2의 배수, 세 도구라면 6의 배수만큼 측정해야 모든 실행 순서가 같은 횟수로 나온다. 부하 때문에 제외한 회차가 있으면 실제 순서를 다시 확인한다.
- 매회 새 제품 폴더에서 시작한다. 매번 내용이 다른 텍스트 리소스를 넣고 XBB의 컴파일·리소스 처리 로그를 확인한다. 공용 SDK 캐시와 운영체제 파일 캐시는 유지한다.
- Swift 파일 하나의 숫자를 같은 길이로 바꾸고 다시 빌드한다. 다음에 입력을 유지한 채 빌드하고, 마지막에 원래 값으로 돌린다. 편집과 원복의 시간은 따로 집계한다. 매번 결과 실행 파일이 예상한 합을 출력해야 한다.
- `wall_seconds`는 명령을 시작하고 마칠 때까지의 경과 시간이다. `wait4_total_cpu_seconds`는 회수한 프로세스의 사용자 CPU 시간과 시스템 CPU 시간을 더한 값이다. `tree_peak_footprint_mb`는 10ms 간격으로 관측한 프로세스 트리의 동시 메모리 사용량 합계 중 최댓값이다. 별도 서비스에서 소비한 CPU나 메모리는 누락될 수 있다. 짧게 실행되는 프로세스와 두 시점 사이의 순간 최대값도 놓칠 수 있다.
- `--check-load`는 메모리 압력이 정상이 아니거나 외부 빌드·테스트 활동을 감지한 회차 전체를 제외한다. 시작 직전과 종료 직후에는 모든 사용자의 프로세스를 확인하고, 측정 중에는 현재 사용자의 프로세스를 확인한다. 두 시점에 모두 있던 감시 대상 프로세스의 CPU 시간 증가량을 합산한다. 합계가 0.02초와 경과 시간의 2% 중 큰 값을 초과하면 외부 활동으로 판정한다.
- `xcodebuild`가 대기하는 동안에도 `xctest`는 CPU를 사용할 수 있다. 두 프로세스를 모두 감시하려면 위 명령으로 수집기를 다시 빌드한다. 이전 기록에 `xctest`의 CPU 시간이 없으면 테스트와 겹친 회차를 다시 측정한다. 표본 사이에 끝난 작업이나 다른 이름으로 실행되는 테스트는 놓칠 수 있다.
- 샘플링한 CPU 시간과 `wait4`의 차이가 큰 쌍은 해당 단계의 CPU 중앙값에서 양쪽 모두 제외한다. 두 값이 모두 0.05초 미만이면 상대 오차를 기준으로 제외하지 않는다. `missed_proc_reads`로 프로세스 정보 조회 누락 수를 남긴다.

`results.json`에서 `complete`가 참이고 `surviving_rounds`가 1 이상인지 확인한다. `balanced_order`는 도구별 실행 순서가 같은 횟수로 남았는지 표시한다. `order_counts`로 순서별 횟수를 확인한다. `omitted`는 예열과 부하로 제외한 회차, `cpu_omitted`는 단계별 CPU 집계에서 추가로 제외한 회차다. 도구별 실행 파일 해시와 Xcode 버전을 측정 전후에 비교한다. 원시 로그와 샘플에는 이 Mac의 경로가 남으므로 공유하기 전에 확인한다.
