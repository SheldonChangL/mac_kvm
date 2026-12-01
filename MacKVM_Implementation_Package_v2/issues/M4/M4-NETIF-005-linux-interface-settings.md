---
id: "M4-NETIF-005"
title: "Linux interface catalog, mackvm-client interfaces and settings, connect --interface, settings file"
milestone: "M4 - Cross-platform Beta（macOS / Windows / Linux）"
epic: "E14 - Linux Platform"
priority: "P1"
size: "M"
risk: "high"
execution_tier: "S"
low_model_autonomous_merge: false
depends_on:
  - "M4-NETIF-002"
contract_refs:
  []
source_refs:
  - "docs/adr/M4-NETIF-001-interface-selection.md"
labels:
  - "milestone:M4"
  - "epic:E14"
  - "priority:P1"
  - "risk:high"
  - "tier:S"
  - "security"
---

# M4-NETIF-005 — Linux interface catalog, mackvm-client interfaces and settings, connect --interface, settings file

> 依 [`docs/adr/M4-NETIF-001-interface-selection.md`](../../../docs/adr/M4-NETIF-001-interface-selection.md)（GitHub Issue #379）；本 Issue 為 GitHub Issue #383。

## Outcome

Linux interface catalog, mackvm-client interfaces and settings, connect --interface, settings file

## Model Routing

- **S**：Security-critical；必須安全 review，不得由低階模型自主 merge。

**規則：** 任何模型都不得自主 merge；C/S/H 任務尤其需要指定 reviewer 或實機驗證。

## Preconditions

- 所有 dependencies 已完成：M4-NETIF-002。
- `docs/adr/M4-NETIF-001-interface-selection.md` 已 merge。

## Exact Files

- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxNetworkInterfaceCatalog.swift`
- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxClientSettingsStore.swift`
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxNetworkInterfaceCatalogTests.swift`
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxClientSettingsStoreTests.swift`
- `Apps/Linux/MacKVMClient/ClientConfiguration.swift`
- `Apps/Linux/MacKVMClient/ClientReport.swift`
- `Apps/Linux/MacKVMClient/main.swift`
- `Tests/Integration/LinuxClientRuntimeTests.swift`
- `docs/platform/linux/M4-NETIF-005-linux-interface-settings.md`
- `evidence/issues/M4-NETIF-005/security-review.md`

Exact Files 以外若必須修改，停止並提出 follow-up，不得偷偷擴大 PR。

## Frozen Contract References

- `docs/adr/M4-NETIF-001-interface-selection.md`：preference model、fallback／restore、計數規則、持久化、狀態字彙與安全考量。

## Scope

- LinuxNetworkInterfaceCatalog（getifaddrs，只在 unit 外的 CLI 使用）；不合名稱規則或名為 `auto` 者不輸出
- LinuxClientSettingsStore：`${XDG_CONFIG_HOME:-~/.config}/mackvm/client-settings.json`，O_EXCL|O_NOFOLLOW 0600 暫存檔 + fsync + rename + 目錄 fsync；讀取 O_NOFOLLOW|O_NONBLOCK + fstat 檢查
- 優先序 flag > file > automatic，整組取用；refused 與 unreadable 各有固定狀態行，皆 → automatic（非 strict）
- `settings set-interface <name|auto> [--strict]`（同時儲存當下 catalog 回報的 kind）、`settings show`（固定欄位：name、kind、strict）、`interfaces`、`connect --interface=<name> [--strict-interface]`（`status` 屬 007）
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
- [ ] RED：拒讀 symlink、FIFO、他人擁有、group／world writable、> 4 KiB 的檔案，以及 owner／mode 不對的 `mackvm` 目錄；`~/.config` 本身是 symlink 時仍可讀。
- [ ] RED：寫入不放寬目錄權限，暫存檔以 O_EXCL|O_NOFOLLOW 建立；automatic 存成空或不存在的欄位，不存 `auto`。
- [ ] RED：`--interface auto --strict-interface`、`settings set-interface auto --strict`、`--strict-interface` 單獨、`--interface <name>` 兩個 token 皆 exit 64。
- [ ] RED：flag 存在時不讀 file 的任一欄位；壞檔與被拒檔分別產生兩條不同的固定狀態行。
- [ ] RED：set-interface 儲存 kind；舊檔沒有 kind 時 `settings show` 輸出空 kind，不報錯。
- [ ] Fresh-context security review（檔案處理）已記錄於 evidence。

## Automated Tests

- [ ] 至少一個 happy-path test。
- [ ] 至少一個 boundary/limit test。
- [ ] 至少一個 invalid input 或 failure test。
- [ ] 如有 async/state/resource：至少一個 cancel/cleanup/idempotency test。

## Required Commands

```bash
make verify-linux ISSUE=M4-NETIF-005
python3 Tools/Backlog/validate_package.py
make architecture-check
```

若 command contract 尚未由 dependency 建立，本 Issue 不得宣稱完成。

## Expected Evidence

- [ ] `evidence/issues/M4-NETIF-005/commands.json`：命令、exit code、起訖時間與 commit。
- [ ] `evidence/issues/M4-NETIF-005/tests/`：machine-readable test report。
- [ ] `evidence/issues/M4-NETIF-005/environment.json`：OS/hardware/network metadata（不含 address、host name、user name）。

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
- [ ] 完整 evidence package：`evidence/issues/M4-NETIF-005/`。
- [ ] 建議 PR title、PR body、rollback instructions 與 follow-up list。

## Rollback Conditions

- 新增 crash、stuck input、silent trust bypass、data leak、未預期的暴露面擴大或 compatibility regression。
- Tests 只能在放寬 assertion、跳過案例或使用不穩定 sleep 後通過。
- 實作偏離 `docs/adr/M4-NETIF-001-interface-selection.md`。

## Required Agent Handoff

完成回報必須依 `AGENT_HANDOFF_TEMPLATE.md`，逐條貼出 AC、命令結果、evidence path、known limitations 與 reviewer requirement。
