---
id: "M4-NETIF-004"
title: "Mac listener interface scope + supervisor fallback/restore + serve --interface"
milestone: "M4 - Cross-platform Beta（macOS / Windows / Linux）"
epic: "E09 - macOS Server Input Capture"
priority: "P1"
size: "M"
risk: "critical"
execution_tier: "S"
low_model_autonomous_merge: false
depends_on:
  - "M4-NETIF-002"
  - "M4-NETIF-003"
contract_refs:
  []
source_refs:
  - "docs/adr/M4-NETIF-001-interface-selection.md"
labels:
  - "milestone:M4"
  - "epic:E09"
  - "priority:P1"
  - "risk:critical"
  - "tier:S"
  - "security"
---

# M4-NETIF-004 — Mac listener interface scope + supervisor fallback/restore + serve --interface

> 依 [`docs/adr/M4-NETIF-001-interface-selection.md`](../../../docs/adr/M4-NETIF-001-interface-selection.md)（GitHub Issue #379）；本 Issue 為 GitHub Issue #382。

## Outcome

Mac listener interface scope + supervisor fallback/restore + serve --interface

## Model Routing

- **S**：Security-critical；必須安全 review，不得由低階模型自主 merge。

**規則：** 任何模型都不得自主 merge；C/S/H 任務尤其需要指定 reviewer 或實機驗證。

## Preconditions

- 所有 dependencies 已完成：M4-NETIF-002, M4-NETIF-003。
- `docs/adr/M4-NETIF-001-interface-selection.md` 已 merge。

## Exact Files

- `Packages/MacPlatform/Sources/MacPlatform/MacTLSServerListener.swift`
- `Packages/MacPlatform/Sources/MacPlatform/ServerListenerSupervisor.swift`
- `Packages/MacPlatform/Sources/MacPlatform/ServerInterfaceOptions.swift`
- `Packages/MacPlatform/Tests/MacPlatformTests/MacTLSServerListenerTests.swift`
- `Packages/MacPlatform/Tests/MacPlatformTests/ServerListenerSupervisorTests.swift`
- `Packages/MacPlatform/Tests/MacPlatformTests/ServerInterfaceOptionsTests.swift`
- `Apps/macOS/MacKVM/ServerConfiguration.swift`
- `Apps/macOS/MacKVM/ServerRuntime.swift`
- `Apps/macOS/MacKVM/MacKVMApplication.swift`
- `docs/components/M4-NETIF-004-server-listener-supervisor.md`
- `evidence/issues/M4-NETIF-004/security-review.md`

Exact Files 以外若必須修改，停止並提出 follow-up，不得偷偷擴大 PR。

## Frozen Contract References

- `docs/adr/M4-NETIF-001-interface-selection.md`：preference model、fallback／restore、計數規則、持久化、狀態字彙與安全考量。

## Scope

- MacTLSServerListenerScope.interface(NWInterface) 以 requiredInterface 實作（確認 Equatable／Sendable）
- ServerListenerSupervisor：預設 strict（不在時不 listen、等待）；`--allow-interface-fallback` 時 path evidence 持續 ≥ 10 秒才 fallback；restore 不延遲、保留並標記 live session、關閉非 live 連線
- port in use（EADDRINUSE）仍 fatal；其他 listener failure 不擴大暴露面
- `serve --interface=<name> [--allow-interface-fallback]`；與 --loopback-only 併用或 modifier 單獨出現 exit 64；狀態行固定文字
- 只建立或修改「Exact Files」列出的檔案；其他檔案如需變更，先停止並提出 follow-up。
- 遵守 E09 與所有 Architecture Guardrails。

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
- [ ] Fresh-context security review 已記錄於 evidence。
- [ ] RED：先佔用 port → fatal exit，不 fallback。
- [ ] RED（fake path、fake clock）：拔線時 listener failure 先於 path update 到達 → strict server 進入等待而不是 exit；grace period（≤ 2 秒）後 path 仍可用 → fatal。
- [ ] RED：fake listener 注入通用 `.failed(ECONNABORTED)` 且 path 可用 → 不啟動 `.anyInterface` listener（fatal，與今天相同）。
- [ ] RED：strict 序列：介面不在 → 不 listen；出現 → listen；消失 → 停止 listen；全程不啟動 `.anyInterface`。
- [ ] RED（fake clock）：opt-in fallback 在 path 消失 10 秒後才發生；flap 不洩漏 listener、不同時跑兩個 listener。
- [ ] RED：fallback 中保持一條未完成 handshake 的連線，path 恢復後仍 restore，該連線被關閉。
- [ ] RED：restore 時 live session 存活並被標記；swap 時有 live accepted connection、以及 session 剛結束時 swap，都不出現 EADDRINUSE。
- [ ] 優先證明 `allowLocalEndpointReuse` 不需要；若必須設定：「先佔 port → fatal」RED test 在 reuse 開啟下執行、另加「server 運作中另一個 process 無法綁同一 port」test，並在 security-review evidence 記錄實際設定的 socket options。
- [ ] 負向 inbound test：scope 到非 loopback 介面時 loopback 連線失敗；scope 到 `lo0` 時經實體介面連線失敗。若 requiredInterface 不過濾 inbound，停止並修訂 ADR，不得自行改用 requiredLocalEndpoint。
- [ ] fallback listener 維持 `includePeerToPeer = false`，不新增任何廣告。
- [ ] 新增固定狀態行：strict not listening、waiting before fallback、fallback listening、a client connected during fallback、back on chosen interface、live session not on chosen interface；皆不含名稱／位址。
- [ ] 參數解析（exit 64 規則）以 MacPlatform 內的純函式實作並有 unit tests。

## Automated Tests

- [ ] 至少一個 happy-path test。
- [ ] 至少一個 boundary/limit test。
- [ ] 至少一個 invalid input 或 failure test。
- [ ] 如有 async/state/resource：至少一個 cancel/cleanup/idempotency test。

## Required Commands

```bash
swift test --package-path Packages/MacPlatform
xcodebuild -workspace MacKVM.xcworkspace -scheme MacKVM -destination 'platform=macOS' build
python3 Tools/Backlog/validate_package.py
make architecture-check
```

若 command contract 尚未由 dependency 建立，本 Issue 不得宣稱完成。

## Expected Evidence

- [ ] `evidence/issues/M4-NETIF-004/commands.json`：命令、exit code、起訖時間與 commit。
- [ ] `evidence/issues/M4-NETIF-004/tests/`：machine-readable test report。
- [ ] `evidence/issues/M4-NETIF-004/environment.json`：OS/hardware/network metadata（不含 address、host name、user name）。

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
- [ ] 完整 evidence package：`evidence/issues/M4-NETIF-004/`。
- [ ] 建議 PR title、PR body、rollback instructions 與 follow-up list。

## Rollback Conditions

- 新增 crash、stuck input、silent trust bypass、data leak、未預期的暴露面擴大或 compatibility regression。
- Tests 只能在放寬 assertion、跳過案例或使用不穩定 sleep 後通過。
- 實作偏離 `docs/adr/M4-NETIF-001-interface-selection.md`。

## Required Agent Handoff

完成回報必須依 `AGENT_HANDOFF_TEMPLATE.md`，逐條貼出 AC、命令結果、evidence path、known limitations 與 reviewer requirement。
