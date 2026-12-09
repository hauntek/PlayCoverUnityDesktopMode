# UnityDesktopModeSkeleton

基于 il2cpp 的 iOS/PlayCover 桌面模式骨架，目前支持两款游戏：

- **原神**：`com.miHoYo.Yuanshen`
- **绝区零**：`com.miHoYo.Nap`

在 **原神 6.7.0 ~ 7.2.0** 和 **绝区零 2.8.0 ~ 3.4.0** 上测试，PC UI、键鼠、鼠标视角、滚轮、指针锁定、
窗口切回游戏等功能全部正常。

## 截图

两款游戏在 macOS 上运行的 PC 版界面（`M2 Max`，3840×2160 渲染，60 FPS）：

| 原神 | 绝区零 |
|---|---|
| ![原神桌面模式：PC UI 与键位提示](img/Yuanshen.png) | ![绝区零桌面模式：PC UI 与键位提示](img/Nap.png) |

## 游戏内使用（PlayCover 4.0.0+）

实际使用时不要手动塞进 app，直接用 **PlayCover 4.0.0 或更高版本** 的自定义 dylib 注入：

1. 打开 PlayCover，选中要注入的游戏；
2. 进入 **设置 → 键盘映射 → 关闭键盘映射布局**；
3. 进入 **设置 → 图像设置 → 选择iOS机型 → iPad Pro (13-inch) (7th gen) | M4 | 8GB**；
4. 进入 **设置 → 杂项 → 添加自定义 dylib**；
5. 选择 `UnityDesktopModeSkeleton/libUnityDesktopModeSkeleton.dylib`；
6. 启动游戏。

PlayCover 4.0.0 以下版本没有这个入口，不能使用本 dylib。

> 不要同时把 dylib 复制到游戏的 `Frameworks/UserPlugins/`，否则会和
> PlayCover 自定义 dylib 重复加载。之前手动放过副本的，先删除 app 内的副本。

## 支持的游戏与功能

两款游戏共用 `src/Core/` 的 il2cpp 基础层，各自只保留游戏相关的 PC UI 补丁与输入接管。
下表是各自的功能与实现方式；每节末尾的可折叠块是对应截图。

### 原神 6.7.0 ~ 7.2.0

| 功能 | 实现 |
|---|---|
| PC UI + 键位提示 | `GetApplicationPlatform`和`get_platform` 改成返回 `WindowsPlayer(2)` |
| 高清模式 | hook `UpdateInnerTarget`，把游戏传入的分辨率改写（极低/低/中/高/极高 → 1920x1080 / 2560×1440 / 3200×1800 / 3840×2160） 
| 键盘 | NSEvent sendEvent → `kMacKeys` → `UnityInputState` 的 `+0x68/+0x88/+0xa8` 位图；按下/抬起成对吞放，避免卡键 |
| 鼠标视角 | NSEvent delta × `Screen/view` 比例 → `Input.GetAxis("MouseAxis1/2")` |
| 鼠标位置 | `INTERNAL_get_mousePosition` 返回窗口内容区换算后的渲染坐标；指针移出窗口时钳制到边缘（不跳到中心） |
| 滚轮 | NSEvent `scrollingDeltaX/Y` → `MouseAxis3` / `INTERNAL_get_mouseScrollDelta` |
| 指针锁定 | `Cursor.visible/lockState` → `Il2CppPointerSync` → `CGAssociate(0/1)` |
| 其它 | Rewired 5 个平台开关关闭、F1–F12/小键盘/修饰键、失焦释放、回焦恢复；只接管游戏窗口的事件（其他窗口放行给 AppKit）；点击内容区补 `activate + makeKeyWindow`；键盘状态只在 app 退到后台时兜底清理 |

详细实现见 [src/Yuanshen/README.md](src/Yuanshen/README.md)。

<details>
<summary>查看原神截图</summary>

![原神桌面模式：PC UI、键位提示与高分辨率渲染](img/Yuanshen.png)

</details>

### 绝区零 2.8.0 ~ 3.4.0

| 功能 | 实现 |
|---|---|
| PC UI | 交换 `LayoutPlatformSettingContext.IsShowOnUIInner` 的两条布局分支目标 |
| 渲染分辨率 | hook `UniversalRenderPipelineAsset.set_renderScale`，把游戏传入的倍率 ×2（低/中/高 → 2560×1440 / 3200×1800 / 3840×2160） |
| 键盘绑定 | UnityFramework 文件特征码命中后把 `b.ne` 改成 `b` |
| 布局分支定位 | 按 `IsShowOnUIInner` 体内第 4 / 第 6 条 `tbnz` 定位并交换目标，不写死偏移 |
| 键盘 | NSEvent sendEvent → `kMacKeys` → InputSystem 虚拟键盘位图 + legacy `gIn.key` |
| 鼠标视角 | NSEvent delta × `Screen/view` → `StateEvent +0x20` → InputSystem `Mouse.current.delta` |
| 滚轮 | NSEvent `scrollWheel` → InputSystem scroll + `Input.mouseScrollDelta` |
| 指针锁定 | `Cursor.visible/lockState` → `Il2CppPointerSync` → `CGAssociate(0/1)` |
| 其它 | 11 个 legacy Input hook（Cursor 的 4 个由核心 `Il2CppCursor*` 接管）、CADisplayLink 帧泵、失焦释放、回焦恢复；按键事件吞掉不生成触摸（标题栏等窗口装饰除外） |

详细实现见 [src/Nap/README.md](src/Nap/README.md)。

