# 本地听写

<img src="Resources/AppIcon.png" width="128" alt="本地听写图标">

在 Mac 上任何地方按 **⌃⌥Space**（Control + Option + 空格）开始说话，说的话会直接打进当前光标所在的 App：Obsidian、微信、备忘录、浏览器都行。

- **免费、离线**：语音识别和文字整理全部在你自己的 Mac 上运行，声音和文字都不会上传。
- **说完一次性输入**：按 Enter 结束，整段话一次识别、一次输入，标点和断句比一句一句识别准得多。光标不在输入框里就放进剪贴板。
- **识别引擎可选**：阿里 SenseVoice（默认，最快）、小红书 FireRed（更准）、OpenAI Whisper，菜单里随时换。
- **词表**：菜单里「添加词」，人名、术语按拼音自动纠正成你的写法。
- **自动整理**：去掉“嗯”“那个那个”这类口头禅；本机小模型改同音错字，而且只改读音相同的字，不会乱改句子。

## 用法

| 操作 | 效果 |
| --- | --- |
| 按一下 ⌃⌥Space | 开始听写，屏幕下方出现一块毛玻璃：麦克风和一条声波线，说话时起伏，安静时是一条横线 |
| 说完按 **Enter**，或再按一下 ⌃⌥Space | 停止，整段文字一次性输入到光标所在的输入框 |
| 按 Esc | 取消，这次说的都不要 |
| 按住 ⌃⌥Space 说话 | 松开就停止并输入（对讲机模式） |
| 点菜单栏的图标（麦克风 + 两行字） | 选识别引擎、纠错模型、麦克风，添加词，复制上次听写的文字，下载/卸载模型，退出 |

- 光标不在输入框里（比如在桌面、在看网页）时，文字会放进剪贴板，按 ⌘V 粘贴。
- 听写期间 Enter 和 Esc 归本地听写用，不会把聊天消息发出去；结束后马上还给其他 App。
- **麦克风**：默认跟随系统的输入设备；插着好几个麦克风（比如外接无线麦）时，在菜单「麦克风」里指定用哪个。
- 没有退出快捷键，免得误按 ⌘Q 关掉；要退出，点菜单栏图标 →「退出本地听写」。
- 说话时不显示识别出的字；长一点的话，停顿时会在后台先识别前面的部分，停止后很快就能输入。

## 模型怎么选

在 M4 MacBook（16 GB）上，用一段 5 分钟的中文口播实测：

| 引擎 | 错字率 | 每说 15 秒要等 | 运行内存 | 下载大小 |
| --- | --- | --- | --- | --- |
| **阿里 SenseVoice（默认）** | 7.9% | 0.2 秒 | 0.85 GB | 0.24 GB |
| 小红书 FireRed 快速版 | 8.0% | 1.8 秒 | 1.45 GB | 0.78 GB |
| 小红书 FireRed 精准版 | **6.3%** | 4.5 秒 | 2.1 GB | 1.2 GB |
| OpenAI Whisper | 13.3% | 1.7 秒 | 1.85 GB | 1.6 GB |

- 错字率 = 和人工校对稿相比，错、漏、多的字占多少。
- 默认用 **SenseVoice**：又快又省，日常够用。
- 想更准就在菜单「识别引擎」里选 **小红书 FireRed 精准版**：错字少两成，但每段要多等几秒；它内存大，选它时纠错模型会暂停（两个加起来超过 3 GB）。

### 识别完之后的整理

每段话识别完，会依次经过：

1. **去口头禅**：去掉“嗯、呃、那个那个、就是说就是说”这类口头禅和重复。用规则做，不用模型。
2. **词表**：把你常用的专有名词按**拼音**纠正。比如词表里写了「唯心主义」，识别成「威信主义」时会自动换掉（读音相同或相近就换，z/zh、in/ing 这类分不清的也算）。
3. **AI 纠错同音错字**（见下，菜单「纠错模型」里选用哪个）。

### AI 纠错同音错字

用一个本机小模型检查每一句话。为了防止它“自作主张”改写句子，App 只接受这样的修改：**改后的字和原来的字读音相同或相近**（语音识别的错字几乎都是这一类）。加字、删字、换成读音不同的字，一律退回原文。

用 19 句识别错句实测（加上“只改同音字”这道检查之后）：

| 纠错模型 | 改对的例子 | 每句多等 | 运行内存 | 下载大小 |
| --- | --- | --- | --- | --- |
| **中文纠错 1.5B（推荐）** | 咽雀 → 燕雀 | 0.25 秒 | 1.16 GB | 0.99 GB |
| Qwen3.5 2B（备选） | 填包 → 填报 | 0.35 秒 | 1.49 GB | 1.28 GB |

