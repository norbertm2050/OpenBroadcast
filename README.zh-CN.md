# OpenBroadcast 视线校正

[English](README.md)

OpenBroadcast 是面向 Apple 芯片 Mac 的菜单栏应用，可在本机实时校正视频会议中的视线。0.4.7 内置四个 Core ML 模型和校准文件，无需另下权重、安装 Python 或注册账号。

## 下载和安装

- **系统要求：** Apple 芯片，macOS 14 或更新版本。
- [下载 macOS 应用](https://github.com/norbertm2050/OpenBroadcast/releases/download/v0.4.7/OpenBroadcast-macOS-arm64.zip)，或[查看 0.4.7 发行说明和校验值](https://github.com/norbertm2050/OpenBroadcast/releases/tag/v0.4.7)。请下载应用压缩包，不要下载 GitHub 自动生成的源码包。
- 解压后将 **Eye Contact.app** 拖到「应用程序」，按系统提示允许摄像头访问。当前应用使用临时签名，未获 Apple 公证。若首次启动被拦，请查看 [Apple 官方说明](https://support.apple.com/zh-cn/102445)，由用户决定是否允许打开已核验的应用。
- 在 Eye Contact 和会议软件中选择同一个已启用的虚拟摄像头。本版支持 **OBS 虚拟摄像头**或 **GhaustCam**。使用 OBS 时，只要首次启用扩展，再停止 OBS 自己的虚拟摄像头输出并退出 OBS。之后无需让 OBS 在后台运行，但要保留 OBS 应用。

[安装、首次授权与验收手册](INSTALL-MAC.md)

**直接发给你电脑上的助手：**「请按 [安装手册](https://github.com/norbertm2050/OpenBroadcast/blob/main/INSTALL-MAC.md) 部署并验收。先校验指定版本，优先复用已有虚拟摄像头。要替换应用、增加依赖或打开摄像头时先征求同意。分开报告本地读回和会议预览是否通过。」

## 0.4.7 的主要改动

- 待处理始终只留最新一帧，推理前和输出前分别检查画面是否过期。采集以摄像头时戳维持节拍。
- 两只眼独立判断可见性，连续追踪可靠后逐渐恢复校正，不沿用旧帧的眼区位置。
- 支持无级居中裁切、480p／720p／1080p 采集档位和本地虚拟摄像头读回。所请求的输入档位不等于输出分辨率。

## 从源码构建

需要 Apple 芯片 Mac 和 Xcode 命令行工具。

```sh
EYECONTACT_INCLUDE_MODELS=0 sh macapp/build.sh dist-local
"dist-local/Eye Contact.app/Contents/MacOS/EyeContact" --menu-smoke-test
```

源码仓库不包含模型文件。想使用内置模型，直接下载上面的发行包。若要将获准使用的本地模型打入自行构建的应用，设置 `EYECONTACT_INCLUDE_MODELS=1`，并将 `EYECONTACT_MODELS_DIR` 指向包含这五项的目录：`encoder.mlpackage`、`decoder.mlpackage`、`frontend/face-detector.mlpackage`、`frontend/landmarks-126.mlpackage` 和 `frontend/nvidia-geometry.json`。自带虚拟摄像头的源码在仓库中，当前发行包未启用该扩展。

[项目许可](LICENSE)。项目源码许可不授予第三方模型资产的使用权。
