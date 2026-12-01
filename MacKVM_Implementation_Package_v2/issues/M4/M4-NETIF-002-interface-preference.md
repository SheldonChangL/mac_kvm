---
id: "M4-NETIF-002"
title: "KVMCore InterfacePreference + InterfaceFallbackPolicy"
milestone: "M4 - Cross-platform Beta（macOS / Windows / Linux）"
epic: "E02 - KVM Contracts 與 Core"
priority: "P1"
size: "S"
risk: "high"
execution_tier: "B"
low_model_autonomous_merge: false
depends_on:
  - "M4-NETIF-001"
contract_refs:
  []
source_refs:
  - "docs/adr/M4-NETIF-001-interface-selection.md"
labels:
  - "milestone:M4"
  - "epic:E02"
  - "priority:P1"
  - "risk:high"
  - "tier:B"
  - "core"
---

# M4-NETIF-002 — KVMCore InterfacePreference + InterfaceFallbackPolicy

> 依 [`docs/adr/M4-NETIF-001-interface-selection.md`](../../../docs/adr/M4-NETIF-001-interface-selection.md)（GitHub Issue #379）；本 Issue 為 GitHub Issue #380。

## Outcome

KVMCore InterfacePreference + InterfaceFallbackPolicy

## Model Routing

- **B**：可由輕量模型實作，但必須由較強模型或工程師完整 review。

**規則：** 任何模型都不得自主 merge；C/S/H 任務尤其需要指定 reviewer 或實機驗證。

## Preconditions

- 所有 dependencies 已完成：M4-NETIF-001。
- `docs/adr/M4-NETIF-001-interface-selection.md` 已 merge。

## Exact Files

- `Packages/KVMCore/Sources/KVMCore/InterfacePreference.swift`
- `Packages/KVMCore/Sources/KVMCore/InterfaceFallbackPolicy.swift`
- `Packages/KVMCore/Tests/KVMCoreTests/InterfacePreferenceTests.swift`
- `Packages/KVMCore/Tests/KVMCoreTests/InterfaceFallbackPolicyTests.swift`
- `docs/components/M4-NETIF-002-interface-preference.md`

Exact Files 以外若必須修改，停止並提出 follow-up，不得偷偷擴大 PR。

## Frozen Contract References

- `docs/adr/M4-NETIF-001-interface-selection.md`：preference model、fallback／restore、計數規則、持久化、狀態字彙與安全考量。

## Scope

- InterfacePreference（.automatic / .named(name, fallback:)）；名稱 `[A-Za-z0-9][A-Za-z0-9._-]{0,14}`；`auto` 保留
- Client policy：只有使用指定介面的 attempt 的 connect-phase 失敗計數；3 次 → automatic；session 結束後與每個新 ReconnectManager generation 回到指定介面並歸零
- Server policy：fallback 只由 path evidence 持續 ≥ 10 秒觸發；restore 不延遲；live session 定義；strict 永不 fallback
- 錯誤分類用不含 `default` 的 exhaustive switch
- 只建立或修改「Exact Files」列出的檔案；其他檔案如需變更，先停止並提出 follow-up。
- 遵守 E02 與所有 Architecture Guardrails。

## Out of Scope

- 不實作 live interface switching（套用設定以 restart 為準）。
- 不改變已凍結 contract、ADR 或 wire format；若不一致，必須停止。
- 不以跳過測試、放寬安全預設、吞掉錯誤或寫死 demo 值來通過驗收。
- 不在 log 或狀態行輸出 interface name、index 或 address。

## Implementation Procedure

- 1. 讀取 README、FROZEN_DECISIONS、ARCHITECTURE_GUARDRAILS、`docs/adr/M4-NETIF-001-interface-selection.md` 與本 Issue。
- 2. 檢查 depends_on 全部完成；否則停止。
- 3. 先新增或更新失敗測試／fixture assertion，再進行最小實作。
- 4. 只依凍結 ADR 實作；不得自行推測 platform API 或 security behavior。
- 5. 執行 Required Commands，保存 machine-readable report 與必要實機 evidence。
- 6. 逐條填寫 Acceptance Criteria 對照、known limitations、rollback 與 follow-up。

## Acceptance Criteria

