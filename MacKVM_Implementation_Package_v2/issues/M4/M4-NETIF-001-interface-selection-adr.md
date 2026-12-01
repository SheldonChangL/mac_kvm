---
id: "M4-NETIF-001"
title: "ADR: network interface selection, fallback and settings UI"
milestone: "M4 - Cross-platform Beta（macOS / Windows / Linux）"
epic: "E00 - 產品方向與架構治理"
priority: "P1"
size: "M"
risk: "high"
execution_tier: "S"
low_model_autonomous_merge: false
depends_on:
  []
contract_refs:
  []
source_refs:
  - "docs/adr/M4-NETIF-001-interface-selection.md"
labels:
  - "milestone:M4"
  - "epic:E00"
  - "priority:P1"
  - "risk:high"
  - "tier:S"
  - "decision"
---

# M4-NETIF-001 — ADR: network interface selection, fallback and settings UI

> 依 [`docs/adr/M4-NETIF-001-interface-selection.md`](../../../docs/adr/M4-NETIF-001-interface-selection.md)（GitHub Issue #379）；本 Issue 為 GitHub Issue #379。

## Outcome

ADR: network interface selection, fallback and settings UI

## Model Routing

- **S**：Security-critical；必須安全 review，不得由低階模型自主 merge。

**規則：** 任何模型都不得自主 merge；C/S/H 任務尤其需要指定 reviewer 或實機驗證。

## Preconditions

- 無 dependency。
- Product Owner 決策已記錄於 GitHub Issue #379。

## Exact Files

- `docs/adr/M4-NETIF-001-interface-selection.md`
- `Tests/Contracts/test_m4_netif_001_interface_selection.py`
- `MacKVM_Implementation_Package_v2/issues_manifest.json`
- `MacKVM_Implementation_Package_v2/issues_index.csv`
- `MacKVM_Implementation_Package_v2/EXECUTION_ORDER.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-001-interface-selection-adr.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-002-interface-preference.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-003-mac-interface-catalog.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-004-mac-listener-interface-scope.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-005-linux-interface-settings.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-006-linux-bind-to-interface.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-007-linux-runtime-fallback.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-008-launcher-interface-picker.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-009-linux-zenity-settings.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-011-evidence-id-pattern.md`
- `MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-010-interface-selection-e2e.md`
- `evidence/issues/M4-NETIF-001/commands.json`
- `evidence/issues/M4-NETIF-001/environment.json`
- `evidence/issues/M4-NETIF-001/tests/`

Exact Files 以外若必須修改，停止並提出 follow-up，不得偷偷擴大 PR。

## Frozen Contract References

- `docs/adr/M4-NETIF-001-interface-selection.md`：preference model、fallback／restore、計數規則、持久化、狀態字彙與安全考量。

## Scope

- 凍結 InterfacePreference（automatic / named + fallback）與名稱規則（首字元英數、`auto` 保留、`--interface=<name>` 單一 token）
- Server：具名介面預設 strict、fallback opt-in、10 秒 hysteresis、只由 path evidence 觸發、restore 不延遲且保留 live session、port in use 仍 fatal、與 --loopback-only 互斥
- Client：SO_BINDTOIFINDEX、TCP／TLS phase 切分、計數／不計數失敗、門檻 3、return point、strict
- 持久化、優先序、狀態字彙、GUI 選擇、安全考量（不加 AF_NETLINK）、known issues 與 issue map
- 只建立或修改「Exact Files」列出的檔案；其他檔案如需變更，先停止並提出 follow-up。
- 遵守 E00 與所有 Architecture Guardrails。

## Out of Scope

- 不實作 live interface switching（套用設定以 restart 為準）。
- 不改變已凍結 contract、ADR 或 wire format；若不一致，必須停止。
- 不以跳過測試、放寬安全預設、吞掉錯誤或寫死 demo 值來通過驗收。
- 不在 log 或狀態行輸出 interface name、index 或 address。

## Implementation Procedure

- 1. 讀取 README、FROZEN_DECISIONS、ARCHITECTURE_GUARDRAILS、`docs/adr/M4-NETIF-001-interface-selection.md` 與本 Issue。
- 2. 檢查 depends_on 全部完成；否則停止。
- 3. 列出選項、限制、威脅、相容性與不可逆成本；產出可簽核 ADR，不先寫 production code。
- 4. 只依凍結 ADR 實作；不得自行推測 platform API 或 security behavior。
- 5. 執行 Required Commands，保存 machine-readable report 與必要實機 evidence。
- 6. 逐條填寫 Acceptance Criteria 對照、known limitations、rollback 與 follow-up。

## Acceptance Criteria

- [ ] 所有 Focus 項目均有可定位的 implementation、test 或簽核證據。
- [ ] ADR/spec 明確列出 Selected、Rejected、Consequences、Security/Compatibility impact 與 Rollback。
- [ ] 所有 open questions 都有 owner 與阻擋條件；不得以「之後再決定」通過。
- [ ] Security reviewer 已檢查 server fallback 的暴露面擴大、server 預設 strict、client strict mode，以及 unit 不加 AF_NETLINK。
- [ ] make docs-check 與 backlog validator 通過。
- [ ] Tier C 與 security fresh-context review 的所有 finding 均已在 ADR 或對應 Issue 處理，或列為有 owner 的 known issue。

## Automated Tests

- [ ] Markdown/schema lint。
- [ ] 所有 referenced contract/issue/evidence path 存在。
- [ ] Contract test 釘住 ADR 的關鍵不變量與 issue map。

## Required Commands

```bash
make docs-check
python3 Tools/Backlog/validate_package.py
python3 -m unittest Tests/Contracts/test_m4_netif_001_interface_selection.py -v
make architecture-check
```

若 command contract 尚未由 dependency 建立，本 Issue 不得宣稱完成。

## Expected Evidence

- [ ] `evidence/issues/M4-NETIF-001/commands.json`：命令、exit code、起訖時間與 commit。
- [ ] `evidence/issues/M4-NETIF-001/tests/`：machine-readable test report。
- [ ] `evidence/issues/M4-NETIF-001/environment.json`：OS/hardware/network metadata（不含 address、host name、user name）。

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
- [ ] 完整 evidence package：`evidence/issues/M4-NETIF-001/`。
- [ ] 建議 PR title、PR body、rollback instructions 與 follow-up list。

## Rollback Conditions

- 新增 crash、stuck input、silent trust bypass、data leak、未預期的暴露面擴大或 compatibility regression。
- Tests 只能在放寬 assertion、跳過案例或使用不穩定 sleep 後通過。
- 實作偏離 `docs/adr/M4-NETIF-001-interface-selection.md`。

## Required Agent Handoff

完成回報必須依 `AGENT_HANDOFF_TEMPLATE.md`，逐條貼出 AC、命令結果、evidence path、known limitations 與 reviewer requirement。
