---
id: "M4-NETIF-006"
title: "LinuxTLSTransport optional interfaceIndex → SO_BINDTOIFINDEX, TCP/TLS phase split"
milestone: "M4 - Cross-platform Beta（macOS / Windows / Linux）"
epic: "E14 - Linux Platform"
priority: "P1"
size: "M"
risk: "critical"
execution_tier: "S"
low_model_autonomous_merge: false
depends_on:
  - "M4-NETIF-001"
contract_refs:
  []
source_refs:
  - "docs/adr/M4-NETIF-001-interface-selection.md"
labels:
  - "milestone:M4"
  - "epic:E14"
  - "priority:P1"
  - "risk:critical"
  - "tier:S"
  - "security"
---

# M4-NETIF-006 — LinuxTLSTransport optional interfaceIndex → SO_BINDTOIFINDEX, TCP/TLS phase split

> 依 [`docs/adr/M4-NETIF-001-interface-selection.md`](../../../docs/adr/M4-NETIF-001-interface-selection.md)（GitHub Issue #379）；本 Issue 為 GitHub Issue #384。

## Outcome

LinuxTLSTransport optional interfaceIndex → SO_BINDTOIFINDEX, TCP/TLS phase split

## Model Routing

- **S**：Security-critical；必須安全 review，不得由低階模型自主 merge。

**規則：** 任何模型都不得自主 merge；C/S/H 任務尤其需要指定 reviewer 或實機驗證。

## Preconditions

- 所有 dependencies 已完成：M4-NETIF-001。
- `docs/adr/M4-NETIF-001-interface-selection.md` 已 merge。

## Exact Files

- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxTLSTransport.swift`
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxTLSTransportTests.swift`
- `docs/platform/linux/M4-NETIF-006-linux-bind-to-interface.md`
- `evidence/issues/M4-NETIF-006/security-review.md`

Exact Files 以外若必須修改，停止並提出 follow-up，不得偷偷擴大 PR。

## Frozen Contract References

- `docs/adr/M4-NETIF-001-interface-selection.md`：preference model、fallback／restore、計數規則、持久化、狀態字彙與安全考量。

## Scope

- 可選 interfaceIndex（> 0），以 NIO socket option 在 SOL_SOCKET 對每個 socket（IPv4／IPv6）設 SO_BINDTOIFINDEX（Glibc 缺時本地定義 62）；strict 用 getsockopt 驗證
- TCP／TLS phase 切分：TCP 建立後的失敗只回 timeout(.handshake)、security(*)、transport(.disconnected) 或 transport(.reset)；保留既有 retry disposition
- index 0、EPERM、ENODEV、invalid index → transport(.unavailable)，不洩漏 channel；錯誤不含 errno 文字或介面名稱
- 記錄 kernel version 與未使用 --cap-add
- 只建立或修改「Exact Files」列出的檔案；其他檔案如需變更，先停止並提出 follow-up。
- 遵守 E14 與所有 Architecture Guardrails。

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
- [ ] RED：server 接受 TCP 但不回應 TLS → timeout(.handshake)，不是 timeout(.connect)（不計數）。
- [ ] RED：index 0 → transport(.unavailable)，socket 沒有被以 unbound 狀態連線。
- [ ] RED：綁 lo + loopback server 可連；綁不存在的 index → ENODEV 快速失敗；綁非 loopback 介面 + loopback server → 在 timeout 內以 counted code 失敗（不假設快速失敗）。
- [ ] RED：dual-stack 目標時每個 channel 都套用 socket option；strict 下 getsockopt 驗證不符時 attempt 失敗。
- [ ] Fresh-context security review 已記錄於 evidence。

## Automated Tests

- [ ] 至少一個 happy-path test。
- [ ] 至少一個 boundary/limit test。
- [ ] 至少一個 invalid input 或 failure test。
- [ ] 如有 async/state/resource：至少一個 cancel/cleanup/idempotency test。

## Required Commands

```bash
make verify-linux ISSUE=M4-NETIF-006
python3 Tools/Backlog/validate_package.py
make architecture-check
```

若 command contract 尚未由 dependency 建立，本 Issue 不得宣稱完成。

## Expected Evidence

- [ ] `evidence/issues/M4-NETIF-006/commands.json`：命令、exit code、起訖時間與 commit。
- [ ] `evidence/issues/M4-NETIF-006/tests/`：machine-readable test report。
- [ ] `evidence/issues/M4-NETIF-006/environment.json`：OS/hardware/network metadata（不含 address、host name、user name）。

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
- [ ] 完整 evidence package：`evidence/issues/M4-NETIF-006/`。
- [ ] 建議 PR title、PR body、rollback instructions 與 follow-up list。

## Rollback Conditions

- 新增 crash、stuck input、silent trust bypass、data leak、未預期的暴露面擴大或 compatibility regression。
- Tests 只能在放寬 assertion、跳過案例或使用不穩定 sleep 後通過。
- 實作偏離 `docs/adr/M4-NETIF-001-interface-selection.md`。

## Required Agent Handoff

完成回報必須依 `AGENT_HANDOFF_TEMPLATE.md`，逐條貼出 AC、命令結果、evidence path、known limitations 與 reviewer requirement。
