<p align="center"><img src="assets/brand/app-icon.png" width="128" alt="爪爪图标"></p>
<h1 align="center">爪爪 · ZhuaZhua</h1>

**[下载 0.8.0 预览版](https://github.com/qiuyiwu1989-star/zhuazhua/releases/download/v0.8.0/ZhuaZhua-0.8.0-macOS.zip)** · [截图与贴图](docs/screenshot-studio.md) · [跨设备个人库](docs/sync09.md) · [收藏和回看](docs/research-library.md) · [Codex 划线和授权](docs/codex-highlights.md)

当前主分支为 **0.10.0 (25) 源码**。上方下载链接是此前发布的 0.8.0 预览版。要使用新版截图、标注、贴图和跨设备资料库，请按下方说明从源码构建。个人库需要获授权的网站账号，本机功能无需登录。

在 Codex 选中文字，右键复制，点「划线」或「批注」。点菜单栏爪印 →「我的划线」回看。需要整理时，点右上角「…」→「整理资料」。

原生 macOS 截图收集与本地 OCR 检索工具。Swift、SwiftUI、AppKit 和 Apple Vision，无第三方 Swift 包依赖。

## 截图与贴图

点菜单栏爪印，打开「截图与贴图」。区域截图沿用已设置的组合键，全新安装默认 ⌃⌥S。按空格切换窗口，Esc 取消。普通截图自动复制并归档，临时截图只复制到本机剪贴板，私密截图只在本机另存一份。Mac 自带的截图快捷键保留。

需要打码时，先用「截图并标注」，完成后资料库只收到合成图。本机保留图层和底图。已归档的图片可以右键标注副本或贴到桌面。每台 Mac 的私密截图和编辑图层独立保留。

## 已实现

- 屏幕顶部截图收纳栏，点击或下拉打开整理抽屉。
- 顶部「＋ 添加素材」支持图片文件和图片数据拖入。点击可粘贴剪贴板图片或选择文件。浏览器若仅提供 URL，请先使用“复制图片”。
- 本地保存独立图片副本，后台识别简体中文、繁体中文和英文。
- 搜索图片文字、文件名、备注与标签；显示命中文字片段。
- 顶部图片单击复制、双击或右上角放大镜打开苹果原生 Quick Look；左右键翻图，空格/Esc 关闭。
- 大图连续预览、备注编辑、批量标签、标签去重与一次撤销。
- 自定义截图、收纳栏、搜索及设置快捷键。

## 开发运行

需要 macOS 14+、Swift 工具链与 Command Line Tools。

```sh
swift test --skip VaultLiveTests  # 完整 Xcode 环境
bash scripts/check-library.sh  # 只有命令行工具时的隔离测试
SIGN_IDENTITY=- bash scripts/build-app.sh debug
open build/ZhuaZhua.app
```

需要 macOS 14 或更新版本，支持 Apple 芯片与 Intel。解压后将 ZhuaZhua.app 拖入「应用程序」，再打开。预览版为临时签名，未获 Apple 公证。若系统拦截，请先核对来源及随包的 SHA-256。跨设备同步要在每台 Mac 登录同一账号并开启。每台 Mac 需单独授权直接划线和截图。

[更新记录](CHANGELOG.md) · [版本发布规范](docs/RELEASING.md)

## 数据与联网

图片和 OCR 在本机处理。全新安装默认不上传，升级沿用原同步开关。历史兼容目录为 `~/Library/Application Support/QiuyiwuCapture/`，截图收件目录为 `~/Library/Application Support/Tendedero/Screenshots/`。保留现有 Bundle ID `com.qiuyiwu.capture`，以延续用户设置。

「同步与存储」里可登录 qiuyiwu.com 并验证个人库权限。原网站工作区的自动保存开关独立生效。普通图片遵循已有开关和工作区选择。不要把任何凭据提交到仓库。

[同步范围与换机说明](docs/sync09.md)

## 边界与后续

OCR 可能有错字。跨实体设备冲突、不同缩放比例的物理多屏和大图库性能仍需更多验证。

## 来源与许可

本项目基于 [Alejandro Buján 的 Tendedero](https://github.com/alejandrobujan/tendedero)，上游源码快照见 `SOURCE-SNAPSHOT.json`。保留上游 MIT 版权与许可；本项目与上游作者不存在背书关系。

爪爪采用独立名称与新图标，不分发上游受保留的图标作品。新增代码及 `assets/brand/` 中的爪爪图形同样以 MIT 许可提供。内部 Swift target 名称暂保留 Tendedero 以兼容现有测试和构建。

### 时间与顶部排列

顶部保留图片原始比例、顶边对齐，采用连续排列，添加入口收进下方工具栏，保留横向滚动，展示当前屏幕容纳的最近图片；完整记录从“搜索与整理”查看。抽屉支持按本机日历日期筛选收集或整理记录。收集时间沿用首次入库时间；整理时间从本版本开始，在实际修改备注或标签时追加，OCR 不算人工整理，历史缺失时间不推断。

顶部历史滑动：启用最近 100 张收纳，按收集时间排列；触控板横向滑动、鼠标滚轮或“更早 / 更新”按钮查看。下方导入入口固定，超过收纳上限的完整记录仍可在整理抽屉搜索。

### 知行档案收件箱

已连接设备可在“同步与存储”中开启自动同步，或在图片整理面板勾选图片后点“同步到知行档案”。原图存入私有 COS，OCR、备注、标签和采集时间进入知行档案；有有效回执的图片显示“已同步到知行档案”。本地原件保留，失败可重试；字节完全相同的图片不会重复入库。

个人库只向获授权的网站账号开放。设备凭据仍兼容旧版收件箱。COS 密钥只放在服务端。当前支持 PNG/JPEG/GIF/WebP/TIFF 图片，单张上限 64 MB。

`swift test` 默认不访问线上资料库。`ZHUA_LIVE_SYNC=1 swift test --filter VaultLiveTests` 是显式生产联调，会将当前用户本地采集库同步到已配置的收件箱，只能在确认目标和范围后使用，运行时应退出桌面应用以免并发写本地账本。
