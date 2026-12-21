<p align="center">
  <img src="Sources/App/Assets.xcassets/AppIcon.appiconset/Drive-128-2x.png" width="96" height="96" alt="轻渡应用图标">
</p>

<h1 align="center">轻渡（Ferry）</h1>

<p align="center">Mac 外置磁盘管理工具，支持 NTFS 读写、磁盘健康与测速、校验传输和断点续传。</p>

<p align="center">
  <a href="https://ferry.yergoo.com/">轻渡官网 · ferry.yergoo.com</a> ·
  <a href="https://ferry.yergoo.com/#guide">使用指南</a> ·
  <a href="https://ferry.yergoo.com/#performance">性能实测</a> ·
  <a href="https://ferry.yergoo.com/#faq">常见问题</a>
</p>

<p align="center">0.1.0（构建 19） · Apple 芯片 · macOS 26.0 及以上 · 简体中文 / English · GPL v2</p>

## 外置磁盘管理

轻渡可以同时管理多块移动硬盘、U 盘和存储卡。点盘名切换磁盘，查看格式、剩余空间和读写权限。接入新盘时，当前复制目标保持不变。

| 磁盘格式 | 可以做什么 |
| --- | --- |
| NTFS | 启用「轻渡 NTFS」扩展后，通过检查的硬盘无需格式化即可在访达中读写。每块盘可单独设置访问方式 |
| exFAT | 在 Mac 和 Windows 之间传文件，复制前检查文件名，复制后逐个回读校验 |
| FAT32 | 单个文件达到或超过 4 GiB 时，在写入前提示更换目标盘 |
| APFS、HFS+ | 保留 Mac 上合法的文件名，支持整批复制、暂停和续传 |

**健康与测速**。点「健康与测速」查看设备提供的 S.M.A.R.T. 状态。在空间充足的读写盘上，轻渡会用临时文件测试读写速度。只读盘可选已有文件测读取速度。设备或转接器无法提供健康数据时，轻渡会提示你。

**安全弹出**。关闭主窗口后，仍可从菜单栏打开或弹出磁盘。设备只挂载一个卷时，还可以选择「校验通过后安全弹出」。

## 第一次使用

