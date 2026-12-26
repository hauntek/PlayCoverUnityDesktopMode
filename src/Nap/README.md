# 绝区零桌面模式（Nap）

本目录只放绝区零（`com.miHoYo.Nap`）相关实现。共享 il2cpp 基础层在 `src/Core/`，
两个游戏共用的指针锁定/显示隐藏/失焦回焦/`Cursor` 状态层在 `src/Core/il2cpp_Core.mm`，
本目录不重复实现。

![绝区零桌面模式：PC UI、键位提示与 2× 渲染分辨率](../../img/Nap.png)

> 在 `M2 Max` 上以 3840×2160 渲染、60 FPS 运行；左下角 `L` / `Tab`、右下角 `F` / `J` / `Q`
> 键位提示和中间的距离标尺说明 PC 布局已生效。

## 1. 文件职责

| 文件 | 作用 |
|---|---|
| [runtime.mm](runtime.mm) | 绝区零入口，只分派：`DmZzzUiStart()` + `DmZzzRenderScaleTraceStart()`（`DmZzzInputStart()` 由 UI.mm 补丁成功后调用） |
| [UI.mm](UI.mm) | PC UI：`IsShowOnUIInner` 分支互换、键盘绑定补丁 |
| [Input.mm](Input.mm) | 输入：NSEvent 本地监视器、`FastMouse`/`FastKeyboard` 虚拟设备、8 个 legacy Input icall hook、指针策略 |
| [RenderScaleTrace.mm](RenderScaleTrace.mm) | renderScale 倍率 ×2 + `RTUnit*` 渲染目标放大 |
| `../runtime.h` | 共享声明与日志宏 |
| `../Core/il2cpp_Core.*` | il2cpp 锚点/API 解析、指针锁定/显示隐藏/失焦回焦、`Cursor` 状态层 |

启动链路：

```text
src/runtime.mm  (共享 DmBoot)
  └─ bundle id == com.miHoYo.Nap
       └─ DmZzzEntry()                // Nap/runtime.mm
            ├─ DmZzzUiStart()         // Nap/UI.mm  (补丁成功后调 DmZzzInputStart)
            └─ DmZzzRenderScaleTraceStart() // Nap/RenderScaleTrace.mm
```

`DmZzzInputStart()` 里 `Install()` 做的事情（按顺序）：

```cpp
ProbeInputReady();          // 等 il2cpp + InputSystem 就绪
Hook(Input, ...) x8;        // 8 个 legacy Input icall 槽位钩子
Il2CppCursorInstall(1, ...); // Cursor 状态层（延迟合并同步）
Il2CppTextInputObserve();   // 文本框焦点监听
InstallInputSource();       // NSEvent 本地监视器
Il2CppPointerInstall(...);  // 指针锁定/失焦回焦
StartReapply();             // 16ms 定时泵：虚拟设备 + 状态回写
```

`Install()` 失败会每秒重试，最多 60 次。

## 2. PC UI 是怎么出来的

绝区零的 PC UI 不是靠改平台 getter，而是直接改布局判定函数
`LayoutPlatformSettingContext.IsShowOnUIInner`，再补键盘绑定。

### 2.1 `IsShowOnUIInner` 分支互换

[UI.mm](UI.mm) 先用 il2cpp 解析出
`Logic.dll` / `MoleMole.LayoutPlatformSettingContext.IsShowOnUIInner`，再在方法体里按**出现顺序**
收集 `tbnz`（第一条 `w0` 寄存器）：

```text
A = 第 4 条    B = 第 6 条    第 3 条用于校验
校验：A 的目标 != B 的目标，且第 3 条与第 6 条同目标
```

它们分别对应手机布局/PC 布局的两个分支。补丁做的是**交换两个分支的目标**：

```text
A 的 tbnz -> 改成 cbnz，目标取 B 原目标
B 的 tbnz -> 改成 tbnz，目标取 A 原目标
```

为什么不写死偏移：`+0x168 / +0x1ac` 只在 3.3.1 ~ 3.4.0 成立，2.8.0 ~ 3.2.0 是
`+0x194 / +0x1e0`；而“第几条 tbnz + 目标关系”从 2.8.0 到 3.4.0 没变过。

命中后打印：

```text
zzzui: IsShowOnUIInner 补丁(体内+%#lx/%#lx) -> %08x, %08x
```

### 2.2 为什么不替身 `MouseInputEnhancement`

