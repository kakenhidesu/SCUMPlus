# SCUM+

SCUM+（SoundCloud Ultimate Mod），一个用于 iOS 版 SoundCloud 的tweaks。


## 安装与升级

1. 从 [GitHub Actions](#github-actions) 下载并解压 `SCUMPlus.dylib`，或[在本地构建](#本地构建)。
2. 在 TrollFools 中选择 SoundCloud，注入 `SCUMPlus.dylib`，重新启动 SoundCloud。打开应用内的「设置」，点击列表顶部的彩色 **SCUM+** 进入插件设置。

## 功能

1. 支持原生和自定义两种播放器样式。
2. 显示当前音频编码和码率。
3. 十段均衡器和参数均衡器，支持调节前级增益。
4. 屏蔽应用更新提示。
5. 拦截广告请求。
6. 隐藏 Go Lite 和部分订阅推广。

## 构建

### 本地构建

把 `THEOS` 改为实际安装路径，在项目根目录执行以下命令。

```bash
export THEOS="$HOME/theos"
export PATH="$(brew --prefix make)/libexec/gnubin:$PATH"
make clean
make FINALPACKAGE=1
```

构建成功后，tweaks位于 `.theos/obj/SCUMPlus.dylib`。

## 鸣谢

- schultzyyy271 开发的 [SCMusicPlusRevanced](https://github.com/schultzyyy271/SCMusicPlusRevanced) 是本项目的基础。
- Rov3r 开发了最初的 SCMusicPlus 插件。

## 许可证

 [WTFPL](LICENSE)

 ~~©~~ 2026 kakenhi
NO RIGHTS RESERVED.
