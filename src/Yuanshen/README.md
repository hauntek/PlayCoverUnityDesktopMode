# 原神桌面模式（Yuanshen）

本目录只放原神（`com.miHoYo.Yuanshen`）相关实现。共享的 il2cpp 基础层在
`src/Core/`，两个游戏共用的指针锁定在 `src/Core/il2cpp_Core.mm`，本目录不重复实现。

![原神桌面模式：PC UI、键位提示与高分辨率渲染](../../img/Yuanshen.png)

> 在 `M2 Max` 上以 3840×2160 渲染、60 FPS 运行；左下角 `Enter`、右下角 `E` / `Q` 键位提示说明
> PC 布局已生效。

## 1. 文件职责

| 文件 | 作用 |
|---|---|
| [runtime.mm](runtime.mm) | 原神入口，只做分派：`DmGcUiStart()` + `DmGcInputStart()` |
| [UI.mm](UI.mm) | PC UI：把游戏/引擎的平台 getter 改成 `WindowsPlayer(2)` |
| [Input.mm](Input.mm) | 键鼠：NSEvent 采集、`UnityInputState` 写入、鼠标视角、滚轮、光标状态 |
| `../runtime.h` | 共享声明（`DmGcEntry` / `DmGcUiStart` / `DmGcInputStart`） |
| `../Core/il2cpp_Core.*` | il2cpp 锚点/API 解析、指针锁定/显示隐藏/失焦回焦 |

启动链路：

```text
src/runtime.mm  (共享 DmBoot)
  └─ bundle id == com.miHoYo.Yuanshen
       └─ DmGcEntry()                 // Yuanshen/runtime.mm
            ├─ DmGcUiStart()          // Yuanshen/UI.mm
            └─ DmGcInputStart()       // Yuanshen/Input.mm
```

`DmGcUiStart()` 在 il2cpp 就绪后立刻执行；`DmGcInputStart()` 按 1 秒间隔重试，最多 60 次，
等 `Input` / `Rewired` / `Cursor` 这些类就绪后再挂钩（`Cursor` 交给核心的 `Il2CppCursorInstall()`）。

## 2. PC UI 是怎么出来的

原神的 UI 布局选择器会调用两个平台判定：

```text
MoleMole.Miscs.GetApplicationPlatform        (Assembly-CSharp.dll)
UnityEngine.Application.get_platform         (UnityEngine.CoreModule.dll)
```

[UI.mm](UI.mm) 不写死偏移，也不依赖 `BOMCNPDGJOP` / `MHCNPJOGAGH` 这类混淆类名，而是：

1. 用 `Il2CppResolve` 按名字找到这两个方法；
2. 把方法入口改成：

```asm
mov w0, #2
ret
```

`2` 就是 `RuntimePlatform.WindowsPlayer`。这样：

- UI 布局选择器看到 WindowsPlayer，走 PC 布局；
- 控制设备/键位提示按 PC 走，而不是触摸；
- 所有调用这两个 getter 的路径都会得到 PC 平台，不需要逐个改调用点。

失败会每 2 秒重试，最多 30 次。日志：

```text
gc: Miscs.GetApplicationPlatform -> Assembly-CSharp.dll
gc: Application.get_platform -> UnityEngine.CoreModule.dll
gc: Miscs.GetApplicationPlatform=0x... orig=... -> mov w0,#2; ret
gc: Application.get_platform=0x... orig=... -> mov w0,#2; ret
gc: 平台 getter 改写 game=1 engine=1
```

## 3. 键盘是怎么工作的

原神的按键最终读的是 Unity 的 `UnityInputState`，不是 InputSystem。所以不需要虚拟
InputSystem 键盘，只要把按键写进引擎的按键位图即可。

### 3.1 找到 `UnityInputState`

[Input.mm](Input.mm) 先解析 `UnityEngine.Input.GetKey`：

- 方法入口可能是跳转桩（`b`），先跟到真实函数体；
- 取真实函数体里第一个 `bl` 的目标，这个目标就是 `UnityInputState*` getter；
- 调用它拿到状态指针，缓存在 `gState`。

状态布局（参考实现已验证）：

| 偏移 | 含义 |
|---|---|
| `+0x68` | 当前按下的键位图 |
| `+0x88` | 本帧按下沿 |
| `+0xa8` | 本帧抬起沿 |

每个 KeyCode 对应一个 bit：`word = key >> 5`，`bit = 1 << (key & 31)`。

### 3.2 NSEvent 采集

`InstallInputSource()` 接管 `-[NSApplication sendEvent:]`（与绝区零一致），处理：

- `keyDown` / `keyUp`
- `flagsChanged`
- 鼠标移动/拖拽、鼠标键、滚轮

接管前有两层门控，任一不满足就把事件原样交回 AppKit：

| 门控 | 判定 |
|---|---|
| 前台 | `Il2CppPointerActive()`（`NSApp.isActive`），与指针层共用同一处判断 |
| 窗口归属 | 事件带 `window` 且不是 `keyWindow` 时放行 —— 输入法候选窗、浮层等窗口的事件不属于游戏 |

