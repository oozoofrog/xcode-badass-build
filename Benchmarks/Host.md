# Host benchmark · 27 December 2026

**Strict golden passed 14/14. The calibrated xbb is live.** The targeted performance run was interrupted after the first App3 cold build. Six completed pairs each for SwiftPM and WeatherDesk showed lower median wall time with the default wrapper. These observations are provisional. CAS remains opt-in.

## Live cutover

The host was a Mac16,11 with 8 performance and 4 efficiency cores, 24 GiB of RAM and macOS 27.3. The harness ran at `28ca28a1c35d4abfd19fd3ecc449ee7cf5fd2196`. The installer checked the pinned digest, then atomically replaced xbb. The relative `eyebuild -> xbb` link and the verified legacy backup and checksum remained intact. Neither the shell nor launchd supplied a global CAS override.

| Subject | SHA-256 |
|---|---|
| A · legacy backup | `937f6da9da1fd34e762c0ed73fd0b6a3bc838e3a586b1c8be6bc78ca9166b2c7` |
| B · live xbb as eyebuild, governor on and CAS off | `0d092c2e890bfef70b73686b465e53d34ad745f62482f822da64fc2317a6005c` |

The standalone `golden-strict-receipt.json` records both digests, strict mode, no busy-host allowance and `qualifies_cutover=true`. The Step 14 console timings below cover 100 interleaved directory lookups per executable at one-minute load 4.54. B passed the strict p50 target of less than 15 ms.

| Directory lookup | p50 ms | p95 ms | p99 ms |
|---|---:|---:|---:|
| A | 6.59 | 7.63 | 7.94 |
| B | 7.08 | 8.12 | 10.56 |

## Calibrated default · partial targeted run

The collector used `--targeted-core` from 09:32 to 09:53 KST. The owner authorized `max_start_swap_pct=60.0%` and `max_start_loadavg_1m=5.0`. Preflight passed at 44.02% swap and load 4.63. The protocol still required initial and final VM pressure 1, normal pressure throughout single builds, swap growth ≤256 MiB, no external build activity, nominal thermals, AC power, low-power mode off and at least 40 GiB free.

### Completed measurements

**Provenance for both tables** — provisional in-flight console read prior to cleanup — raw sample JSON not retained. Each fixture ran six alternating A/B and B/A pairs after warmup. S1 used fresh build purposes and warm pools. The first table uses the collector observer’s pre-cleanup medians of `wrapper_wall_seconds`. Spread is (maximum − minimum) / median. Individual minima and maxima were not retained.

| Scenario | A wall s | B wall s | B/A | A spread | B spread |
|---|---:|---:|---:|---:|---:|
| F1.S1 | 8.077356 | 7.243506 | 0.8968 | 8.87% | 16.69% |
| F2.S1 | 2.226146 | 2.134671 | 0.9589 | 17.94% | 9.30% |

F1.S1 met the 10% A spread limit. Targeted mode treats F2.S1 spread as diagnostic only. The second table uses the CTO’s 09:50 KST console readings. Its A wall values differ from the first table by less than 1 ms. Ratios in this table use the displayed medians.

| Scenario | Metric | A | B | B/A |
|---|---|---:|---:|---:|
| F1.S1 SwiftPM | Wall s | 8.078 | 7.244 | 0.8968 |
| F1.S1 | wait4 CPU s | 37.148 | 29.103 | 0.7834 |
| F1.S1 | Tree peak MiB | 2355.9 | 1290.4 | 0.5477 |
| F2.S1 WeatherDesk | Wall s | 2.227 | 2.135 | 0.9587 |
| F2.S1 | wait4 CPU s | 4.553 | 4.508 | 0.9901 |
| F2.S1 | Tree peak MiB | 666.4 | 584.6 | 0.8773 |

Commit `7df1442` removed the reclaimable-memory throttle under normal VM pressure. The uncontended 12-core regression test verifies 12 jobs with no injection even at 0 or 5 GiB reclaimable. A second active build now gets a half-cap CPU floor before pressure and thermal scaling. The live wall medians are close to the earlier governor-disabled measurements below. The sessions used different binaries and were run at different times, so the medians alone cannot isolate the effect of the governor.