早期版本会把 `Foundation.MouseInputEnhancement` 的 25 个方法替换成 `nop / false / 0`，
理由是“不替身会在 20 秒内空引用退出”。实测结论相反：

- 只要 InputSystem 里**存在虚拟鼠标设备**（`FastMouse`），游戏这一路就不会空引用；
- 被替掉的方法里包含 `get_CurrentPosition`、`GetTrackedPointerPressingState` 等
  **指针/命中判定**要用的东西，替掉之后游戏算出来的指针是垃圾值；
- 表现是“光标看着对、点击却偏一段”，而且调注入坐标完全没用——它根本不读。

所以现在**不再替身**，让游戏自己的 PC 指针逻辑跑在注入的 `Mouse.current` 上。

### 2.3 键盘绑定补丁

`PatchKeyboardBinding()` 在 `UnityFramework` 文件里搜索 32 字节特征：

```text
9f 0e 00 71 ec 00 00 54 88 0a 00 51 1f 09 00 71
82 01 00 54 7f 22 00 71 81 01 00 54 18 00 00 14
```

命中后把特征 `+0x18` 的 `b.ne` 改成无条件 `b`（`54000181 -> 1400000c`），
让键盘绑定设置走 PC 分支。失败会每 2 秒重试，最多 30 次。

## 3. 键盘是怎么工作的

绝区零的 PC 键位同时走两条通路：InputSystem 虚拟键盘和 legacy Input。两条都由同一个
`gHeld[512]` 驱动：

```text
NSEvent keyDown / keyUp / flagsChanged
  -> kMacKeys[128] 映射成 Unity KeyCode
  -> SendKey(code, down)
       ├─ gHeld[code] = down
       ├─ WriteKeyState() -> gKbBits[14]（InputSystem 键盘位图）
       └─ QueueKeyboard() -> StateEvent(QueueEvent) 投递给虚拟键盘
```

### 3.1 NSEvent 入口

`InstallInputSource()` 接管 NSEvent 本地监视器 `addLocalMonitorForEventsMatchingMask:handler:`：

- `keyDown` / `keyUp` / `flagsChanged` 交给键盘逻辑；
- 鼠标移动/拖拽、鼠标键、滚轮交给鼠标逻辑；
- 返回 `nil` 即吞掉事件，返回 `ev` 则继续派发。

回调最前面是两层门控：`Il2CppPointerActive()`（前台）与 `keyWindow` 非空（窗口归属），
任一不满足就原样放行。

键盘细节：

- `keyCode -> kMacKeys[128]`，包含字母、数字、符号、方向键、F1–F12、小键盘等；
- `gHeld` 去重，避免重复 down/up；
- `isARepeat` 的重复 keyDown 直接吞掉；
- `Cmd+键` 不投游戏，放行给 macOS；
- GUI 键 `309/310` 不投游戏；
- 映射结果超出 `gHeld` 范围（如 F17+）直接放行，不越界；
- `flagsChanged` 用左右 side mask 推导 Shift/Ctrl/Alt，Option 有特判，CapsLock 单独发 301；
- 文本输入期间（`Il2CppTextInputFocused()` 为真）键盘事件暂时不接管，放行给 AppKit。

### 3.2 InputSystem 键盘

虚拟键盘由 `EnsureKeyboard()` 通过 il2cpp 调用 `InputSystem.AddDevice` 创建：

```text
InputSystem.AddDevice("Keyboard", "NapDesktopKeyboard", "") -> FastKeyboard
```

`WriteKeyState()` 把 Unity KeyCode 转成 InputSystem Key 索引，写进 `gKbBits[14]`；
`QueueKeyboard()` 每帧（或按键时）投递：

```text
StateEvent.From(FastKeyboard, &ev, Temp)
  -> memcpy(ev + 0x18, gKbBits, 14)
  -> InputSystem.QueueEvent(InputEventPtr)
```

### 3.3 legacy Input 键盘

`Install()` 里的 legacy Input hook 共 8 个：`GetAxis/GetAxisRaw/get_mousePresent/
get_mousePosition/get_mouseScrollDelta/GetMouseButton/GetMouseButtonDown/GetMouseButtonUp`。
`GetAxis` 的 `Horizontal/Vertical` 由 `gHeld['d']-gHeld['a']`、`gHeld['w']-gHeld['s']` 合成；
`GetAxisRaw` 返回符号（-1/0/1）。