[官网](https://ferry.yergoo.com/)提供操作演示和 Mac App Store 搜索入口。轻渡在你所在的地区上架后，即可通过商店安装和更新。从源码运行请看[构建与签名](#构建与签名)。

1. **接入磁盘**。exFAT、FAT32、APFS 和 HFS+ 由 macOS 管理，可直接使用。需要写入 NTFS 时，在齿轮菜单点「文件系统扩展…」，在系统设置中启用「轻渡 NTFS」（Ferry NTFS）。扩展基于 FSKit，无需安装内核扩展或 macFUSE。
2. **浏览或复制**。点「在访达中打开」直接操作文件。如果打开超时，点「选择并打开」并选中该盘的根目录。需要核对副本时，把文件或文件夹拖进轻渡。
3. **安全弹出**。传输完成后，关闭相关文件，点「弹出」。等磁盘从列表中消失后再拔掉连接线。

## 设置 NTFS 访问方式

轻渡会记住每块 NTFS 硬盘的选择。以下设置仅对「轻渡 NTFS」扩展挂载的卷生效。

| 访问方式 | 可以做什么 | 适合的场景 |
| --- | --- | --- |
| 读写 | 新建、修改和删除文件 | 日常编辑或整理工作盘 |
| 仅新增 | 添加新文件，禁止覆盖和删除。新文件写入并关闭后锁定 | 向归档盘追加照片，保留已有素材 |
| 只读 | 查看文件，或把文件从盘上复制出来 | 查阅原件，取回重要数据 |

通过检查的新外置 NTFS 盘默认请求读写。内置分区和磁盘镜像默认只读。

## 复制并校验

要把一批照片交给使用 Windows 的同事，可以选中 exFAT 硬盘，把整个文件夹拖进轻渡。复制与校验都在本机完成，无需账号。

1. **预览文件名。** 轻渡会标出 Windows 不支持的字符、保留名称和重名冲突。可以只调整副本名称，也可以跳过有问题的项目，原件名称保持不变。
2. **回读副本。** 轻渡在复制时计算每个普通文件的 SHA-256，写完后再读一次目标文件，核对两次结果。传输可以暂停，继续时会检查原件和已经写入的内容。
3. **导出报告。** 点击「导出报告」，保存包含相对路径、文件大小和 SHA-256 的 JSON 文件，方便日后核对。

直接在访达中复制不会触发上述校验。只想提前检查名称时，可从齿轮菜单选择「检查 Windows 文件名…」，无需接入磁盘。

如果副本后来损坏，且原件和上次传输的恢复记录仍在，可以选择「检查与恢复 → 从原件恢复上次副本…」。轻渡会核对原件，在 Mac 内置盘上另建一个文件夹存放恢复的文件。恢复记录只保存路径和校验信息，无法替代原件。

## 遇到磁盘只读警告时

如果轻渡提示 Windows 仍在休眠或 NTFS 日志尚未提交，请先备份重要文件，再回到 Windows 按提示处理。轻渡会阻止写入，避免在状态不明的卷上继续修改文件。

如果窗口提供「检查副本…」，可以先把整个分区复制到 Mac 内置盘，再尝试修复副本。已有未挂载的单个 NTFS 分区镜像时，也可以选择「检查与恢复 → 检查 NTFS 镜像…」，支持 `.img`、`.raw` 和 `.ntfs`。

**修复只在工作副本上进行。** 请在内置盘预留能容纳整个分区的空间。镜像中可能包含已删除的数据，请保存在私密目录中。

修复后，轻渡会复查文件系统结构并核对文件清单和数据流摘要，通过后才保留修复镜像。已经损坏的文件可能无法找回。

## 构建与签名

在配备 Apple 芯片的 Mac 上安装完整版 Xcode，确保其中包含 macOS 26 或更高版本的 SDK。在仓库根目录打开工程。

```sh
open Ferry.xcodeproj
```

### 只检查编译

在仓库根目录运行以下命令，可同时编译主程序、FerryFS 扩展和 FerryCheck 检查器。生成的未签名应用无法直接用于验证磁盘挂载。

```sh
xcodebuild -project Ferry.xcodeproj -scheme Ferry \
  -configuration Debug -destination 'generic/platform=macOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build
```

如果只需要编译 `FerryKit`，可以运行 `swift build`。这个 Swift 包包含复制、恢复和磁盘管理相关代码，完整应用和扩展由 Xcode 工程构建。

### 在本机运行

公开工程使用 `org.example.ferry` 作为示例标识。要使用文件系统扩展，请在 Xcode 中完成以下配置。

1. 为 `Ferry`、`FerryFS` 和 `FerryCheck` 选择同一签名团队，并为各目标设置唯一的 Bundle ID。
2. 为 `FerryFS` 启用 FSKit Module 权限。主程序和扩展使用同一 App Group。检查 [Config](Config) 目录中两份 `.entitlements` 文件的组名，确保它们与 `App.plist` 和 `Driver.plist` 中的 `QDSuite` 一致。
3. 同步更新 [Hub.swift](Sources/App/Hub.swift) 中用于识别扩展的 Bundle ID。选择 `Ferry` 方案构建并运行。

## 源码导航

| 路径 | 内容 |
| --- | --- |
| [Sources/App](Sources/App) | 主窗口、菜单栏、多盘管理、健康与测速 |
| [Sources/Copy](Sources/Copy) | 文件名检查、复制、续传和回读校验 |
| [Sources/Recovery](Sources/Recovery) | 分区镜像、工作副本修复和结果核对 |
| [Sources/Shared](Sources/Shared) | 主程序与扩展共用的访问策略和磁盘状态 |
| [Driver](Driver) · [Vendor/NTFSCore](Vendor/NTFSCore) | FSKit 文件系统扩展和 NTFS 核心实现 |
| [Vendor/NTFSCheck](Vendor/NTFSCheck) | FerryCheck 镜像检查器 |

## 未来规划

- 缩短从接入移动硬盘到能在访达中打开的时间。
- 加快批量复制和校验小文件的速度。
- 在更多外置硬盘上验证 macOS 与 Windows 交替读写的兼容性。

## 许可与致谢

Ferry 采用 [GNU GPL v2](LICENSE)。文件系统扩展基于 [TT NTFS Native](Vendor/NTFSCore/UPSTREAM.md)，FerryCheck 基于 [ntfsprogs-plus](Vendor/NTFSCheck/README.md)。上游版本、版权归属和本地修改见[第三方声明](THIRD_PARTY.md)。