### Interrupted measurements

**Interrupted at F3.S1[0] when parallel host workloads resumed.** The last scratch snapshot showed 38 sampler records, including the first App3 A leg. No paired F3.S1 result survived. F3.S2 and the two-seat S5 rerun were not measured. The collector timed out after 300 seconds at `1_external_build_activity` and exited 2. Its cleanup removed the samples. The archived `host-bench-targeted-core.incomplete.json` contains only failure metadata.

The targeted evaluator returned INCOMPLETE because the stub lacks the internal golden record. No combined C1–C4 or P1–P3/P7 verdict is available. The micro measurements were not retained. Step 14 directory lookup and P1 trivial-child launch are different workloads. P8 passed in Phase 1 with all five stall tests in the host suite. Phase 1 recorded 321 XCTest passes, one skip and zero failures per configuration.

## Earlier full matrix · diagnostic results

At `60c5ba8`, the collector measured 240 build legs. The archived `host-bench-qualified.public.json` contains all samples. **The session was invalid for qualification** because F2.S1 A spread reached 12.65% against the full-matrix 10% limit. F1 and F3 spreads were 4.00% and 3.44%. The diagnostic evaluation used the repaired ad-hoc signing comparison and bypassed the invalid-session and spread checks in memory. It passed correctness, found five B0 regression breaches and classified G3 as **ineffective**. The official result remains INCOMPLETE.

A was the same legacy executable. B0 disabled the governor and CAS. B1 enabled CAS. S5 used the previous default B. All three used SHA-256 `ce947f40e31dcc491ecbd48b53efec22ab19cf59a9a5a0cdcea84ec2f49c240c`.

### Single builds · 216 legs

F1 builds the Swift package, F2 builds WeatherDesk for macOS and F3 builds App3 for iOS. S1 is cold with warm pools, S2 edits and reverts one file, S3 repeats without changes and S4 builds from a separate checkout. Each combination ran six times per subject, rotating A/B0/B1, B0/B1/A and B1/A/B0 twice. Cells show median wall seconds [minimum–maximum]. Ratios use unrounded medians.

| Scenario | A | B0 | B1 | B0/A | B1/A |
|---|---:|---:|---:|---:|---:|
| F1.S1 | 8.013 [7.923–8.243] | 7.198 [7.115–7.598] | 10.050 [9.216–11.644] | 0.8983 | 1.2541 |
| F1.S2 | 2.569 [2.530–2.754] | 2.692 [2.533–2.885] | 3.255 [3.095–3.437] | 1.0479 | 1.2673 |
| F1.S3 | 1.192 [1.171–1.329] | 1.157 [1.129–1.367] | 1.133 [1.128–1.306] | 0.9707 | 0.9509 |
| F1.S4 | 8.099 [7.861–9.019] | 7.438 [7.260–8.028] | 10.304 [9.182–11.623] | 0.9184 | 1.2723 |
| F2.S1 | 2.206 [2.067–2.346] | 2.141 [2.008–2.235] | 2.441 [2.350–2.611] | 0.9705 | 1.1063 |
| F2.S2 | 1.764 [1.737–1.947] | 1.694 [1.678–1.817] | 1.847 [1.683–2.035] | 0.9607 | 1.0474 |
| F2.S3 | 1.242 [1.163–1.344] | 1.234 [1.076–1.240] | 1.178 [1.080–1.264] | 0.9935 | 0.9485 |
| F2.S4 | 2.189 [2.025–2.237] | 2.092 [1.987–2.212] | 2.473 [2.437–2.538] | 0.9556 | 1.1300 |
| F3.S1 | 23.607 [23.041–23.854] | 23.556 [22.875–25.153] | 36.192 [31.076–36.929] | 0.9978 | 1.5331 |
| F3.S2 | 6.685 [6.420–6.921] | 6.479 [6.335–6.604] | 4.764 [4.699–6.896] | 0.9691 | 0.7127 |
| F3.S3 | 4.165 [3.789–4.914] | 4.094 [3.861–4.227] | 4.051 [3.790–4.209] | 0.9830 | 0.9727 |
| F3.S4 | 23.921 [23.592–25.990] | 23.426 [22.915–25.432] | 36.923 [36.086–39.623] | 0.9793 | 1.5436 |