> 注意：这一版**没有** hook `Input.GetKey/GetKeyDown/GetKeyUp`，只有上面两个轴方法。

### 3.4 设备创建时机

`ProbeInputReady()` 分两步等输入栈就绪（il2cpp 的 `Screen.width` 可读、InputSystem 的
`devices` 非空），之后 `ReapplyKeys()` 每 16ms 调 `EnsureMouse()`/`EnsureKeyboard()`，
各最多尝试 20 次。设备建好后：

- `ReapplyKeys()` 每 16ms 把 `gHeld` 里仍按住的键重写进键盘位图并重投递一次，
  防止引擎每帧重置状态导致长按键掉线；
- 鼠标位置/按键/滚轮经 `sDirty` 标记，每 16ms 投递一次 `QueueMouse()`。

## 4. 鼠标视角是怎么转动的

绝区零走的是 **InputSystem 鼠标 delta**，不是 `Input.GetAxis`。

### 4.1 NSEvent 采集与缩放

监视器收到 `mouseMoved` / `leftMouseDragged` / `rightMouseDragged`：

```text
NSEvent deltaX / deltaY
  -> sx = Screen.width  / view.width
     sy = Screen.height / view.height
  -> gDx =  dx * sx
     gDy = -dy * sy
```

`Screen` 走 il2cpp，`view` 走 `UIWindowScene` 的 key window 的
`rootViewController.view.bounds`；在这台 2x 环境里日志是 `2.000/2.000`。
只有指针锁定态才更新 `gDx/gDy` 并立即 `QueueMouse()`；未锁定时清零。

### 4.2 InputSystem 注入

`QueueMouse()` 把状态写进 InputSystem 的 `StateEvent`：

| 偏移 | 字段 |
|---|---|
| `+0x18` / `+0x1c` | position x / y |
| `+0x20` / `+0x24` | delta x / y |
| `+0x28` / `+0x2c` | scroll x / y |
| `+0x30` | buttons（16 位位图） |
| `+0x32` | 保留（写 0） |
| `+0x34` | clickCount |

然后 `InputSystem.QueueEvent` 投递。虚拟鼠标由 `EnsureMouse()` 通过
`InputSystem.AddDevice("Mouse", "NapDesktopMouse", "")` 创建，类型名包含 `Mouse` 才算成功。
游戏的相机读 `Mouse.current.delta`，于是镜头跟着鼠标转。

### 4.3 指针锁定

指针锁定同样由核心统一处理：

```text
游戏 Cursor.set_visible / set_lockState
  -> 核心 Cursor 状态层记录 visible / lockState
  -> Il2CppPointerSync()
  -> 核心:
       锁定: 居中 + CGDisplayHideCursor + CGAssociate(0)
       释放: CGAssociate(1) + CGDisplayShowCursor
```

`Il2CppCursorWantsLock()` 的规则（`GcPointerWants()` 直接返回它）：

```cpp
Il2CppCursorWantsLock()   // (!visible || lockState == Locked) ? 锁定 : 释放
```

锁定后系统指针被冻结，但 NSEvent 的 delta 仍持续进入 `gDx/gDy`，所以镜头能一直转；
释放后光标恢复，可以点 UI。失焦时核心释放锁，并回调 `GcPointerLost()` 清掉注入状态；
回焦时回调 `GcPointerGained()` 清 delta 并置中（不再从引擎刷新，避免旧值把锁解掉），
再重新同步。每次核心同步后 `ZzzAfterCursorSync()` 把 `gPosX/gPosY` 置中。

### 4.4 鼠标位置

`UpdatePosFromCursor()` 取 `CGEventCreate(NULL)` 的系统光标坐标，按窗口的
**内容区**（`contentLayoutRect`，不含 28 点标题栏）归一化，再按 `Screen` 像素换算成渲染坐标，
写进 `gPosX/gPosY`（并置 `sDirty`）。鼠标移动/点击事件、未锁定时的 16ms 定时泵都会调用它，
再由 `QueueMouse` 写进 StateEvent `+0x18`。

未锁定时 `ReapplyKeys()` 每 16ms 也会主动调 `UpdatePosFromCursor()`：鼠标静止就没有 NSEvent，
光靠事件会把位置停在旧值，游戏那边（轮盘等 UI）会因为收不到新 position 而丢掉高亮。

