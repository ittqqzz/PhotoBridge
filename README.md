<p align="center">
  <img src="ios/PhotoBridge/Assets.xcassets/AppIcon.appiconset/PhotoBridge.png" width="88" alt="PhotoBridge 图标">
</p>

# PhotoBridge

把 Mac 上的图片文件夹通过 **USB 数据线**或**局域网 Wi-Fi** 导入 iPhone 系统「照片」。选一个文件夹对应一本相簿。相簿已存在就追加，没有就创建。

也可以通过 **USB 数据线**在 Mac 上勾选 iPhone 的相簿，将相簿内的原始资源按原层级导出为文件夹。

PhotoBridge 直接传输原始文件，不压缩、不缩放、不转码、不重写 EXIF。导入后由 iPhone 从「照片」读回原件进行核对。导出后由 Mac 读回已写入的文件，生成逐文件校验报告。

[快速开始](#快速开始) · [配对](#连接与配对) · [从 iPhone 导出](#从-iphone-导出) · [同步](#同步文件夹) · [常见问题](#常见问题) · [命令行](#命令行) · [测试](#快速验证) · [技术方案](docs/design.md)

<p align="center">
  <img src="docs/prototypes/mac.png" width="73%" alt="Mac 端选择相簿、查看进度和已连接的 iPhone">
  <img src="docs/prototypes/iphone.png" width="22%" alt="iPhone 端接收报告和各相簿结果">
</p>

两个界面使用不同的合成样本。手机上的橙色失败项来自刻意损坏的 JPEG，用来验证其他图片能否继续导入。[查看完整界面和说明](docs/prototypes/README.md)

## 使用前先了解

- **范围**　导入按所选目录的第一层处理。导出可浏览 iPhone 的自建相簿和嵌套相簿，复制 PhotoKit 提供的照片、视频及实况照片配套资源。
- **原件**　导入以 Mac 上的源文件为准，导出以 iPhone「照片」提供的原始资源为准。校验核对原件字节和相簿归属。
- **文件名**　导入时，系统明确拒绝重名且确认本次写入已回滚，PhotoBridge 才会**重命名 Mac 源文件**并重试一次，例如 `海边.jpg` 变为 `海边_K7M2Q8.jpg`。导出时给目标中的同名文件加编号，例如 `海边 (2).jpg`。
- **首次使用**　建议先用少量合成样本验证流程。真机大批量迁移待验证。

## 快速开始

目前从源码构建。Mac 端应用内置 Go 命令行工具，iPhone 端需用 Xcode 单独安装。只想试运行可以完成前两步，无需手机或 Apple 账户。

### 1. 准备环境并构建 Mac 端

| 用途 | 环境 |
| --- | --- |
| Mac 应用 | macOS 14 或以上、Go 1.22 或以上、完整 Xcode，首次启动 Xcode 完成组件安装 |
| iPhone 应用 | 部署目标 iOS 17 或以上，Xcode 需支持目标设备与系统版本，真机安装需要开发签名 |
| 自动化测试 | Python 3，模拟器测试另需兼容的 iOS Simulator 运行时 |

本项目使用 macOS 15.6、Apple 芯片、Go 1.22.12、Xcode 26.3 和 Python 3.9.6 做过构建和测试。系统最低部署版本与实际测试版本见[验证记录](docs/design.md#6-验证记录与下一阶段)。

```bash
git clone https://github.com/ittqqzz/PhotoBridge.git
cd PhotoBridge
go version
xcodebuild -version
scripts/mac.sh
```

脚本生成并本地签名 `.local/PhotoBridge.app`，包含窗口、图标和传输工具。以下命令均在项目根目录运行。

### 2. 先离线预览两张图片

在同一个终端窗口运行。命令在 `.local` 下新建临时目录，只生成样本和本地计划，不连接手机。

```bash
PB="$PWD/.local/PhotoBridge.app/Contents/Helpers/photobridge"
T="$(mktemp -d "$PWD/.local/demo.XXXXXX")"
"$PB" samples --out "$T/samples"
mkdir "$T/PhotoBridge-Demo"
cp "$T/samples/B 家庭/海边.jpg" "$T/samples/B 家庭/合照.png" "$T/PhotoBridge-Demo/"
"$PB" scan --source "$T/PhotoBridge-Demo" --job "$T/preview" --mode offline
"$PB" plan --job "$T/preview" --paths
echo "$T/PhotoBridge-Demo"
```

预期最后一份 JSON 中相簿名为 `PhotoBridge-Demo`，`total=2`、`pending=2`、`verified=0`。复制最后一行打印的文件夹路径，稍后可在 Mac 文件选择窗口按 **⌘⇧G** 粘贴。想先在模拟器里完整试传，跳到[快速验证](#快速验证)。

### 3. 安装并打开两端应用

```bash
open .local/PhotoBridge.app
open ios/PhotoBridge.xcodeproj
```

1. 在 Xcode 的设置中添加自己的 Apple 账户。用数据线连接并解锁 iPhone，按系统提示信任电脑、开启开发者模式。
2. 选择 **PhotoBridge** 应用目标，在 **Signing & Capabilities** 使用自动签名并选择自己的 Team。为真机指定可用的唯一 Bundle Identifier。建议把个人设置放在已被 Git 忽略的 `ios/Signing.local.xcconfig`，示例见下方。
3. 选择 **PhotoBridge** 方案和自己的 iPhone，按 **⌘R** 构建安装，按需在手机上信任自己的开发者签名。安装完成后打开手机上的 PhotoBridge。以后无线配对和同步可以不插线。
4. 在 iPhone 左上角「连接设置」点「申请照片完整访问权限」，选择允许完全访问。追加到已有相簿、查找已有原件和入库回读都需要读取权限。仅允许添加或有限访问无法完成核验。

<details>
<summary>本地签名配置与 Mac 长期安装</summary>

工程已通过 `ios/App.xcconfig` 可选加载本地配置。把以下占位值换成自己的团队标识和唯一应用标识。限定 `iphoneos` 可保留自动化测试依赖的模拟器标识。不要提交个人签名信息或带有账户信息的工程修改。

```xcconfig
DEVELOPMENT_TEAM[sdk=iphoneos*] = YOUR_TEAM_ID
PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*] = com.example.yourname.PhotoBridge
CODE_SIGN_STYLE[sdk=iphoneos*] = Automatic
```

Mac 应用可以直接从构建目录运行。若想安装到 `~/Applications` 并在第一次打开时预载一批相簿目录，先退出应用，把下例路径换成一个已有父目录的绝对路径。安装脚本不会覆盖已有应用。只在尚无保存列表时预载直属子目录，父目录本身不能被选作相簿。

```bash
scripts/install-mac.sh "$HOME/Pictures/待导入"
open "$HOME/Applications/PhotoBridge.app"
```

升级时先退出应用，依次执行 `scripts/mac.sh` 和 `scripts/upgrade-mac.sh`。旧应用备份于 `.local/upgrade.*`。图标仍为占位图时，退出后运行 `scripts/refresh-mac-icon.sh`。

</details>

## 连接与配对

保持 iPhone 解锁、PhotoBridge 在前台。如果接收已暂停，先点「继续」。在 Mac 左下角点「连接 iPhone…」，选择一种方式。

| 方式 | iPhone | Mac |
| --- | --- | --- |
| USB 数据线 | 使用能传数据的线，信任这台电脑 | 选「USB 数据线」，核对目标手机。不需要开启无线服务 |
| 无线局域网 | 在「连接设置」打开「允许无线连接」，允许本地网络访问 | 连接同一局域网，允许本地网络访问，选「无线局域网」→「附近的 iPhone」，也可直接输入手机应用显示的 IPv4 地址 |

首次配对时，在手机点「配对」，把六位字母数字码输入 Mac。可整串粘贴，自动转大写。配对码在 3 分钟后、配对成功或连续输错 5 次后失效。**首次无线配对还有一次核对**，两端显示的核对码一致才在手机点「一致，允许配对」。

确认两端都显示已连接和预期通道。Mac 显示机型、iOS 版本，可从设备菜单切换手机。每台手机分别配对一次，之后自动识别。添加另一台无线设备时可勾选「配对另一台或重新配对」。各机共用文件夹列表，配对和任务进度分开保存。切换后需重新勾选。

同一台手机同时可用时优先 USB。开始后固定设备和通道，断线不会悄悄改走 Wi-Fi。自动连接不会自动开始新任务。

## 从 iPhone 导出

1. 两端更新到 PhotoBridge 0.9.5 或以上。用 USB 数据线连接 iPhone，首次使用时按[连接与配对](#连接与配对)完成配对。
2. 在 iPhone 左上角打开「连接设置」，开启「允许导出」并授予照片的「完整访问」权限。导出期间保持 iPhone 解锁，PhotoBridge 留在前台。
3. 在 Mac 主窗口左侧点「从 iPhone 导出」，在打开的独立窗口点「读取相簿」。按名称或上级文件夹搜索，逐本勾选所需相簿。
4. 选择 Mac 上的目标文件夹，再点「开始或继续导出」。两端显示进度和速度。结束后，Mac 会在导出窗口打开报告。

以手机上的相簿名创建文件夹，保留所选相簿的上级层级。空相簿也创建文件夹。同一张照片属于多本已勾选相簿时，每本都保存一份。遇到同名文件或文件夹时加编号，保留已有内容。

两端更新到 0.9.3 后，要导出 PhotoKit 能读取的可见图库，先全选相簿，再单独勾选「未归入相簿」。后者将未加入普通相簿的照片和视频导出到同名文件夹，支持断点续传。

导出报告展示已核验、复用、失败和待完成项目。选中相簿可查看该相簿的文件和失败原因，展开文件可核对 iPhone 原件、Mac 收到的数据和落盘回读的 SHA-256 与字节数。选择原导出文件夹后，可在「历史报告」查看过往结果。

断开或停止后，在 Mac 选同一台 iPhone、同一目标目录和要继续的相簿，再点「开始或继续导出」。已核验且未变化的项目会跳过，未传完的原件会从 Mac 已保存的字节继续。PhotoBridge 最多同时导出 3 本相簿，每完成一本就处理下一本待导出相簿。

从 iPhone 端 0.9.4 起，「允许导出」开启且应用在前台时，屏幕在读取相簿、检查续传记录和传输期间保持亮起。结束后可在「连接设置」关闭「允许导出」，恢复系统的自动锁屏。手动锁屏或切到后台会中断会话，解锁后回到 PhotoBridge 并重新开启「允许导出」，再在 Mac 继续原任务。

请保留目标目录内的隐藏导出记录和部分文件。升级前用 0.9.1 导出的文件，保留原导出报告即可在同一目录重新核对并复用。重新核对需要 iPhone 能读取原件。

相簿列表优先保留自建层级，PhotoKit 可读取的其他普通相簿也会列出。隐藏和最近删除的内容不在导出范围内。系统智能分类不参与普通相簿归属的判断，例如只出现在系统「视频」分类中的影片属于「未归入相簿」。仅存于 iCloud 的资源由 iPhone 按需下载，读取失败会记入报告。

## 同步文件夹

假设 Mac 上有以下目录，想在手机上得到「旅行」和「家人」两本相簿，直接多选这两个子目录，跳过最外层「待导入」。

```text
待导入/
├── 旅行/
│   ├── 海边.jpg
│   └── 精选/
│       └── 日落.jpg
└── 家人/
    └── 合照.png
```

1. 点「导入文件夹」，按住 **⌘** 多选。第一次试传可以只选刚才生成的 `PhotoBridge-Demo`。加入列表不会传图。
2. 勾选目标或用「全选」。全选只作用于当前筛选，切换筛选会保留其他勾选。查看底部总数，点「开始同步」，复核设备和清单后点「确认同步」。
3. Mac 检查每个目录的第一层。发现子目录时会暂停询问。**拒绝或取消**会终止整批，不创建相簿、不传图，已扫描的目录可能留下本地清单。**同意**后上例只导入 `海边.jpg` 和 `合照.png`，不会进入「精选」。没有直属图片时也可能创建空相簿。
4. Mac 对整批待传数据做空间预检。空间不足或无法确定时停止，先少选几个目录、移出部分待传文件或清理手机存储。手机默认不共享容量数字，仍会在本机检查。可在「连接设置」打开「在已配对的 Mac 上显示可用空间」。
5. 完成后从 Mac 每行的「…」查看报告和日志。iPhone 接收报告显示新增照片、相簿、大小和失败原因。首次导入两张样本应看到一本相簿、两张已核验。再次同步未变的样本应复用原件，新增为零。

### 同名相簿与重复图片

首次匹配只在能唯一确定同名普通可写相簿时追加。存在多个同名候选或目标只读时停止。已有任务会再次检查绑定的相簿和成员。只有目标相簿内的**文件名、原件字节数、SHA-256 和归属**全部匹配，才复用已有照片。同名但内容不同会先尝试按原名追加。

只在目标相簿内查重。若只删除了相簿，旧照片还在图库其他位置，重新导入可能产生独立副本。接收报告反映任务历史，不能用来统计整个图库的实时库存。

### 暂停、清除和重置

| 想做什么 | 操作与影响 |
| --- | --- |
| 断线后继续或补传新图 | USB 等待同一手机重连，无线短暂中断会重试。若已停止，选同一手机与同一路径再次开始，重新扫描并沿用原任务。切换通道前先「停止本轮」 |
| 换一批目录 | 在「全部文件夹」多选或全选，点「清除」。只移出列表，保留两端文件和任务。误操作可立即点「撤销清除」 |
| 手机上删过相簿或照片，提示「需重置」 | 核对手机现状后，勾选受影响的目录，点「重置任务…」→「确认重置」。仅归档 Mac 旧任务，下次确认同步才重新匹配，不清空手机 |
| 废止旧配对 | 在 iPhone 暂停接收，点「重置配对」，在中央提示框点红色「确认重置」。旧密钥失效，需重新配对。普通断线无需重置 |

## 常见问题

- **无线列表为空**　检查两端本地网络权限、Wi-Fi 和前台接收状态。在 Mac 重新查找或手动填入手机应用显示的 IPv4。访客网络、设备隔离和 VPN 可能阻止访问。能 ping 通也不代表应用正在接收。
- **显示上次已完成，手机上找不到相簿**　灰色状态来自历史回执。重新选择原目录发起核对，绿色「已完成」表示本次打开应用后核验通过。提交结果不明时先查报告，避免盲目重传。
- **数据存在哪里**　Mac 窗口的任务和配对资料位于 `~/Library/Application Support/PhotoBridge/Manual/`，下方命令的样本放在 `.local/`。不要公开密钥、任务目录、含路径的报告或私人图片。仅在可信局域网内使用。若手机已开启 iCloud 照片，系统仍可能同步入库后的照片。

## 命令行

沿用快速开始中的 `PB` 和 `T`。窗口用户可以直接运行 `python3 -B scripts/manual-status.py --proofs` 只读复核 Mac 已保存回执，或运行 `python3 -B scripts/live-status.py --seconds 180` 观察进度。以下为独立 CLI 示例，不用于接管窗口的任务。

### 导出 iPhone 相簿

手机开启「允许导出」后，用已配对设备的 `device` 和配对文件读取相簿列表。将需要导出的相簿 `id` 组成 JSON 数组，通过标准输入传给导出命令。`--out` 指定已存在的目标文件夹。重试时指定原目录即可复用已校验文件并继续传输。

```bash
"$PB" export-albums --device "$DEVICE" --key "$KEY"
printf '%s\n' '["所选相簿ID"]' | "$PB" export --device "$DEVICE" --key "$KEY" --out "$DESTINATION" --progress
```

### USB 真机联调

在测试手机上打开「配对」。从 `usb-devices` 输出复制目标的 `device` 值，按提示输入六位配对码。已配对可跳过 `pair`，保留原密钥。

```bash
"$PB" usb-devices
DEVICE="替换为目标设备标识"
KEY="$PWD/.local/iphone.key"
"$PB" pair --device "$DEVICE" --key "$KEY"
"$PB" probe --device "$DEVICE" --key "$KEY" --required 0
"$PB" scan --source "$T/PhotoBridge-Demo" --job "$T/job" --mode usb
"$PB" plan --job "$T/job" --paths
```

**下方发送命令会写入 iPhone 系统「照片」。** 确认目标和计划后选择 USB 或无线其中一种执行。

```bash
"$PB" usb --job "$T/job" --device "$DEVICE" --key "$KEY" --once
"$PB" status --job "$T/job" --json
```

### 无线 CLI

沿用上面的设备标识、密钥和真机任务。历史字段 `mode=usb` 表示真机任务，实际通道看 `transport`。第一条探测命令只检查连接，最后一条发送图片。

```bash
IP="替换为手机显示的局域网 IPv4"
"$PB" probe --device "$DEVICE" --key "$KEY" --wifi "$IP" --required 0
"$PB" wifi --job "$T/job" --device "$DEVICE" --key "$KEY" --wifi "$IP" --once
```

中断时复用原任务目录。补传新增文件时先停止发送，运行 `"$PB" refresh --job "$T/job"` 和 `"$PB" resume --job "$T/job"`，再运行对应通道的发送命令。用 `"$PB" report --job "$T/job" --paths` 查看明细。核对 `verified`、`failed` 和 `pending`，其中 `reused` 属于已核验项。

## 快速验证

```bash
scripts/test.sh             # Go 和 Swift 离线集成、失败隔离、续传
scripts/test-mac.sh         # Mac 窗口逻辑、多设备队列与导出入口
scripts/test-discovery.sh   # 限本机的 Bonjour 发现
scripts/build.sh simulator  # 模拟器编译
scripts/build.sh device     # 真机目标免签名编译，不能直接安装
scripts/simulator.sh --usb  # 新建独立模拟器，验证 PhotoKit 导入、导出与传输
```

测试使用新生成的样本。离线替身只计 `simulated`。0.9.1 在专用模拟器验证了 3 本相簿的 USB 导出流程，覆盖嵌套层级、空相簿、跨相簿归属和逐文件校验。0.8.1 在真机上通过 3 本相簿、3 张图片的无线导入测试，随后也复测了 USB。

[技术方案与复现步骤](docs/design.md) · [真机测试记录](docs/test-2026-12-30.md) · [开发约定](AGENTS.md)

## 许可证

项目采用 [Apache License 2.0](LICENSE)。
