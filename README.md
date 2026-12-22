<p align="center">
  <img src="Sources/App/Assets.xcassets/AppIcon.appiconset/Drive-128-2x.png" width="88" height="88" alt="轻渡应用图标">
</p>

<h1 align="center">轻渡 - 磁盘管理助手</h1>

<p align="center"><strong>简体中文</strong> · <a href="README.en.md" lang="en">English</a></p>

<p align="center">在访达里读写 NTFS 硬盘。把文件拖进轻渡，复制后逐个读回校验。</p>

<p align="center">
  <strong><a href="https://github.com/kailuo99/ferry/releases/latest">下载最新版</a></strong> ·
  <a href="https://github.com/kailuo99/ferry/releases">历史版本</a>
</p>

<p align="center">
  <a href="https://ferry.yergoo.com/?lang=zh">官网</a> ·
  <a href="https://ferry.yergoo.com/?lang=zh#guide">使用指南</a> ·
  <a href="https://ferry.yergoo.com/?lang=zh#performance">性能实测</a> ·
  <a href="https://ferry.yergoo.com/?lang=zh#faq">常见问题</a> ·
  <a href="#构建与签名">从源码构建</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Documentation/transfer-zh-dark.png">
    <img src="Documentation/transfer-zh-light.png" width="460" alt="轻渡正在读回旅行影像盘上的副本，显示文件数、速度和暂停按钮。图中为示例数据。">
  </picture>
</p>

轻渡在 Mac 菜单栏中运行，可以查看多块移动硬盘、U 盘和存储卡的剩余空间、读写权限与健康状态。关闭主窗口后，仍可从菜单栏打开或弹出磁盘。复制与校验都在本机完成，无需账号。

**系统要求**　搭载 Apple 芯片的 Mac，macOS 26.0 或更高版本。界面支持简体中文和英文。

