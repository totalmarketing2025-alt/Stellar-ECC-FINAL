# Stellar Windows and Android QA

This branch tests the 0.2.3+60 source from [56ebc7ed](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/commit/56ebc7ed088bb8e3f22816dc4098dd5c26d63f86). The public 0.1.16+56 Windows installer is a different build. A peer lacking the v2 call capability must trigger an update request.

## Scope

| Workflow | What it checks |
| --- | --- |
| [Three native clients](../.github/workflows/stellar-peers.yml) | Two independent Windows Server 2022 hosts and one Android 15 x86-64 emulator. Each app uses a new identity, secure storage, SQLCipher and Signal sessions. |
| [Platform checks](../.github/workflows/stellar-native-qa.yml) | Windows toast callbacks, sign-in preference, background transitions and Android call notification instrumentation. A separate guest capability check probes a second emulator configuration. |
| [Original release lifecycle](../.github/workflows/stellar-lifecycle.yml) | Repeated minimize, close, second launch, resume and exit on the unmodified release bundle from run 52817217233. Security tests run even after lifecycle failures. |
| [Windows audio candidate](../.github/workflows/stellar-audio-qa.yml) | Ten repetitions with the upstream Windows [event ownership fix](https://github.com/bluefireteam/audioplayers/commit/992d50748e6d32a0a292d4f32d0905b7eca02ad1) in an isolated copy of audioplayers_windows 4.3.0. |
| [Offline Windows suite](../.github/workflows/stellar-windows-regression.yml) | Flutter regression tests and extra scenarios for direct and group messages, calls, stories, attachments and onboarding. |
| [Windows live media](../.github/workflows/stellar-live-media.yml) | Two native processes, separate mutex names on one VM, experimental WebRTC receiver lookup, with the original comparison available in the run below. Local generated audio and video stand in for microphones and webcams. |
| [Mixed live media](../.github/workflows/stellar-mixed-media.yml) | Experimental local Android guest and Windows desktop, ephemeral loopback signaling and private TURN test allocations. |

## Reproduction and interpretation

Use the linked Actions runs and choose **Re-run all jobs** for the three-client workflow. All three roles must participate in the same attempt. The transport uses per-attempt artifacts with one-day retention. The bundle used for release comparisons also has a retention limit. After it expires, rebuild the pinned source and update the artifact reference explicitly.

The three-client workflow passes only after every peer has completed 13 exchanges and 10 checks. It passes public identity bundles and encrypted envelopes between jobs. Private keys stay on the VM. This exercises the application’s actual session, message envelope, call cipher and native WebRTC description APIs with a test transport. It checks both directions for every pair, including replies and further messages after reopening the database, out-of-order delivery, view-once image metadata, group control messages and voice/video offer and answer. A hosted run never requires production credentials.

Only the separate media workflows measure connected calls. They use the call coordinator and service with a temporary directory, synthetic users, local signaling and generated tracks. The call fixture is pinned to [57a09744](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/commit/57a09744cdb31abc0795ee64523efe2605b5fd83). A successful offer and answer alone do not demonstrate live sound or video. A failed or missing counter prevents a passing media report. Physical microphones, speakers, webcam quality, external network transitions and production push delivery require independent verification.

All candidate patches are applied to disposable build directories. No workflow signs, installs on a personal device, changes production accounts or publishes a Stellar release.

## Evidence from 30 December 2026

| Check | Observation |
| --- | --- |
| [Windows A, Windows B and Android 15](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52823878250) | All three completed 13 exchanges and 10 checkpoints each. The legacy capability test used a bundle without the required capability, not an installed old Windows client. |
| [Native notifications](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52822069853) | Windows desktop callbacks and all 6 Android instrumentation tests passed. This run also exposed a Windows tray exit failure and an unavailable nested hardware accelerator. |
| [Original Windows A](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52823323909) and [original Windows B](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52823878269) | 3 of 5 and 4 of 5 cycles failed at exit in audioplayers_windows_plugin.dll. Run B includes 181 passing tests and successful native storage and privacy probes. |
| [Audio plugin candidate](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52824081598) | Passed 10 of 10 cycles, including 20 clean exits. This checks process shutdown, not voice transport. |
| [Windows media comparison](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52824346246) | The original failed with MediaStreamAddTrack at call_service.dart during the answer. The receiver variant completed the scenarios and decoded 362 + 361 frames in the measurement windows. All 26 media samples showed zero received audio packets. The media run failed. |
| [Offline baseline](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52824670072) | 9 call checks and 30 extra checks passed. The main suite had 392 passes, 1 intentional live-relay skip and 6 failures. Five source comparisons used LF on a CRLF checkout. The remaining case exposed cleanup of a referenced attachment under a different Windows path spelling. |

### Additional runs

- [Offline regression with LF checkout and Windows attachment patch](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52825675537)
- [Windows synthetic tone, audio endpoint and send/receive measurements](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52825675581)
- [Windows and Android call media on one host](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52824518835)

No connected voice or mixed-platform media pass should be inferred from the signaling workflow. Review the separate measurements before a release decision.