`ActiveWindow()` 取 `keyWindow` 后不再调用 `isKeyWindow`：从 `-keyWindow` 拿到的窗口按定义就是
key window，那个判断恒为真。

按键流程：

```text
NSEvent keyCode
  -> kMacKeys[128] 映射成 Unity KeyCode
  -> SendKey(code, down)
  -> WriteKeyState() 写 +0x68/+0x88/+0xa8
```

键盘细节：

- `isARepeat` 的重复 keyDown 直接吞掉，不重复发按下沿；
- `Cmd+键` 不投游戏，放行给 macOS（避免 Cmd+Q 之类触发游戏按键）；
- GUI 键 `309/310` 不投游戏；
- 左右 Shift/Ctrl/Alt 通过 `flagsChanged` 的 side mask 分开处理；
- 没有 `CGEventSourceKeyState` 物理校验，键保持到 `keyUp` 或失焦释放，避免 F1–F12 这类
  功能键被误判成“已松开”；
- 键盘事件**不受“窗口是否 key”影响**：否则会出现“按下时是 key、松开时不是 key”，
  漏掉 `keyUp` 导致按键卡住；
- 映射结果超出 `gHeld` 范围（如 F17–F19 对应的 671+）直接放行，不写位图也不越界访问。

`ReapplyKeys()` 每 16ms 把 `gHeld` 里仍按住的键重新写回 `UnityInputState`，防止引擎每帧
重置 `cur` 位图导致长按键掉线。只有 **app 真的退到后台**（`NSApp.isActive` 为假）才清空
键状态，不再以“窗口是不是 key window”为条件——窗口暂时不是 key 并不代表不能输入，
否则按住的方向键会被这个 16ms 定时器反复清掉。失焦时 `GcPointerLost()` 还会
`ReleaseAllKeys()` 兜底。

## 4. 鼠标视角是怎么转动的

### 4.1 视角数据

鼠标移动仍由 NSEvent 提供：

```text
NSEvent deltaX / deltaY
  -> gScaleX = Screen.width  / view.width
     gScaleY = Screen.height / view.height
  -> gDx =  dx * gScaleX
     gDy = -dy * gScaleY
  -> gDeadline = now + 50ms
```

`Screen.width/height` 来自 `UnityEngine.Screen`，`view.width/height` 来自当前
`UIWindow` 的 `rootViewController.view.bounds`。这与绝区零的
`sx = Screen.width / view.width` 算法一致；在这台 2x 环境里就是 `2.000/2.000`。

### 4.2 游戏读轴

[Input.mm](Input.mm) hook 了：

```text
UnityEngine.Input.GetAxis
UnityEngine.Input.GetAxisRaw
```

替换实现 `AxisValue()` 只处理鼠标轴：

| 轴名 | 返回 |
|---|---|
| `MouseAxis1` / `Mouse X` | `gDx`（50ms 内有效） |
| `MouseAxis2` / `Mouse Y` | `gDy`（50ms 内有效） |
| `MouseAxis3` / `Mouse ScrollWheel` | `gScrollY`，读完清零 |
| 其它轴 | `0` |

游戏/Rewired 每帧读这些轴，就得到“这一帧鼠标移动了多少”，从而转动镜头。

### 4.3 锁定与释放

鼠标视角必须配合指针锁定，否则系统光标会撞到屏幕边缘：

```text
游戏调用 Cursor.set_visible / Cursor.set_lockState
  -> 核心 Cursor 状态层记录 visible / lockState      (Il2CppCursorInstall)
  -> Il2CppPointerSync()
  -> 核心 Il2CppPointerApply()
       锁定: 居中 + CGDisplayHideCursor + CGAssociate(0)
       释放: CGAssociate(1) + CGDisplayShowCursor
```

`GcPointerWants()` 直接返回核心的判定：

```cpp
Il2CppCursorWantsLock()   // (!visible || lockState == Locked) ? 锁定 : 释放
```

锁定后 `CGAssociate(0)` 冻结系统指针，NSEvent 仍然持续给 `deltaX/deltaY`，所以镜头能一直转；
释放后系统指针恢复，用于点 UI。

`Cursor` 的 4 个方法由 `../Core/il2cpp_Core.mm` 的 `Il2CppCursor*` 接管，原神没有 icall
槽位，核心会自动退回 Dobby 生成的 trampoline。同步是事件驱动的：`Cursor` setter、失焦、
回焦都会触发；回焦通知在 200ms 窗口内去重。

本目录只保留两件核心做不了的事：

- `GcPointerLost()` / `GcPointerGained()`：清本地的 `gDx/gDy`、`gSwallowedBtn`，释放按下中的键；
- `GcAfterCursorSync()`：核心每次同步后回调，把 `gPosX/gPosY` 置中（见 4.4）。

### 4.4 鼠标位置

未锁定时，`UpdatePosFromCursor()` 用系统光标位置和窗口内容区换算出渲染坐标：

```text
cursor -> 窗口内容区相对位置 -> Screen 像素坐标
  -> gPosX / gPosY
```