**GitHub 版**　从 [Releases](https://github.com/kailuo99/ferry/releases/latest) 下载文件名以 `-arm64.zip` 结尾的应用包，解压后将 `Ferry.app` 拖入「应用程序」。如有 DMG，也可以打开镜像后拖入安装。如需自行编译，请看[构建与签名](#构建与签名)。

**检查更新**　在齿轮菜单或菜单栏选「检查更新…」。轻渡仅在你发起检查时向 GitHub 查询正式版，不发送磁盘信息或文件路径。有新版时，点「下载更新」即可在浏览器中下载安装包。替换旧版前，请先结束传输、安全弹出轻渡挂载的磁盘并退出轻渡。

**Mac App Store 版**　在你所在的地区上架后，可搜索「轻渡 - 磁盘管理助手」安装。商店版由 App Store 更新。

## 第一次使用

1. **接入并选盘。** 点窗口顶部的盘名，确认格式、可用空间和目标位置。接入另一块盘不会改变当前复制目标。
2. **按需启用 NTFS。** 点齿轮菜单里的「文件系统扩展…」，在系统设置中启用「轻渡 NTFS」。扩展基于 FSKit，无需安装内核扩展或 macFUSE。其余格式由 macOS 管理。
3. **打开或复制。** 日常编辑点「在访达中打开」。若打开超时，点「选择并打开」，选中磁盘根目录。需要校验副本时，将文件或文件夹拖进轻渡。
4. **安全弹出。** 等待传输完成，关闭占用磁盘的文件，点「弹出」。磁盘从列表消失后再拔出。设备上只挂载了一个卷时，也可勾选「校验通过后安全弹出」。

## 支持的磁盘格式

| 格式 | 复制和使用时的区别 |
| --- | --- |
| NTFS | 通过检查后可在访达中直接读写，无需格式化。每块盘可单独设置读写权限 |
| exFAT | 在 Mac 和 Windows 之间传文件时，提前检查文件名，并按磁盘的分配单元估算占用空间 |
| FAT32 | 同样按分配单元估算空间。单个文件达到或超过 4 GiB 时，会在写入前提示更换目标盘 |
| APFS、HFS+ | 保留 Mac 上合法的名称。区分大小写的卷可以同时保存 `Photo.JPG` 和 `photo.jpg` |

### 设置 NTFS 访问方式

| 模式 | 适用场景 | 对文件的影响 |
| --- | --- | --- |
| 读写 | 日常编辑 | 允许新建、修改和删除 |
| 仅新增 | 追加归档照片 | 禁止覆盖或删除已有文件。新文件写完并关闭后锁定 |
| 只读 | 查阅和取回原件 | 可打开或复制到别处，禁止写入 |

轻渡会记住每块盘的选择。新接入且通过检查的外置 NTFS 数据盘默认申请读写，未配置的内置分区和镜像默认只读。以上限制只对「轻渡 NTFS」扩展挂载的卷生效。

## 复制并校验

例如要把一批照片交给使用 Windows 的同事，选中 exFAT 硬盘，把照片文件夹拖进轻渡。默认复制到盘的根目录，也可从「根目录 → 选择目标文件夹…」更换位置。

1. **预览文件名。** 遇到 Windows 不支持的字符、保留名或重名，选择「全部修复并复制」只改副本名称。也可以跳过问题项。跳过文件夹会跳过其中的全部内容。
2. **回读校验。** 轻渡写入时计算每个普通文件的 SHA-256，再打开目标文件读回比对。传输区会分别显示复制、回读、复核和交付进度。直接在访达里复制会跳过这些检查。
3. **暂停和续传。** 保留原件、路径和未完成的文件。重新接入原盘后点「继续」，轻渡会检查原件、目标和已写入的内容。商店版重新启动后，可能需要再次选择原件和目标文件夹。
4. **导出报告。** 点「导出报告」保存 JSON 文件，包含相对路径、大小和 SHA-256。报告会标出跳过的数量，校验范围只包括实际复制的文件。

只想检查名称时，从齿轮菜单选择「检查 Windows 文件名…」。无需接入磁盘，也不会改动文件。实际复制前，轻渡还会检查目标位置的重名和路径长度。

### 健康与测速

在「健康与测速」中查看系统提供的 S.M.A.R.T. 状态。如果设备或转接器没有提供数据，就无法判断健康状况。磁盘报告故障或出现 NTFS 警告时，请先取回重要文件。

- **读写测速**需要至少 160 MiB 可用空间。轻渡写入并同步一个 128 MiB 临时文件，读回比对后清理。
- **只测读取**可选择本盘上至少 8 MiB 的普通文件，最多读取前 128 MiB，原文件保持不变。速度以十进制 MB/s 显示，接口和缓存都会影响结果。

## 当磁盘或副本出现问题

**NTFS 变成只读。** 遇到 Windows 休眠、日志异常或设备错误时，轻渡会阻止写入。请先备份重要文件，再按提示回到 Windows 检查磁盘，完全关机后重新接入。

**检查 NTFS 镜像。** 在「检查与恢复 → 检查 NTFS 镜像…」中选择未挂载的单分区原始镜像（`.img`、`.raw`、`.ntfs`）。请在内置盘的私密目录预留整个分区的空间。镜像可能包含已删除的数据。

轻渡只修复工作副本，复查文件系统结构、文件清单和数据流摘要后才保留修复镜像。已经损坏的文件可能无法恢复。商店版仅检查你选择的镜像。默认源码构建还可对符合条件的只读分区使用「检查副本…」，并将修复镜像以只读方式打开。

**上次传输的副本损坏。** 保留了原件和恢复记录时，可选「检查与恢复 → 从原件恢复上次副本…」。轻渡会在内置盘另建目录，重新复制并校验。默认仅在本机保留最近一次成功传输的路径和校验信息，可在同一菜单关闭并清除。请另行备份重要文件。

## 构建与签名

在搭载 Apple 芯片的 Mac 上安装包含 macOS 26 或更高版本 SDK 的完整 Xcode。在仓库根目录运行以下命令，可以无签名编译主应用、FerryFS 扩展和 FerryCheck 检查器。

```sh
xcodebuild -project Ferry.xcodeproj -scheme Ferry \
  -configuration Debug -destination 'generic/platform=macOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
  REGISTER_WITH_LAUNCH_SERVICES=NO build
```

只编译复制、恢复和磁盘管理模块可运行 `swift build`。无签名构建仅供检查编译。要实际挂载磁盘，请用 Xcode 打开 `Ferry.xcodeproj` 并完成签名。

1. 公开工程使用示例标识 `org.example.ferry`。为 `Ferry`、`FerryFS` 和 `FerryCheck` 选择同一团队，分别设置唯一的 Bundle ID。
2. 为 `FerryFS` 启用 FSKit Module。主应用和扩展共用一个 App Group。[Config](Config) 中两份权限文件的组名应与两份 plist 中的 `QDSuite` 一致。
3. 同步修改 [Hub.swift](Sources/App/Hub.swift) 中用于识别扩展的 Bundle ID。安全弹出轻渡挂载的卷，退出旧版，选择 `Ferry` 方案构建并运行。

## 源码导航

| 路径 | 内容 |
| --- | --- |
| [Sources/App](Sources/App) | 主窗口、菜单栏、多盘管理、授权与测速 |
| [Sources/Copy](Sources/Copy) | 文件名检查、空间估算、复制、续传与回读校验 |
| [Sources/Recovery](Sources/Recovery) | 分区镜像、工作副本修复与结果核对 |
| [Sources/Shared](Sources/Shared) | 主应用与扩展共用的访问策略和磁盘状态 |
| [Driver](Driver) · [Vendor/NTFSCore](Vendor/NTFSCore) | FSKit 文件系统扩展与 NTFS 核心 |
| [Vendor/NTFSCheck](Vendor/NTFSCheck) | FerryCheck 镜像检查器 |

## 未来规划

- 缩短接入磁盘后等待访达打开的时间。
- 加快大批量小文件的复制和校验。
- 在更多外置盘上验证 macOS 和 Windows 交替读写的兼容性。

## 反馈与许可

[技术支持](https://ferry.yergoo.com/support.html#zh) · [隐私政策](https://ferry.yergoo.com/privacy.html#zh) · [提交问题](https://github.com/kailuo99/ferry/issues)

反馈时请注明 macOS 和轻渡的版本、磁盘格式及复现步骤。请隐去文件名、路径和磁盘序列号，避免公开完整报告或磁盘镜像。

轻渡采用 [GNU GPL v2](LICENSE)。文件系统扩展基于 [TT NTFS Native](Vendor/NTFSCore/UPSTREAM.md)，FerryCheck 基于 [ntfsprogs-plus](Vendor/NTFSCheck/README.md)。上游版本、版权归属和本地修改见[第三方声明](THIRD_PARTY.md)。
