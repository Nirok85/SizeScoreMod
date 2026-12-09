# Test Harness and Build

> 23 nodes · cohesion 0.10

## Key Concepts

- **run_tests.py** (17 connections) — `tests/run_tests.py`
- **native/build.bat** (5 connections) — `AUDIT.txt`
- **Review 1 (Blocking): VS '18' Path Removal Breaks Build and Tests** (5 connections) — `AUDIT_REVIEW.txt`
- **Finding 11: VS Path List and Python 3.8+ Compatibility** (4 connections) — `AUDIT.txt`
- **Live In-Game Verification (cLeon_game?listen)** (4 connections) — `MODLOG.md`
- **Review Verdict: Lua Tests Pass, Full Test Run Fails on MSVC Discovery** (3 connections) — `AUDIT_REVIEW.txt`
- **native/build.bat** (3 connections) — `README.md`
- **test_size_math.lua** (3 connections) — `tests/test_size_math.lua`
- **Offline + Native C++ Test Suite Verification** (2 connections) — `MODLOG.md`
- **Test Dependency: lupa>=2.0** (2 connections) — `tests/requirements.txt`
- **find_vcvars64()** (2 connections) — `tests/run_tests.py`
- **hashlib** (1 connections)
- **lupa** (1 connections)
- **os** (1 connections)
- **Path** (1 connections)
- **pathlib** (1 connections)
- **shutil** (1 connections)
- **subprocess** (1 connections)
- **sys** (1 connections)
- **tempfile** (1 connections)
- **assert_eq()** (1 connections) — `tests/test_size_math.lua`
- **assert_near()** (1 connections) — `tests/test_size_math.lua`
- **typing** (1 connections)

## Relationships

- [Audit Findings and Remediation](Audit_Findings_and_Remediation.md) (5 shared connections)
- [Session Policy and Installer](Session_Policy_and_Installer.md) (5 shared connections)
- [Native Hook Core and Docs](Native_Hook_Core_and_Docs.md) (1 shared connections)
- [Pure Size Math and Policy](Pure_Size_Math_and_Policy.md) (1 shared connections)

## Source Files

- `AUDIT.txt`
- `AUDIT_REVIEW.txt`
- `MODLOG.md`
- `README.md`
- `tests/requirements.txt`
- `tests/run_tests.py`
- `tests/test_size_math.lua`

## Audit Trail

- EXTRACTED: 30 (81%)
- INFERRED: 7 (19%)
- AMBIGUOUS: 0 (0%)

---

*Part of the graphify knowledge wiki. See [index](index.md) to navigate.*