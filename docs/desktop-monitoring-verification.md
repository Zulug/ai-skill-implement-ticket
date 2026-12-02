# Desktop monitoring verification

## Avalonia benchmark

On December 2, 2026, both arms replayed the first two C# rounds of `AvaloniaUI__Avalonia-2900`, a property-lookup performance change. Each arm ran two Feature Review rounds in one PowerShell process. The replay driver staged the historical patches and verified the Git trees before and after each round. The patches matched the dataset's hunk contents. The historical checkout had no `AGENTS.md` or `CLAUDE.md`. [MCR-Bench dataset](https://github.com/DeepSoftwareAnalytics/MCR-bench), [Avalonia PR #2900](https://github.com/AvaloniaUI/Avalonia/pull/2900).

Both arms used the same worker, prompts, and installed Feature Review revision `81f4839bd99c94a75c369f399f55a540f4f8b780`. Arm A used a 55-second sleep followed by a separate launcher-log check. Arm B used one bounded 55-second wait on the original process handle. The experiment ran A then B in one Desktop chat, with one trial per arm. Provider outputs and runtimes varied across arms.

### Observed monitoring

| Arm | Wait windows | Sleep returns | Log checks | Process wait returns | Monitoring tool returns |
|---|---:|---:|---:|---:|---:|
| A · sleep and log | 12 | 12 | 12 | 0 | 24 |
| B · process handle | 12 | 0 | 0 | 12 | 12 |

Counts exclude the initial launch yield and the final evidence verification. In B, 11 waits returned the live handle, including one that delivered round 1's result, and the final wait returned round 2's result and exit code 0. Both arms completed and the saved results matched all four terminal events.

### Desktop calls, time, tokens, and cost

| Arm | Phase | Wall time (s) | Model calls | Uncached input tokens | Cached input tokens | Cache write tokens | Output tokens | Estimated API cost (USD) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| A | Before pipeline | 8.933 | 2 | 1,749 | 250,112 | 0 | 504 | 0.033549 |
| A | During pipeline | 697.606 | 23 | 5,447 | 2,925,952 | 0 | 1,358 | 0.317069 |
| A | After pipeline | 51.837 | 2 | 475 | 257,024 | 0 | 144 | 0.028092 |
| A | Total | 758.376 | 27 | 7,671 | 3,433,088 | 0 | 2,006 | 0.378711 |
| B | Before pipeline | 11.749 | 2 | 614 | 257,536 | 0 | 251 | 0.029492 |
| B | During pipeline | 689.012 | 12 | 3,882 | 1,560,064 | 0 | 1,081 | 0.174580 |
| B | After pipeline | 3.855 | 1 | 598 | 131,200 | 0 | 61 | 0.014926 |
| B | Total | 704.617 | 15 | 5,094 | 1,948,800 | 0 | 1,393 | 0.218998 |

The measured interval starts with the arm's preflight tool call. The pipeline phase runs from the first round's launch through the second round's `workflow_complete` record. The final phase ends when Desktop verifies both saved outcomes. Shared fixture preparation and report writing fall outside the arm measurements. Desktop calls are distinct response IDs assigned by their usage-record timestamps. Costs use Feature Review's Standard short-context rate snapshot for `gpt-6.2-sol`.

During the pipeline, B used 48% fewer Desktop model calls and cost 45% less by the API estimate. The pipeline windows differed by 8.6 seconds. The final sleep and log check left 48.2 seconds between A's pipeline completion and its terminal monitoring return. B's terminal return arrived 0.2 seconds after completion.

### Feature Review provider calls and costs

| Arm and round | Run ID | Pipeline time (s) | Codex calls | Codex estimated USD | Claude calls | Claude recorded USD | Total calls | Total USD |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| A1 | `e56d583c-a5ec-4ede-b638-0efbeaab0a88` | 393.095 | 25 | 0.568250 | 15 | 0.700629 | 40 | 1.268879 |
| A2 | `af204b7b-4d2f-4539-9ccf-de606576d251` | 303.806 | 21 | 0.441608 | 13 | 0.623814 | 34 | 1.065422 |
| A total | | 696.901 | 46 | 1.009858 | 28 | 1.324443 | 74 | 2.334301 |
| B1 | `7efe9d89-886a-41b1-8adb-8adeb421904a` | 411.251 | 25 | 0.406482 | 15 | 0.690229 | 40 | 1.096711 |
| B2 | `73a14210-740b-4d31-99a3-ecd63d77fc70` | 277.081 | 20 | 0.401042 | 9 | 0.515812 | 29 | 0.916854 |
| B total | | 688.332 | 45 | 0.807524 | 24 | 1.206041 | 69 | 2.013565 |

