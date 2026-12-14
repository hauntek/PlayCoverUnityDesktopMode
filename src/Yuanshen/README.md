# 原神桌面模式（Yuanshen）

本目录只放原神（`com.miHoYo.Yuanshen`）相关实现。共享的 il2cpp 基础层在
`src/Core/`，两个游戏共用的指针锁定/光标显示隐藏/失焦回焦/`Cursor` 状态层在
`src/Core/il2cpp_Core.mm`，本目录不重复实现。

![原神桌面模式：PC UI、键位提示与高分辨率渲染](../../img/Yuanshen.png)

> 在 `M2 Max` 上以 3840×2160 渲染、60 FPS 运行；左下角 `Enter`、右下角 `E` / `Q` 键位提示说明
> PC 布局已生效。

## 1. 文件职责

| 文件 | 作用 |
|---|---|
| [runtime.mm](runtime.mm) | 原神入口，只做分派：`DmGcUiStart()` + `DmGcInputStart()` + `DmGcRenderScaleStart()` |
| [UI.mm](UI.mm) | PC UI：改 `InitLayoutVersion` / `InitInputDeviceType` 里的两处平台判定调用点 |
| [Input.mm](Input.mm) | 键鼠：NSEvent 本地监视器、`UnityInputState` 写入、鼠标视角、滚轮、光标状态 |
| [RenderScaleTrace.mm](RenderScaleTrace.mm) | 渲染精度：hook `PostProcessLayer.UpdateInnerTarget`，改写渲染目标尺寸 |
| `../runtime.h` | 共享声明（`DmGcEntry` / `DmGcUiStart` / `DmGcInputStart` / `DmGcRenderScaleStart`） |
| `../Core/il2cpp_Core.*` | il2cpp 锚点/API 解析、指针锁定/显示隐藏/失焦回焦、`Cursor` 状态层、文本框焦点 |

启动链路：

```text
src/runtime.mm  (共享 DmBoot)
  └─ bundle id == com.miHoYo.Yuanshen
       └─ DmGcEntry()                 // Yuanshen/runtime.mm
            ├─ DmGcUiStart()          // Yuanshen/UI.mm
            ├─ DmGcInputStart()       // Yuanshen/Input.mm
            └─ DmGcRenderScaleStart() // Yuanshen/RenderScaleTrace.mm
```

`DmGcUiStart()` 在 il2cpp 就绪后立刻执行，失败每 2 秒重试，最多 30 次；`DmGcInputStart()` 按 1 秒间隔重试，
最多 60 次，等 `Input` / `Rewired` 这些类就绪后再挂钩（`Cursor` 交给核心的 `Il2CppCursorInstall()`）；
`DmGcRenderScaleStart()` 一次性执行，找不到 `UpdateInnerTarget` 只记日志、不重试。

## 2. PC UI 是怎么出来的

原神的 UI 布局选择器会调用两个平台判定：

```text
MoleMole.Miscs.GetApplicationPlatform        (Assembly-CSharp.dll)
UnityEngine.Application.get_platform         (UnityEngine.CoreModule.dll)
```

[UI.mm](UI.mm) 的做法与 UnideskInput 的 `genshin_game.cpp` 一致：**改调用点，不改 getter 函数体**。

1. 在主程序可执行文件里按字节特征找两处调用点：
   - 第 1 条特征命中 `InitLayoutVersion()` 里对 `Miscs.GetApplicationPlatform` 的 `bl` 之前；
   - 第 2 条特征命中 `InitInputDeviceType()` 里对 `Application.get_platform` 的 `bl` 之前；
2. 用 `Il2CppResolve` 按名字解析出两个 getter 的真实地址（`Il2CppFollowBranches` 跟跳转桩），
   校验命中位置前 4 字节确实是一条 `bl` 且目标就是该 getter；
3. 把这条 `bl` 改成：

```asm
mov x0, #2      ; 0xD2800040  RuntimePlatform.WindowsPlayer
```

这样：

- UI 布局选择器看到 WindowsPlayer，走 PC 布局；
- 控制设备/键位提示按 PC 走，而不是触摸；
- 只改这一处调用，这两个 getter 的其它调用者不受影响，函数体本身不动。

原神没有 `UnityFramework`，字节序列在主程序自己的可执行文件里搜（`_NSGetExecutablePath`），
写入走 `Il2CppPagePatch` 整页 remap。失败每 2 秒重试，最多 30 次。日志：

```text
gc: Image __TEXT ... fileOff=0
gc: base=... 字节序列 layout=... device=...
gc: 平台判定改写 layout=1 device=1
```

## 3. 键盘是怎么工作的

原神的按键最终读的是 Unity 的 `UnityInputState`，不是 InputSystem。所以不需要虚拟
InputSystem 键盘，只要把按键写进引擎的按键位图即可。

### 3.1 找到 `UnityInputState`

