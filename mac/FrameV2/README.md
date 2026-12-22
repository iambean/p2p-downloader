# Mora 内置 Frame 片库

Mora 0.6.0 起，主应用直接加载 Frame V2。日常修改在 Mora 和 Frame 两个仓库的 `main` 上完成。标准构建生成 `mac/dist/Mora.app`，应用标识为 `com.xinfan.p2p-downloads`。原生播放器、Fetch、经典视图、云盘和设置共享同一窗口。经典视图经 V2 兼容接口读取片库。

## 主线构建

需要 Apple Silicon、Xcode、Homebrew Python 3.10 及以上、FFmpeg、aria2、yt-dlp，以及 Frame 源码和 ChaosPlayer 的 libVLC 构建依赖。默认查找与 `video-downloader` 同级的 `frame` 目录和 `~/code/chaos-player`。可通过 `MORA_FRAME_ROOT`、`MORA_CHAOS_ROOT` 或 `CHAOS_DERIVED_DATA` 指定位置。预编译的 `MORA_PLAYBACK_BUNDLE` 需标明 `MoraFrameProtocol=2`。缺少配套组件时构建会停止，避免交付缺少片库的安装包。

在 Mora 仓库根目录执行

~~~sh
zsh mac/scripts/build.sh
codesign --verify --deep --strict mac/dist/Mora.app
~~~

`build-integrated.sh` 兼容旧命令，调用同一构建。主程序只在标准安装位置使用正式队列和片库。构建不会安装应用或迁移现有资料。模型权重不随应用分发。可选离线模型统一保存在 `~/.local/share/mora/models`。客户端从本机读取模型，AI 服务和输入级别由用户选择。

## 安装和资料

安装命令是 `zsh mac/scripts/install.sh`。实际切换前核对现有任务、盘上迁移和未同步修改，保留可恢复的旧应用与资料。安装程序在旧服务停止后读取旧资料的只读副本，核对并创建新的主线片库。原版快照、封面、迁移清单都保存在 `~/Library/Application Support/Mora/Frame-v2`。重复安装保留已有 V2 资料。缺少凭据的部分迁移会中止安装并保留旧应用。

原位置仅用于核对。在「片源管理」中明确选择目录后才可扫描或接入档案。下载器只登记完成的文件。新扫描支持 MP4、M4V、MOV、MKV、WebM、AVI 和 TS。历史 FLV、RM、RMVB 和 MP3 仅按已登记位置和内容身份恢复。已授权硬盘使用 `.frame-meta/v2`。首次导入、下载完成、授权目录扫描时，新登记的位置需要完整 SHA-256、字节数和来源身份一致，且无整理和个人选择冲突，才会自动关联到唯一匹配的条目。仅有同名、同编号或相同封面不会触发自动关联。拔盘保留资料，接回时按卷身份核对。

切换到 0.5.3 只读快照后能够浏览旧资料，返回 V2 会继续使用当前档案和整理记录。切换前请结束播放、传输、扫描与整理。换机时通过已接入的随盘档案和参与同步的精简清单重建，播放进度留在原本机。

## 重复检查

Frame 侧栏的「重复检查」按已登记资料比对全部位置，包括离线位置。无需为了检查而重读视频。来源缺失的同文件留给用户确认。文件内容不同的可能版本单独列出。选择「保持独立」后可恢复提示，关联后可从「已关联」中撤销所选位置。操作保留各位置的原始资料、译名与旧标识，拆分时沿用当前收藏与分类。

## 作品编号和译名

从 0.6.2 起，在 Frame 侧栏选择「重复检查 → 译名检查」可检索原文、译名及片库序号。相同资料跨盘登记只统计一次。「已修正」也可包含只修正了部分内容、仍有其他疑问的记录。

整理请求从文字字段中移除作品编号。返回时由片库恢复原始编号，拦截凭空生成的编号或不一致的编号。作品比对优先读取原始来源。历史记录保留导入凭据，当前译名与原文可分别核对。

多版本条目分别保存版本标识、位置和播放进度。版本选择器标记优先版本，也允许手动选择。撤销关联保留原来的文件位置和版本标识。

## 清晰度筛选

点击 1080p 等档位可选中整档，点击箭头或按方向键向右可展开画幅。上下键移动选项，向左收起，Esc 关闭。数量按当前搜索、标签、来源和播放状态下的作品计数。同一作品有多个位置时，每个档位仅计一次。详情保留所选版本的实际宽高和画面比例。

横屏按 8K、4K、1440p、1080p、720p 分档。标准尺寸允许宽高各偏差 8 像素，宽银幕按对应编码宽度和 2.0 到 2.8 的宽高比判断。短边低于 720 像素归入「其他」，竖屏单列。未匹配的高清尺寸按实际宽高列出。仅修改展示和筛选，无需重扫文件。

## 测试

~~~sh
swift test --package-path mac --arch arm64
python3 -B -m unittest discover -s tests
zsh mac/Tests/FrameV2/build.zsh
/opt/homebrew/bin/python3 -IBS mac/Tests/FrameV2/run.py
/opt/homebrew/bin/python3 -IBS mac/Tests/FrameV2/catalog_checks.py
~~~

`PLAYERQA` 只用于 `mac/.build/FrameTests` 下的隐藏测试程序。窗口测试只使用临时档案、本地模拟服务和样片。传入 `TEST_ROOT` 时须为全新的 `/private/tmp/frame-studio-test-*` 目录。可在测试目录添加 `checks/metadata-only` 标记，对已有的 1223 条数据基线进行历史回归。首次导入时加 `--link-verified` 并同时使用 `checks/metadata-only` 和 `checks/checks-linked` 可回归关联、拆分、保留独立和重建索引。`checks/native-sources` 用于临时卷事件回归。

`mac/Tests/FrameV2/check_release.py` 与 `check-install.zsh` 接收位于 `/private/tmp` 下的应用副本和已封存的旧资料副本。前者检查应用内的真实运行时、回退和只读播放器。后者只调用安装前的资料准备函数，不替换系统应用。
