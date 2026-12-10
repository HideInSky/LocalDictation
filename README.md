# 本地听写

<img src="Resources/AppIcon.png" width="128" alt="本地听写图标">

在 Mac 上任何地方按 **⌃⌥Space**（Control + Option + 空格）开始说话，说的话会直接打进当前光标所在的 App：Obsidian、微信、备忘录、浏览器都行。

- **免费、离线**：语音识别和文字整理全部在你自己的 Mac 上运行，声音和文字都不会上传。
- **说完一次性输入**：按 Enter 结束，整段话一次识别、一次输入，标点和断句比一句一句识别准得多。光标不在输入框里就放进剪贴板。
- **逗号、顿号、分段**：中途停顿过的话，说完会把各段接起来，用标点模型重新断句，该用逗号、顿号的地方不会全是句号；说得长就自动分段：开着 AI 纠错（Qwen3.5 2B）时**边说边按意思分段**（每停顿一下就让它看看前面的话在哪换了话题，说完时大部分已经分好），关掉时按长度分。

  说完以后要等多久（实测，按真实语速说）：30 秒的话 0.5 秒，50 秒的话 1.6 秒，96 秒的话 1.5 秒。不用 AI 纠错时分别是 0.3、1.5、1.3 秒，差不多。
- **识别引擎可选**：阿里 SenseVoice（默认，最快）、阿里 Qwen3-ASR（英文、中英混说最准）、小红书 FireRed（中文最准）、OpenAI Whisper，菜单里随时换。
- **转写音频文件**：把录音、视频拖进窗口，先看要多久、占多少内存，再转成文字；用 AI 时还能改错字、按意思分好段。
- **词表**：菜单里「添加词」，人名、术语按拼音自动纠正成你的写法。
- **自动整理**：去掉“嗯”“那个那个”这类口头禅；本机小模型改同音错字，而且只改读音相同的字，不会乱改句子。

## 用法

| 操作 | 效果 |
| --- | --- |
| 按一下 ⌃⌥Space | 开始听写，屏幕下方出现一块毛玻璃：麦克风和一条声波线，说话时起伏，安静时是一条横线 |
| 说完按 **Enter**，或再按一下 ⌃⌥Space | 停止，整段文字一次性输入到光标所在的输入框 |
| 按 Esc | 取消，这次说的都不要 |
| 按住 ⌃⌥Space 说话 | 松开就停止并输入（对讲机模式） |
| 点菜单栏的图标（麦克风 + 两行字） | 开始听写、复制上次听写的文字、转写音频文件；选识别引擎、纠错模型、麦克风；添加词；设置；退出 |

- 光标不在输入框里（比如在桌面、在看网页）时，文字会放进剪贴板，按 ⌘V 粘贴。
- 听写期间 Enter 和 Esc 归本地听写用，不会把聊天消息发出去；结束后马上还给其他 App。
- **麦克风**：默认跟随系统的输入设备；插着好几个麦克风（比如外接无线麦）时，在菜单「麦克风」里指定用哪个。
- 没有退出快捷键，免得误按 ⌘Q 关掉；要退出，点菜单栏图标 →「退出本地听写」。
- 说话时不显示识别出的字；长一点的话，停顿时会在后台先识别前面的部分，停止后很快就能输入。

## 模型怎么选

在 M4 MacBook（16 GB）上实测，三组音频：

- **中文**：5 分钟真人中文口播，和人工校对稿比；
- **英文**：40 句真人英文朗读（约 4.5 分钟）；
- **中英混说**：20 句“提一个 pull request”“这个 deadline 有点紧”这样的话，用 macOS 自带的中文语音朗读（不是真人，英文发音不太标准，只适合横向比较）。

| 引擎 | 中文错字率 | 英文错词率 | 中英混说错误率 | 每说 15 秒要等 | 运行内存 | 下载大小 |
| --- | --- | --- | --- | --- | --- | --- |
| **阿里 SenseVoice（默认）** | 7.8% | 6.4% | 10.8% | **0.3 秒** | **0.85 GB** | 0.24 GB |
| 阿里 Qwen3-ASR | 6.8% | **2.9%** | 6.8% | 2 秒 | 2.2 GB | 0.99 GB |
| 小红书 FireRed | **6.3%** | 4.3% | **3.6%** | 4–7 秒 | 2.2 GB | 1.2 GB |
| OpenAI Whisper | 10.1% | 4.1% | **3.6%** | 2.5 秒 | 1.9 GB | 1.6 GB |

