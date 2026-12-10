# SizeScoreMod — 观察得分随躲藏者体型缩放

[Русский](README.md) · [English](README.en.md) · [简体中文](README.zh-CN.md)

适用于 **MECCHA CHAMELEON** 的模组（UE 5.6，[UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) v4.0.0）。

在原版游戏中，躲藏者（Survivor）每次被观察都会得到固定数量的得分——无论其体型多大：只有猫那么高的微型方块和占据半张地图的巨人，给猎人带来的都是同样的 `+45`。**SizeScoreMod 让这些得分与体型尺寸成正比：** 体型小不划算，体型大才划算。

```
体型 0.5  ->  x0.5   +45 -> +22, +23
体型 1.0  ->  x1.0   +45 -> +45
体型 1.4  ->  x1.4   +45 -> +63
体型 1.5  ->  x1.5   +45 -> +67, +68
体型 1.7  ->  x1.7   +45 -> +76, +77
```

模组能在**多人游戏中工作——前提是只在主机上安装**：得分由服务器计算，未安装模组的原版客户端看到的数字、`+N` 弹出提示、颜色、音效和观察轨迹都正确。单人游戏同样可用。

> **谁需要它。** 模组不会「强化」猎人，也不提供作弊：它只改变一条计分规则——一次观察能带来多少得分。回合总分仍是各次观察得分之和，只是现在它取决于目标的体型尺寸。

---

## 目录