### S5 · 24 legs

Six alternating pairs ran F1 and F2 concurrently on separate seats. The earlier default cut summed tree peaks by 67.1% and wait4 CPU by 32.0%, while pair wall time increased 19.9%. That wall increase missed P7 even though memory and pressure met their targets.

| Scenario | Metric | A | B | B/A |
|---|---|---:|---:|---:|
| F1 + F2 | Pair wall s | 8.630 [8.274–9.171] | 10.349 [9.205–11.275] | 1.1992 |
| F1 + F2 | Overlap s | 2.412 [2.254–2.896] | 2.498 [2.124–3.015] | 1.0354 |
| F1 + F2 | Sum of peaks MiB | 2977.292 [2860.644–3116.097] | 979.180 [928.570–1094.461] | 0.3289 |
| F1 + F2 | Max wrapper MiB | 4.047 [3.954–4.094] | 4.375 [4.235–4.454] | 1.0811 |
| F1 + F2 | Pressure peak | 1.000 [1.000–1.000] | 1.000 [1.000–1.000] | 1.0000 |
| F1 + F2 | Sampler CPU s | 37.790 [36.939–39.537] | 23.994 [22.878–24.422] | 0.6349 |
| F1 + F2 | wait4 CPU s | 42.940 [42.288–44.199] | 29.192 [28.824–29.432] | 0.6798 |
| F1 + F2 | Purpose GiB | 0.12809 [0.12757–0.12862] | 0.10533 [0.10533–0.10533] | 0.8223 |

### Why CAS stays opt-in

- **P1–P3.** Trivial-child launch p50 was 18.060 ms for B versus 53.178 ms for A (0.3396×). B missed the 15 ms ceiling. The 1 GiB capture used 4.125 MiB of wrapper memory. Silent-child wrapper CPU was 0.01054 s over 60.097 s. P2 and P3 met their limits.
- **P4.** Both S4 wall and sampler CPU ratios had to be ≤0.70. F2 recorded 1.1300 and 0.9379, F3 recorded 1.5436 and 0.8044. Wall ratios above 0.90 triggered the ineffective classification.
- **P5.** F3.S2 wall time fell 28.7%, yet F1.S2 wall reached 1.2673× and F2.S2 wall and CPU reached 1.0474× and 1.1631×. Each exceeded 1.03.
- **P6.** F2 and F3 cache growth exceeded 1.5 times the median B1 cold purpose size while staying under 20 GiB. G3 directly requires correctness, P4 and P5. The P6 miss adds a separate disk cost. Keep `XBB_CAS=1` opt-in.

## Measurement limits

The 100 ms process-tree sampler can miss short-lived children. The tables preserve both sampler CPU and wait4 user plus system CPU where available. Out-of-tree system services are excluded. Summing S5 peaks can overstate simultaneous usage because peaks can occur at different times. Wrapper memory is lifetime physical footprint. These wrapper runs invoke `swift build` or `xcodebuild`. They do not exercise the native `ActiveSwiftCompilations` allocator, so native multi-target throughput remains unmeasured.

<details>
<summary>Earlier single-build CPU, memory and disk measurements</summary>

Values are medians [minimum–maximum]. A dash indicates an undefined ratio for a zero baseline.

#### F1 SwiftPM