- 错字率 = 和人工校对稿相比，错、漏、多的字（英文按词）占多少。
- **日常说中文**：用默认的 **SenseVoice**，又快又省，几乎不用等。
- **常说英文，或者中英夹杂**：选 **Qwen3-ASR**。英文错得最少，中文也比 SenseVoice 准，每段多等 1–2 秒。
- **只要中文最准**：选 **小红书 FireRed**，但每段要多等几秒。
- **Whisper**：中英混说和英文都很准，中文比上面三个差一点；要另装 whisper.cpp。
- Whisper 的语言让它自己听，不指定、也不给提示词：以前写死“中文”并给一句中文提示词，结果说英文时它会把英文翻成中文（英文错词率 84%）。去掉之后英文是 4.1%。中文没标点的部分用标点模型补上。
- Qwen3-ASR 和 FireRed 内存大，选它们时，听写用的纠错模型会暂停（加起来超过 3 GB）；转写音频文件不受影响（识别完才开纠错模型）。

另外测过、没放进来的：小红书 FireRed 快速版（各项都不如 Qwen3-ASR，速度差不多，已从列表里拿掉；以前下载过的可以在「下载/卸载模型」里删掉）、阿里 Fun-ASR-Nano（和 Qwen3-ASR 差不多准，但内存 2 GB 起）、阿里 Paraformer（基本不认英文）、SenseVoice 的两个新版本（没有比原版好）、Whisper 的 onnx 版（比 whisper.cpp 慢、漏字多）。

### 识别完之后的整理

每段话识别完，会依次经过：

1. **去口头禅**：去掉“嗯、呃、那个那个、就是说就是说”这类口头禅和重复。用规则做，不用模型。
2. **词表**：把你常用的专有名词按**拼音**纠正。比如词表里写了「唯心主义」，识别成「威信主义」时会自动换掉（读音相同或相近就换，z/zh、in/ing 这类分不清的也算）。
3. **AI 纠错和分段**（见下，可以在菜单「纠错模型」或设置里关掉）。

### AI 纠错和分段（Qwen3.5 2B）

用本机的 Qwen3.5 2B 做两件事：

- **边说边按意思分段**：这是它主要的用处，见上面「逗号、顿号、分段」。
- **改同音错字**：为了防止它“自作主张”改写句子，App 只接受**改后的字和原来的字读音相同或相近**的修改（语音识别的错字几乎都是这一类）；加字、删字、换成读音不同的字，一律退回原文。没加这道检查时，模型会把「显花」改成「烟花」、「研保」改成「保养」，意思全变了。

老实说，改错字的作用很小：5 分钟口播的识别结果（错字率 7.9%）改完是 7.8%，只改了 2 处。真正管用的是**词表**。

| 模型 | 运行内存 | 下载大小 | 说明 |
| --- | --- | --- | --- |
| **Qwen3.5 2B** | 1.7 GB（其中 1.28 GB 是模型文件） | 1.28 GB | 唯一的选项，默认开 |

试过、拿掉的：

- **中文纠错 1.5B**（以前的默认）：同一段口播只改了 4 处，错字率没变；它只会改字，让它分段它原样照抄；原作者在 Hugging Face 上的下载地址也已经失效。以前下载过的，可以在「下载/卸载模型」里删掉，腾出 1 GB。
- **Qwen3.5 0.8B**：一个字都没改，分段也分不出来（说完反而要等 6 秒）。
- 4B 纠错模型（内存 2.6 GB，超出 3 GB 上限，改得也不准）、MacBERT 纠错、pycorrector。

- 默认 SenseVoice + Qwen3.5 2B，加起来约 2.6 GB。
- Qwen3-ASR、FireRed（约 2.2 GB）、Whisper（1.9 GB）再加它会超过 3 GB，所以听写时选它们，纠错和按意思分段自动暂停（按长度分段）。

