# Freefall client and protocol review

[Freefall revision 9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91/clients) was the baseline. A local script enumerated and read all 112 tracked files under `clients/` and `protocol/`, decoded text except the JPEG fixture, parsed the JSON files and indexed Rust declarations and test annotations using patterns. The table counts physical lines by directory, including comments, blanks and inline tests. Dedicated test files are counted separately. This was a structural scan with targeted source reading. It did not include a line-by-line manual review, a Rust build or a Windows or Linux session.

| Client component | Source files | Lines | Dedicated test files | Test lines |
| --- | ---: | ---: | ---: | ---: |
| brain/gate | 5 | 1,402 | 2 | 1,049 |
| brain/lines | 8 | 3,233 | 2 | 702 |
| brain/pycompat | 5 | 704 | 0 | 0 |
| core | 11 | 3,189 | 3 | 1,551 |
| linux | 17 | 4,756 | 1 | 239 |
| protocol | 2 | 1,112 | 1 | 253 |
| windows | 17 | 5,461 | 3 | 555 |
| **Total** | **65** | **19,857** | **12** | **4,349** |

## Findings from focused reading

- In `core/src/session.rs`, the queue checks for user intervention between commands. An interruption drains pending commands, releases held inputs and records their outcomes. The session records the time after a command returns. Element actions recheck a fresh accessibility tree against the original table. The scenarios in `core/tests/session_fake.rs` cover interruptions during waits and drags.
- `core/src/privacy.rs` binds private capture to a process and its start time. `linux/src/atspi.rs` describes filtering hidden and protected subtrees. `windows/src/uia.rs` maps Windows control types to shared roles. The OS adapters have separate capture, input and process identity interfaces in `core/src/backend.rs`.
- `brain/lines/src/commands.rs` parses incoming lines individually. `brain/gate/src/rules.rs` describes a partial Rust port of the Python decision process. Its scope excludes several later decisions, so counting both language implementations overstates distinct capabilities.
- [The wire schema](https://github.com/walidboulanouar/freefall/blob/9f629e494186bab87a19731037c3d03981a15d91/protocol/freefall-protocol.v1.json) contains 41 definitions and 34 envelope event types. It separates command results from clock reports. `clients/protocol/tests/spec.rs` uses example payloads and schema fields to check round trips.

## Canopy comparison

[RunReceipt](../Sources/CanopyEngine/RunReceipt.swift) projects an engine run onto phase, index and elapsed milliseconds. Run IDs, version and counters accompany that timeline. It drops user text, URLs, window names and evidence. The receipt contains no executable plan. The UI can display a timing summary locally without writing to disk.

Time starts at execution after review. First dispatch is the announcement immediately before an attempted action. An announcement cancelled before any attempt has no dispatch time. Already-satisfied goals can verify without dispatch. Waiting time covers intervals from a waiting event to the next event, including polling overhead. It cannot isolate network or inference latency. A missing milestone stays absent, while a real sub-millisecond measurement rounds down to zero.

For matched benchmarks, measure the same endpoints on both systems. Canopy's first dispatch precedes app acknowledgement and its first verified goal may already have been satisfied. Neither is a substitute for Freefall's first acknowledged input or end-of-speech latency. Compare outcomes and wrong-target actions before comparing durations.
