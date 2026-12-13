# SizeScoreMod — Installation

Requires **RE-UE4SS v4.0.0** (<https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0>).
Install the mod on the **host**; clients do not need it. Private lobbies only.

## Русский

1. Установите [RE-UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0).
2. Закройте игру и распакуйте архив. Запустите PowerShell в распакованной папке и выполните
   `powershell -ExecutionPolicy Bypass -File .\Install-SizeScoreMod.ps1 -NoBuild`.
3. Запустите игру через Steam и создайте приватное лобби. Мод нужен хосту. **F7** включает и
   выключает масштабирование.

## English

1. Install [RE-UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0).
2. Close the game and unpack this archive. From the extracted folder run
   `powershell -ExecutionPolicy Bypass -File .\Install-SizeScoreMod.ps1 -NoBuild`.
3. Launch through Steam and create a private lobby. Install on the host. **F7** toggles scaling.

## 简体中文

1. 安装 [RE-UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0)。
2. 退出游戏并解压压缩包。在解压目录运行
   `powershell -ExecutionPolicy Bypass -File .\Install-SizeScoreMod.ps1 -NoBuild`。
3. 通过 Steam 启动并创建私人大厅。请在主机上安装模组。按 **F7** 切换倍率功能。

## Manual installation

Copy the contents of `Mod\SizeScoreMod` into
`<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\`. The target folder must directly
contain `enabled.txt`, `Scripts\` and `bin\`. Keep your existing `Scripts\config.lua` when
upgrading manually.

## Verifying and troubleshooting

The badge shows `SizeScore: READY (lobby)` in the lobby and `SizeScore: ACTIVE (N hiders)` in a
round. Diagnostics:
`<Mods>\SizeScoreMod\runtime\i_<token>\status.txt` (each game process has its own directory;
take the newest one). See the main README for the full troubleshooting table:

<https://github.com/Nirok85/SizeScoreMod#readme>