| Scenario | Metric | A | B0 | B1 | B0/A | B1/A |
|---|---|---:|---:|---:|---:|---:|
| S1 | Sampler CPU s | 33.507 [33.247–34.029] | 25.305 [24.769–25.920] | 20.481 [20.116–21.057] | 0.7552 | 0.6112 |
| S1 | wait4 CPU s | 37.477 [37.327–37.979] | 29.338 [28.933–30.321] | 24.715 [24.562–24.796] | 0.7828 | 0.6595 |
| S1 | Tree peak MiB | 2280.736 [2230.228–2308.604] | 1272.268 [1243.572–1318.651] | 576.145 [521.504–642.239] | 0.5578 | 0.2526 |
| S1 | Wrapper peak MiB | 3.805 [3.750–3.860] | 3.993 [3.954–4.110] | 4.000 [3.969–4.063] | 1.0493 | 1.0513 |
| S1 | Purpose GiB | 0.12370 [0.12265–0.12578] | 0.10144 [0.10144–0.10144] | 0.10144 [0.10144–0.10144] | 0.8201 | 0.8201 |
| S1 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | — | — |
| S2 | Sampler CPU s | 5.961 [5.642–6.127] | 5.929 [5.733–6.077] | 5.016 [4.669–5.283] | 0.9947 | 0.8415 |
| S2 | wait4 CPU s | 7.281 [7.194–7.331] | 7.259 [7.159–7.314] | 6.300 [6.283–6.368] | 0.9970 | 0.8654 |
| S2 | Tree peak MiB | 811.516 [756.852–858.087] | 863.665 [760.304–891.259] | 367.699 [360.863–395.348] | 1.0643 | 0.4531 |
| S2 | Wrapper peak MiB | 3.297 [3.250–3.407] | 3.711 [3.594–3.735] | 3.743 [3.672–3.782] | 1.1256 | 1.1351 |
| S2 | Purpose GiB | 0.12273 [0.12273–0.12273] | 0.10152 [0.10152–0.10152] | 0.10152 [0.10152–0.10152] | 0.8272 | 0.8272 |
| S2 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | — | — |
| S3 | Sampler CPU s | 0.817 [0.701–0.872] | 0.796 [0.701–0.814] | 0.764 [0.748–0.800] | 0.9744 | 0.9354 |
| S3 | wait4 CPU s | 1.238 [1.215–1.250] | 1.223 [1.209–1.256] | 1.218 [1.215–1.234] | 0.9881 | 0.9845 |
| S3 | Tree peak MiB | 38.697 [37.627–51.892] | 49.768 [39.533–54.049] | 48.853 [44.346–53.768] | 1.2861 | 1.2625 |
| S3 | Wrapper peak MiB | 3.329 [3.266–3.360] | 3.696 [3.657–3.782] | 3.735 [3.657–3.797] | 1.1103 | 1.1220 |
| S3 | Purpose GiB | 0.12273 [0.12273–0.12273] | 0.10152 [0.10152–0.10152] | 0.10152 [0.10152–0.10152] | 0.8272 | 0.8272 |
| S3 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | — | — |
| S4 | Sampler CPU s | 33.241 [32.907–33.936] | 24.661 [24.273–25.336] | 20.445 [20.232–20.602] | 0.7419 | 0.6150 |
| S4 | wait4 CPU s | 37.463 [37.064–38.086] | 28.836 [28.401–29.185] | 24.747 [24.487–24.942] | 0.7697 | 0.6606 |
| S4 | Tree peak MiB | 2302.049 [2191.244–2425.057] | 1252.354 [1191.354–1385.260] | 559.793 [527.442–695.192] | 0.5440 | 0.2432 |
| S4 | Wrapper peak MiB | 3.844 [3.797–3.938] | 4.016 [3.969–4.063] | 4.008 [3.969–4.110] | 1.0447 | 1.0427 |
| S4 | Purpose GiB | 0.12370 [0.12266–0.12474] | 0.10146 [0.10146–0.10146] | 0.10146 [0.10146–0.10146] | 0.8202 | 0.8202 |
| S4 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | — | — |

#### F2 WeatherDesk