[Input.mm](Input.mm) 先解析 `UnityEngine.Input.GetKey`：

- 方法入口可能是跳转桩（`b`），先沿 `b` 链跟到真实函数体；
- 取真实函数体里第一条 `bl` 的目标，这个目标就是 `UnityInputState*` getter；
- 调用它拿到状态指针，缓存在 `gState`。

状态布局（参考实现已验证）：

| 偏移 | 含义 |
|---|---|
| `+0x68` | 当前按下的键位图 |
| `+0x88` | 本帧按下沿 |
| `+0xa8` | 本帧抬起沿 |
| `+0xc8` | 鼠标滚轮 delta（`GcSetMouseScrollDelta` 写入） |

每个 KeyCode 对应一个 bit：`word = key >> 5`，`bit = 1 << (key & 31)`。

### 3.2 NSEvent 采集

`InstallInputSource()` 接管 NSEvent 本地监视器 `addLocalMonitorForEventsMatchingMask:handler:`
（与绝区零的入口一致），监听：

- `keyDown` / `keyUp` / `flagsChanged`
- 鼠标移动/拖拽（`mouseMoved` / `leftMouseDragged` / `rightMouseDragged`）
- 鼠标键（左/右/中）、滚轮

监视器回调最前面有两层门控，任一不满足就把事件原样交回 AppKit：

| 门控 | 判定 |
|---|---|
| 前台 | `Il2CppPointerActive()`（`NSApp.isActive`），与指针层共用同一处判断 |
| 窗口归属 | 当前 `keyWindow` 非空；没有 key window 时事件不属于游戏 |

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
- 映射结果超出 `gHeld` 范围（如 F17–F19 对应的 671+）直接放行，不写位图也不越界访问；
- 文本输入期间（`Il2CppTextInputFocused()`）键盘事件不接管，直接放行给 AppKit。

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

`Screen.width/height` 来自 `UnityEngine.Screen`（拿不到时退回 `UIScreen` 的 bounds × scale），
`view.width/height` 来自当前 `UIWindowScene` 的 key window 的
`rootViewController.view.bounds`。这与绝区零的 `sx = Screen.width / view.width` 算法一致；
在这台 2x 环境里就是 `2.000/2.000`。

只有指针处于锁定态时才更新 `gDx/gDy`；未锁定时它们被清零，避免 UI 状态下残留 delta 转动镜头。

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

`Cursor` 的 4 个方法由 `../Core/il2cpp_Core.mm` 的 `Il2CppCursor*` 接管；原神没有 icall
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

点击内容区时，左/右键根据是否锁定成对吞放：锁定态按下会吞掉事件并在抬起时一并吞掉，
避免系统重新合成触摸导致卡键或两套坐标打架；未锁定时事件放行给 AppKit。

## 5. 滚轮

NSEvent `scrollWheel`：

```text
scrollingDeltaX/Y
  -> GcSetMouseScrollDelta()  写 UnityInputState +0xc8（原样数值）
  -> gScrollX / gScrollY      给 GetAxis 用
```

两个出口：

1. `GetAxis("MouseAxis3")` / `GetAxis("Mouse ScrollWheel")`
   -> 返回 `gScrollY`，并清零；
2. `UnityInputState +0xc8` 的滚轮 delta
   -> 引擎自己的 `mouseScrollDelta` / Rewired 路径能读到。

这样无论游戏走 legacy 轴还是 `Input.mouseScrollDelta`，都能读到滚轮。

## 6. 渲染精度（RenderScaleTrace.mm）

[RenderScaleTrace.mm](RenderScaleTrace.mm) 让 3D 场景按更高的内部分辨率渲染，不受游戏
“渲染精度”档位限制。

拦截点是 `Assembly-CSharp-firstpass.dll` 的
`UnityEngine.Rendering.PostProcessing.PostProcessLayer.UpdateInnerTarget()`（按方法名解析，
不写死地址）。hook 里拿到的 `CameraTargets`（`a0`）：

| 偏移 | 含义 |
|---|---|
| `+0x88` | 缩放比例（写 1.0） |
| `+0x94` / `+0x98` | 渲染目标宽 / 高 |
| `+0x9c` / `+0xa0` | 副目标宽 / 高 |

处理逻辑：

1. 按当前宽度判定档位（绝对像素阈值，不除以屏幕宽）：`<1459 / <1751 / <2129 / ≥2129`；
2. 档位映射为屏幕比例（千分比）：**极低 500 / 低 667 / 中 833 / 高 1000**；
   屏幕为 3840×2160 时即 1920×1080 / 2560×1440 / 3200×1800 / 3840×2160。
   （源码里只认这四档；游戏里如果还有更高档位，也只会落到「高=100%」这一档。）
3. 把四组宽高改写成「屏幕像素 × 档位比例」，缩放比例写 1.0；
4. 只处理主渲染目标（`宽 ≥ 256 && 高 ≥ 128 && 面积 ≥ 100000`），阴影/反射小目标不动。

