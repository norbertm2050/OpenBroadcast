# Eye Contact 0.4.7：Apple Silicon Mac 安装、启用与验收

适用于 **Apple 芯片、macOS 14 或以上**。0.4.7 的 ZIP 已内置四个 Core ML 模型和校准文件，不需要另下权重、安装 Python 或编译源码。此预览版未获 Apple 公证，不自带已签名的虚拟摄像头。会议输出可使用已启用的 **OBS Virtual Camera** 或 **GhaustCam**；已有能用的扩展就跳过 OBS 安装。OBS 方案免费，配置完不用运行 OBS，但要保留 OBS.app。

## 给其他电脑上的 Agent

把这个文件链接和这句一起发给 Agent：

> 请按这个文件的顺序，在这台 Mac 上安装并验证 Eye Contact 0.4.7。先做检查并报告计划；可以自动完成已授权的下载、校验、解压和检查。系统弹窗、替换现有应用、安装 OBS、使用摄像头和启动会议预览，都在相应阶段停下来让我确认。不要录像、截图、共享画面或加入会议。

每次开始或恢复都先判断哪一步已完成，别重复安装。保留原设置；不要关闭正在通话或录制的应用。没有交互桌面或用户不在场时，只完成获准的非交互步骤，并报告停在哪一步。不要使用 `sudo`、关闭 Gatekeeper/SIP、删除隔离属性或绕过设备管理。不要运行博客或下载站提供的安装脚本。

## 1. 检查这台 Mac 和已有安装

- 「苹果菜单 → 关于本机」应显示 Apple 芯片及 macOS 14 或更高版本。Intel Mac 不支持这一包。不要只依据翻译进程下的 `uname -m` 判断硬件。
- 看「应用程序」是否已有 **Eye Contact.app**、**OBS.app** 或 **GhaustCam.app**；在 Eye Contact 的「设备设置 → 虚拟摄像头」查看是否有已启用的输出。已有能用的输出时不装新依赖。
- 已经安装同版本且使用正常：不覆盖，直接到第 4 步。遇到旧版或新版：报告版本并请用户决定，不自动覆盖或降级。需要更换时让用户先退出 Eye Contact，用 Finder 保留旧 app 的可恢复备份，不清空偏好设置。

## 2. 下载并安装 Eye Contact

