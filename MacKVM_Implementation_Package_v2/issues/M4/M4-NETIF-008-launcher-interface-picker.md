---
id: "M4-NETIF-008"
title: "MacKVMLauncher interface picker, fallback opt-in, indicators, disconnect and return"
milestone: "M4 - Cross-platform Beta（macOS / Windows / Linux）"
epic: "E15 - Discovery、Pairing 與 Product UI"
priority: "P1"
size: "M"
risk: "medium"
execution_tier: "A/H"
low_model_autonomous_merge: false
depends_on:
  - "M4-NETIF-003"
  - "M4-NETIF-004"
contract_refs:
  []
source_refs:
  - "docs/adr/M4-NETIF-001-interface-selection.md"
labels:
  - "milestone:M4"
  - "epic:E15"
  - "priority:P1"
  - "risk:medium"
  - "tier:A"
  - "tier:H"
  - "ui"
---

# M4-NETIF-008 — MacKVMLauncher interface picker, fallback opt-in, indicators, disconnect and return

> 依 [`docs/adr/M4-NETIF-001-interface-selection.md`](../../../docs/adr/M4-NETIF-001-interface-selection.md)（GitHub Issue #379）；本 Issue 為 GitHub Issue #386。

## Outcome

MacKVMLauncher interface picker, fallback opt-in, indicators, disconnect and return

## Model Routing

- **A**：可由 Haiku 等輕量模型實作，但仍需 CI；review 可抽查。
- **H**：需要實機、憑證、OS 權限或人工操作才能驗收。

**規則：** 任何模型都不得自主 merge；C/S/H 任務尤其需要指定 reviewer 或實機驗證。

## Preconditions

- 所有 dependencies 已完成：M4-NETIF-003, M4-NETIF-004。
- `docs/adr/M4-NETIF-001-interface-selection.md` 已 merge。

## Exact Files

- `Tools/MacKVMLauncher/Sources/main.swift`
- `docs/tooling/M4-NETIF-008-launcher-interface-picker.md`
- `evidence/issues/M4-NETIF-008/manual.md`

Exact Files 以外若必須修改，停止並提出 follow-up，不得偷偷擴大 PR。

## Frozen Contract References

- `docs/adr/M4-NETIF-001-interface-selection.md`：preference model、fallback／restore、計數規則、持久化、狀態字彙與安全考量。

## Scope

- Interface picker（Automatic + `MacKVM interfaces --json`，顯示 kind）與 off-by-default 的 fallback opt-in（旁附警語）
- config.json 持久化 `interface`／`allowInterfaceFallback`／`interfaceKind`；舊檔 → automatic；以 `--interface=<name>` 單一 token 傳遞
- 完整比對固定狀態行判斷狀態；fallback／not listening 持續顯示 menu-bar variant + banner；live session 不在指定介面時持續警示並提供「中斷並回到所選介面」（restart serve）
- 設定變更在下次 start 生效，server 執行中時提供「restart to apply」；不新增個人預設值
- 只建立或修改「Exact Files」列出的檔案；其他檔案如需變更，先停止並提出 follow-up。
- 遵守 E15 與所有 Architecture Guardrails。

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
- [ ] 名稱與 `MacKVM interfaces --json` 每個 entry 都以同一 regex 驗證；儲存的名稱無效時拒絕啟動並顯示錯誤，不悄悄改成 automatic。
- [ ] 無法辨識的狀態顯示「status unknown」，不顯示為正常；一般 log 行不會覆蓋 fallback 狀態。
- [ ] 選定介面時儲存 `interfaceKind`；目前 kind 與 `interfaceKind` 不同時顯示警告（不阻擋）；缺少 `interfaceKind` 時不警告。
- [ ] config 檔無法 decode 時顯示可見警告，不悄悄丟棄已存的介面設定。
- [ ] 含介面名稱的 argv log 不寫入檔案或 evidence。
- [ ] Manual/實機 evidence 已由非執行 Agent 的 reviewer 驗證。

## Automated Tests

- [ ] 至少一個 happy-path test。
- [ ] 至少一個 boundary/limit test。
- [ ] 至少一個 invalid input 或 failure test。
- [ ] 如有 async/state/resource：至少一個 cancel/cleanup/idempotency test。

## Required Commands

```bash
Tools/MacKVMLauncher/build.sh
python3 Tools/Backlog/validate_package.py
make architecture-check
```

若 command contract 尚未由 dependency 建立，本 Issue 不得宣稱完成。

## Expected Evidence

- [ ] `evidence/issues/M4-NETIF-008/commands.json`：命令、exit code、起訖時間與 commit。
- [ ] `evidence/issues/M4-NETIF-008/tests/`：machine-readable test report。
- [ ] `evidence/issues/M4-NETIF-008/environment.json`：OS/hardware/network metadata（不含 address、host name、user name）。
- [ ] `evidence/issues/M4-NETIF-008/manual.md`：步驟、預期、實際、reviewer。

## Manual Verification

- [ ] 依 Issue Focus 在指定 OS／硬體執行，不可用 mock 取代。
- [ ] 記錄日期、build commit、OS/build、CPU architecture 與網路拓撲（只用 generic interface 名稱）。
- [ ] 保存 sanitized log、result.json、必要 screenshot；不得包含 address、host name、user name 或 secret。
- [ ] 由 reviewer 確認操作結果，而不只接受 Agent 自述。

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
- 沒有指定的實機／權限／對端環境，不能以 mock 宣稱完成。

## Deliverables

- [ ] Exact Files 中列出的 production/test/docs 變更。
- [ ] 完整 evidence package：`evidence/issues/M4-NETIF-008/`。
- [ ] 建議 PR title、PR body、rollback instructions 與 follow-up list。

## Rollback Conditions

- 新增 crash、stuck input、silent trust bypass、data leak、未預期的暴露面擴大或 compatibility regression。
- Tests 只能在放寬 assertion、跳過案例或使用不穩定 sleep 後通過。
- 實作偏離 `docs/adr/M4-NETIF-001-interface-selection.md`。

## Required Agent Handoff

完成回報必須依 `AGENT_HANDOFF_TEMPLATE.md`，逐條貼出 AC、命令結果、evidence path、known limitations 與 reviewer requirement。