总内存上限是 3 GB（在 `Sources/Config.swift` 的 `memoryBudgetMB` 里改）：加起来超过 3 GB 的组合，菜单里会变灰。

## 转写音频文件

打开「本地听写」时会弹出一个小窗口（关掉也没关系，菜单栏图标 →「转写音频文件…」随时打开）：

1. 把录音或视频拖进虚线框（或者点一下选文件）。m4a、mp3、wav、mp4、mov 都行，会显示时长。
2. 选**识别引擎**。没下载的灰着，点「下载更多模型…」去下载。
3. 选要不要 **AI 改错字、分段**：
   - 用 **Qwen3.5 2B**：改同音错字，再**按意思分成自然段**（换话题、换场景的地方另起一段）；
   - 不用 AI：按长度自动分段，每段一两百字。
4. 窗口里直接写着**预计要多久、最多占多少内存**（按这台 Mac 的实测速度估算，比如 5 分钟录音用 SenseVoice + Qwen3.5 2B 约 40 秒，最多占 1.5 GB）。
5. 点「开始转写」：进度条走着，转好的字边转边显示；中途可以停，已经转好的部分会留下。
6. 转完可以直接在框里改，然后「复制全部」或「存为文本…」。

识别和纠错是先后做的：识别完先把识别模型放掉，再开纠错模型，所以内存只算两者里大的那个。

## 安装

需要 macOS 14 或更新，Apple 芯片和 Intel 都行。**不用注册任何账号**，程序和模型都是免费下载。

### 方式一：Homebrew（推荐）

**在国内**（从 Gitee 下载，快）：

```bash
export HOMEBREW_API_DOMAIN=https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles/api HOMEBREW_BOTTLE_DOMAIN=https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles && brew tap hideinsky/tap https://gitee.com/hideinsky/homebrew-tap.git && brew install --cask hideinsky/tap/local-dictation-cn && open -a 本地听写
```

前面两个 `export` 让 Homebrew 用清华镜像（不然要连国外的服务器，很慢）。模型在 App 里下载，自动用国内镜像 hf-mirror.com。

**在国外**（从 GitHub 下载）：

```bash
brew install --cask HideInSky/tap/local-dictation && open -a 本地听写
```

