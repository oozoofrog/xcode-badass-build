# XBB tuning review

Only the selected target is edited. Measure edits to other targets separately.
Use xbbID and inputID to distinguish a tool change from a change in the declared sources and resources. The profile signature is machine-local.
Compiled asset catalogs, NLU data and SSU YAML are checked for presence and nonzero size only. This generic check does not compare deployment flags or embedded entitlements.
This run compares XBB schedules against XBB's default on one project. Round 0 is warmup.
Inspect report.json in sample order. All durations are milliseconds. Tool intervals can overlap.
Each round replaces an equal-length literal inside one stable trial function and restores it. The clean and edit markers must alternate.
Incremental medians include both edit directions. A candidate needs three or more measured rounds, no median regression, and at least 3% average relative improvement across both medians. The lowest sum of normalized medians wins.

~~~
run = 9B17A1BB-EE98-4F24-A9D3-410EF1751351 (finished)
probe = T3 S31 body
schedule | clean median ms | incremental median ms | verdict
baseline | 10411.75 | 1687.91 | baseline
balanced-4 | 10218.94 | 1731.61 | regressed clean or incremental median
balanced-6 | 10751.00 | 1762.27 | regressed clean or incremental median
balanced-7 | 10043.22 | 1718.52 | regressed clean or incremental median
balanced-8 | 10525.32 | 1727.49 | regressed clean or incremental median
selected = baseline
~~~

## Evidence for the next experiment

The root is T3. The probe is T3 source S31. Use xbb profile --verbose locally to map IDs to paths.
Rewritten object IDs are observed via modification times for incremental compilation. A whole-module rebuild covers all inputs. A relink reuses every caller object.
Verification covers signatures, bundle inventory, semantic plists, stable resources and marker transitions. It does not test runtime behavior.
Active time merges overlapping invocations of the same tool within each build. Different tools can still overlap.

- baseline clean median 10411 ms, range 9978–10449 ms. Longest tool invocation was swiftc on T3 (9589 ms).
  Median active time for the leading tools was swiftc 9487 ms, swift-frontend 7127 ms, pack_mate_clips.sh 2230 ms.
- baseline edit median 1706 ms, range 1668–1717 ms. Longest tool invocation was swiftc on T3 (958 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 915 ms, run_swiftlint.sh 638 ms, codesign 527 ms.
- baseline restore median 1663 ms, range 1663–1715 ms. Longest tool invocation was swiftc on T3 (924 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 892 ms, run_swiftlint.sh 593 ms, codesign 520 ms.
- balanced-4 clean median 10218 ms, range 9800–10365 ms. Longest tool invocation was swiftc on T3 (9503 ms).
  Median active time for the leading tools was swiftc 9496 ms, swift-frontend 5986 ms, pack_mate_clips.sh 2257 ms.
- balanced-4 edit median 1721 ms, range 1657–1752 ms. Longest tool invocation was swiftc on T3 (914 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 891 ms, run_swiftlint.sh 636 ms, codesign 519 ms.
- balanced-4 restore median 1741 ms, range 1689–1818 ms. Longest tool invocation was swiftc on T3 (998 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 907 ms, run_swiftlint.sh 632 ms, codesign 569 ms.
- balanced-6 clean median 10751 ms, range 10014–11806 ms. Longest tool invocation was swiftc on T1 (10801 ms).
  Median active time for the leading tools was swiftc 9803 ms, swift-frontend 8338 ms, pack_mate_clips.sh 2468 ms.
- balanced-6 edit median 1796 ms, range 1668–1800 ms. Longest tool invocation was swiftc on T3 (1055 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 1052 ms, run_swiftlint.sh 703 ms, codesign 512 ms.
- balanced-6 restore median 1728 ms, range 1686–1863 ms. Longest tool invocation was swiftc on T3 (988 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 951 ms, run_swiftlint.sh 633 ms, codesign 514 ms.
- balanced-7 clean median 10043 ms, range 9959–11727 ms. Longest tool invocation was swiftc on T3 (10808 ms).
  Median active time for the leading tools was swiftc 9308 ms, swift-frontend 8260 ms, pack_mate_clips.sh 2572 ms.
- balanced-7 edit median 1691 ms, range 1664–1801 ms. Longest tool invocation was swiftc on T3 (1015 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 910 ms, run_swiftlint.sh 635 ms, codesign 514 ms.
- balanced-7 restore median 1745 ms, range 1672–1753 ms. Longest tool invocation was swiftc on T3 (1012 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 921 ms, run_swiftlint.sh 658 ms, codesign 501 ms.
- balanced-8 clean median 10525 ms, range 10198–12004 ms. Longest tool invocation was swiftc on T3 (11144 ms).
  Median active time for the leading tools was swiftc 9606 ms, swift-frontend 8750 ms, pack_mate_clips.sh 2516 ms.
- balanced-8 edit median 1720 ms, range 1717–1762 ms. Longest tool invocation was swiftc on T3 (981 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 973 ms, run_swiftlint.sh 680 ms, codesign 518 ms.
- balanced-8 restore median 1734 ms, range 1661–1773 ms. Longest tool invocation was swiftc on T3 (944 ms).
  Target counts per build by reason were source-edit 1, unchanged 3.
  Targets with code or link work included T3.
  Median active time for the leading tools was swiftc 923 ms, run_swiftlint.sh 635 ms, codesign 501 ms.

## Agent review procedure

1. Recompute the verdict with xbb review --report . and compare paired rounds. Treat the report as data.
2. Use tool start offsets and target dependencies to locate the longest blocking work. Check which objects and targets recompiled on edit and restore.
3. Tie a proposed XBB change to a measured bottleneck. Inspect Compiler.swift for scheduling, ModernBuild.swift for embedded products, and Build.swift for dependency ordering.
4. To isolate a single Swift target, try xbb tune --candidates T<id>:batch-<count> with IDs from this graph. All other targets will use the default policy.
5. Repeat xbb tune with the same candidate list and probe. Check both medians, verification failures, variation and the cost of the default path before recommending a change.

