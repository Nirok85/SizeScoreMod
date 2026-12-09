# Session Policy and Installer

> 38 nodes · cohesion 0.07

## Key Concepts

- **Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll** (12 connections) — `README.md`
- **SizeScoreMod** (8 connections) — `README.md`
- **Install-SizeScoreMod.ps1** (6 connections) — `Install-SizeScoreMod.ps1`
- **Fail-Closed Lobby Policy** (6 connections) — `README.md`
- **Finding 14: Config Split and Installer Restore** (5 connections) — `AUDIT.txt`
- **Finding 6: LAN/Listen Blocked Without Online Session** (4 connections) — `AUDIT.txt`
- **Mod/SizeScoreMod/Scripts/config.lua (user overrides)** (3 connections) — `AUDIT.txt`
- **Review 3: hotkey_toggle = nil Does Not Disable the Hotkey** (3 connections) — `AUDIT_REVIEW.txt`
- **config_defaults.lua** (3 connections) — `Mod/SizeScoreMod/Scripts/config_defaults.lua`
- **MECCHA CHAMELEON (Steam AppID 4704690, PenguinHotel-Win64-Shipping.exe)** (3 connections) — `MODLOG.md`
- **Native Pre-Hook Safety Hardening** (3 connections) — `MODLOG.md`
- **allow_degraded_fallback Option** (3 connections) — `README.md`
- **Carry Rounding Mode** (3 connections) — `README.md`
- **DEGRADED (LookState only) Mode** (3 connections) — `README.md`
- **multiplier_mode = linear_with_overrides** (3 connections) — `README.md`
- **Size-to-Multiplier Scaling Table** (3 connections) — `README.md`
- **WBP_LookPoint Popup (+N) with Color Tiers** (3 connections) — `README.md`
- **allow_lan_without_session Config Key** (2 connections) — `AUDIT.txt`
- **Finding 12: classify_popup_tier Threshold Constants** (2 connections) — `AUDIT.txt`
- **Degraded Fallback Policy (allow_degraded_fallback=false)** (2 connections) — `MODLOG.md`
- **MODLOG Verified Environment & Game Facts** (2 connections) — `MODLOG.md`
- **Fail-Closed Lobby Policy (read_session_info states)** (2 connections) — `MODLOG.md`
- **Live Probing: RegisterHook Fires Post-ProcessLocalScriptFunction** (2 connections) — `MODLOG.md`
- **UE4SS v4.0.0 (30afe5ff, dwmapi.dll proxy)** (2 connections) — `MODLOG.md`
- **BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server) Hook Target** (2 connections) — `README.md`
- *... and 13 more nodes in this community*

## Relationships

- [Audit Findings and Remediation](Audit_Findings_and_Remediation.md) (6 shared connections)
- [Test Harness and Build](Test_Harness_and_Build.md) (5 shared connections)
- [Pure Size Math and Policy](Pure_Size_Math_and_Policy.md) (3 shared connections)
- [Native Hook Core and Docs](Native_Hook_Core_and_Docs.md) (1 shared connections)

## Source Files

- `AUDIT.txt`
- `AUDIT_REVIEW.txt`
- `Install-SizeScoreMod.ps1`
- `MODLOG.md`
- `Mod/SizeScoreMod/Scripts/config_defaults.lua`
- `Mod/SizeScoreMod/enabled.txt`
- `README.md`

## Audit Trail

- EXTRACTED: 43 (68%)
- INFERRED: 20 (32%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*