- [快速开始](#快速开始)
- [这个模组具体做什么](#这个模组具体做什么)
- [要求](#要求)
- [安装](#安装)
- [内部工作原理](#内部工作原理)
- [配置](#配置)
- [HUD 指示器、热键与控制台](#hud-指示器热键与控制台)
- [如果出问题了](#如果出问题了)
- [限制与兼容性](#限制与兼容性)
- [卸载](#卸载)
- [从源码构建与测试](#从源码构建与测试)
- [仓库结构](#仓库结构)
- [许可证](#许可证)

---

## 快速开始

1. 将 **UE4SS v4.0.0** 安装到游戏中（见 [要求](#要求)）——没有它模组无法加载。
2. 下载仓库并运行安装器（Steam/游戏路径会自动检测，也可通过 `-GameDir` 指定）：

   ```powershell
   .\Install-SizeScoreMod.ps1
   ```

   如果自动搜索没有找到游戏，或需要指定非标准目录：

   ```powershell
   .\Install-SizeScoreMod.ps1 -GameDir "C:\Program Files (x86)\Steam\steamapps\common\MECCHA CHAMELEON"
   ```

3. **通过 Steam** 启动游戏（直接启动 `PenguinHotel-Win64-Shipping.exe` 无法通过 EOS 授权——见 [限制与兼容性](#限制与兼容性)），创建一个**私人大厅**。左上角的状态徽章**在大厅中、回合开始前**就会出现——`SizeScore: READY (lobby)`；准备阶段为——`SizeScore: READY (N hiders)`，若你自己就是躲藏者则为 `Size x1.4  |  Ready (x1.4)`；如果策略禁止缩放——`SizeScore: OFF (<原因>)`。活动回合中状态徽章会变为 `SizeScore: ACTIVE (N hiders)` / `Size x1.5  |  Score x1.5`。**F7** 键可随时开关模组。

如果没有状态徽章——请看 [如果出问题了](#如果出问题了)。

---

## 这个模组具体做什么

### 倍率 = 体型尺寸

基本规则（默认 `multiplier_mode = "linear_with_overrides"`）：`倍率 = 体型`（在检查 `size_overrides` 之后；`"linear"` 模式——同样的倍率，但不使用覆盖项）。它适用于任何尺寸——标准尺寸（`0.5`、`1.0`、`1.4`、`1.5`、`1.7`）以及游戏在改变尺寸的模式中偶尔给出的自定义/动态尺寸。倍率会被「安全钳制」`0.1 … 10.0` 限制，以免畸形的缩放给出 `x1000` 分。

尺寸取自多个来源并依次检查——因此模组能适应游戏对不同资源的命名方式：

1. Blueprint 类名（`..._1point5_C`、`..._1_5`、`Cube_1.4`）；
2. UI 中的尺寸文本（`x0.5`、`1.4x`）；
3. 角色的实时几何（胶囊体高度 / 网格缩放相对于基准 `Cube_1point0`）。

如果无法确定尺寸——倍率为 `1.0`，即原版行为。模组永远不会以损害玩家为代价去「猜测」。

### 哪些会缩放，哪些不会

模组在游戏计算并广播结果**之前**对得分进行缩放，因此所有派生结果都会一致地变化：

| 什么 | 是否缩放 | 说明 |
|---|---|---|
| 主机上的权威得分表 `LookState` | ✅ | 最终总分以此为基础计算 |
| `+N` 弹出提示（`WBP_LookPoint`） | ✅ | 包括颜色阈值：绿色 `<= 25`、青色 `26…40`、橙色 `> 40` |
| 弹出提示音（`SC_Point`、`SC_AddCoin`）与粒子 | ✅ | 由游戏按分值大小选择 |
| 猎人光束/轨迹（`Hunter:ShowEvent(Client)` → `NI_LookPointTrail`） | ✅ | 颜色与循环层级正确 |
| 排行榜表格（`SyncRanking` / `WatchRanking`） | ✅ | 不会加速 30 秒的 `UpdateTime` 计时器 |
| **Basic**、**Double**、**Chicken**、**Team Battle** 模式的结算 | ✅ | 通过 `AddToViewDataForce` 发放的 `+500` 奖励不会被扭曲 |
| 冷却、速度、命中判定框、角色行为 | ❌ | 模组不触碰玩法 |

### 诱饵 (Decoy)

在游戏自身的协议中，猎人客户端会把对躲藏者的直接观察得分与其诱饵（`BP_cLeonDecoy_Base_C`）的得分汇总到同一张 `SendTargetInView[OwnerPlayerState]` 映射中，**然后**才发送 RPC `AddtoViewDatas(Server)`。服务器实际无法区分 tick 的来源，因此诱饵会自然地继承其所有者体型尺寸的倍率——这是游戏自身的行为，而不是模组额外添加的逻辑。

### 模组不做什么

- 不让猎人透视墙壁、扩大视野半径或提高速度；
- 不改变角色尺寸、命中判定框和物理效果；
- 不作为作弊菜单使用，也不与外部服务器通信；
- 不通过网络发送任何内容——所有逻辑都在本地，网络复制保持原版。

---

## 要求

| 组件 | 版本 / 说明 |
|---|---|
| 游戏 | **MECCHA CHAMELEON**（Steam AppID `4704690`，`PenguinHotel-Win64-Shipping.exe`） |
| 引擎 | Unreal Engine **5.6** |
| 模组加载器 | **UE4SS v4.0.0**（`30afe5ff`），`FileVersion` 严格为 `4.0.0.0`（硬白名单，与原生 DLL 中一致），以代理加载器（`dwmapi.dll` / `winmm.dll` / `xinput1_3.dll`）的形式安装 |
| 操作系统 | Windows 10/11 x64 |
| 安装方式 | **仅安装在主机上**（客户端不需要模组） |
| 构建 DLL 所需 | Visual Studio 2019/2022/2026，须包含「Desktop development with C++」 |

> **UE4SS 版本很重要。** 原生预钩子会校验 ABI，当版本/结构不匹配时**它会自行禁用缩放**，而不是破坏得分。也就是说，在不支持的版本上模组不会弄坏游戏——它只是不会工作。安装器会提前检查：`ue4ss\UE4SS.dll` 必须存在，其 `FileVersion` 必须是 `4.0.0.0`，且游戏目录旁必须有代理加载器；否则安装会在对游戏文件夹做任何改动之前中止。

---

## 安装

### 方式 A — 安装器（推荐）

```powershell
# 安装（游戏路径会自动通过 Steam/注册表检测）
.\Install-SizeScoreMod.ps1

# 自定义游戏路径
.\Install-SizeScoreMod.ps1 -GameDir "D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON"

# 强制从源码重新构建原生 DLL（需要 MSVC）
.\Install-SizeScoreMod.ps1 -BuildNative

# 禁止自动构建（如果 DLL 过期或未通过清单校验，安装将以错误结束）
.\Install-SizeScoreMod.ps1 -NoBuild

# 卸载模组
.\Install-SizeScoreMod.ps1 -Uninstall
```

安装器首先确认 UE4SS v4 确实已安装：`ue4ss\UE4SS.dll` 存在，其 `FileVersion` 在白名单 `4.0.0.0` 内（与 `native\SizeScoreHook.cpp` 中的一致），并且旁边有代理加载器（`dwmapi.dll`、`winmm.dll` 或 `xinput1_3.dll`）。如果游戏正在运行，安装和卸载都会带着提示信息中止——已加载的 DLL 无法替换。随后安装器检查 `SizeScoreHook.dll` 的新鲜度与清单（如果有源码，会自动重新构建过期的 DLL，或在 `-NoBuild` 下以错误结束），把更新构建到相邻的临时文件夹，校验目录树，保留你的 `config.lua`，并以事务方式替换，任何失败时回滚整个之前的安装。回滚是严格的：如果无法自动恢复目录树，安装器会打印剩余 backup/staging 目录的路径供手动清理（而不是吞掉错误）。

> **写入权限。** Steam 库经常位于 `C:\Program Files (x86)`，普通用户无法在那里写入。如果 PowerShell 无法在 `...\Chameleon\Binaries\Win64\ue4ss\Mods` 中创建文件，安装器会带着提示停下：请**以管理员身份**运行 PowerShell，或选择可写的 Steam 库（把游戏移到另一个库）。

> 如果 PowerShell 阻止运行脚本：`powershell -ExecutionPolicy Bypass -File .\Install-SizeScoreMod.ps1`

### 方式 B — 手动

把 `Mod\SizeScoreMod` 文件夹整体复制到：

```
<游戏>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\
```

结果应当如下：

```
ue4ss\Mods\SizeScoreMod\
├── enabled.txt              <- 空标记文件，用于在 UE4SS 中启用模组
├── Scripts\
│   ├── main.lua             <- 主 Lua 模组（大厅策略、HUD、钩子）
│   ├── size_math.lua        <- 纯数学：尺寸解析、倍率、取整
│   ├── config_defaults.lua  <- 随附的默认设置（会被覆盖）
│   └── config.lua           <- 你的覆盖项（会保留）
└── bin\
    ├── SizeScoreHook.dll    <- 原生预钩子（在计算得分之前拦截）
    └── SizeScoreHook.sha256 <- 二进制文件与源码文件的 SHA-256 清单
```

### 方式 C — Thunderstore（模组管理器）

模组也已发布到 [Thunderstore 的 MECCHA CHAMELEON 社区](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/)：
可通过 Thunderstore Mod Manager / r2modman 安装，管理器会自动拉取 `MecchaChameleon_UE4SS` 依赖。
注意：社区 overlay 安装的是没有 `FileVersion 4.0.0.0` 的实验版 UE4SS，而原生预钩子需要官方
RE-UE4SS v4.0.0，否则模组会显示 `SizeScore: OFF (native_disarmed)`（见 [如果出问题了](#如果出问题了)）。

### 检查模组是否已加载

启动游戏后，打开 `<游戏>\Chameleon\Binaries\Win64\ue4ss\UE4SS.log` 并找到这些行：

```
[SizeScoreMod] SizeScoreMod initialized (root=...).
[SizeScoreMod] Native ProcessLocalScriptFunction pre-hook armed (ue4ss=4.0.0.0, abi=ok, instance=...).
[SizeScoreMod] Policy state: allowed=true reason=private_lobby_allowed
```

`Policy state` **只在**状态**发生变化时**打印（而不是每 250 毫秒），因此一次会话的日志中通常只有几行。钩子布防行里精确的 `ue4ss=4.0.0.0` 是有用信号：如果那里是别的版本，原生钩子就不会布防（`instance=...` 字段是与双游戏实例防护一起出现的；旧构建中没有它）。

在游戏内，`SizeScore: ...` 状态徽章**在大厅中**（阶段 0）就能看到——它指示模组已加载、当前生效的策略以及倍率。如果 UE4SS 控制台未启用（默认关闭，见 [HUD 指示器、热键与控制台](#hud-指示器热键与控制台)），不读日志也能在模组每约 2 秒更新的文件 `<Mods>\SizeScoreMod\runtime\status.txt` 中找到同样的数据。回合中是否发生缩放可通过 `+N` 弹出提示看出。

---

## 内部工作原理

### 问题：普通 Lua 钩子触发得太晚

在 UE4SS v4 中，针对 Blueprint 函数（`/Game/...`）的 `RegisterHook` 是**事后**调用的——此时服务器已经写入 `LookState` 并广播了弹出提示、音效和轨迹的 `NetMulticast` 包。如果在这种钩子里修改得分，就会出现不同步：得分表里是一个数字，弹出提示和轨迹里却是另一个。

因此模组在**入口**处拦截调用，早于任何计算和网络发送。

### 解决方案：原生预钩子

`bin/SizeScoreHook.dll`（源码见 [native/SizeScoreHook.cpp](native/SizeScoreHook.cpp)）通过 `RegisterProcessLocalScriptFunctionPreCallback` 注册，并拦截

```
BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)
```

——这是所有观察得分都会经过的唯一入口（既包括主机的本地调用，也包括猎人客户端的 RPC）。

单次调用的处理顺序：

1. **栈解析**——从 `FFrame` 中取出 `OutParms`（或按经过验证的 `FProperty::Offset_Internal` 偏移取 `Locals`）：参数严格按真实的 `FProperty*` 标识符匹配（`PlayerStates` 和 `Points` 通过 UE4SS 的 `ForEachProperty` / `UStruct::FindProperty`）。如果没有确认参数身份，模组会**拒绝修改（fail-closed）**，绝不「按位置」猜测数组。
2. **安全检查（fail-closed）。** 在每次访问内存之前：
   - 检查 `RC::Unreal::IsInGameThread()`（UE4SS 的 GameThread 约定；若从其他线程调用，钩子会被禁用）；
   - `VirtualQuery` 作为指针可读/可写性检查（不用于同步原语）；
   - 指针的规范性以及每个 `PlayerState*` 的对齐；
   - 不变量 `FFrame::Object == Context`，以及得分允许范围检查（`0 .. 1_000_000`，防止 `int32_t` 溢出和 UB）；
   - 数组边界，以及通过 SEH 保护的注册/解析（`__try / __except`）。

   只要有一项检查未通过——返回码 `FRAME_STATUS_*`，本次调用的缩放被跳过，失败计数进入统计（`abi_ok=0`、`restart_required=1`）。在 ABI 或 `CmdDisable` 故障之后，模组会**阻止钩子直到游戏重启**。不存在「只应用了一半」的得分。
3. **就地缩放。** 每个得分点乘以所属躲藏者的倍率；对每个玩家维护小数部分的累积进位（`rounding = "carry"`）。
4. **之后交给游戏原有流程。** 已缩放的数字进入 `LookState`、弹出提示、音效、轨迹、排行榜和结算。无需再向客户端额外发送任何内容。

```
猎人客户端                     主机                          客户端
      |                          |                               |
      |  AddtoViewDatas(Server)  |                               |
      |------------------------->| [SizeScoreHook] validate ABI  |
      |                          | scale Points[i] * mult        |
      |                          | -> LookState (authoritative)  |
      |                          | NetMulticast popups/trails    |
      |                          |------------------------------>|  看到 +N，
      |                          |                               |  颜色、音效
```

### 取整：为什么是 `+22, +23` 而不是 `+23, +23`

得分是整数，而 `0.5 × 45 = 22.5`。如果每次 tick 单独取整，尺寸为 `0.5` 的玩家会得到 `23 + 23 + …`，总和超过原版——也就是倍率会「漂移」。因此默认启用 `carry` 模式：小数部分在 tick 之间累积，`0.5 × 45` 会稳定地先给 `22`、再给 `23`——总和正好 `45`，即 `45 × 0.5`。在长距离上倍率保持诚实。

也提供常规模式：`round`、`floor`、`ceil`。

### 大厅策略（fail-closed）

模组有意**在无法检查大厅规则的地方拒绝工作**，而不是悄悄改变其他玩家的平衡。以下情况下缩放会被禁用：

| 原因（`sizescore status` / HUD / `runtime\status.txt`） | 出现时机 |
|---|---|
| `not_authority` | 你不是主机——得分由服务器计算，客户端不需要模组 |
| `disabled_by_config` | 配置中 `enabled = false` |
| `session_inspect_failed` | 已过时的通用原因「无法读取 `OnlineSessionSubsystem`」；较新的构建会打印下面列表中的具体原因 |
| `no_subsystem` | 未找到在线会话子系统（尚未创建 / 上下文不对） |
| `read_error` | 读取会话设置时发生异常/失败 |
| `settings_missing` | `GetSessionSettings()` 返回的对象没有 `Settings` |
| `settings_iter_failed` | 无法遍历设置（读取时发生异常） |
| `settings_empty` | 会话设置中没有任何记录——不可信任 |
| `get_value_failed` | `GetSessionSettings():GetValue()` 返回 `nil` 或抛出异常 |
| `session_unverified_offline` | 会话缺失不足约 3 次更新，且网络类型未在 Lua 中 exposed——「离线」尚未确认 |
| `public_lobby_blocked` | 大厅是公开的（`IsPrivate ~= true`） |
| `privacy_unknown_blocked` | 大厅的私密性无法确定 |
| `lobby_no_mods` | 大厅设置中禁止模组 |
| `search_tag_37_no_mods` | 会话标签中包含 `SearchTag_37`（「no mods」） |
| `session_tag_unknown_blocked` | 无法读取会话标签（包括空字符串的情况） |
| `unverified_multiplayer_session` | 没有在线会话的 LAN/listen 会话：私密性与标签都无法验证 |
| `player_count_unknown` | 玩家数量未知 |
| `offline_solo_disallowed` | 单人游戏被配置禁止 |
| `foreign_instance_config` | `runtime\` 文件属于另一个正在运行的游戏实例（同一台机器上存在两份游戏） |
| `native_config_write_failed` | Lua 无法为原生 DLL 写入 `runtime\config.cfg`/`multipliers.cfg`（权限/杀毒软件/锁） |
| `native_data_latch` | 原生 DLL 记录到一系列数据异常（不是 ABI）并临时停止缩放；可通过 `CmdReenable`/重启回合解决 |
| `internal_error` | Lua 更新循环内部错误（模组会安全地关闭）；详情见 `UE4SS.log` |
| `hook_never_matched` | 钩子已注册，但从未匹配到目标函数 `AddtoViewDatas(Server)`（通常在游戏更新之后——模组会安全地不进行缩放）；会写入日志和 `status.txt` |

可以在单人模式（`offline_local_authority`）和私人大厅（`private_lobby_allowed`）中游玩。对于可信的 LAN 有显式的选择加入项 `allow_lan_without_session = true`。会话设置检查会为性能而缓存，并在 `GameState`、玩家数量、游戏阶段/模式变化时强制重置；在大厅和禁止状态下缓存每约 0.5 秒刷新一次（活动回合中每约 2.0 秒）。

### 原生 DLL 不可用时

默认情况下（`allow_degraded_fallback = false`）模组会**完全禁用**缩放：宁可不工作，也不愿向玩家显示 `+30` 的弹出提示却在表中写入 `+45`。

如果显式启用 `allow_degraded_fallback = true`，模组会进入 `DEGRADED (LookState only)` 模式：表中的得分由 Lua 后置钩子缩放，但弹出提示、音效和轨迹保持原版（正是那种不同步）。这是为更看重总分的玩家提供的自觉折中。

<details>
<summary>技术细节：结构与偏移</summary>

- `FFrame`：`Node` (+0x10)、`Object` (+0x18)、`Code` (+0x20)、`Locals` (+0x28)、`OutParms` (+0x80)——都提取为命名常量，并用 `static_assert` 校验指针大小。
- 导出函数 `RegisterProcessLocalScriptFunctionPreCallback` 只在按白名单校验 `UE4SS.dll` 版本（`4.0.0.0`）之后，按签名 `void(UObject*, FFrame&, void*)` 的**精确 mangled 名称**检查；前缀扫描仅用于诊断（`incompatible_pre_pls_export`），并且从不会调用未经证实的导出。注册本身由 SEH 边界保护。
- 参数 `PlayerStates` 和 `Points` 严格按 `FProperty*` 绑定（`outparam_mode=1`），通过 Lua 的 `ForEachProperty` 或 C++ 的 `UStruct::FindProperty` 解析。
- 配置 `RuntimeConfig` 在 `SRWLOCK` 下读取，IPC 文件（`runtime\config.cfg`、`runtime\multipliers.cfg`、`runtime\stats.txt`）通过临时文件原子写入，包含单调递增的代际计数器（`config_gen`、`mult_gen`、`stats_seq`）和 FNV-1a 校验和（`checksum`）。
- DLL 中嵌入 `build_stamp=hash-based`（确定性的标记，代替 `__TIMESTAMP__`）、`SIZESCORE_SOURCE_SHA256`（源码内容的权威 SHA-256）和 `SIZESCORE_BUILD_SCRIPT_SHA256`（`native/build.bat` 的 SHA-256）；安装器和测试会把它们与 `SizeScoreHook.sha256` 清单（`dll_sha256`、`source_sha256`、`build_script_sha256`）核对。
- `config.lua` 的所有字段在与 `config_defaults.lua` 合并后都会被校验；错误的类型、未知的键或 `min_multiplier > max_multiplier` 会被安全地重置为默认值，并向 `UE4SS.log` 写入警告。

</details>

---

## 配置

设置分为两个文件：

| 文件 | 用途 | 模组更新时 |
|---|---|---|
| `Scripts\config_defaults.lua` | 随附的默认值 | **会被覆盖**（新选项会自动出现） |
| `Scripts\config.lua` | 仅你的覆盖项 | **会保留** |

正确的修改方式是把需要的键加入 `config.lua`：

```lua
-- Mod/SizeScoreMod/Scripts/config.lua
return {
    hotkey_toggle = "F8",
    show_hud_badge = false,
    rounding = "round",
    size_overrides = {
        ["0.5"] = 0.75,   -- 给体型小的稍柔和一点
        ["1.7"] = 2.0,    -- 给巨人双倍得分
    },
}
```

### 全部参数

| 键 | 默认值 | 描述 |
|---|---|---|
| `enabled` | `true` | 模组总开关 |
| `multiplier_mode` | `"linear_with_overrides"` | `"linear"` — 倍率 = 尺寸；`"linear_with_overrides"` — 先查 `size_overrides`，再按尺寸；`"table"` — 只用 `size_overrides`，否则为 `1.0` |
| `size_overrides` | `{}` | 覆盖项：数值形式的尺寸键（`["1.5"] = 1.8`）或类名子串（`["Cube"] = 2.0`）。优先级：最长子串 → 字典序 → 精确尺寸 |
| `min_multiplier` / `max_multiplier` | `0.1` / `10.0` | 倍率的安全钳制 |
| `rounding` | `"carry"` | `"carry"`（长距离下求和公平）/ `"round"` / `"floor"` / `"ceil"` |
| `min_points` | `0` | 当 `base > 0` 时每 tick 的最低得分（`0` 能在 1 分的微 tick 上保住 carry 精度） |
| `require_private_lobby` | `true` | 要求 `IsPrivate == true` |
| `respect_no_mods_tag` | `true` | 阻止带有「no mods」标签的大厅 |
| `allow_offline_solo` | `true` | 允许单人游戏 |
| `allow_lan_without_session` | `false` | 允许没有在线会话的 LAN/listen（不检查私密性） |
| `allow_degraded_fallback` | `false` | DLL 拒绝时改为 `DEGRADED (LookState only)` 模式，而不是完全禁用 |
| `show_hud_badge` | `true` | 显示状态徽章 |
| `hud_offset_x` / `hud_offset_y` | `24` / `22` | 状态徽章在屏幕上的位置 |
| `hotkey_toggle` | `"F7"` | 开/关热键；`false` — 禁用（不是 `nil`） |
| `debug_log` | `false` | 向 `UE4SS.log` 输出详细日志 |

---

## HUD 指示器、热键与控制台

状态徽章只对主机可见，但现在**大厅中（阶段 0）**和对局中都会显示。确切的文本：

| 状态徽章 | 含义 |
|---|---|
| `SizeScore: READY (lobby)` | 大厅（阶段 0）——模组已加载并等待开始；现在这里也会显示状态徽章 |
| `SizeScore: READY (N hiders)` | 准备阶段（1），模组就绪；`N` — 躲藏者数量 |
| `Size x1.4  |  Ready (x1.4)` | 准备阶段（1），你自己就是躲藏者：你的尺寸与倍率（格式为 `Size x%.2g  \|  Ready (x%.2g)`，`\|` 两侧各有**两个空格**） |
| `SizeScore: ACTIVE (N hiders)` | 活动回合（阶段 2），一切正常 |
| `Size x1.5  |  Score x1.5` | 活动回合，你自己就是躲藏者（精确格式 `Size x%.2g  \|  Score x%.2g`，`\|` 两侧各有**两个空格**；`%.2g` = 两位有效数字，因此为 `Size x1.5`、`Size x0.5`、`Size x1.7`） |
| `SizeScore: IDLE (<原因>)` | 不在活动阶段/未知模式；括号内为策略表中的原因 |
| `SizeScore: OFF (<原因>)` | 策略禁止缩放（原因见上表） |
| `SizeScore: OFF (native_disarmed)` | 原生 DLL 已注册但不可用（例如 ABI/CmdDisable 故障后）——需要重启游戏 |
| `SizeScore: DEGRADED (LookState only)` | DLL 不可用，运行受限模式 |
| `SizeScore: ROUND END` | 回合结束 |

带尺寸的行的颜色：倍率 `< 0.99` 时为**绿色**（体型小——得分更少），`> 1.01` 时为**橙色**（体型大——得分更多），在 `0.99…1.01` 范围内为中性色。不躲藏的主机自身图标按状态显示为青色/灰色。

**热键：** `F7` —— 随时开/关（日志中为：`Runtime scaling toggled`）。通过 `hotkey_toggle` 修改（要禁用请用 `false`，而不是 `nil`）。执行 `sizescore reload` 后旧回调立即停止触发，如果新按键未被占用则会绑定（UE4SS v4 中按键注册的完全解除发生在游戏重启时）。

### `runtime\status.txt` — 无需控制台的诊断

模组每约 2 秒（以及强制同步时）原子地重写 `<Mods>\SizeScoreMod\runtime\status.txt`（`tmp`+rename，带 `.bak` 兜底）。格式为 `key=value` 行，键为 ASCII，值经过清理。当前键集合：`seq`、`mode`、`allowed`、`reason`、`phase`、`game_mode`、`players`、`active`、`native_hook`、`abi_ok`、`restart_kind`、`target_matches`、`sync_fail_count`、`hiders`、`last_sync_status`、`hook_never_matched`，以及 `hider=<PlayerState>|size=<数值>|mult=<数值>` 行（每个躲藏者各一行）。游戏运行时可以用记事本打开该文件；当 UE4SS 控制台关闭时，它完全替代 `sizescore status`。如果文件没有出现——说明模组未加载或没有运行到 `sync_state`（请查看 `UE4SS.log`）。

### UE4SS 控制台：默认是关闭的

在 UE4SS 的标准安装中控制台是**关闭的**：`...\Win64\ue4ss\UE4SS-settings.ini` 中默认 `ConsoleEnabled = 0` 和 `GuiConsoleEnabled = 0`，而 `...\Win64\ue4ss\Mods\mods.txt` 中是 `ConsoleEnablerMod : 0`。控制台关闭时 `sizescore ...` 命令不可用（此时 `UE4SS.log` 中没有错误——这是预期行为）。可以用以下方式之一启用：

1. **GUI 控制台（推荐）：** 在 `UE4SS-settings.ini` 中（键位于 `[General]` 段；如果布局不同——请按名称查找）设置 `GuiConsoleEnabled = 1` 和 `GuiConsoleVisible = 1`；必要时也设置 `ConsoleEnabled = 1`。
2. **ConsoleEnablerMod：** 在 `ue4ss\Mods\mods.txt` 中把 `ConsoleEnablerMod : 0` 改为 `ConsoleEnablerMod : 1`。
3. 重启游戏；打开控制台的按键在 `UE4SS-settings.ini` 中设置（`ConsoleKey`，默认 `` ` ``/`~`——取决于版本和键盘布局）。

没有控制台时请使用 `runtime\status.txt`（见上）和 HUD——常规诊断这样就够了。

### `runtime\trail.txt` — 最后一次 tick 的轨迹（用于分析崩溃）

如果游戏**崩溃了**，下次启动时请查看 `<Mods>\SizeScoreMod\runtime\trail.prev.txt`：
这是上一个进程保存下来的轨迹。其中有 `stage`（`sync_start` / `survivors` /
`native_push` / `hud` / `sync_end`）、`phase`、`players`、`policy` 和 `instance_id`。
通过 `stage`+`phase` 组合可以看出进程死在哪一步（`UE4SS.log` 在启动时会被清空，
所以这是唯一保留下来的轨迹）。如果你要报告崩溃——请附上 `trail.prev.txt`、
`runtime\status.txt` 和崩溃时间。

命令（如果控制台已启用，在主机上执行）：

```
sizescore status    # 模式、大厅策略、所有躲藏者的尺寸与倍率、原生钩子统计
sizescore toggle    # 开/关
sizescore reload    # 无需重启游戏即可重新读取 config.lua 和热键（在 CmdDisable/ABI 故障后恢复原生钩子需要重启游戏）
sizescore reset     # 重置计数器和累积的小数余量
```

---

## 如果出问题了

先查看 `runtime\status.txt`（或控制台已启用时用 `sizescore status`）——那里能直接看到模式和原因。大厅中的 HUD 也会显示状态。

| 症状 | 原因 | 处理办法 |
|---|---|---|
| 没有状态徽章，得分是原版的 | 模组未加载 | 检查 `Scripts\` 旁的 `enabled.txt`，在 `UE4SS.log` 中查找 `SizeScoreMod initialized`；确认安装器已输出 `UE4SS verified` |
| `SizeScore: OFF (public_lobby_blocked)` | 大厅是公开的 | 创建**私人大厅** |
| `SizeScore: OFF (search_tag_37_no_mods)` / `lobby_no_mods` | 大厅中禁止模组 | 在大厅设置中启用模组 |
| `SizeScore: OFF (not_authority)` | 你不是主机 | 模组只在主机上需要；客户端不需要它 |
| `SizeScore: OFF (unverified_multiplayer_session)` | 没有在线会话的 LAN 会话 | 对于可信的 LAN：设置 `allow_lan_without_session = true`，或通过在线会话进行游戏 |
| `SizeScore: OFF (no_subsystem)` / `settings_missing` / `settings_iter_failed` / `settings_empty` / `get_value_failed` / `read_error` | 无法读取会话设置（包括游戏更新之后） | 检查游戏/UE4SS 版本，必要时更新模组；详情见 `UE4SS.log` |
| `SizeScore: OFF (session_unverified_offline)` | 会话不存在，但「离线」尚未确认（连续更新不足约 3 次） | 等几秒；如果仍未恢复——请查看 `UE4SS.log`（会话可能正在创建/重建） |
| `SizeScore: OFF (session_inspect_failed)` | 已过时的通用会话读取原因 | 同上；较新的构建会打印具体原因（见上一行） |
| `SizeScore: OFF (foreign_instance_config)` | 两个正在运行的游戏实例共用一个 `runtime\` | 关闭多余的游戏副本；如果情况并非如此——删除 `runtime\config.cfg`/`multipliers.cfg`/`stats.txt` 并重启游戏 |
| `SizeScore: OFF (native_config_write_failed)` | Lua 无法写入 `runtime\` 文件 | 关闭游戏，检查模组文件夹权限和杀毒软件；以管理员身份运行 PowerShell 并重新安装模组 |
| `hook_never_matched` 出现在 `status.txt` / `UE4SS.log` 中 | 钩子已布防，但目标 `AddtoViewDatas(Server)` 未匹配（通常在游戏更新之后） | fail-closed 的安全行为；此时 HUD 仍会显示正常状态；请检查游戏版本，等待模组更新 |
| `SizeScore: DEGRADED (LookState only)` | `SizeScoreHook.dll` 未加载 | 检查 `bin\SizeScoreHook.dll` 是否存在且未被杀毒软件拦截；在 `UE4SS.log` 中查找 `abi_ok=0` |
| 模组曾正常工作，之后失效 | 游戏更新且 ABI 发生变化 | 这是预期的安全行为（fail-safe）；请等待模组更新 |
| 弹出提示 `+N` 与得分表不一致 | 启用了 `DEGRADED`，或你的配置在事后修改得分 | 关闭 `allow_degraded_fallback`，移除修改得分的第三方模组 |
| 得分「不对」 | 倍率基于尺寸计算 | 查看 `sizescore status` / `runtime\status.txt`（其中会列出每个玩家的 `size` 和 `mult`）或 `runtime\stats.txt` |
| 游戏崩溃（例如在选择体型 x1.4 时） | UE4SS 内部在角色切换/重生交界处发生硬崩溃；需要轨迹来定位元凶 | 崩溃后不要立刻重启游戏：先复制 `runtime\trail.txt` 和 `runtime\status.txt`，然后再启动游戏——上一次的轨迹会保存到 `runtime\trail.prev.txt`；请提供这两个文件和崩溃时间 |
| 游戏无法启动，窗口显示 `Failed due to invalid or missing authentication token` | `PenguinHotel-Win64-Shipping.exe` 被直接启动，绕过了 Steam | **只能通过 Steam 启动游戏**（或 `steam.exe -applaunch 4704690`）；直接启动会破坏 EOS 授权 |
| `sizescore ...` 不起作用，控制台打不开 | UE4SS 默认 `ConsoleEnabled=0`/`GuiConsoleEnabled=0` 且 `ConsoleEnablerMod : 0` | 启用控制台（见 [HUD 指示器、热键与控制台](#hud-指示器热键与控制台)），或改用 `runtime\status.txt` |

有用的文件：

- `ue4ss\UE4SS.log` — 模组加载与运行日志（`Policy state`、`pre-hook armed` 行，Lua/ABI 错误）；
- `<Mods>\SizeScoreMod\runtime\status.txt` — 无需控制台的简要状态：`mode`、`allowed`、`reason`、`phase`、`game_mode`、`players`、`active`、`native_hook`、`abi_ok`、`restart_kind`、`target_matches`、`sync_fail_count`、`hiders`、`last_sync_status`、`hook_never_matched` 以及 `hider=...|size=...|mult=...` 行；每约 2 秒更新一次；
- `<Mods>\SizeScoreMod\runtime\stats.txt` — 原生钩子统计，格式为 `key=value`。**键集合取决于 DLL 版本**（缺少某个字段不是错误）。主要键：`abi_ok`、`abi_status`、`abi_errors`、`restart_required`、`hook_registered`、`game_thread_guard`、`ue4ss_version`、`outparam_mode`、`last_cmd_status`、`config_gen`、`mult_gen`、`stats_seq`、`round_token`、`sync_gen`、`build_stamp`、`source_sha256`、`enabled`、`total_events`、`total_base`、`total_scaled`、`entries`、`checksum`，以及 `entry=...` 行（每个玩家的尺寸/倍率/carry）和 `event=...` 行（最近的得分记录）。较新的构建还会额外写入 `instance_id`、`target_matches`、`target_skips`、`last_skip_status`、`warn_count`、`last_warn_status`、`restart_kind`、`param_sizes`、`toolset`；
- `sizescore reset` — 如果得分在回合之间「卡住」时使用。

---

## 限制与兼容性

- **仅主机。** 客户端不需要模组：得分由服务器计算，网络复制保持原版。
- **不要与其他同样会修改观察得分的模组一起使用**——会造成双重缩放。
- **与引擎版本绑定。** 预钩子会校验 ABI；当游戏更新改变了 `FFrame`/函数签名时，模组会安全地禁用（`abi_ok=0`），而不是破坏得分。
- **私人大厅与对「no mods」标签的尊重**——默认情况下模组不会在公开大厅以及禁止模组的地方工作。
- **诱饵继承其所有者的倍率**——这是游戏协议的连带结果（见 [诱饵](#诱饵-decoy)）。
- **其他玩家看不到模组**——他们收到的数字已经由主机计算好；他们那边不需要安装任何东西。
- **只能通过 Steam 启动。** 直接启动 `PenguinHotel-Win64-Shipping.exe`（调试 UE4SS 时的常见做法）会卡在 EOS 授权并显示 `Failed due to invalid or missing authentication token`——游戏无法启动。请通过 Steam 或 `steam.exe -applaunch 4704690 -windowed ...` 启动；诊断详情见 [如果出问题了](#如果出问题了)。

---

## 卸载

```powershell
# 卸载模组；用户的 config.lua 会保存到备份
.\Install-SizeScoreMod.ps1 -Uninstall

# 卸载模组并且不保存用户的 config.lua（明确放弃备份）
.\Install-SizeScoreMod.ps1 -Uninstall -KeepConfig:$false
```

`-Uninstall` 不会悄悄删除用户设置：

1. 检查游戏未在运行；
2. 如果 `Scripts\config.lua` **与随附模板不同**（即你修改过它），先把它复制到 `<Mods>\SizeScoreMod.config.lua.bak` 并**打印备份的完整路径**；如果文件与模板一致，则不创建备份（也会打印相应消息），而在 `-KeepConfig:$false` 下会有意不创建备份（打印警告）；
3. 删除模组文件夹及其中的 `runtime\`，并报告删除了多少个诊断文件（`stats.txt`、`config.cfg`、`multipliers.cfg`）；
4. 清理中断的安装遗留的 `.SizeScoreMod.backup.*` / `.SizeScoreMod.staging.*` 目录；如果某些内容无法删除——打印供手动清理的路径并以错误结束。

重装后恢复设置：把 `<Mods>\SizeScoreMod.config.lua.bak` 复制到 `<Mods>\SizeScoreMod\Scripts\config.lua`。

也可以手动删除——但那样不会创建 `config.lua` 备份：

```
<游戏>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\
```

模组不会在自己的文件夹之外写入任何内容（除了其中的 `runtime\`）。

---

## 从源码构建与测试

### 原生 DLL

```powershell
.\native\build.bat
```

脚本会自己找到 MSVC：先在 PATH 中找 `cl.exe`，然后用 `vswhere`，再尝试 Visual Studio **2019 / 2022 / 2026** 的标准路径（包括 `18` 和 `2026` 目录、`vcvars64.bat`）。它把 `SizeScoreHook.cpp` 编译为 `Mod\SizeScoreMod\bin\SizeScoreHook.dll`（`/O2 /W4 /MD /LD`），并生成清单 `Mod\SizeScoreMod\bin\SizeScoreHook.sha256`，其中嵌入源码的 SHA-256 和 DLL 的哈希。

需要「Desktop development with C++」（MSVC x64）。如果没有 VS——可以只安装 **Build Tools**。

### 测试

**要求：** Windows 10/11、**Windows PowerShell 5.1**（`powershell.exe`）、**MSVC x64**（Visual Studio 2019/2022/2026 或带「Desktop development with C++」的 Build Tools）以及 Python 3.8+ 和 `lupa` 包。没有 MSVC/Windows 时，原生测试和安装器测试不会跳过，而是以明确的错误消息失败——这是有意为之：没有原生门禁的「静默绿色」测试运行比报错更危险。

```powershell
pip install -r .\tests\requirements.txt
python .\tests\run_tests.py
```

检查内容：

| 测试块 | 内容 |
|---|---|
| Lua 数学（`tests\test_size_math.lua`） | 审计时 119 项检查（实际数字由测试自身打印）：尺寸解析（不会对版本号误判）、配置模式校验、FNV-1a、`size_overrides` 优先级、取整模式、`carry`、大厅策略 |
| `main.lua` 集成（`tests\test_main_integration.lua`） | UE4SS API 的 mock：生命周期与钩子重试、世界切换与 HUD、会话缓存、`PlayerState` 校验、`sizescore reload` / 按键切换、`WriteStats` 失败 / `stats.txt` 过期的检查、降级模式。此外 `run_tests.py` 还会检查 fixture 是否覆盖**会话设置的现实形态**——不带 `:ForEach` 的普通 Lua 表（AUDIT_v2 C1/L20）；如果尚未添加该用例，会打印 `SKIP` 而不是失败 |
| 语法与配置 | 对所有 `*.lua` 的语法检查（通过 `lupa`）以及完整的 `config_defaults.lua` 模式 |
| 原生代码（`tests\test_native_hook.cpp`） | 14 个进程内（in-process）场景 + 生产版 `SizeScoreHook.dll` 的 ABI 检查（审计时为 13 个场景）：真实 DLL、多余/顺序错乱的 `OutParms`、UB/`INT32_MAX` 防护、IPC/校验和错误、`CmdDisable`/`CmdReenable`、多线程压力测试。`run_tests.py` 会检查场景数量没有减少（`NATIVE SCENARIO COUNT ASSERTION OK`） |
| UE4SS 注册（`tests\test_ue4ss_registration.cpp`） | 5 个 `UE4SS.dll` mock 构建：有效的 4.0.0.0 + `FindProperty` + `IsInGameThread`、错误的 5.0.0.0 版本、不兼容的前缀导出、注册时的 SEH，以及缺少 `IsInGameThread` 导出（fail-closed，M7） |
| 真实的 `UE4SS.dll`（PE 导出） | 如果找到 DLL，会检查精确的 mangled 导出。查找顺序：环境变量 `UE4SS_DLL_PATH` → 通过 Steam/注册表/`libraryfolders.vdf` 自动搜索游戏（可设置 `SIZESCORE_GAME_DIR`）→ 已知开发路径仅作为最后回退。如果没有 DLL，会打印明确的 `SKIP: real UE4SS.dll not found ...`，并在最终汇总中可见 |
| 安装器（`Install-SizeScoreMod.ps1`） | 临时目录中的 14 个场景：安装时检查真实的 UE4SS `FileVersion` 与代理加载器、更新并保留 `config.lua`、对过期 DLL 拒绝（`-NoBuild`）、替换失败时回滚整棵目录树、带 `config.lua` 备份并打印路径的 `-Uninstall`、`-KeepConfig:$false`、配置 = 模板（无需备份）、清理 `.SizeScoreMod.backup.*`/`.staging.*` 并报告已删除的 `runtime\` 文件、游戏运行中时中止、缺少 `UE4SS.dll`/版本为 `5.0.0.0`/缺少代理时拒绝、对过期 DLL 的**真实自动重新构建**、在 `-NoBuild` 下对「源码已改，但 DLL 与清单一致」拒绝 |
| DLL 新鲜度（默认严格模式） | 将 `SizeScoreHook.cpp` 的 SHA-256 与二进制文件哈希同 DLL 及 `SizeScoreHook.sha256` 比较（任何不一致都是错误）。`SIZESCORE_ALLOW_STALE_DLL=1` 会把该门禁降为警告，但会打印醒目的 `WARNING` 并**更改最终结果行**为 `PASSED (WITH 1 DOWNGRADE WARNING(S) - RESULTS ARE NOT RELEASE-GRADE)`——使用过期 DLL 的「绿色」运行不再看起来像发布级 |
| 超时 | 每个子进程（`build.bat`、测试 `.exe`、PowerShell、`vcvars`）都有 `timeout`（普通进程 120 秒，构建/测试 300 秒）；挂起时会打印部分 stdout/stderr 并让运行失败，而不是一直卡住 |

预期输出（格式；`checks=` 的数字由测试自身打印——审计时为 119 和 34，随着测试集扩大它们会增长）：

```
SizeMath checks=<N> failures=0
...
LUA UNIT TESTS PASSED
MainIntegration checks=<N> failures=0
LUA INTEGRATION TESTS PASSED
Native hook C++ checks PASSED (14 in-process scenarios + production DLL ABI checks)
NATIVE SCENARIO COUNT ASSERTION OK (14 >= 13; 14 in-process scenarios + production DLL ABI checks)
UE4SS registration C++ checks PASSED (5 modes)
REAL UE4SS.dll PE EXPORTS OK (...)
DLL source & manifest SHA-256 OK (...)
INSTALLER TESTS PASSED (14 scenarios)
ALL PYTHON, LUA, INSTALLER, AND NATIVE C++ TESTS PASSED
```

用于本地诊断的有用环境变量：`UE4SS_DLL_PATH` / `SIZESCORE_GAME_DIR`（在哪里查找真实的 `UE4SS.dll`）和 `SIZESCORE_ALLOW_STALE_DLL=1`（有意接受过期的 DLL；结果会被标记为非发布级）。

此外仓库中还包含 [AUDIT_v2.txt](AUDIT_v2.txt)（在实机测试之后的最新审计）、[FULL_AUDIT.txt](FULL_AUDIT.txt)——**历史快照**（在标题中标注，其结论针对 remediation 之前的代码）、历史报告 [AUDIT.txt](AUDIT.txt) / [AUDIT_REVIEW.txt](AUDIT_REVIEW.txt) 以及 [MODLOG.md](MODLOG.md)（开发、修复和验证日志）。

---

## 仓库结构

```
SizeScoreMod/
├── Install-SizeScoreMod.ps1        安装 / 卸载 / 重新构建
├── Mod/SizeScoreMod/               模组本体（复制到游戏里的内容）
│   ├── enabled.txt                 用于在 UE4SS 中启用模组的标记
│   ├── Scripts/
│   │   ├── main.lua                大厅策略、HUD、钩子、控制台命令
│   │   ├── size_math.lua           纯数学（可离线测试）
│   │   ├── config_defaults.lua     默认值（会被覆盖）
│   │   └── config.lua              用户覆盖项
│   └── bin/
│       ├── SizeScoreHook.dll       原生预钩子（已构建）
│       └── SizeScoreHook.sha256    DLL 与源码文件的哈希清单
│       (runtime\ 在首次启动时创建：status.txt、stats.txt、config.cfg、multipliers.cfg)
├── native/
│   ├── SizeScoreHook.cpp           预钩子的源码
│   └── build.bat                   通过 MSVC 构建 DLL 和清单
├── tests/
│   ├── run_tests.py                测试编排器
│   ├── test_size_math.lua          Lua 数学与校验的单元测试
│   ├── test_main_integration.lua   带 UE4SS mock 的 main.lua 集成测试
│   ├── test_native_hook.cpp        真实 DLL 的测试（13 个场景）
│   ├── test_ue4ss_registration.cpp 使用 mock UE4SS.dll 的注册测试
│   └── mock_ue4ss.cpp              用于 ABI 与注册测试的 UE4SS.dll mock
├── .gitattributes                  EOL 策略（LF）与 merge 驱动 graphify
├── graphify-out/                   项目知识图谱（代码导航）
├── AUDIT_v2.txt                    最新审计（静态分析 + 游戏内实机测试）
├── FULL_AUDIT.txt                  历史审计快照（superseded）
├── AUDIT.txt                       早期审计的历史快照
├── AUDIT_REVIEW.txt                中期审查的历史快照
├── thunderstore.toml               Thunderstore 包配置（tcli）
├── thunderstore/                   Thunderstore README、图标与发布指南
├── MODLOG.md                       开发与验证日志
├── README.md                       俄语版本（主要、权威）
├── README.en.md                    英语译文
└── README.zh-CN.md                 中文译文（简体中文）
```

> **关于 `graphify-out\graph.json`。** `.gitattributes` 为 JSON 图设置了 `* text=auto eol=lf` 和 merge 驱动 `graphify`。驱动本身不包含在仓库中——只能在本地配置：
> `git config merge.graphify.name "graphify JSON merge"` 和 `git config merge.graphify.driver "graphify merge-driver %O %A %B"`。没有驱动时 git 会执行普通的文本合并，并在冲突时留下标记（文件不会被悄悄弄坏，但 JSON 需要手动合并）——这是安全的兜底，而不是错误。

---

## 版本与发布

- 当前版本——**v1.1.1**（v1.1.0：57 项审计 v2 的发现；v1.1.1：双游戏实例隔离 + crash-trail）。
- 变更历史：[CHANGELOG.md](CHANGELOG.md)。
- 现成构建：[GitHub Releases](https://github.com/Nirok85/SizeScoreMod/releases)。
- Thunderstore：[goodteam/SizeScoreMod](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/)
  —— 通过模组管理器安装，该包正在社区审核中。
- **最小安装包**——来自
  [v1.1.1-minimal 发布](https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.1-minimal)
  的 `SizeScoreMod-v1.1.1-minimal.zip`：只包含安装所需内容——模组文件、`Install-SizeScoreMod.ps1`、
  许可证以及三语 `INSTALL.md`，不含审计报告和测试。
  解压、关闭游戏后运行安装器；或手动把 `Mod\SizeScoreMod` 文件夹复制到
  `<游戏>\Chameleon\Binaries\Win64\ue4ss\Mods\`。
- 不含安装器与说明的模组 ZIP——`SizeScoreMod-v1.1.1.zip`，位于
  [v1.1.1 发布](https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.1)。

---

## 许可证

[MIT](LICENSE) © 2026 Nirok85

与 MECCHA CHAMELEON 的开发者无关。使用风险自负：模组会改变计分规则，请在私人大厅中游玩并提前告知你的同伴。

---

> 本文件是俄语 [README.md](README.md) 的简体中文译文。如内容有出入，以俄语原文为准。代码块中的命令、路径和标识符保持不变，仅其中的注释已译为中文。
