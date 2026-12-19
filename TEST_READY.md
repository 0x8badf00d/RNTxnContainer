# E2E Test Suite Ready (`TEST_READY.md`)

> **Status:** `READY` — Verified 5/5 PASS (Final Track Verification Wave 3)
> **Track:** E2E Testing Track (Requirement-Driven, Opaque-Box)
> **Target System:** Native iOS Transaction Container (`@internal/kiosk-host`, Kiosk Session Isolation Platform v3.0)
> **Published:** `2026-12-19T05:10:00Z`
> **Test Infrastructure Spec:** [`TEST_INFRA.md`](./TEST_INFRA.md)

---

## Test Runner

```bash
# Run individual tiers sequentially (Final Milestone M7 Phase 1: Tier 1 -> 2 -> 3 -> 4)
./e2e/run-e2e.sh --tier 1
./e2e/run-e2e.sh --tier 2
./e2e/run-e2e.sh --tier 3
./e2e/run-e2e.sh --tier 4

# Run entire E2E suite (Tiers 1–4 across Swift, JS, and iOS Structural)
./e2e/run-e2e.sh --tier all

# Optionally scope to a single suite
./e2e/run-e2e.sh --tier all --suite swift
./e2e/run-e2e.sh --tier all --suite js
./e2e/run-e2e.sh --tier all --suite structural

# Audit catalog & coverage thresholds (38/38 requirements)
./e2e/run-e2e.sh --list
./e2e/run-e2e.sh --check-coverage
```

**Exit Code Contract:** `0` = all executed tests in scope built and passed with 0 skipped/vacuous tests; non-zero = build failure, missing deliverable, or test failure.

---

## Coverage Summary

| Tier | Description | Swift | JS | iOS Structural | Total | Minimum Required | Status |
|---|---|---:|---:|---:|---:|---:|---|
| **Tier 1** | Isolated Feature Coverage (Happy Path, `>= 5`/feature) | 57 | 14 | 25 | **96** | `>= 80` | **MET (6/5 per feature)** |
| **Tier 2** | Boundary, Corner & Negative-Input BVA (`>= 5`/feature) | 57 | 14 | 25 | **96** | `>= 80` | **MET (6/5 per feature)** |
| **Tier 3** | Cross-Feature Pairwise Combinations | 14 | 3 | 3 | **20** | `>= 16` | **MET** |
| **Tier 4** | Real-World POS Kiosk End-to-End Scenarios | 8 | 1 | 1 | **10** | `>= 8` | **MET** |
| **Total** | **All Tiers Combined** | **136** | **32** | **54** | **222** | **`>= 184`** | **MET (38/38 checks, 0 duplicates)** |

---

## Feature Checklist (`FEAT-01`..`FEAT-16`)

