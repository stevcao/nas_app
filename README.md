# NAS 存储

连接局域网中的 `nas_store_server`，登录或凭邀请码注册，访问个人空间和别人共享的目录。支持 Android、iOS、macOS 和 Windows。[页面与连接设计](docs/design.md)

## 运行客户端

使用 Flutter 3.35.3、Dart 3.9.2。Android 构建使用 JDK 17，Apple 平台使用 Xcode 和 CocoaPods，Windows 使用 Visual Studio 的 C++ 桌面开发工作负载。

```sh
flutter pub get
flutter devices
flutter run -d macos
```

也可以把 `macos` 替换成 Android 设备 ID、iOS 模拟器 ID 或 `windows`。首次打开填写 NAS 地址。省略协议时使用 HTTPS，证书须由设备信任。联调可显式输入 `http://NAS_IP:8090`；Android 模拟器访问宿主机可用 `10.0.2.2`，Apple 设备需允许局域网访问。HTTPS 反向代理须转发 WebSocket Upgrade。

本机有多套 Xcode 时，可用 `DEVELOPER_DIR=/Applications/Xcode-26.5.app/Contents/Developer flutter run -d macos` 指定完整安装。Android 默认使用 Flutter 推荐的 NDK 27；Gradle 的 `nasNdkVersion` 属性可覆盖本地调试构建的版本。

进入目录后点图片或视频即可预览，点文件右侧的下载按钮加入传输队列。

## 上传与下载

在「设置 → 下载设置」选择默认目录和同时下载文件数（1–4，默认 2）。调高并行度后立即补位，调低时在途下载继续完成。下载会保留当前可见的 NAS 路径，例如「我的空间/照片/东京.jpg」；共享条目从「共享给我」下的可见目录开始。改变下载目录后，新任务使用新位置。

进入要写入的 NAS 目录，点右上角上传菜单，可多选本地文件，或添加自动上传目录。自动上传保留源目录下的相对路径，首次扫描现有文件，之后每 30 秒检查新增和修改的文件。App 回到前台或重新连上 NAS 时也会补扫。在「设置 → 备份设置」添加、编辑、停用或移除规则，也可立即扫描。在「传输」页处理 NAS 版本冲突。每个备份项可单独选择仅 Wi-Fi、Wi-Fi 或有线、任意可用网络；切换到不满足条件的网络时，自动备份在分块边界暂停，NAS 可达且网络满足条件时恢复。旧备份项沿用任意可用网络。

「设置 → 基础设置」提供跟随系统、浅色、深色外观，支持选择登录后的文件页或传输页。

上传使用本地快照和服务端确认的偏移；下载将同一 NAS 版本的分块写入本地暂存文件，完成后再放入目标目录。请为暂存文件预留磁盘空间。可暂停、继续或重试；退出后重新登录同一个 NAS 账号可恢复队列。上传会话过期后重新建立。Android 使用系统文档提供方，iOS/macOS 保存授权目录的安全书签；卸载 App 或撤销系统授权会影响目录访问。

## 媒体预览

- 图片支持 JPEG、PNG、GIF、WebP、BMP。左右滑动或按方向键切换同目录图片，双指缩放或双击放大。超过 40 MB 的原图可使用下载打开。
- 视频支持 MP4、MOV、MKV、WebM、AVI 等容器，具体解码能力取决于视频编码和平台。视频按需从 NAS 读取，可拖动进度；原文件无法播放时会尝试 NAS 已生成的 MP4 预览。手机全屏时切换横屏，桌面可按 F 切换全屏、Esc 退出、空格暂停、左右方向键快退或快进。

## 配置存储服务

使用同一工作区中带本次 MVP 路由的 [nas_store_server](https://github.com/stevcao/nas_store_server)。按服务端 README 初始化 PostgreSQL 和管理员。生成一次性邀请码：

```sh
uv run python -m store invite --admin admin --hours 24
```

当前台 WebSocket 掉线时客户端自动重试；切回 App 会主动恢复连接，并刷新当前目录。运行 `flutter analyze` 和 `flutter test` 验证客户端。GitHub Actions 配置了四端构建，其中 iOS 产物用于模拟器。

## 微信绑定

在微信开放平台准备已审核且开通微信登录的网站应用。将 NAS 的可信 HTTPS 域名设为对应授权回调域；服务端配置 `NAS_STORE_ORIGIN` 为该域名完整来源，设置 `NAS_WECHAT_APP_ID` 和 `NAS_WECHAT_APP_SECRET`。NAS 主机须能访问 `api.weixin.qq.com`。

在 App 的「账号」页点击「绑定微信」，用微信扫描浏览器中的授权码。扫码页若与微信运行在同一手机上，可用另一台微信设备完成扫码。浏览器显示结果后返回 App，可手动刷新状态。微信绑定用于关联现有账号；登录仍使用本地账号密码。