`GcRsRefresh()` 只在 `MainCamera` / `LoginCamera` 存在时生效（登录界面/加载中的渲染目标
交给游戏自己处理），由 0.35s 的 `NSTimer` 驱动。hook 安装失败只记日志不重试。

## 7. 其它 hook

| Hook | 作用 |
|---|---|
| `Input.GetAxis` / `Input.GetAxisRaw` | 鼠标轴（见 4.2） |
| `Input.INTERNAL_get_mousePosition` | 返回 `gPosX/gPosY` |
| `Input.get_mousePresent` | 始终返回 `true` |
| `Cursor.set_visible` / `get_visible` | 由核心 `Il2CppCursor*` 接管 |
| `Cursor.get_lockState` / `set_lockState` | 由核心 `Il2CppCursor*` 接管 |
| `Rewired.Data.ConfigVars.GetPlatformVar_*` | 5 个平台开关改成 `false`，允许原生键鼠 |

输入侧一共 4 个 legacy Input hook（`GetAxis`/`GetAxisRaw`/`INTERNAL_get_mousePosition`/`get_mousePresent`），
日志里的 `hooks=4` 指的就是这几个。

## 8. 启动日志与排查

> 正式版默认关闭日志；需要日志时在 `src/runtime.h` 取消 `// #define DM_ENABLE_LOG 1` 注释并重新编译。

正常启动大致会看到：

```text
gc: 原神入口已启用
gc: PC UI 初始化
gc: Image __TEXT ... fileOff=0
gc: base=... 字节序列 layout=... device=...
gc: 平台判定改写 layout=1 device=1
gcin: 原神输入初始化
gcin: UnityInputState=0x...
gcin: hook GetAxis @+0x...
gcin: hook GetAxisRaw @+0x...
gcin: hook INTERNAL_get_mousePosition @+0x...
gcin: hook get_mousePresent @+0x...
gcin: screen=...
cursor: hook set_visible    dobby code=0x... orig=0x...
cursor: hook get_visible    dobby code=0x... orig=0x...
cursor: hook get_lockState  dobby code=0x... orig=0x...
cursor: hook set_lockState  dobby code=0x... orig=0x...
gcin: NSEvent monitor 已安装
ptr: 通用指针锁定已安装
gcin: 安装完成 hooks=4 rewired=5
scale: PostProcessLayer.UpdateInnerTarget 已 hook ...
scale: 屏幕 3840x2160, 档位映射 极低50.0% 低66.7% 中83.3% 高100.0%
```

常见失败日志（这些通过 `DmError` 输出到 `os_log`，正式版也能看到）：

| 日志 | 含义 |
|---|---|
| `gcin: Input 类未就绪` | il2cpp 元数据还没好，1 秒后重试 |
| `gcin: UnityInputState 未就绪` | `Input.GetKey` 形状不对，检查第一条 `bl` |
| `gcin: Rewired ConfigVars 未就绪 (n)` | 5 个平台开关没找全 |
| `gcin: hook ... 失败` | 方法入口不是可写的代码页，或跳转桩形状变了 |
| `gcin: Cursor 状态层安装失败` | 核心两路降级都没成功，指针层不会工作 |
| `gc: 未找到 InitLayoutVersion 字节序列` | 主程序特征码变了，PC 布局补丁没打上 |
| `gc: ... bl 校验失败` | 调用点定位到了但 `bl` 目标不是预期的 getter |

## 9. 已知边界

- 方法按名字解析（`Miscs.GetApplicationPlatform`、`Input.GetAxis` 等），混淆类名不参与定位；
- PC UI 依赖主程序文件里的两条字节特征，游戏更新后特征可能失效，需要重新取特征；
- `UnityInputState` 的 `+0x68/+0x88/+0xa8` 是引擎 ABI，不是游戏偏移；
- `GetAxis/GetAxisRaw` 对未知轴返回 0（参考实现行为）；如果以后发现某个非鼠标 legacy 轴失效，
  需要给未知轴加 trampoline 调原函数；
- `Rewired ConfigVars` 目前只要至少 2 个补丁成功就会继续安装，日志里的 `rewired=n` 可确认实际数量；
- 鼠标 delta 的 50ms 有效期用于避免松开鼠标后旧 delta 持续转镜头；
- **游戏内的输入框无法打字**：本插件把非 Cmd 的 `keyDown` 吞掉（写位图给快捷键用），
  AppKit 因此收不到字符事件。已确认原神的输入框由 Unity 自己绘制 —— 视图树里没有
  `UITextField`/`UITextView`，`UINSInputView` 的 `insertText:` 从未被调用；直接放行事件
  只会触发系统提示音。要修复需要定位游戏的输入框对象并主动激活它的原生输入框。
  （代码已保留 `Il2CppTextInputFocused()` 门控，若将来出现原生文本框会自动放行键盘事件。）
