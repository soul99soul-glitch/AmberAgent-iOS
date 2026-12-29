# TinyASR for macOS arm64

独立的终端工具，支持 macOS 15 及以上。Amber 只启动外部进程，不链接识别库，也不打包模型。

## 离线构建

在仓库根目录运行。需要本机 Swift 6、macOS SDK、Rust 1.97.1 和 aarch64-apple-darwin 工具链。准备 [dkaraush/tinyasr 源码](https://github.com/dkaraush/tinyasr/tree/8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0) 的 `src/`、`include/`、`Cargo.toml`、`README.md` 和两份许可文件。无需模型或上游 Git 元数据。

```sh
TINYASR_SOURCE=/tmp/tinyasr-poc/tinyasr CARGO_HOME=/tmp/tinyasr-poc/cargo-home tools/tinyasr/build.sh test
macApp/build/tinyasr/tinyasr status
```

可直接运行产物。需要让 Amber 和终端共用时，用户可单独安装到 `~/.local/bin/tinyasr`，确保终端 PATH 包含该目录。Amber 也检查 `/opt/homebrew/bin` 和 `/usr/local/bin`。Agent Shell 在命令专属目录提供同一可执行文件的链接。

## 语言包与转写

```sh
tinyasr models
tinyasr download zh
tinyasr download en
tinyasr --lang auto --format timestamp podcast.m4a
tinyasr --lang zh --format json interview.mp4
tinyasr --lang en --no-para lecture.wav
```

只有 `download` 联网，来源为 [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR/tree/fd84d0d9d53869464859e521b7e783ddae89f056/models)。中文和英语共享 VAD、TinyLID 和 TinyPar。下载后检查压缩包与解压文件的 SHA-256，再逐文件原子安装。默认目录为 `~/Library/Application Support/Amber/TinyASR`，独立 CLI 可用 `TINYASR_MODEL_DIR` 指向已解压模型目录。`status` 输出已校验的可用语种 JSON。识别、查询、打开设置都不下载模型。

输入为 AVFoundation 可解码的本地音视频文件。每 300 秒建立一个识别器，每秒推送一块 16 kHz 单声道 PCM。`auto` 按片在已装语种中选一种，不在一句话内切换。可用 `--no-para` 关闭分段。默认输出纯文本，`timestamp` 生成 `[MM:SS]` 行，`json` 输出含 start、end（秒）、text、language 的数组。分片边界可能影响断句。按 Control-C 取消。

Mac 的 `watch_video` 保留字幕、云端转写、离线转写的顺序。云端已配置但请求失败时保留原有错误处理。公开链接仍走 yt-dlp，仍受原音轨大小和任务时限约束。独立 CLI 不走这条下载路径。

## 许可

本目录的 CLI 适用 GPL-3.0-or-later。上游 TinyASR 代码与模型的许可见 [LICENSE](LICENSE) 与上游附加许可 [LICENSE-EXCEPTION.md](LICENSE-EXCEPTION.md)。上游标注 [Silero VAD](https://github.com/snakers4/silero-vad) 为 MIT。分发 CLI 时保留许可与声明，并提供对应版本的完整源码和构建方式。此处不分发上游二进制或模型。
