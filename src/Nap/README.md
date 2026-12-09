# 绝区零桌面模式（Nap）

本目录只放绝区零（`com.miHoYo.Nap`）相关实现。共享 il2cpp 基础层在 `src/Core/`，
两个游戏共用的指针锁定/显示隐藏/失焦回焦在 `src/Core/il2cpp_Core.mm`，本目录不重复实现。

![绝区零桌面模式：PC UI、键位提示与 2× 渲染分辨率](../../img/Nap.png)

> 在 `M2 Max` 上以 3840×2160 渲染、60 FPS 运行；左下角 `L` / `Tab`、右下角 `F` / `J` / `Q`
> 键位提示和中间的距离标尺说明 PC 布局已生效。

## 1. 文件职责

| 文件 | 作用 |
|---|---|
| [runtime.mm](runtime.mm) | 绝区零入口，只分派：`DmZzzUiStart()` + `DmZzzInputStart()` |
| [UI.mm](UI.mm) | PC UI：`IsShowOnUIInner` 分支、键盘绑定补丁 |
| [Input.mm](Input.mm) | 输入：legacy Input hooks、InputSystem 虚拟键鼠、NSEvent、键盘、指针策略 |
| `../runtime.h` | 共享声明与日志宏 |
| `../Core/il2cpp_Core.*` | il2cpp 锚点/API 解析、指针锁定/显示隐藏/失焦回焦 |

启动链路：

```text
src/runtime.mm  (共享 DmBoot)
  └─ bundle id == com.miHoYo.Nap
       └─ DmZzzEntry()                // Nap/runtime.mm
            ├─ DmZzzUiStart()         // Nap/UI.mm
            └─ DmZzzInputStart()      // Nap/Input.mm
```

`DmZzzInputStart()` 内部顺序：

```cpp
DmInstallSwizzles();        // NSApplication sendEvent: / UnityView keyCommands
DmInstallFocusObservers();  // 核心 Il2CppPointerInstall
DmInputInit();              // 15 个 legacy Input / Cursor icall 钩子
DmMouseBridgeInit();        // InputSystem 虚拟鼠标/键盘 + CADisplayLink 帧泵
```

## 2. PC UI 是怎么出来的

绝区零的 PC UI 不是靠改平台 getter，而是直接改布局判定函数
`LayoutPlatformSettingContext.IsShowOnUIInner`，再补键盘绑定。

### 2.1 `IsShowOnUIInner` 分支互换

[UI.mm](UI.mm) 先用 il2cpp 解析出
`MoleMole.LayoutPlatformSettingContext.IsShowOnUIInner`，再在方法体里按**出现顺序**
收集 `tbnz w0,#0`：

```text
A = 第 4 条    B = 第 6 条    第 3 条用于校验
校验：A 的目标 != B 的目标，且第 3 条与第 6 条同目标
```

它们分别对应手机布局/PC 布局的两个分支。补丁做的是**交换两个分支的目标**：

```text
A 的 tbnz -> 改成 cbnz，目标取 B 原目标
B 的 tbnz -> 改成 tbnz，目标取 A 原目标
```

为什么不写死偏移：`+0x168 / +0x1ac` 只在 3.3.1~3.4.0 成立，2.8.0~3.2.0 是
`+0x194 / +0x1e0`；而“第几条 tbnz + 目标关系”从 2.8.0 到 3.4.0 没变过。

命中后打印：

```text
ui: IsShowOnUIInner 补丁(体内+0x168/0x1ac) 37000d20->35000ea0, ...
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

绝区零同时维护两条键盘通路：

```text
DmHandleKeyEvent(keyCode, type, flags, isRepeat)
  -> kMacKeys[128] 映射成 Unity KeyCode
  -> SetKey() 去重
  -> SendGameKey()
       ├─ DmKbSetKey()   -> InputSystem 虚拟键盘位图
       └─ DmInputSetKey()-> legacy Input 状态 gIn.key