- [x] **FEAT-01** — Disposable Native OAuth 2.0 + PKCE Login & Keychain Storage (`6` T1, `6` T2, `2` T3 refs, `T4-01/08/10`)
- [x] **FEAT-02** — Token Revocation, Offline Pending Queue, `invalid_grant` & Zero-Leak Shift Handoff (`6` T1, `6` T2, `3` T3 refs, `T4-02/05/08`)
- [x] **FEAT-03** — Airship Push Tickle + 5-Minute T&A Shift Sync & 15-Minute Offline Fail-Closed (`6` T1, `6` T2, `5` T3 refs, `T4-02/05`)
- [x] **FEAT-04** — Graceful Mid-Checkout Drain & `X-Kiosk-Associate-State` Header (`6` T1, `6` T2, `3` T3 refs, `T4-02/06`)
- [x] **FEAT-05** — Split HTTP Layer, `SessionTag` Cancellation & Domain Allowlist (`6` T1, `6` T2, `2` T3 refs, `T4-01/03/10`)
- [x] **FEAT-06** — Scoped Bearer Injection, Proactive Refresh, `3xx` Auth Strip & Single-Flight `401` Coordinator (`6` T1, `6` T2, `3` T3 refs, `T4-03`)
- [x] **FEAT-07** — Internal API `Cache-Control: no-store` & Public CDN Disk `URLCache` Isolation (`6` T1, `6` T2, `2` T3 refs, `T4-01/03`)
- [x] **FEAT-08** — Metro In-Memory Storage Shims (`AsyncStorage` & `MMKV`) & `react-native-webview` Build Block (`6` T1, `6` T2, `2` T3 refs, `T4-09`) — **Verified LIVE PASS vs M5**
- [x] **FEAT-09** — Pre-Booted Ephemeral `RCTHost`, 0ms Activation, Monotonic Idle Kill Switch (VoiceOver 2.5x) & Non-Blocking Teardown (`6` T1, `6` T2, `5` T3 refs, `T4-01/04/06/07`)
- [x] **FEAT-10** — Structural iOS Input Hygiene, 3rd-Party Keyboard Blocking, Privacy Masking, Clipboard & TTS Sanitization (`6` T1, `6` T2, `1` T3 ref, `T4-10`)
- [x] **FEAT-11** — Hardware Peripheral Safety Hooks (`setHoldTeardown` 90s Watchdog & `addTeardownListener`) (`6` T1, `6` T2, `4` T3 refs, `T4-04/06`)
- [x] **FEAT-12** — Crash Interception, Boot-Time Sweep, Reboot-Safe Circuit Breaker & Minimal 2-Screen Native Shell UI (`6` T1, `6` T2, `4` T3 refs, `T4-07`)
- [x] **FEAT-13** — Synchronous Token-Free TurboModules (`KioskAssociate`, `KioskConfig`, `KioskSession`) (`6` T1, `6` T2, `3` T3 refs, `T4-09/10`) — **JS Facades Verified LIVE PASS vs M5**
- [x] **FEAT-14** — `KioskHostConfig`, PII-Free Telemetry (`onHostMetric`), Privacy Manifest & `KioskAppDelegate` Retrofit Entry (`6` T1, `6` T2, `2` T3 refs, `T4-04/10`)
- [x] **FEAT-15** — CI Lockfile Forbidden-Pod Check & Debug Sandbox/Keychain/Clipboard Snapshot Assert (`6` T1, `6` T2, `2` T3 refs, `T4-01/08/09`) — **CLI Lockfile Guard Verified LIVE PASS vs M5**
- [x] **FEAT-16** — Automated Verification Scenarios & 1,000-Cycle Soak SLO Validation (`6` T1, `6` T2, Cross-cutting T3, `T4-01..04/10`)

---

## Verification Gate Provenance (Final Track Wave 3 — 5/5 PASS)

- **Forensic Integrity Auditor (`e2e_track_aud_3`):** **`CLEAN`** (0 `@testable import`, 0 skips/vacuous assertions, 222 distinct tests on disk, 8/8 modified file SHA-256 verified, `.agents/teamwork/` strictly `.md`-only, zero Implementation Track mutations).
- **Primary Full-Track Reviewer (`e2e_track_rev_5`):** **`APPROVE`** (`bash -n` OK, `node --check` 33/33 OK, `swiftc -parse -swift-version 6` 44/44 OK, isolated `E2ETestSupport` build exit 0, `--list` & `--check-coverage` 38/38 exit 0, `./e2e/run-e2e.sh --tier all --suite js` **32/32 PASS**).
- **Secondary Contract Reviewer (`e2e_track_rev_6`):** **`APPROVE`** (canonical Gradle coordinate verified, 14/14 Tier 2 JS PASS, all 8 harmonized Swift public API signatures 100% consistent across Tiers 1–4 with 0 legacy labels).
- **Swift Track Challenger (`e2e_track_chal_5`):** **`APPROVE / CONFIRMED`** (136 unique non-vacuous Swift tests, isolated `E2ETestSupport` build PASS, honest failure of `E2ETier1Tests` on unimplemented M2/M3 targets).
- **JS & Runner Track Challenger (`e2e_track_chal_6`):** **`APPROVE / CONFIRMED`** (32/32 JS E2E PASS including single-artifact isolation of all 7 forbidden Gradle coordinates, CLI error paths exit 2, CWD-independent execution from `/tmp`, honest failure of iOS structural suite on unimplemented M4/M6 targets).