The audit counted distinct Codex response IDs within each step's transcript timestamps and distinct Claude request IDs with input usage. Request input totals reconciled with all provider step reports. Codex costs use reconciled step tokens. Claude costs use the provider's recorded spend, with earlier turns subtracted on resume. Provider differences describe these individual runs. The monitoring change's measured savings are in the Desktop table.

Evidence is under `$HOME/.feature-review/ab-desktop-avalonia-2900-20261202`. `desktop-monitoring.json` records each monitoring return. `call-cost-audit.json` records phase boundaries, usage, and per-step sources. `results-A` and `results-B` contain the compact results, transcripts, reports, and launcher logs.

## Historical Jellyfin Desktop baseline

The two-arm Jellyfin benchmark ran on December 2, 2026. The Desktop coordinator observed a 917.364-second pipeline window covering both arms. Desktop usage is attributed by the timestamp of each model usage event.

| Phase | Wall time (s) | Desktop model calls | Uncached input tokens | Cached input tokens | Cache write tokens | Output tokens | Estimated API cost (USD) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Before pipeline | 224.250 | 15 | 36,273 | 2,902,656 | 0 | 8,929 | 0.452102 |
| During pipeline | 917.364 | 42 | 38,033 | 9,665,536 | 0 | 14,527 | 1.187890 |
| After pipeline | 20.898 | 2 | 1,178 | 486,912 | 0 | 987 | 0.060917 |
| Total | 1,162.512 | 59 | 75,484 | 13,055,104 | 0 | 24,443 | 1.700908 |

The phases run from the start of preparation to the first round's launch, from launch through the last pipeline completion, and from completion through the final usage snapshot. The 42 calls include monitoring and verification work. Costs use the benchmark's API rate snapshot.

## Historical Jellyfin Feature Review provider usage

| Arm and round | Run ID | Pipeline time (s) | Codex calls | Codex estimated USD | Claude calls | Claude recorded USD | Total calls | Total USD |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| A1 | `28b5d421-f7cb-4097-a354-9cfcab87382e` | 260.802 | 27 | 0.351046 | 7 | 0.331647 | 34 | 0.682693 |
| A2 | `0e54d6d9-787a-4b3a-a44a-19a6639b89d0` | 223.548 | 23 | 0.347581 | 9 | 0.303458 | 32 | 0.651039 |
| B1 | `ac68960b-aa06-48eb-8920-41a497c3763c` | 256.468 | 25 | 0.421096 | 10 | 0.469757 | 35 | 0.890854 |
| B2 | `5a23b3a1-7164-4627-a0fd-3d97974e0087` | 174.865 | 15 | 0.252762 | 5 | 0.252617 | 20 | 0.505379 |
| Total | | 915.683 | 90 | 1.372486 | 31 | 1.357479 | 121 | 2.729965 |

The audit deduplicated Codex usage increments using cumulative totals within each step. It counted distinct Claude request IDs with input usage and used the incremental recorded cost for resumed sessions. Totals use unrounded costs. Source records are in `$HOME/.feature-review/ab-mcr-20261202/call-cost-audit.json`.

## Local round recovery

`pwsh -NoProfile -File scripts/Test-TicketRound.ps1` passed. A held fixture's bounded wait timed out and a second wait was cancelled. The original process then returned one JSON result with the reserved run ID and evidence paths. A ledger recovery call replayed that result. The fixture recorded one launcher invocation. The suite also checked startup failure, preflight failure, and incomplete review results.

## Desktop wait

A 76-second PowerShell smoke test on Codex Desktop yielded a session handle after about 10 seconds. An empty `write_stdin` with `yield_time_ms: 55000` returned after 55.01 seconds with the same handle and no output. The next call on that handle returned one compact JSON line and exit code 0 after 5.44 seconds. The probe used two wait calls and made zero Feature Review provider calls. Desktop model usage for the probe is unreported.

A continuously running 917.364-second process would take about 17 wait returns at 55 seconds per window, including the terminal return. Initial yield, scheduling gaps, and separate round boundaries can change the count.