```

### 3.1 NSEvent 入口

`DmInstallSwizzles()` 接管：

- `NSApplication sendEvent:`：`keyDown` / `keyUp` / `flagsChanged` 交给 `DmHandleKeyEvent`；
- `UnityView keyCommands`：提供桌面基础按键命令集合。

键盘细节：

- `keyCode -> kMacKeys[128]`，包含字母、数字、符号、方向键、F1–F12、小键盘等；
- `SetKey` 做去重，避免重复 down/up；
- `isARepeat` 的重复 keyDown 直接吞掉；
- `Cmd+键` 不投游戏，放行给 macOS；
- GUI 键 `309/310` 不投游戏；
- `flagsChanged` 用左右 side mask 推导 Shift/Ctrl/Alt，Option 有特判，CapsLock 单独发 301。

### 3.2 InputSystem 键盘

`DmMouseBridgeInit()` 通过反射创建：

```text
InputSystem.AddDevice("Keyboard", ...) -> FastKeyboard
```

`DmKbSetKey()` 把 Unity KeyCode 转成 InputSystem Key 索引，写进 `gKbBits[96]`；
每帧 `QueueKeyboard()`：

```text
StateEvent.From(FastKeyboard, &ev, Temp)
  -> memcpy(ev + 0x18, gKbBits, 85)
  -> InputSystem.QueueEvent(InputEventPtr)
```

### 3.3 legacy Input 键盘

`DmInputInit()` hook 了 `Input.GetKey/GetKeyDown/GetKeyUp`，读 `gIn.key/prevKey`；
`DmInputEndFrame()` 在每帧泵里更新 `prevKey`。这样即使游戏某条路径走 legacy Input，
也能拿到同一份按键状态。

## 4. 鼠标视角是怎么转动的

绝区零走的是 **InputSystem 鼠标 delta**，不是 `Input.GetAxis`。

### 4.1 NSEvent 采集与缩放

`DmSendEvent` 收到 `mouseMoved` / `leftMouseDragged`：

```text
NSEvent deltaX / deltaY
  -> sx = Screen.width  / view.width
     sy = Screen.height / view.height
  -> sDx += dx * sx
     sDy -= dy * sy
```

`Screen` 走 il2cpp，`view` 走 `UIWindow` 的 `rootViewController.view.bounds`；
在这台 2x 环境里日志是 `2.000/2.000`。缩放后的 delta 累加到 `sDx/sDy`。

### 4.2 InputSystem 注入

`QueueMouse()` 把状态写进 InputSystem 的 `StateEvent`：

| 偏移 | 字段 |
|---|---|
| `+0x18` | position |
| `+0x20` | delta x/y |
| `+0x28` | scroll x/y |
| `+0x30` | buttons |
| `+0x34` | clickCount |

然后 `InputSystem.QueueEvent` 投递。`CADisplayLink` 每帧调用 `Pump()`，
`Pump` 里 `QueueMouse()` / `QueueKeyboard()` 把累积状态刷给 InputSystem。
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

`DmPointerWants()` 的规则：

```cpp
(!gIn.visible || gIn.lockState == 1) ? 锁定 : 释放
```

锁定后系统指针被冻结，但 NSEvent 的 delta 仍持续进入 `sDx/sDy`，所以镜头能一直转；
释放后光标恢复，可以点 UI。失焦时核心释放锁，并回调 `DmReleaseMouse()` 清掉注入状态；
回焦时回调 `DmQueryEngineCursor()` 用引擎 Cursor 状态刷新 `gIn`，再重新同步。

### 4.4 鼠标位置

`DmSendEvent` 对每个事件取 `locationInWindow`，用**内容区**（`contentView.bounds`，
不含 28 点标题栏）归一化后调用 `DmOnNSEventPos()`；后者按 `Screen` 像素换算成渲染坐标，
写进 `sPosX/sPosY`，再由 `QueueMouse` 写进 StateEvent `+0x18`。

> 不要用窗口 `frame` 归一化：`frame` 高 859、内容区只有 831，按 `frame` 算会让指针
> 越靠上越偏下（顶部约差 70 像素）。

### 4.5 点击事件与触摸

按键事件（`leftMouseDown/Up` 等）注入虚拟鼠标后**不再交给系统**（`consumed = 1`），
这样 Catalyst 不会把这次点击再合成成 UITouch，避免“按下走触摸、命中走鼠标指针”
两套坐标打架。

唯一例外：**指针不在游戏内容区**（标题栏、边框）时事件原样交回 AppKit，
否则关闭/最小化/最大化/全屏按钮和拖动窗口都会失灵。

## 5. 滚轮

`DmSendEvent` 的 `scrollWheel` 分支：

```text
precise ? 3.0 : 120.0
  -> DmOnNSEventScroll(sx * f, sy * f)