老实说，纠错模型能救回来的同音字不多（19 句里各救回 1 处），真正管用的是**词表**。它的好处是不会乱改。
没加这道检查时，模型会把「显花」改成「烟花」、「研保」改成「保养」，意思全变了。

另外试过但没用上的：4B 纠错模型（内存 2.6 GB，超出 3 GB 上限，改得也不准）、MacBERT 纠错、pycorrector。

- 默认 SenseVoice + 纠错 1.5B，加起来约 2 GB。
- FireRed 精准版（约 2.1 GB）再加纠错模型会超过 3 GB，所以选它时纠错自动暂停。

总内存上限是 3 GB（在 `Sources/Config.swift` 的 `memoryBudgetMB` 里改）：加起来超过 3 GB 的组合，菜单里会变灰。

## 安装

需要 macOS 14 或更新，Apple 芯片和 Intel 都行。**不用注册任何账号**，程序和模型都是免费下载。

### 方式一：Homebrew（推荐）

**在国内**（从 Gitee 下载，快）：

```bash
brew tap hideinsky/tap https://gitee.com/hideinsky/homebrew-tap.git && brew install --cask hideinsky/tap/local-dictation-cn && open -a 本地听写
```

**在国外**（从 GitHub 下载）：

```bash
brew install --cask HideInSky/tap/local-dictation && open -a 本地听写
```

