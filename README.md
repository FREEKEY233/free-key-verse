# FreeKey Verse

FreeKey Verse 是一款运行在 macOS 菜单栏的 Touch Bar 歌词工具。它能在切到其他窗口时显示当前歌词，暂停时保留所在行和已点亮的位置。

- **普通模式**显示整行歌词，过长时随播放进度滚动。
- **KTV 跟唱模式**按时间点从左到右高亮。网易云歌词有逐词数据时按词跟唱，有逐句数据时按两行之间的进度渐亮。
- **Apple Music**通过 macOS 自动化权限读取播放状态和曲目信息。支持曲目里带时间戳的歌词，也可选择使用第三方 LRCLIB 匹配。启用匹配后会发送曲名、艺人、专辑名和曲目时长。
- 菜单栏可配置 Touch Bar 中轴、网易云前台显示和登录时启动。

## 构建

需要装有 Touch Bar 的 Mac，以及 Xcode Command Line Tools。构建使用系统自带的 Swift、AppKit、CoreAudio 和 ScriptingBridge。

```sh
./build.sh
open "build/FreeKey Verse.app"
```

默认产物为本机临时签名。要保留同一签名身份，可把本机签名证书的 SHA-1 指纹传给 `VERSE_SIGN_IDENTITY`。脚本也接受一个自定义的输出应用路径。

网易云适配读取播放器本机的播放缓存。它依赖可选的本机适配配置 `NetEaseLocal.h`，该文件留在配置了网易云适配的机器上。标准源码构建可运行 Apple Music 集成和歌词演示。若没有本机图标资源，控制栏会使用系统图标。Touch Bar 的后台整栏和系统栏切换依赖特定 macOS 实现，位置按 1004 点宽的硬件布局设置，其他机型或系统版本的表现可能不同。

## 使用

启动后，点屏幕顶部的 **F** 图标。首次接入 Apple Music 时先打开系统「音乐」App，再从 FreeKey Verse 菜单勾选「接入 Apple Music」。网易云的播放控制使用系统「辅助功能」授权。

## 验证

```sh
"build/FreeKey Verse.app/Contents/MacOS/TouchBarLyrics" --check
"build/FreeKey Verse.app/Contents/MacOS/TouchBarLyrics" --demo --karaoke-demo
```