```

`DmOnNSEventScroll` 同时写两条通路：

1. `sScrollX/sScrollY` -> InputSystem `StateEvent +0x28`；
2. `DmInputScroll()` -> legacy `gIn.scrollX/scrollY` -> `Input.mouseScrollDelta`。

滚轮事件会被吞掉（`consumed=1`），不再交给系统，避免重复滚动。

## 6. legacy Input / Cursor hooks

`DmInputInit()` 安装 15 个 hook：

```text
Input: GetKeyDown / GetKeyUp / GetKey
       get_mousePresent / get_mousePosition / get_mouseScrollDelta
       GetMouseButton / GetMouseButtonDown / GetMouseButtonUp
       GetAxis / GetAxisRaw
Cursor: set_visible / get_visible / get_lockState / set_lockState
```

- `get_mousePosition` 返回 `gIn.posX/posY`；
- `get_mouseScrollDelta` 返回 `gIn.scrollX/scrollY` 并清零；
- `GetMouseButton*` 读 `gIn.btn/btnDown/btnUp`；
- `GetAxis("Horizontal"/"Vertical")` 由 `gIn.key` 合成；
- `Cursor.set_visible/set_lockState` 由核心的 Cursor 状态层接管后驱动同步。

## 7. 启动日志与排查

> 正式版默认关闭日志；需要日志时在 `src/runtime.h` 取消 `// #define DM_ENABLE_LOG 1` 注释并重新编译。

正常启动大致会看到：

```text
zzz: 绝区零入口已启用
zzz: PC UI 初始化
ui: IsShowOnUIInner 补丁...
ui: 键盘绑定 ... b.ne -> b
ui: 结果 IsShowOnUIInner=1 KeyboardBinding=1
hook: GetKeyDown             ok slot=...
...
input: 挂钩完成 15 个
isys: 虚拟鼠标就绪 ...
isys: 虚拟键盘就绪 ...
isys: 帧回调泵已启动 (CADisplayLink)
ptr: 通用指针锁定已安装
boot: ok
```

常见失败：

| 日志 | 含义 |
|---|---|
| `ui: IsShowOnUIInner 体内 tbnz 不足 6 条` / `分支结构不符` | 方法体结构变了，检查 A/B 序号与目标关系 |
| `ui: 键盘绑定特征码未命中` | UnityFramework 文件特征变了 |
| `hook: ... 找不到 icall 槽位` | `gIl2CppFw` 镜像为空或方法形状变化 |
| `isys: AddDevice 第 n 次为空` | InputSystem 还没就绪，帧泵会重试 |
| `isys: 格式不符` | StateEvent 布局不是预期的 `MOUS` |

## 8. 已知边界

- PC UI 靠方法体内特征 + 文件特征码，换版本可能需要更新特征；
- 键盘映射表 `kMacKeys[128]` 是固定表，新增键位需要补；
- legacy 鼠标轴 `Input.GetAxis("Mouse X/Y")` 目前返回 0，因为 ZZZ 主路径走 InputSystem；
  如果以后发现某条 legacy 路径需要鼠标轴，可以在 `DmOnNSEvent` 里同时写 `gIn.dx/dy`；
- InputSystem 设备名是 `NapDesktopMouse` / `NapDesktopKeyboard`，是字符串不是函数命名；
- 指针锁定/显示隐藏/焦点处理只在 `il2cpp_Core.mm`，本目录只提供 `want` 和回调；
- 点击只走虚拟鼠标（按键事件不放行、系统不合成触摸）。如果虚拟鼠标设备没建出来，
  UI 会点不动——日志里先确认 `isys: 虚拟鼠标就绪`；
- 进全屏后游戏画面不放大、右侧/下方出现白边，是 PlayCover 的窗口尺寸与 UIKit 视图
  不同步（本目录不改窗口/视图尺寸），与本 dylib 无关。
