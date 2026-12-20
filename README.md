<p align="center">
  <img src="Sources/App/Assets.xcassets/AppIcon.appiconset/Drive-128-2x.png" width="96" height="96" alt="轻渡 NTFS 应用图标">
</p>

<h1 align="center">Ferry · 轻渡 NTFS</h1>

<p align="center">在 Mac 上用访达读写 NTFS 移动硬盘，或把文件拖进轻渡，复制后逐个回读校验。</p>

<p align="center">Apple 芯片 · macOS 26.0 及以上 · 简体中文 / English · GPL v2</p>

轻渡通过 macOS 的 FSKit 文件系统扩展挂载 NTFS 卷。你可以为每块盘选择访问方式，关闭主窗口后也能从菜单栏打开轻渡。

> [!IMPORTANT]
> 本仓库提供源码。要在 Mac 上用轻渡挂载磁盘，请先完成[构建与签名](#构建与签名)。首次测试建议使用已备份的磁盘。

## 第一次接入磁盘

1. 打开轻渡，点击「打开系统设置」，在「通用 → 登录项与扩展 → 文件系统扩展」中启用「轻渡 NTFS」。
2. 接入 NTFS 移动硬盘，在窗口里确认盘名和当前访问方式。点击盘名右侧的访问方式可以切换模式，轻渡会记住这块盘的选择。
3. 点击「在访达中打开」直接操作文件。需要逐个校验时，把文件或文件夹拖进轻渡窗口。
4. 等传输完成，点击「安全弹出」，确认弹出成功后再拔盘。

| 访问方式 | 可以做什么 | 适合的场景 |
| --- | --- | --- |
| 读写 | 新建、修改和删除文件 | 日常编辑或整理工作盘 |
| 仅新增 | 添加新文件，禁止覆盖和删除。新文件写入并关闭后锁定 | 向归档盘追加照片，保留已有素材 |
| 只读 | 查看文件，或把文件从盘上复制出来 | 查阅原件，取回重要数据 |

通过检查的新外置 NTFS 盘默认请求读写。内置分区和磁盘镜像默认只读。以上限制只对由轻渡挂载的卷生效。

## 复制并校验

例如，要把一批照片交给使用 Windows 的同事，可以把整个文件夹拖进轻渡。

1. **预览文件名。** 轻渡会标出 Windows 不支持的字符、保留名称和重名冲突。可以只调整副本名称，也可以跳过有问题的项目，原件名称保持不变。
2. **回读副本。** 轻渡在复制时计算每个普通文件的 SHA-256，写完后再读一次目标文件，核对两次结果。传输可以暂停，继续时会检查原件和已经写入的内容。
3. **导出报告。** 点击「导出报告」，保存包含相对路径、文件大小和 SHA-256 的 JSON 文件，方便日后核对。

直接在访达中复制不会触发上述校验。只想提前检查名称时，可从齿轮菜单选择「检查 Windows 文件名…」，无需接入磁盘。

如果副本后来损坏，且原件和上次传输的恢复记录仍在，可以选择「检查与恢复 → 从原件恢复上次副本…」。轻渡会核对原件，在 Mac 内置盘上另建一个文件夹存放恢复的文件。恢复记录只保存路径和校验信息，无法替代原件。

## 遇到磁盘只读警告时

如果轻渡提示 Windows 仍在休眠或 NTFS 日志尚未提交，请回到 Windows 按提示处理。轻渡会阻止写入，避免在状态不明的卷上继续修改文件。

如果窗口提供「检查副本…」，可以先把整个分区复制到 Mac 内置盘，再尝试修复副本。已有未挂载的单个 NTFS 分区镜像时，也可以选择「检查与恢复 → 检查 NTFS 镜像…」，支持 `.img`、`.raw` 和 `.ntfs`。

**修复只在工作副本上进行。** 请在内置盘预留能容纳整个分区的空间。镜像中可能包含已删除的数据，请保存在私密目录中。

修复后，轻渡会复查文件系统结构并核对文件清单和数据流摘要，通过后才保留修复镜像。已经损坏的文件可能无法找回。

## 构建与签名

请在配备 Apple 芯片的 Mac 上安装完整版 Xcode，确保其中包含 macOS 26 或更高版本的 SDK。

```sh
git clone https://github.com/kailuo99/ferry.git
cd ferry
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
3. 同步更新 [Hub.swift](Sources/App/Hub.swift) 中用于识别扩展的 Bundle ID，以及 [AppUpdate.swift](Sources/App/AppUpdate.swift) 中用于识别主程序的 Bundle ID。选择 `Ferry` 方案构建并运行。

## 源码导航

| 路径 | 内容 |
| --- | --- |
| [Sources/App](Sources/App) | 主窗口、菜单栏、磁盘管理和本地更新 |
| [Sources/Copy](Sources/Copy) | 文件名检查、复制、续传和回读校验 |
| [Sources/Recovery](Sources/Recovery) | 分区镜像、工作副本修复和结果核对 |
| [Sources/Shared](Sources/Shared) | 主程序与扩展共用的访问策略和磁盘状态 |
| [Driver](Driver) · [Vendor/NTFSCore](Vendor/NTFSCore) | FSKit 文件系统扩展和 NTFS 核心实现 |
| [Vendor/NTFSCheck](Vendor/NTFSCheck) | FerryCheck 镜像检查器 |

## 许可与致谢

Ferry 采用 [GNU GPL v2](LICENSE)。文件系统扩展基于 [TT NTFS Native](Vendor/NTFSCore/UPSTREAM.md)，FerryCheck 基于 [ntfsprogs-plus](Vendor/NTFSCheck/README.md)。上游版本、版权归属和本地修改见[第三方声明](THIRD_PARTY.md)。
