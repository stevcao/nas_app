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

进入目录后点图片或视频即可预览，点文件右侧的下载按钮保存或导出：macOS 和 Windows 打开保存对话框，Android 和 iOS 打开系统分享面板。会话在进程内保存；NAS 地址会保留。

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