会顺便装好 AI 纠错要用的 [llama.cpp](https://github.com/ggml-org/llama.cpp)。还没有 Homebrew 的话，先按 [brew.sh](https://brew.sh) 装一个（国内可以用 [清华镜像的安装方法](https://mirrors.tuna.tsinghua.edu.cn/help/homebrew/)）。

以后更新：`brew upgrade --cask local-dictation-cn`（国内）或 `brew upgrade --cask local-dictation`（国外）

### 方式二：直接下载

从 [Gitee 发行版](https://gitee.com/hideinsky/LocalDictation/releases)（国内）或 [GitHub Releases](https://github.com/HideInSky/LocalDictation/releases) 下载 `LocalDictation-x.y.z.zip`，解压后把 `本地听写.app` 拖进「应用程序」。

这个 App 没有付费的苹果开发者签名，第一次打开会被 macOS 拦下。在终端运行一次下面这行就好：

```bash
xattr -dr com.apple.quarantine /Applications/本地听写.app
```

AI 纠错还需要 llama.cpp：`brew install llama.cpp`（第一次打开时，下载模型的窗口也会问你）。

### 方式三：自己从源码编译

需要先装 Xcode 命令行工具（`xcode-select --install`），然后运行：

```bash
./build.sh
```

第一次编译会自动下载 [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) 运行库（约 47 MB，放在 `vendor/`）。编译结果装在 `~/Applications/本地听写.app`，同时生成 `build/LocalDictation-x.y.z.zip`。

发布新版本：改 `Info.plist` 里的版本号，运行 `scripts/release.sh HideInSky hideinsky`，会生成安装包，并更新旁边 `../homebrew-tap` 里的两份 cask（`local-dictation` 从 GitHub 下载，`local-dictation-cn` 从 Gitee 下载）。

## 第一次使用

第一次打开时，App 会检查有没有下载语音模型。没有的话会**自动打开「终端」**，先测一下网速，然后：

1. 列出可选的识别引擎和纠错模型，每个都写明下载大小、按你的网速要下载多久、用的时候占多少内存，推荐的标 ★，已下载的标 ✓；
2. 你输入编号选择（可多选）。直接回车 = 推荐组合：阿里 SenseVoice + 中文纠错 1.5B，共下载约 1.2 GB，用的时候占内存约 2 GB；
3. 告诉你一共多大、大概要下载多久、存在哪里（`~/Library/Application Support/LocalDictation/models/`），确认后才开始下载；
4. 需要 whisper.cpp 或 llama.cpp 时，会问你要不要用 [Homebrew](https://brew.sh) 安装；
5. 下载中断没关系，再运行一次会从断点接着下。官方地址 huggingface.co 和国内镜像 hf-mirror.com 哪个快用哪个，都不用账号。

以后想加、换或删模型：菜单栏图标 →「下载/卸载模型…」。已下载的模型旁边写着占多少硬盘，编号前加 `-` 就删除（比如 `-4` 删掉 Whisper，`2 -1` 下载 FireRed 快速版并删掉 SenseVoice），删之前会再确认一次。

macOS 还会请求两个权限，都点允许：

- **麦克风**：用来听你说话。
- **辅助功能**（系统设置 → 隐私与安全性 → 辅助功能，打开「本地听写」）：用来把文字打进当前 App。不开的话，文字会放进剪贴板，按 ⌘V 手动粘贴。

## 词表

人名、术语、英文名总被认错？加进词表：

**最简单**：菜单栏麦克风图标 →「添加词到词表…」，打开词表窗口：在上面的输入框里打字、按 Enter 就加进去，输入框留在原地，可以接着打下一个。下面列着全部词，可以滚动，点行尾的 × 或选中后按 Delete 删除。下一段话就生效。

以后识别出读音相同或相近的词（「张三风」「张山丰」），都会自动换成「张三丰」。

英文词也一样：词表里有 `Obsidian`，识别成 `obsceian`、`obsidion` 都会换回来（只差一两个字母才换，不会乱改别的英文）。

读音差得远、按拼音救不回来的，写成 `错的 => 对的`，比如 `威信主义 => 唯心主义`。

想一次加很多：菜单 →「打开词表文件…」，会用文本编辑打开 `~/Library/Application Support/LocalDictation/词表.txt`，每行一个：

```
张三丰
Obsidian
小红书
威信主义 => 唯心主义
```

小技巧：

- 写**完整的词**，别写一两个字的短词。短词太容易和别的词读音撞上，比如词表里有「声器」，「生气」也可能被换掉。

## 常见问题

- **内存**：模型只在用的时候加载，停用 5 分钟后自动释放；也可以在菜单里点「释放模型内存」。
- **Apple 芯片和 Intel Mac**：都能用，Apple 芯片（M1 及以后）快得多。
- **快捷键冲突**：改 `Sources/Config.swift` 里的 `hotKeyCode` 和 `hotKeyModifiers` 后重新编译。停顿时长、灵敏度等参数也在那里。
- **重新编译后要重新授权**：这个 App 是本机临时签名，每次重新编译后，需要在「辅助功能」里把「本地听写」关掉再打开一次。
- **日志**：`~/Library/Logs/LocalDictation.log`

## 卸载

用 Homebrew 装的：

```bash
brew uninstall --cask --zap local-dictation-cn   # 国外装的把 -cn 去掉
```

`--zap` 会连模型、词表、设置一起删掉。llama.cpp 不用了的话：`brew uninstall llama.cpp`。

手动装的：退出 App，删除 `本地听写.app` 和 `~/Library/Application Support/LocalDictation`（模型和词表）。

## 项目结构

```
Sources/Config.swift        参数、模型位置、引擎列表、用户设置
Sources/Audio.swift         麦克风、断句、音量、WAV
Sources/Engines.swift       识别引擎：SenseVoice / FireRed（sherpa-onnx）、Whisper（whisper.cpp）
Sources/Text.swift          去口头禅、词表（拼音 / 英文拼写纠正）、AI 纠错（llama.cpp）
Sources/Dictation.swift     听写流程：分段在后台识别、纠错、说完一次性输出
Sources/Overlay.swift       听写时的浮窗：麦克风 + 声波
Sources/WordList.swift      词表窗口
Sources/UI.swift            菜单栏、快捷键、判断光标在不在输入框、自动输入
Sources/main.swift          入口 + 命令行测试（--bench / --polish / --fix）
Resources/setup.command     下载模型的引导脚本
packaging/                  Homebrew cask 模板
scripts/release.sh          打包发布
build.sh                    编译 + 打包 + 安装
```

## 用到的开源项目

- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)：运行 SenseVoice / FireRed
- [SenseVoice](https://github.com/FunAudioLLM/SenseVoice)（阿里）、[FireRedASR](https://github.com/FireRedTeam/FireRedASR)（小红书）
- [whisper.cpp](https://github.com/ggerganov/whisper.cpp) + OpenAI Whisper
- [llama.cpp](https://github.com/ggml-org/llama.cpp) + [chinese-text-correction-1.5b](https://huggingface.co/shibing624/chinese-text-correction-1.5b)、[Qwen3.5](https://huggingface.co/Qwen)
- 拼音词表的思路参考了 [CapsWriter-Offline](https://github.com/HaujetZhao/CapsWriter-Offline)

## 许可

代码用 [MIT 许可](LICENSE)。语音模型和纠错模型不随本项目分发，是第一次使用时从 Hugging Face 下载的，各自遵循原作者的许可。