1. 打开 [OpenBroadcast 0.4.7 发布页](https://github.com/norbertm2050/OpenBroadcast/releases/tag/v0.4.7)。下载 Assets 下的 **OpenBroadcast-macOS-arm64.zip** 和 **SHA256SUMS.txt**。不要下载 GitHub 自动生成的 Source code ZIP，不要拿没有模型的 0.4.1 代替。如果资产只在草稿里而当前用户无访问权，报告并停止。
2. 使用下列命令在临时目录校验和解压。任何一步失败都停止，不打开该包。代码签名完整性核验不等于 Apple 公证。若按图形界面操作，先让 Agent 或管理员帮忙核验下载，再用「归档实用工具」解压。

   ```sh
   set -eu
   work="$(mktemp -d "${TMPDIR:-/tmp}/openbroadcast-047.XXXXXXXX")"
   cd "$work"
   base='https://github.com/norbertm2050/OpenBroadcast/releases/download/v0.4.7'
   curl -fLsS --proto '=https' --proto-redir '=https' -O "$base/OpenBroadcast-macOS-arm64.zip"
   curl -fLsS --proto '=https' --proto-redir '=https' -O "$base/SHA256SUMS.txt"
   shasum -a 256 -c SHA256SUMS.txt
   printf '%s\n' '51099907b6cad7011ca7b47062e56e85ef1dd8d5a23990e810661795368a3711  OpenBroadcast-macOS-arm64.zip' | shasum -a 256 -c -
   ditto -x -k OpenBroadcast-macOS-arm64.zip extracted
   app="$work/extracted/Eye Contact.app"
   codesign --verify --deep --strict "$app"
   test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = '0.4.7'
   for model in encoder decoder face-detector landmarks-126; do
     test -s "$app/Contents/Resources/$model.mlpackage/Manifest.json"
   done
   test -s "$app/Contents/Resources/nvidia-geometry.json"
   printf 'Validated app: %s\n' "$app"
   ```

3. 经授权后，把验证过的 **Eye Contact.app** 拖到「应用程序」，再从该处打开。对未公证提示，只让用户本人决定是否按 [Apple 的「仍要打开」说明](https://support.apple.com/zh-cn/102445) 为这个已核验版本授权。出现“会损坏电脑”、文件已损坏、签名/哈希不符、或管理员策略禁止时停止，不尝试强开。
4. 菜单栏应出现眼睛图标，点开能看到 0.4.7。不要选「添加本地模型…」来覆盖内置权重。

## 3. 仅在没有可用虚拟摄像头时，启用官方 OBS 扩展

1. 先请用户确认确实要增加免费依赖，再从 [OBS 官网](https://obsproject.com/download) 选 **macOS → Apple Silicon / arm64**。使用官网指向的正式 DMG，不从不明网站下载。挂载后将原样的 **OBS.app** 拖入「应用程序」；不拆分、不重签扩展。如果已有可用 OBS，不自动替换。如果用命令验证，安装前可以对 DMG 使用 `hdiutil verify`，对挂载的 OBS.app 使用 `codesign --verify --deep --strict` 和 `spctl --assess --type execute --verbose` 检查完整性和系统信任；验证失败则停止。
2. 打开 OBS。只用于注册虚拟摄像头，不需要配置直播、添加实体摄像头源，或授予 OBS 屏幕录制、麦克风权限。出现「系统扩展被阻止」时让用户点「打开系统设置」。
3. 请用户按系统版本启用 **OBS**：
   - **macOS 14**：「系统设置 → 隐私与安全性」，在安全性区域允许 OBS 加载系统软件。
   - **macOS 15 或更新版本**：先按 [OBS 官方指引](https://obsproject.com/kb/virtual-camera-troubleshooting) 找「系统设置 → 通用 → 登录项与扩展 → 摄像头扩展」，启用 OBS。有些版本的面板位置或名称会变；找不到时以系统提示跳转到的位置为准，不用关闭安全功能。
4. 按 OBS 提示退出后重开它。在「控制」区点「启动虚拟摄像头」，确认没有“未安装”或权限错误，再点「停止虚拟摄像头」，用 **⌘Q** 退出 OBS。不要让 OBS 和 Eye Contact 同时向同一个虚拟摄像头送画面。
5. 如果提示已启用却还没有摄像头，可先重开 OBS、Eye Contact 和会议软件，再按官方指南检查。不能用时记录具体报错；不要自行重启整台 Mac、移除扩展或改系统设置。

## 4. 启动、读回和真人检查

1. 在 Eye Contact 的「设备设置 → 虚拟摄像头」选 **OBS Virtual Camera**（或现有的 GhaustCam）。用「启动原画面」先确认基本输出。需要打开实体摄像头时先取得用户同意，让用户亲自批准 Eye Contact 的摄像头权限。
2. 输出正在运行时，点「设备设置 → 测试虚拟摄像头」。记下约 5 秒的读回帧数、分辨率和帧率。OBS 预期输出 **1280×720**；设备输入和设置档位可能不同。**有帧读回只证明本地输出通，不能当作校正有效或会议远端延迟的证据。**
3. 停止读回后，在用户面前、没有加入通话的情况下打开会议应用的本地设置预览，选择同名虚拟摄像头；让用户确认画面随动作更新。打开「视线校正」，由用户查看正脸、侧脸、歪头和遮挡时的表现。无人时只能记“真人校正未测”，不能报通过。
4. 不保存画面、不截图、不发起会议。在得到许可的前提下，结束后用「设备设置 → 停止摄像头」释放设备；若用户还在使用，则保持原状。

Agent 最后只报告：**安装版本 / SHA-256 / 是否复用或新增虚拟摄像头 / 本地读回结果 / 会议预览及真人校正是否实际确认 / 仍待用户处理的权限**。没有测到的项目留空或标“未测”，别用菜单正常替代出帧正常。