`INTERNAL_get_mousePosition` 被 hook 成返回 `gPosX/gPosY`，所以 UI 悬停/点击位置正确。

光标移出窗口时钳制到内容区边缘，**不再上报画面中心**：旧做法会让游戏误以为指针停在屏幕
中间，把中间那排 UI 按钮点亮。锁定态不会走到这条路径 —— 此时核心已经把物理指针 Warp 到
窗口中心，采样不会越界。

`gPosX/gPosY` 是游戏读的逻辑坐标，核心并不知道它的存在，所以需要两处配合：

| 时机 | 处理 |
|---|---|
| 游戏调用 `Cursor` setter | 核心同步后回调 `GcAfterCursorSync()`，锁定时置中 |
| 失焦后回焦 | `GcPointerGained()` 先把 `gDx/gDy` 清零，再按 `GcPointerWants()` 置中 |

## 5. 滚轮

NSEvent `scrollWheel`：

```text
scrollingDeltaX/Y
  -> gScrollX / gScrollY
```

两个出口：

1. `GetAxis("MouseAxis3")` / `GetAxis("Mouse ScrollWheel")`
   -> 返回 `gScrollY`，并清零；
2. `INTERNAL_get_mouseScrollDelta`
   -> 返回 `(gScrollX, gScrollY)`，并清零。

这样无论游戏走 legacy 轴还是 `Input.mouseScrollDelta`，都能读到滚轮。

## 6. 其它 hook

| Hook | 作用 |
|---|---|
| `Input.get_mousePresent` | 始终返回 `true` |
| `Cursor.set_visible` / `get_visible` | 由核心 `Il2CppCursor*` 接管，本目录不再挂钩 |
| `Cursor.get_lockState` / `set_lockState` | 同上 |
| `Rewired.Data.ConfigVars.GetPlatformVar_*` | 5 个平台开关改成 `false`，允许原生键鼠 |

## 7. 启动日志与排查

> 正式版默认关闭日志；需要日志时在 `src/runtime.h` 取消 `// #define DM_ENABLE_LOG 1` 注释并重新编译。

正常启动大致会看到：

```text
gc: 原神入口已启用
gc: PC UI 初始化
gc: Miscs.GetApplicationPlatform -> Assembly-CSharp.dll
gcin: 原神输入初始化
gcin: UnityInputState=0x...
gcin: hook GetAxis @+0x...
gcin: hook GetAxisRaw @+0x...
gcin: hook INTERNAL_get_mousePosition @+0x...
gcin: hook INTERNAL_get_mouseScrollDelta @+0x...
gcin: hook get_mousePresent @+0x...
gcin: screen=...
cursor: hook set_visible    dobby code=0x... orig=0x...
cursor: hook get_visible    dobby code=0x... orig=0x...
cursor: hook get_lockState  dobby code=0x... orig=0x...
cursor: hook set_lockState  dobby code=0x... orig=0x...
gcin: sendEvent: 已接管
ptr: 通用指针锁定已安装
gcin: 安装完成 hooks=5 rewired=5
```

`hooks=5` 是 legacy Input 的 5 个 hook；`Cursor` 的 4 个由核心的 `Il2CppCursor*` 安装，不在这个计数里。

常见失败日志（这些通过 `DmError` 输出到 `os_log`，正式版也能看到）：

| 日志 | 含义 |
|---|---|
| `gcin: Input 类未就绪` | il2cpp 元数据还没好，1 秒后重试 |
| `gcin: UnityInputState 未就绪` | `Input.GetKey` 形状不对，检查第一个 `bl` |
| `gcin: Rewired ConfigVars 未就绪 (n)` | 5 个平台开关没找全 |
| `gcin: hook ... 失败` | 方法入口不是可写的代码页，或跳转桩形状变了 |
| `cursor: hook ... 失败(无槽位且 Dobby 失败)` | 核心两路降级都没成功，指针层不会工作 |

## 8. 已知边界

- 方法按名字解析（`Miscs.GetApplicationPlatform`、`Input.GetAxis` 等），混淆类名不参与定位；
- `UnityInputState` 的 `+0x68/+0x88/+0xa8` 是引擎 ABI，不是游戏偏移；
- `GetAxis/GetAxisRaw` 对未知轴返回 0（参考实现行为）；如果以后发现某个非鼠标 legacy 轴失效，
  需要给未知轴加 trampoline 调原函数；
- `Rewired ConfigVars` 目前只要至少 2 个补丁成功就会继续安装，日志里的 `rewired=n` 可确认实际数量；
- 鼠标 delta 的 50ms 有效期用于避免松开鼠标后旧 delta 持续转镜头。
- **游戏内的输入框无法打字**：本插件把非 Cmd 的 `keyDown` 吞掉（写位图给快捷键用），
  AppKit 因此收不到字符事件。已确认原神的输入框由 Unity 自己绘制 —— 视图树里没有
  `UITextField`/`UITextView`，`UINSInputView` 的 `insertText:` 从未被调用；直接放行事件
  只会触发系统提示音。要修复需要定位游戏的输入框对象并主动激活它的原生输入框。