> 不要用窗口 `frame` 归一化：`frame` 高 859、内容区只有 831，按 `frame` 算会让指针
> 越靠上越偏下（顶部约差 70 像素）。

### 4.5 点击事件与触摸

左键在**指针锁定**（3D 场景）时注入虚拟鼠标并吞掉事件（`return nil`），未锁定（UI）时只更新位置、
事件直接放行，让系统合成 UITouch —— 否则同一次点击会同时走两条通道。右/中键无条件注入虚拟鼠标并吞掉。

吞放成对：按下被吞过才吞抬起，避免系统收不到抬起导致触摸卡在按下。

监视器在**前台且有 keyWindow** 的门控通过后才会处理这些事件；窗口没有 `keyWindow`（例如只
点了标题栏、窗口不是 key）时事件原样交回 AppKit。

### 4.6 鼠标图案（embedded cursor）

`InstallGameCursor()` 把内嵌的 64×64 PNG（`ZzzCursorPNG`）做成 `NSCursor`，用
`method_setImplementation` 替换 `NSCursor.set`：

- **指针未锁定（UI 模式）且鼠标在游戏窗口内容区内** → 显示游戏图案；
- 否则 → 恢复系统箭头；
- 同时禁用窗口的 `cursorRects`，避免 AppKit 自己设 `arrowCursor` 把游戏指针顶掉
  （表现为“时而是 PNG 时而是系统箭头”）。

日志：`zzzin: cursor 已安装 (embedded)`。

## 5. 滚轮

监视器的 `scrollWheel` 分支：

```text
precise ? 3.0 : 120.0
  -> gScrollX += sx * f; gScrollY += sy * f
  -> sDirty = 1; 立即 QueueMouse()
```

`QueueMouse()` 把累计值写进 InputSystem `StateEvent +0x28/+0x2c`，投递后清零；
legacy `get_mouseScrollDelta` hook 返回 `(gScrollX, gScrollY)` 并清零。

滚轮事件会被吞掉（`return nil`），不再交给系统，避免重复滚动。

## 6. legacy Input / Cursor hooks

`Install()` 通过 icall 槽位安装 8 个 hook：

```text
Input: GetAxis / GetAxisRaw
       get_mousePresent / get_mousePosition / get_mouseScrollDelta
       GetMouseButton / GetMouseButtonDown / GetMouseButtonUp
```

- `get_mousePosition` 返回 `gPosX/gPosY`；
- `get_mouseScrollDelta` 返回 `gScrollX/gScrollY` 并清零；
- `GetMouseButton/Down/Up` 返回 `sButtons/sBtnDown/sBtnUp` 位图（0–4 号键），越界转发原实现；
- `GetAxis("Horizontal"/"Vertical")` 由 `gHeld` 合成；
- 未命中的轴转发回原实现（`orig_getAxis` / `orig_getAxisRaw`）；
- `get_mousePresent` 始终返回 `true`。

`Cursor` 的 4 个方法（`set_visible/get_visible/get_lockState/set_lockState`）不在上面这 8 个里，
由核心的 `Il2CppCursorInstall()` 接管（`deferSync=1`，同一次状态切换里的多个 setter 合并成一次同步），
安装失败会直接报错并放弃本次 `Install()`。

## 7. 渲染分辨率（RenderScaleTrace.mm）

[RenderScaleTrace.mm](RenderScaleTrace.mm) 做两件事：

1. **`renderScale` 倍率 ×2**：hook `Unity.RenderPipelines.Universal.Runtime.dll` 的
   `UniversalRenderPipelineAsset.set_renderScale`（按名字解析），把游戏传入的倍率乘以
   `DM_RS_MULT = 2.0f` 后再交给原函数。
   `set_renderScale` 是有函数体的托管方法（不是 icall 桩，没有可替换的槽位），
   所以用 Dobby 做内联 hook；它唯一的直接调用点是 `GraphicSettings.SetRenderScale`
   （在 UnityFramework 里），但那边离 dylib 太远、不能可靠地改成 `bl` 到我们这里。
   3840×2160 屏幕下低/中/高各档渲染分辨率被放大一倍。
2. **`RTUnit*` 渲染目标放大**：有些界面（ESC 角色界面、主界面背景 3D 等）用自己的
   `RenderTexture`，名字里写死尺寸（`RTUnit<N>,*_<宽>x<高>_ARGB32`），不经过
   `set_renderScale`。启动 10 秒后挂接 `RenderTexture.Create`。主线程显式创建时，
   仅当纹理尚未分配且宽高与名字里的原始尺寸一致，才在创建前放大 ×2。
   隐式创建或创建后才命名的纹理可能不会命中。

