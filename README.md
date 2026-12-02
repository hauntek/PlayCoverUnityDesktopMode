# UnityDesktopModeSkeleton

基于 il2cpp 的 iOS/PlayCover 桌面模式骨架，目前支持两款游戏：

- **原神**：`com.miHoYo.Yuanshen`
- **绝区零**：`com.miHoYo.Nap`

在 **原神 6.7.0 ~ 7.2.0** 和 **绝区零 2.8.0 ~ 3.4.0** 上测试，PC UI、键鼠、鼠标视角、滚轮、指针锁定、
窗口切回游戏等功能全部正常。

## 支持的游戏与功能

### 原神 6.7.0 ~ 7.2.0

| 功能 | 实现 |
|---|---|
| PC UI + 键位提示 | `MoleMole.Miscs.GetApplicationPlatform` 和 `UnityEngine.Application.get_platform` 改成返回 `WindowsPlayer(2)` |
| 键盘 | NSEvent sendEvent → `kMacKeys` → `UnityInputState` 的 `+0x68/+0x88/+0xa8` 位图；按下/抬起成对吞放，避免卡键 |
| 鼠标视角 | NSEvent delta × `Screen/view` 比例 → `Input.GetAxis("MouseAxis1/2")` |
| 鼠标位置 | `INTERNAL_get_mousePosition` 返回窗口内容区换算后的渲染坐标 |
| 滚轮 | NSEvent `scrollingDeltaX/Y` → `MouseAxis3` / `INTERNAL_get_mouseScrollDelta` |
| 指针锁定 | `Cursor.visible/lockState` → `Il2CppPointerSync` → `CGAssociate(0/1)` |
| 其它 | Rewired 5 个平台开关关闭、F1–F12/小键盘/修饰键、失焦释放、回焦恢复；点击内容区补 `activate + makeKeyWindow`；键盘状态只在 app 退到后台时兜底清理 |

详细实现见 [src/Yuanshen/README.md](src/Yuanshen/README.md)。

### 绝区零 2.8.0 ~ 3.4.0

| 功能 | 实现 |
|---|---|
| PC UI | 交换 `LayoutPlatformSettingContext.IsShowOnUIInner` 的两条布局分支目标 |
| 键盘绑定 | UnityFramework 文件特征码命中后把 `b.ne` 改成 `b` |
| 布局分支定位 | 按 `IsShowOnUIInner` 体内第 4 / 第 6 条 `tbnz` 定位并交换目标，不写死偏移 |
| PC 鼠标兼容 | **不替身** `Foundation.MouseInputEnhancement`：只要虚拟鼠标设备存在，游戏原生指针逻辑即可正常工作 |
| 键盘 | NSEvent sendEvent → `kMacKeys` → InputSystem 虚拟键盘位图 + legacy `gIn.key` |
| 鼠标视角 | NSEvent delta × `Screen/view` → `StateEvent +0x20` → InputSystem `Mouse.current.delta` |
| 滚轮 | NSEvent `scrollWheel` → InputSystem scroll + `Input.mouseScrollDelta` |
| 指针锁定 | `Cursor.visible/lockState` → `Il2CppPointerSync` → `CGAssociate(0/1)` |
| 其它 | 15 个 legacy Input/Cursor hook、CADisplayLink 帧泵、失焦释放、回焦恢复；按键事件吞掉不生成触摸（标题栏等窗口装饰除外） |

详细实现见 [src/Nap/README.md](src/Nap/README.md)。

## 目录结构

```text
UnityDesktopModeSkeleton/
├── README.md
├── build.sh
└── src/
    ├── runtime.h              # 公共声明/日志
    ├── runtime.mm             # 共享入口：日志、il2cpp 初始化、bundle 分派
    ├── Core/
    │   ├── il2cpp_Core.h
    │   └── il2cpp_Core.mm     # il2cpp 基础设施 + 通用指针锁定
    ├── Yuanshen/
    │   ├── runtime.mm         # 原神入口
    │   ├── UI.mm              # 原神 PC UI
    │   ├── Input.mm           # 原神键鼠/滚轮/指针策略
    │   └── README.md
    └── Nap/
        ├── runtime.mm         # 绝区零入口
        ├── UI.mm              # 绝区零 PC UI
        ├── Input.mm           # 绝区零输入
        └── README.md
```

## 编译

只需要执行：

```sh
./build.sh
```

脚本会编译并自动 ad-hoc 签名，产物是：

```text
UnityDesktopModeSkeleton/libUnityDesktopModeSkeleton.dylib
```

## 游戏内使用（PlayCover 4.0.0+）

实际使用时不要手动塞进 app，直接用 **PlayCover 4.0.0 或更高版本** 的自定义 dylib 注入：

1. 打开 PlayCover，选中要注入的游戏；
2. 进入 **设置 → 杂项 → 添加自定义 dylib**；
3. 选择 `UnityDesktopModeSkeleton/libUnityDesktopModeSkeleton.dylib`；
4. 启动游戏。

PlayCover 4.0.0 以下版本没有这个入口，不能使用本 dylib。

> 不要同时把 dylib 复制到游戏的 `Frameworks/UserPlugins/`，否则会和
> PlayCover 自定义 dylib 重复加载。之前手动放过副本的，先删除 app 内的副本。

## src/Core 做了什么

`src/Core/` 只有两个文件，是两款游戏共用的 il2cpp 基础层：

- **锚点定位**：用 13 条指令特征在 `__TEXT` 或 `LC_FUNCTION_STARTS` 里找 il2cpp API veneer 表；
- **API 形状解析**：不查固定偏移表，按函数形状/相邻结构解析 20 个 il2cpp API，当前 20/20；
- **镜像兼容**：优先 `UnityFramework.framework`，原神没有该 framework 时自动回退 Image；
- **托管方法解析**：按程序集/命名空间/类/方法名定位，支持跳转桩跟随；
- **icall 槽位 hook**：替换 `__DATA` 里的内部调用缓存指针，不改代码页；
- **代码页补丁**：整页 remap 写入，支持 12 字节跳板/入口改写；
- **通用指针模块**：`Il2CppPointer*` 统一处理光标显示/隐藏、`CGAssociate` 锁定/释放、
  窗口居中、失焦释放、回焦恢复、500ms 周期同步；游戏侧只提供“是否想锁”的回调。

## 说明

- 定位优先使用非混淆入口和代码特征，不依赖游戏内固定地址；
- PC UI 补丁、键盘映射、InputSystem 注入等仍与游戏版本相关，换版本时按新二进制更新特征即可；

## 日志

正式版默认**不输出日志**：

- 不创建 `Downloads/nap_dm.log`；
- 不写 `os_log`；
- 对性能没有日志开销。

需要排查时，打开 [src/runtime.h](src/runtime.h)，取消这一行的注释：

```c
// #define DM_ENABLE_LOG 1
```

改成：

```c
#define DM_ENABLE_LOG 1
```

然后重新执行 `./build.sh`。开启后日志会写到 app 沙盒的
`Downloads/nap_dm.log`。
