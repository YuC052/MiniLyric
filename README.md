# MiniLyric (iOS Apple Music 桌面悬浮歌词)

极简、免费、开源的 iOS 桌面歌词工具。通过监听系统 Apple Music 播放状态，从开源歌词库 LRCLIB 拉取时间轴歌词，并利用 iOS 画中画 (PiP) 实现全局悬浮双行歌词显示。

## 一、免 Mac 云端编译 IPA 步骤（GitHub Actions）

1. 登录 [GitHub](https://github.com)，点击右上角 `+` -> `New repository`，新建一个仓库（推荐设为 **Private 私有**）。
2. 将本压缩包**解压**，打开解压后的文件夹。
3. 在 GitHub 仓库页面点击 `uploading an existing file`，将文件夹内的所有内容（包括 `.github` 文件夹、`MiniLyric` 文件夹、`project.yml`、`README.md`）**全选拖入**网页，点击 `Commit changes`。
4. 上传完成后，点击仓库顶部的 **Actions** 标签页，等待 `Build Unsigned iOS IPA` 运行完成（约 2~4 分钟，出现绿色对勾）。
5. 点击进入该次运行记录，在页面最底部的 **Artifacts** 区域下载 `MiniLyric-unsigned-ipa`（解压后即可得到 `.ipa` 安装包）。

> **提示**：如果网页拖放时未上传 `.github` 文件夹导致 Actions 没自动触发，可以在 GitHub 网页点 `Add file` -> `Create new file`，文件名直接输入 `.github/workflows/build-ipa.yml`，把本地同名文件里的内容复制粘贴进去提交即可。

## 二、Windows 电脑安装到 iPhone（自签）

推荐使用 **Sideloadly**（最简单）或 **AltStore / SideStore**：

1. 在 Windows 电脑安装 [Sideloadly](https://sideloadly.io/)（如未装 iTunes / iCloud 非微软商店版，按官网提示安装）。
2. 用数据线连接 iPhone，在手机上点击“信任此电脑”。
3. 打开 Sideloadly，拖入下载好的 `MiniLyric-unsigned.ipa`，输入你的 Apple ID（用于个人签名，仅传给苹果验证），点击 **Start** 等待安装完成。
4. 安装后在 iPhone 上打开：**设置 -> 通用 -> VPN与设备管理**，点击你的 Apple ID 并选择**信任**。
5. 如果你的系统是 iOS 16 及以上，还需在 **设置 -> 隐私与安全性 -> 开发者模式** 中开启开发者模式（需重启手机一次）。

## 三、使用方式与注意事项

- **权限**：首次打开请允许访问“媒体与 Apple Music”。
- **开启悬浮**：先在 Apple Music 播放一首歌，再切到 MiniLyric 点击“开启桌面悬浮歌词”，随后返回桌面即可看到悬浮窗；可用双指捏合调整画中画窗口大小，或拖到屏幕边缘隐藏。
- **7 天续签限制**：使用免费个人 Apple ID 自签安装的 App 有效期为 **7 天**，到期后重新用 Sideloadly 签一次（或使用 SideStore 在手机端自动 Wi-Fi 续签）即可。
- **歌词库说明**：歌词来自免费的开源社区库 LRCLIB，英文/热门中文歌覆盖率较高，部分极冷门曲目可能暂无时间轴歌词。
- **系统限制**：iOS 同时只能运行一个画中画窗口；刷 B站/抖音 等开启其他视频画中画时，歌词悬浮窗会自动关闭。