<details>
<summary>查看绝区零截图</summary>

![绝区零桌面模式：PC UI、键位提示与 2× 渲染分辨率](img/Nap.png)

</details>

## 目录结构

```text
UnityDesktopModeSkeleton/
├── README.md
├── build.sh
├── img/
│   ├── Yuanshen.png           # 原神运行截图
│   └── Nap.png                # 绝区零运行截图
└── src/
    ├── runtime.h              # 公共声明/日志
    ├── runtime.mm             # 共享入口：日志、il2cpp 初始化、bundle 分派
    ├── Core/
    │   ├── il2cpp_Core.h
    │   └── il2cpp_Core.mm     # il2cpp 基础设施 + 通用指针锁定 + 通用 Cursor 状态
    ├── Yuanshen/
    │   ├── runtime.mm         # 原神入口
    │   ├── UI.mm              # 原神 PC UI
    │   ├── Input.mm           # 原神键鼠/滚轮/指针策略
    │   └── README.md
    ├── Nap/
    │   ├── runtime.mm         # 绝区零入口
    │   ├── UI.mm              # 绝区零 PC UI
    │   ├── Input.mm           # 绝区零输入
    │   └── README.md
    └── vendor/
        ├── build_dobby.sh     # 把 Dobby 编成 .build/libdobby.a
        ├── THIRD-PARTY-NOTICES.md
        └── dobby/             # Dobby 源码(裁剪到 arm64/Mach-O/Catalyst)
```

## 编译

只需要执行：

```sh
./build.sh
```

脚本首次运行会先用 [src/vendor/build_dobby.sh](src/vendor/build_dobby.sh) 把 Dobby 编成
`.build/libdobby.a`，之后复用；然后编译并自动 ad-hoc 签名，产物是：

```text
UnityDesktopModeSkeleton/libUnityDesktopModeSkeleton.dylib
```

Dobby 只在“方法没有 icall 槽位”时使用（原神这类静态链接引擎）。绝区零有槽位，
仍然走 icall 槽位替换，不触碰代码页。

## src/Core 做了什么

`src/Core/` 只有两个文件，是两款游戏共用的 il2cpp 基础层：

- **锚点定位**：用 13 条指令特征在 `__TEXT` 或 `LC_FUNCTION_STARTS` 里找 il2cpp API veneer 表；
- **API 形状解析**：不查固定偏移表，按函数形状/相邻结构解析 20 个 il2cpp API，当前 20/20；
- **镜像兼容**：优先 `UnityFramework.framework`，原神没有该 framework 时自动回退 Image；
- **托管方法解析**：按程序集/命名空间/类/方法名定位，支持跳转桩跟随；
- **icall 槽位 hook**：替换 `__DATA` 里的内部调用缓存指针，不改代码页；
- **代码页补丁**：整页 remap 写入，支持 12 字节跳板/入口改写；
- **通用指针模块**：`Il2CppPointer*` 统一处理光标显示/隐藏、`CGAssociate` 锁定/释放、
  窗口居中、失焦释放、回焦恢复；游戏侧只提供“是否想锁”的回调。同步完全是事件驱动的
  （`Cursor` setter、失焦、回焦），没有轮询定时器；应用与窗口通知常成对触发，回焦在
  200ms 窗口内去重，保证一次焦点变化只产生一次指针回中；
- **通用 Cursor 状态**：`Il2CppCursor*` 接管 `UnityEngine.Cursor` 的
  `set/get_visible` 与 `get/set_lockState`，记录游戏想要的状态并驱动指针层。
  每个方法先试 icall 槽位（UnityFramework 形态），没有槽位时用 Dobby 生成 trampoline
  （静态链接形态）；同一次状态切换里的多个 setter 可合并成一次同步。

## 第三方组件

- [Dobby](https://github.com/jmpews/Dobby)（Apache-2.0）：`src/vendor/dobby/`，裁剪到
  arm64 / Mach-O / Mac Catalyst 所需文件，用于没有 icall 槽位时的 inline hook。
- [TINYSTL](https://github.com/mendsley/tinystl)（MIT，随 Dobby 带入）。

完整声明见 [src/vendor/THIRD-PARTY-NOTICES.md](src/vendor/THIRD-PARTY-NOTICES.md)。

## 许可

本项目以 GPL-3.0 发布（见 [LICENSE](LICENSE)）。第三方组件保留各自许可，见上方“第三方组件”。

## 说明

- 定位优先使用非混淆入口和代码特征，不依赖游戏内固定地址；
- PC UI 补丁、键盘映射、InputSystem 注入等仍与游戏版本相关，游戏版本更新时自动按il2cpp特征定位；

## 日志

正式版默认**不输出调试日志**：

- 不创建 `Downloads/nap_dm.log`；
- 不写调试用的 `os_log`；
- 对性能没有开销 —— `DmLog` / `Il2CppLog` 在关闭时是编译期宏，参数不会被求值。

**关键失败仍会打印**：安装失败、定位失败的 hook、Cursor 状态层未装齐等通过
`DmError` / `Il2CppLogError` 输出到 `os_log`，不写文件：

```sh
log stream --predicate 'eventMessage CONTAINS "napdm"'
```

需要完整排查时，打开 [src/runtime.h](src/runtime.h)，取消这一行的注释：

```c
// #define DM_ENABLE_LOG 1
```

改成：

```c
#define DM_ENABLE_LOG 1
```

然后重新执行 `./build.sh`。开启后日志会写到 app 沙盒的
`Downloads/nap_dm.log`，同时输出到 `os_log`。