## 8. 启动日志与排查

> 正式版默认关闭日志；需要日志时在 `src/runtime.h` 取消 `// #define DM_ENABLE_LOG 1` 注释并重新编译。

正常启动大致会看到：

```text
zzz: 绝区零入口已启用
zzzui: PC UI 初始化
zzzui: IsShowOnUIInner 补丁(体内+0x.../0x...) -> ...
zzzui: 键盘按键绑定 0x...: 54000181 -> 1400000c (b.ne -> b)
zzzui: 结果 IsShowOnUIInner=1 KeyboardBinding=1
zzzin: PC Input 初始化
zzzin: hook GetAxis                icall slot=... orig=... (...)
zzzin: hook GetAxisRaw             icall slot=... orig=... (...)
zzzin: hook get_mousePresent       icall slot=... orig=... (...)
zzzin: hook get_mousePosition      icall slot=... orig=... (...)
zzzin: hook get_mouseScrollDelta   icall slot=... orig=... (...)
zzzin: hook GetMouseButton         icall slot=... orig=... (...)
zzzin: hook GetMouseButtonDown     icall slot=... orig=... (...)
zzzin: hook MouseButtonUp          icall slot=... orig=... (...)
cursor: hook set_visible    icall slot=... orig=... (...)
...
zzzin: Add3=... From=... Queue=...
zzzin: screen=...
zzzin: 虚拟鼠标就绪 ...
zzzin: 虚拟键盘就绪 ...
zzzin: cursor 已安装 (embedded)
zzzin: NSEvent monitor 已安装
ptr: 通用指针锁定已安装
zzzin: 安装完成 hooks=8
scale: UniversalRenderPipelineAsset.set_renderScale 已 hook ...
scale: RenderTexture.Create 已 icall slot=... orig=... (...)
```

常见失败：

| 日志 | 含义 |
|---|---|
| `zzzui: IsShowOnUIInner 体内 tbnz 不足 6 条` / `分支结构不符` | 方法体结构变了，检查 A/B 序号与目标关系 |
| `zzzui: 键盘按键绑定特征码未命中` | UnityFramework 文件特征变了 |
| `zzzin: hook ... 找不到 icall 槽位` | `gIl2CppFw` 镜像为空或方法形状变化 |
| `zzzin: AddDevice Mouse 第 n 次为空` | InputSystem 还没就绪，帧泵会重试 |
| `zzzin: 鼠标格式不符` | StateEvent 布局不是预期的 `MOUS` |
| `zzzin: Cursor 状态层安装失败` | 核心 Cursor 层没装齐，本次 `Install()` 失败并重试 |
| `scale: RenderTexture.Create 找不到 icall 槽位` | `RenderTexture.Create` 形状变化或 `gIl2CppFw` 镜像为空 |

## 9. 已知边界

- PC UI 靠方法体内特征 + 文件特征码，换版本可能需要更新特征；
- 键盘映射表 `kMacKeys[128]` 是固定表，新增键位需要补；
- legacy `GetAxis` 只处理 `Horizontal`/`Vertical`；鼠标视角/滚轮走 InputSystem 的
  `Mouse.current`（虚拟 `FastMouse` 的 delta/scroll）；`gDx/gDy` 由 `QueueMouse()` 消费后立即清零；
  legacy 键盘状态只通过 `gHeld` 被 `Horizontal/Vertical` 轴间接使用；
- InputSystem 设备名是 `NapDesktopMouse` / `NapDesktopKeyboard`，是字符串不是函数命名；
- 指针锁定/显示隐藏/焦点处理只在 `il2cpp_Core.mm`，本目录只提供 `want` 和回调；
- 点击在**指针锁定**时只走虚拟鼠标（事件被吞，系统不合成触摸）；未锁定时放行给系统合成触摸。
  如果虚拟鼠标设备没建出来，锁定时会点不动——日志里先确认 `zzzin: 虚拟鼠标就绪`；
- 进全屏后游戏画面不放大、右侧/下方出现白边，是 PlayCover 的窗口尺寸与 UIKit 视图
  不同步（本目录不改窗口/视图尺寸），与本 dylib 无关。