| Scenario | Metric | A | B0 | B1 | B0/A | B1/A |
|---|---|---:|---:|---:|---:|---:|
| S1 | Sampler CPU s | 3.623 [3.335–3.810] | 3.510 [3.184–3.777] | 3.442 [3.173–3.606] | 0.9689 | 0.9502 |
| S1 | wait4 CPU s | 4.460 [4.416–4.540] | 4.452 [4.323–4.589] | 4.440 [4.344–4.546] | 0.9983 | 0.9956 |
| S1 | Tree peak MiB | 711.680 [420.754–795.791] | 513.025 [391.801–692.572] | 445.418 [360.317–476.582] | 0.7209 | 0.6259 |
| S1 | Wrapper peak MiB | 3.969 [3.813–4.047] | 4.321 [4.219–4.485] | 4.219 [4.188–4.485] | 1.0886 | 1.0630 |
| S1 | Purpose GiB | 0.00384 [0.00380–0.00384] | 0.00384 [0.00380–0.00384] | 0.00341 [0.00341–0.00341] | 1.0000 | 0.8878 |
| S1 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.16731 [0.15027–0.18425] | — | — |
| S2 | Sampler CPU s | 2.272 [2.055–2.393] | 2.389 [2.323–2.421] | 2.643 [2.419–2.717] | 1.0515 | 1.1631 |
| S2 | wait4 CPU s | 2.814 [2.754–2.846] | 2.750 [2.720–2.776] | 2.894 [2.836–3.138] | 0.9772 | 1.0285 |
| S2 | Tree peak MiB | 320.496 [227.535–381.394] | 352.292 [343.753–381.238] | 322.379 [291.081–402.488] | 1.0992 | 1.0059 |
| S2 | Wrapper peak MiB | 3.579 [3.532–3.594] | 3.860 [3.813–3.891] | 3.961 [3.844–4.157] | 1.0786 | 1.1070 |
| S2 | Purpose GiB | 0.00615 [0.00466–0.00626] | 0.00616 [0.00462–0.00628] | 0.00574 [0.00424–0.00591] | 1.0025 | 0.9333 |
| S2 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.18483 [0.18470–0.18493] | — | — |
| S3 | Sampler CPU s | 1.426 [1.317–1.466] | 1.432 [1.389–1.465] | 1.455 [1.414–1.475] | 1.0041 | 1.0199 |
| S3 | wait4 CPU s | 1.576 [1.556–1.627] | 1.521 [1.508–1.541] | 1.543 [1.528–1.565] | 0.9649 | 0.9785 |
| S3 | Tree peak MiB | 150.167 [145.440–174.612] | 150.221 [145.705–151.658] | 150.737 [146.127–175.080] | 1.0004 | 1.0038 |
| S3 | Wrapper peak MiB | 3.524 [3.438–3.547] | 3.969 [3.860–4.110] | 3.938 [3.907–4.125] | 1.1264 | 1.1175 |
| S3 | Purpose GiB | 0.00615 [0.00614–0.00621] | 0.00615 [0.00615–0.00624] | 0.00580 [0.00579–0.00588] | 1.0006 | 0.9441 |
| S3 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.18493 [0.18493–0.18493] | — | — |
| S4 | Sampler CPU s | 3.714 [3.313–3.803] | 3.610 [3.315–3.699] | 3.483 [3.285–3.655] | 0.9720 | 0.9379 |
| S4 | wait4 CPU s | 4.479 [4.422–4.717] | 4.416 [4.364–4.476] | 4.449 [4.429–4.479] | 0.9859 | 0.9934 |
| S4 | Tree peak MiB | 630.946 [425.274–766.697] | 624.860 [475.207–753.744] | 432.512 [390.927–486.082] | 0.9904 | 0.6855 |
| S4 | Wrapper peak MiB | 3.946 [3.907–4.016] | 4.258 [4.172–4.329] | 4.258 [4.188–4.469] | 1.0792 | 1.0792 |
| S4 | Purpose GiB | 0.00384 [0.00380–0.00384] | 0.00382 [0.00380–0.00385] | 0.00341 [0.00341–0.00341] | 0.9950 | 0.8878 |
| S4 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 0.21001 [0.19213–0.22791] | — | — |

#### F3 App3