- [ ] 所有 Focus 項目均有可定位的 implementation、test 或簽核證據。
- [ ] Happy path、boundary、invalid input、error/cancel/cleanup tests 全部通過。
- [ ] 行為與 `docs/adr/M4-NETIF-001-interface-selection.md` 一致；偏離時先修訂 ADR。
- [ ] Architecture checker、lint、build、unit tests 全部通過且沒有新增 warning。
- [ ] Production logs 與狀態行不包含 interface name、interface index、address、typed text 或 clipboard payload。
- [ ] RED：名稱規則拒絕 `-x`、`.`、`..`、`--strict`、`--loopback-only`、16 bytes、空字串；接受 `en0`、`eth0`、`lo0`、`wlan0.1`。
- [ ] RED：counted 只含 transport(.unavailable)、transport(.refused)、timeout(.connect)；security／cancellation／protocol／timeout(.handshake)／transport(.disconnected)／transport(.reset) 不改變 counter。
- [ ] RED：automatic attempt（名稱不存在或 fallback 中）不改變 counter；第 3 次計數失敗後切 automatic；建立的 session 結束後下一次 attempt 回到指定介面且 counter 歸零；新 generation 同樣歸零。
- [ ] RED：server policy：listener failure 而 path 仍可用 → fatal，不 fallback；path 消失 9.9 秒 → 不 fallback；10 秒 → fallback；path 恢復 → 立即 restore；live session 存在時 restore 仍發生並標記該 session。
- [ ] RED：strict（server 預設、client opt-in）在所有輸入序列下永不 fallback。
- [ ] RED：listener failure 先於 path update 到達：failure 後 2 秒 grace period 內（< 2 秒）path 顯示介面消失 → strict 等待／fallback 開始 hysteresis（自 failure 起算）；grace period 結束時（剛好 2.000 秒起）path 仍可用或才顯示消失 → fatal（不擴大暴露面的一側；PR #391 owner 決定）。

## Automated Tests

- [ ] 至少一個 happy-path test。
- [ ] 至少一個 boundary/limit test。
- [ ] 至少一個 invalid input 或 failure test。
- [ ] 如有 async/state/resource：至少一個 cancel/cleanup/idempotency test。

## Required Commands

```bash
swift test --package-path Packages/KVMCore
python3 Tools/Backlog/validate_package.py
make architecture-check
```

若 command contract 尚未由 dependency 建立，本 Issue 不得宣稱完成。

## Expected Evidence

- [ ] `evidence/issues/M4-NETIF-002/commands.json`：命令、exit code、起訖時間與 commit。
- [ ] `evidence/issues/M4-NETIF-002/tests/`：machine-readable test report。
- [ ] `evidence/issues/M4-NETIF-002/environment.json`：OS/hardware/network metadata（不含 address、host name、user name）。

## Manual Verification

- [ ] 無強制實機步驟；reviewer 仍需重跑 Required Commands。

## Prohibited Shortcuts

- 不得將 Acceptance Criteria 改成符合目前實作。
- 不得新增 sleep/retry 來掩蓋 race condition。
- 不得 catch-all 後忽略錯誤或永遠回傳成功。
- 不得讓 trust／TLS 失敗觸發 fallback，或讓 strict mode 在任何路徑上 fallback。
- 不得在未取得 evidence 時猜測 platform API 或 security behavior。

## Stop Conditions

遇到任一條件就停止實作、保留目前 evidence，回報 blocker：

- 任一 depends_on 未完成、未 merge 或 evidence 不可讀。
- `docs/adr/M4-NETIF-001-interface-selection.md`、CONTRACT_CATALOG 與現有 repository 行為互相衝突。
- 需要修改 Exact Files 以外的架構或 public API 才能完成。
- 無法寫出會先失敗、能客觀驗證需求的測試。
- 發現 fallback 會擴大暴露面卻未被 ADR 涵蓋，或 strict mode 會被繞過。

## Deliverables

- [ ] Exact Files 中列出的 production/test/docs 變更。
- [ ] 完整 evidence package：`evidence/issues/M4-NETIF-002/`。
- [ ] 建議 PR title、PR body、rollback instructions 與 follow-up list。

## Rollback Conditions

- 新增 crash、stuck input、silent trust bypass、data leak、未預期的暴露面擴大或 compatibility regression。
- Tests 只能在放寬 assertion、跳過案例或使用不穩定 sleep 後通過。
- 實作偏離 `docs/adr/M4-NETIF-001-interface-selection.md`。

## Required Agent Handoff

完成回報必須依 `AGENT_HANDOFF_TEMPLATE.md`，逐條貼出 AC、命令結果、evidence path、known limitations 與 reviewer requirement。
