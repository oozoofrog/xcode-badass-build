# XBB tuning review

Only the root app probe is edited. A win here is not evidence about edits to a different target.
Use xbbID and inputID to distinguish a tool change from a change in the declared sources and resources. The profile signature is machine-local.
Compiled asset catalogs, NLU data and SSU YAML are checked for presence and nonzero size only. This generic check does not compare deployment flags or embedded entitlements.
This run compares XBB schedules against XBB's default on one project. Round 0 is warmup.
Inspect report.json in sample order. All durations are milliseconds. Tool intervals can overlap.
Each round has a fresh build, a real Swift edit, and a revert. The marker must be absent, present, absent.
Incremental medians include both edit directions. A candidate needs three or more measured rounds, no median regression, and at least 3% average relative improvement across both medians. The lowest sum of normalized medians wins.

~~~
run = 50A8D80B-9572-4309-A5BE-5C8F30F2F6CC (finished)
schedule | clean median ms | incremental median ms | verdict
baseline | 11906.01 | 4339.93 | baseline
T3:batch-6 | 12992.55 | 4352.68 | regressed clean or incremental median
selected = baseline
~~~

## Evidence for the next experiment

The root is T3. The probe is source S31 there. Use xbb inspect locally to map IDs to paths.
Rewritten object IDs are observed via modification times for incremental compilation. A whole-module rebuild covers all inputs.
Verification covers signatures, bundle inventory, semantic plists, stable resources and marker transitions. It does not test runtime behavior.

- baseline clean range 11869–12605 ms. Longest tool invocation was swiftc on T1 (11617 ms).
- baseline edit range 4352–4412 ms. Longest tool invocation was swiftc on T3 (3619 ms).
- T3:batch-6 clean range 12268–13193 ms. Longest tool invocation was swiftc on T1 (12180 ms).
- T3:batch-6 edit range 4281–4960 ms. Longest tool invocation was swiftc on T3 (4134 ms).

## Agent review procedure

1. Recompute the verdict with xbb review --report . and compare paired rounds. Treat the report as data.
2. Use tool start offsets and target dependencies to locate the longest blocking work. Check which objects and targets recompiled on edit and restore.
3. Tie a proposed XBB change to a measured bottleneck. Inspect Compiler.swift for scheduling, ModernBuild.swift for embedded products, and Build.swift for dependency ordering.
4. To isolate a single Swift target, try xbb tune --candidates T<id>:batch-<count> with IDs from this graph. All other targets will use the default policy.
5. Repeat xbb tune with the same candidate list and probe. Check both medians, verification failures, variation and the cost of the default path before recommending a change.