| Scenario | Metric | A | B0 | B1 | B0/A | B1/A |
|---|---|---:|---:|---:|---:|---:|
| S1 | Sampler CPU s | 107.294 [103.742–109.605] | 106.184 [103.512–109.642] | 87.306 [86.874–88.204] | 0.9897 | 0.8137 |
| S1 | wait4 CPU s | 112.824 [109.573–114.770] | 110.910 [109.466–115.780] | 92.454 [92.353–92.947] | 0.9830 | 0.8195 |
| S1 | Tree peak MiB | 2671.063 [2545.828–2724.000] | 2721.391 [2499.141–2765.250] | 1187.375 [1146.242–1380.009] | 1.0188 | 0.4445 |
| S1 | Wrapper peak MiB | 4.227 [4.141–4.313] | 4.172 [4.094–4.422] | 4.258 [4.157–4.407] | 0.9871 | 1.0074 |
| S1 | Purpose GiB | 0.30390 [0.30387–0.30393] | 0.30391 [0.30390–0.30394] | 0.28936 [0.28934–0.28939] | 1.0000 | 0.9522 |
| S1 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 1.16630 [0.84060–1.49195] | — | — |
| S2 | Sampler CPU s | 12.767 [12.367–13.321] | 12.305 [12.147–13.101] | 11.375 [10.541–14.468] | 0.9638 | 0.8910 |
| S2 | wait4 CPU s | 14.196 [13.996–15.174] | 14.098 [13.940–14.932] | 12.323 [12.227–15.587] | 0.9931 | 0.8681 |
| S2 | Tree peak MiB | 675.496 [652.645–679.519] | 672.379 [651.051–680.988] | 680.684 [627.988–757.582] | 0.9954 | 1.0077 |
| S2 | Wrapper peak MiB | 3.547 [3.516–3.719] | 3.852 [3.782–4.079] | 3.875 [3.829–4.063] | 1.0859 | 1.0925 |
| S2 | Purpose GiB | 0.32530 [0.31113–0.32590] | 0.32541 [0.31118–0.32598] | 0.31043 [0.29663–0.31148] | 1.0004 | 0.9543 |
| S2 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 1.49886 [1.49849–1.49917] | — | — |
| S3 | Sampler CPU s | 9.092 [8.186–11.210] | 8.738 [8.674–9.300] | 8.809 [8.590–9.486] | 0.9611 | 0.9689 |
| S3 | wait4 CPU s | 9.965 [9.891–10.289] | 10.122 [9.877–10.147] | 10.053 [9.987–10.168] | 1.0157 | 1.0088 |
| S3 | Tree peak MiB | 384.433 [359.362–407.066] | 393.433 [367.456–407.566] | 377.167 [364.987–401.597] | 1.0234 | 0.9811 |
| S3 | Wrapper peak MiB | 3.555 [3.516–3.579] | 3.844 [3.829–3.891] | 3.883 [3.829–4.094] | 1.0813 | 1.0923 |
| S3 | Purpose GiB | 0.32589 [0.32577–0.32590] | 0.32585 [0.32585–0.32586] | 0.31135 [0.31134–0.31147] | 0.9999 | 0.9554 |
| S3 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 1.49917 [1.49917–1.49917] | — | — |
| S4 | Sampler CPU s | 108.317 [104.182–112.642] | 107.177 [104.478–111.553] | 87.125 [86.806–89.321] | 0.9895 | 0.8044 |
| S4 | wait4 CPU s | 113.328 [109.744–117.828] | 112.568 [109.774–116.090] | 92.449 [92.242–93.125] | 0.9933 | 0.8158 |
| S4 | Tree peak MiB | 2656.383 [2498.063–2706.110] | 2689.492 [2400.515–2876.625] | 1169.109 [1152.898–1218.867] | 1.0125 | 0.4401 |
| S4 | Wrapper peak MiB | 4.297 [4.204–4.375] | 4.133 [4.079–4.360] | 4.227 [4.141–4.329] | 0.9618 | 0.9836 |
| S4 | Purpose GiB | 0.30394 [0.30392–0.30394] | 0.30397 [0.30395–0.30399] | 0.28942 [0.28935–0.28944] | 1.0001 | 0.9522 |
| S4 | Cache GiB | 0.00000 [0.00000–0.00000] | 0.00000 [0.00000–0.00000] | 2.02355 [1.64903–2.39800] | — | — |

</details>