还没有 Homebrew 的话，先按 [brew.sh](https://brew.sh) 装一个（国内可以用 [清华镜像的安装方法](https://mirrors.tuna.tsinghua.edu.cn/help/homebrew/)）。

以后更新：`brew upgrade --cask local-dictation-cn`（国内）或 `brew upgrade --cask local-dictation`（国外）

### 方式二：直接下载

从 [Gitee 发行版](https://gitee.com/hideinsky/LocalDictation/releases)（国内）或 [GitHub Releases](https://github.com/HideInSky/LocalDictation/releases) 下载 `LocalDictation-x.y.z.zip`，解压后把 `本地听写.app` 拖进「应用程序」。

这个 App 用的是自己做的签名，没有交给苹果公证（那要每年 99 美元），所以第一次打开会被 macOS 拦下。两种办法任选一个：

- 打开「系统设置 → 隐私与安全性」，拉到最下面，点「仍要打开」；
- 或者在终端运行一次：

```bash
xattr -dr com.apple.quarantine /Applications/本地听写.app
```

只有第一次要这样。签名是固定的，以后更新到新版本，「辅助功能」权限也不会丢。

Apple 芯片的 Mac 不用装 Homebrew：AI 纠错要用的 llama.cpp 已经打包在 App 里。Intel Mac 要先装 [Homebrew](https://brew.sh)，下载纠错模型时会自动用它装 llama.cpp。

### 方式三：自己从源码编译

需要先装 Xcode 命令行工具（`xcode-select --install`），然后运行：

```bash
./build.sh
```

第一次编译会自动下载 [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) 运行库（约 47 MB，放在 `vendor/`）。编译结果装在 `~/Applications/本地听写.app`，同时生成 `build/LocalDictation-x.y.z.zip`。

签名：钥匙串里有「LocalDictation Signing」证书（作者自己做的，免费）就用它签名，每个版本的签名身份都一样，macOS 不会让用户重新授权「辅助功能」；没有的话用临时签名，也能用。

发布新版本：改 `Info.plist` 里的版本号，运行 `scripts/release.sh HideInSky hideinsky`，会生成安装包，并更新旁边 `../homebrew-tap` 里的两份 cask（`local-dictation` 从 GitHub 下载，`local-dictation-cn` 从 Gitee 下载）。

## 第一次使用

第一次打开时，App 会检查有没有下载语音模型。没有的话会打开**「下载/卸载模型」窗口**（不用开终端），先测一下网速，然后：

1. 列出可选的识别引擎和纠错模型，每个都写明下载大小、按你的网速要下载多久、用的时候占多少内存，推荐的标 ★，已下载的标 ✓；
2. 点「下载推荐组合」= 阿里 SenseVoice + Qwen3.5 2B，共下载约 1.6 GB，用的时候占内存约 2.6 GB；也可以在每一行点「下载」单独下；
3. 下载时有进度条、网速和剩余时间。关掉窗口也会在后台接着下，下好了会提示；
4. 中断了没关系，点「继续下载」会从断点接着下。官方地址 huggingface.co 和国内镜像 hf-mirror.com 哪个快用哪个，都不用账号；
5. 识别引擎会顺带下载 80 MB 的标点模型（加逗号、顿号用）；纠错要的 llama.cpp 在 Apple 芯片的 Mac 上已经自带；Whisper 要的 whisper.cpp（以及 Intel Mac 上的 llama.cpp）会用 Homebrew 自动装。

以后想加、换或删模型：菜单栏图标 →「设置…」→「识别」→「下载/卸载模型…」。已下载的模型旁边写着占多少硬盘，点「删除」，确认后删掉。模型存在 `~/Library/Application Support/LocalDictation/models/`。

macOS 还会请求两个权限，都点允许：

- **麦克风**：用来听你说话。
- **辅助功能**（系统设置 → 隐私与安全性 → 辅助功能，打开「本地听写」）：用来把文字打进当前 App。不开的话，文字会放进剪贴板，按 ⌘V 手动粘贴。

## 设置

菜单栏图标 →「设置…」，三页，改完马上生效：

- **通用**：开始/停止听写的快捷键（点一下按钮，再按想要的组合键）；按住说话、松开输入；麦克风；开机自动打开（默认开，在菜单栏待命，不说话时不占内存）；自己打开 App 时要不要显示转写窗口（默认不显示）。
- **识别**：识别引擎；AI 纠错用哪个模型（或者不用）；停顿多久算说完一句（0.4–1.5 秒，默认 0.7 秒，说话慢的人调长）；编辑词表；转写音频文件；查看模型参数、下载/卸载模型。
- **关于**：版本、隐私说明、开发者（Yc，GitHub：[HideInSky](https://github.com/HideInSky)）、查看日志、保存听写录音（测试版）、恢复全部默认。

### 听写记录（测试版）

想找出哪些词总被认错：在「设置 → 关于」里勾选「保存每次听写的录音」。之后每次听写都会存一份录音和识别结果，菜单里多出「听写记录（测试版）…」：

- 左边是录音列表，右边可以回放录音，下面是识别出的文字和纠错前的原始识别；
- 选中认错的字词，点「标记认错的词…」（⌘E，或右键），写上应该是什么。标记会用黄底红线显示，也可以顺手加到词表；
- 想看看换个引擎会不会认得更准：在文字上方选一个引擎，点「重新识别」，结果和听写时的放在一起，可以来回切换对比（说英文时 Whisper 最准）；
- 录音存在 `~/Library/Application Support/LocalDictation/录音/`，每次一个 `.wav` 和一个 `.json`（里面有识别结果和你的标记），只在本机。加起来超过 500 MB 会自动删最旧的。

## 词表

人名、术语、英文名总被认错？加进词表：

**最简单**：菜单栏麦克风图标 →「添加词到词表…」，打开词表窗口：在上面的输入框里打字、按 Enter 就加进去，输入框留在原地，可以接着打下一个。下面列着全部词，可以滚动，点行尾的 × 或选中后按 Delete 删除。下一段话就生效。

以后识别出读音相同或相近的词（「张三风」「张山丰」），都会自动换成「张三丰」。

英文词也一样：词表里有 `Obsidian`，识别成 `obsceian`、`obsidion` 都会换回来（只差一两个字母才换，不会乱改别的英文）。

**常用英文词已经自带**：Claude、ChatGPT、Gemini、DeepSeek、GitHub、prompt、token、skill、agent、session 等七十来个 AI 和软件常用词，不用自己加。

- 用 **Qwen3-ASR** 时，这些词和你词表里的词会作为「热词」交给它，识别时就往这些写法上认。实测把「单独开一个 skill」从 studio 认对了，ChatGPT、MCP 也不再拆开。
- 用 FireRed 时，会把它输出的 `GEMINI`、`SKILL` 统一成 `Gemini`、`skill`。
- **SenseVoice 不支持热词**，英文常被听成别的（Gemini → jamin、skill → st、GitHub → gttop），词表也救不回来。说话里英文多的话，换成 Qwen3-ASR。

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

- **内存**：模型只在用的时候加载；停用 5 分钟后自动释放，下次按快捷键再自动加载（多等 1–3 秒），不用手动管理。
- **Apple 芯片和 Intel Mac**：都能用，Apple 芯片（M1 及以后）快得多。
- **快捷键冲突**：改 `Sources/Config.swift` 里的 `hotKeyCode` 和 `hotKeyModifiers` 后重新编译。停顿时长、灵敏度等参数也在那里。
- **重新编译后要重新授权**：这个 App 是本机临时签名，每次重新编译后，需要在「辅助功能」里把「本地听写」关掉再打开一次。
- **日志**：`~/Library/Logs/LocalDictation.log`

## 卸载

用 Homebrew 装的：

```bash
brew uninstall --cask --zap local-dictation-cn   # 国外装的把 -cn 去掉
```

`--zap` 会连模型、词表、设置一起删掉。

手动装的：退出 App，删除 `本地听写.app` 和 `~/Library/Application Support/LocalDictation`（模型和词表）。

## 项目结构

```
Sources/Config.swift        参数、模型位置、引擎列表、用户设置
Sources/Audio.swift         麦克风、断句、音量、WAV
Sources/Engines.swift       识别引擎：SenseVoice / Qwen3-ASR / FireRed（sherpa-onnx）、Whisper（whisper.cpp）
Sources/Text.swift          去口头禅、词表（拼音 / 英文拼写纠正）、AI 纠错（llama.cpp）
Sources/Dictation.swift     听写流程：分段在后台识别、纠错、说完一次性输出
Sources/Overlay.swift       听写时的浮窗：麦克风 + 声波
Sources/WordList.swift      词表窗口
Sources/Transcribe.swift    转写音频文件窗口：读音频、估算时间和内存、识别、纠错、分段
Sources/ModelInfo.swift     “模型参数”窗口：各模型的实测准确率、速度、内存
Sources/Downloads.swift     “下载/卸载模型”窗口：测速、选镜像、断点续传、删除
Sources/Settings.swift      “设置”窗口：快捷键、开机启动、停顿时长、纠错
Sources/UI.swift            菜单栏、快捷键、判断光标在不在输入框、自动输入
Sources/main.swift          入口 + 命令行测试（--bench / --polish / --fix / --transcribe / --download）
packaging/                  Homebrew cask 模板
scripts/release.sh          打包发布
build.sh                    编译 + 打包 + 安装
```

## 用到的开源项目

- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)：运行 SenseVoice / FireRed
- [SenseVoice](https://github.com/FunAudioLLM/SenseVoice)（阿里）、[FireRedASR](https://github.com/FireRedTeam/FireRedASR)（小红书）
- [whisper.cpp](https://github.com/ggerganov/whisper.cpp) + OpenAI Whisper
- [llama.cpp](https://github.com/ggml-org/llama.cpp)（MIT，Apple 芯片版打包在 App 里）+ [Qwen3.5](https://huggingface.co/Qwen)
- 拼音词表的思路参考了 [CapsWriter-Offline](https://github.com/HaujetZhao/CapsWriter-Offline)

## 许可

代码用 [MIT 许可](LICENSE)。语音模型和纠错模型不随本项目分发，是第一次使用时从 Hugging Face 下载的，各自遵循原作者的许可。
