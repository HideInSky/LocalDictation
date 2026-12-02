#!/bin/bash
# 本地听写 · 下载 / 卸载语音模型（第一次使用，或者想换、加、删模型时运行）
# 测网速 → 列出识别引擎和纠错模型（下载大小、要多久、占多少内存、哪个推荐、哪些已下载）
# → 输入编号下载，编号前加 - 删除 → 确认后执行

MODELS="${LD_MODELS_DIR:-$HOME/Library/Application Support/LocalDictation/models}"
HF="https://huggingface.co"
MIRROR="https://hf-mirror.com"

bold() { printf "\033[1m%s\033[0m\n" "$*"; }
green() { printf "\033[32m%s\033[0m\n" "$*"; }
gray() { printf "\033[90m%s\033[0m\n" "$*"; }
red() { printf "\033[31m%s\033[0m\n" "$*"; }
ask() { local a; read -r -p "$1 [Y/n] " a; [[ -z "$a" || "$a" =~ ^[Yy] ]]; }
finish() { echo; read -r -p "按回车关闭这个窗口…" _; exit "${1:-0}"; }

# 编号|名字|说明|下载大小(MB)|子文件夹|仓库|文件…|运行内存(GB)|推荐
ITEMS=(
  "1|阿里 SenseVoice|识别引擎：最快，中文好，自带标点|239|sense-voice|csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17|model.int8.onnx tokens.txt|0.85|1"
  "2|小红书 FireRed 快速版|识别引擎：中文准，另需 75 MB 标点模型|776|fire-red-ctc|csukuangfj2/sherpa-onnx-fire-red-asr2-ctc-zh_en-int8-2026-02-25|model.int8.onnx tokens.txt|1.45|0"
  "3|小红书 FireRed 精准版|识别引擎：中文最准，每段多等几秒，另需 75 MB 标点模型|1235|fire-red-aed|csukuangfj2/sherpa-onnx-fire-red-asr2-zh_en-int8-2026-02-26|encoder.int8.onnx decoder.int8.onnx tokens.txt|2.1|0"
  "4|OpenAI Whisper|识别引擎：中英混说，需要 whisper.cpp|1625|whisper|ggerganov/whisper.cpp|ggml-large-v3-turbo.bin|1.85|0"
  "5|中文纠错 1.5B|纠错模型：识别完改同音错字，只改读音相同的字|986|llm|mav23/chinese-text-correction-1.5b-GGUF|chinese-text-correction-1.5b.Q4_K_M.gguf|1.2|1"
  "6|Qwen3.5 2B|纠错模型：和 5 效果差不多，二选一即可|1281|llm|unsloth/Qwen3.5-2B-GGUF|Qwen3.5-2B-Q4_K_M.gguf|1.5|0"
)
RECOMMENDED="1 5"

field() { echo "$1" | cut -d'|' -f"$2"; }
installed() { # 这一项的文件是否都在
  local dir="$MODELS/$(field "$1" 5)" f
  for f in $(field "$1" 7); do [[ -s "$dir/$f" ]] || return 1; done
  return 0
}
disk_mb() { # 这一项在硬盘上占多少 MB
  local dir="$MODELS/$(field "$1" 5)" f t=0
  for f in $(field "$1" 7); do [[ -f "$dir/$f" ]] && t=$((t + $(stat -f %z "$dir/$f")))
    [[ -f "$dir/$f.part" ]] && t=$((t + $(stat -f %z "$dir/$f.part"))); done
  echo $((t / 1000000))
}
gb() { awk -v m="$1" 'BEGIN{printf "%.2f", m/1000}'; }
eta() { # $1 = MB → “约 N 分钟”
  local secs=$(( $1 * 1000000 / SPEED ))
  if (( secs < 60 )); then echo "不到 1 分钟"; else echo "约 $(( (secs + 59) / 60 )) 分钟"; fi
}

clear
bold "=== 本地听写 · 下载 / 卸载模型 ==="
echo "本地听写完全在你的 Mac 上识别语音，不联网、不收费、不用注册任何账号。模型只需要下载一次。"
echo
echo "先测一下网速，好告诉你每个模型要下载多久…"
# 同时试官方地址和国内镜像，哪个快用哪个
PROBE="csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx"
BASE=""; SPEED=0
for b in "$HF" "$MIRROR"; do
  # 只按“开始传数据以后”的速度算，不把连接、跳转的时间算进去
  r=$(curl -L -s -r 0-19999999 -o /dev/null --max-time 8 -w '%{size_download} %{time_starttransfer} %{time_total}' "$b/$PROBE" 2>/dev/null)
  s=$(echo "$r" | awk '{t=$3-$2; if ($1 > 500000 && t > 0.2) printf "%d", $1/t; else print 0}')
  if [[ -n "$s" && "$s" -gt "$SPEED" ]]; then BASE="$b"; SPEED=$s; fi
done
OFFLINE=0
if [[ -z "$BASE" || "$SPEED" -lt 20000 ]]; then
  red "连不上模型下载地址（huggingface.co 和国内镜像 hf-mirror.com 都不行），现在只能删除模型。"
  OFFLINE=1; SPEED=1000000; BASE="$MIRROR"
else
  MBPS=$(awk -v s="$SPEED" 'BEGIN{printf "%.1f", s/1000000}')
  gray "网速约 $MBPS MB/s（$BASE）"
fi
echo

for it in "${ITEMS[@]}"; do
  n=$(field "$it" 1); name=$(field "$it" 2); note=$(field "$it" 3); mb=$(field "$it" 4); ram=$(field "$it" 8)
  tag=""; [[ "$(field "$it" 9)" == 1 ]] && tag="  ★ 推荐"
  if installed "$it"; then
    green "  $n) $name$tag  ✓ 已下载（占硬盘 $(gb "$(disk_mb "$it")") GB，输入 -$n 删除）"
  else
    bold "  $n) $name$tag"
  fi
  echo "     $note"
  gray "     下载 $(gb "$mb") GB · $(eta "$mb") · 运行时占内存 $ram GB"
done
echo
bold "  推荐：直接回车 = 1 + 5（阿里 SenseVoice + 中文纠错 1.5B）"
gray "        共下载 1.23 GB，$(eta 1225)；用的时候一共占内存约 2 GB"
gray "  一个识别引擎 + 一个纠错模型就够用；之后在菜单栏的麦克风图标里随时切换。"
echo
gray "  不用的模型可以删掉腾出硬盘：在编号前加 -，比如 -4 删除 Whisper。可以和下载一起写，比如 2 -1。"
echo
read -r -p "输入编号，用空格隔开（直接回车 = 推荐）： " PICK
[[ -z "$PICK" ]] && PICK="$RECOMMENDED"

# ---- 删除 ----
REMOVE=(); FREED=0
for n in $PICK; do
  [[ "$n" == -* ]] || continue
  for it in "${ITEMS[@]}"; do
    if [[ "$(field "$it" 1)" == "${n#-}" ]]; then
      if [[ "$(disk_mb "$it")" -gt 0 ]]; then REMOVE+=("$it"); FREED=$((FREED + $(disk_mb "$it")))
      else gray "  $(field "$it" 2) 本来就没下载，不用删。"; fi
    fi
  done
done
if (( ${#REMOVE[@]} )); then
  echo
  bold "要删除"
  for it in "${REMOVE[@]}"; do echo "  · $(field "$it" 2)  $(gb "$(disk_mb "$it")") GB"; done
  echo "  一共腾出 $(gb "$FREED") GB。删了以后想用，再运行这里重新下载就行。"
  if ask "确定删除吗？"; then
    for it in "${REMOVE[@]}"; do   # 纠错模型可能正被本地听写占着，先停掉，下次说话会自动重开
      [[ "$(field "$it" 5)" == llm ]] && pkill -f "llama-server.*$(field "$it" 7)" 2>/dev/null
    done
    for it in "${REMOVE[@]}"; do
      dir="$MODELS/$(field "$it" 5)"
      for f in $(field "$it" 7); do rm -f "$dir/$f" "$dir/$f.part"; done
      rmdir "$dir" 2>/dev/null
      green "  ✓ 已删除 $(field "$it" 2)"
    done
    # 两个 FireRed 都没了，标点模型也用不上了
    if [[ ! -s "$MODELS/fire-red-ctc/model.int8.onnx" && ! -s "$MODELS/fire-red-aed/encoder.int8.onnx" && -d "$MODELS/punct" ]]; then
      rm -rf "$MODELS/punct"; green "  ✓ 已删除 标点模型（只有 FireRed 用它）"
    fi
    echo "  如果删的正是现在用的引擎或纠错模型，在菜单栏图标里换一个已下载的。"
  else
    echo "好的，不删。"
  fi
fi

SELECTED=()
TOTAL=0
for n in $PICK; do
  [[ "$n" == -* ]] && continue
  for it in "${ITEMS[@]}"; do
    if [[ "$(field "$it" 1)" == "$n" ]] && ! installed "$it"; then
      SELECTED+=("$it"); TOTAL=$((TOTAL + $(field "$it" 4)))
    fi
  done
done

need_brew_pkg() { # $1=命令 $2=brew 包名 $3=说明
  for p in /opt/homebrew/bin/$1 /usr/local/bin/$1; do [[ -x "$p" ]] && return 0; done
  local BREW=""
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [[ -x "$b" ]] && BREW="$b" && break; done
  echo
  bold "需要安装 $3（开源，几十 MB）"
  if [[ -z "$BREW" ]]; then
    red "这台 Mac 还没有 Homebrew（macOS 上常用的免费软件安装工具）。"
    echo "请先按 https://brew.sh 上的说明安装，装好后在菜单栏图标里点“下载/卸载模型”再运行一次。"
    open "https://brew.sh"
    return 1
  fi
  ask "现在用 Homebrew 安装吗？" || return 1
  "$BREW" install "$2"
}

picked_nums=" $(for it in "${SELECTED[@]}"; do field "$it" 1; done | tr '\n' ' ')"
if [[ "$picked_nums" == *" 4 "* ]]; then need_brew_pkg whisper-server whisper-cpp "whisper.cpp（Whisper 引擎）" || red "跳过 Whisper。"; fi
if [[ "$picked_nums" == *" 5 "* || "$picked_nums" == *" 6 "* ]]; then need_brew_pkg llama-server llama.cpp "llama.cpp（AI 纠错用）" || red "没装 llama.cpp，AI 纠错暂时用不了，模型照样下载。"; fi

# FireRed 输出没有标点，需要一个小的标点模型（75 MB）
PUNCT_DIR="$MODELS/punct"
NEED_PUNCT=0
if [[ "$picked_nums" == *" 2 "* || "$picked_nums" == *" 3 "* ]] && [[ ! -s "$PUNCT_DIR/model.int8.onnx" ]]; then
  NEED_PUNCT=1; TOTAL=$((TOTAL + 75))
fi

if (( ${#SELECTED[@]} == 0 )); then
  echo
  if (( ${#REMOVE[@]} )); then green "完成。"
  else green "选中的模型都已经下载好了。按 ⌃⌥Space（Control+Option+空格）开始说话，说完按 Enter。"; fi
  finish 0
fi
if (( OFFLINE )); then red "现在连不上网，没法下载。检查网络后再运行一次。"; finish 1; fi

echo
bold "下载信息"
for it in "${SELECTED[@]}"; do echo "  · $(field "$it" 2)  $(gb "$(field "$it" 4)") GB"; done
(( NEED_PUNCT )) && echo "  · 标点模型（FireRed 用）  0.08 GB"
echo "  合计：    $(gb "$TOTAL") GB，预计 $(eta "$TOTAL")（按刚测的网速估算）"
echo "  保存到：  $MODELS/"
echo "  来源：    $BASE"
echo
ask "开始下载吗？" || { echo "好的，先不下载。"; finish 1; }

FAILED=0
for it in "${SELECTED[@]}"; do
  dir="$MODELS/$(field "$it" 5)"; repo=$(field "$it" 6)
  mkdir -p "$dir"
  echo
  bold "下载 $(field "$it" 2)"
  for f in $(field "$it" 7); do
    [[ -s "$dir/$f" ]] && continue
    echo "  $f"
    ok=0
    for attempt in 1 2 3; do
      if curl -L -C - --fail --retry 3 --progress-bar -o "$dir/$f.part" "$BASE/$repo/resolve/main/$f"; then ok=1; break; fi
      echo "  下载中断，重试（$attempt/3）…"; sleep 2
    done
    if (( ok )); then mv "$dir/$f.part" "$dir/$f"; else red "  $f 没下完，再运行一次会从断点接着下。"; FAILED=1; fi
  done
done

if (( NEED_PUNCT )); then
  echo
  bold "下载 标点模型"
  mkdir -p "$PUNCT_DIR"
  PN=sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8
  TMP="$MODELS/.punct-download"; mkdir -p "$TMP"
  for f in model.int8.onnx tokens.json; do
    curl -L -C - --fail --retry 3 --progress-bar -o "$PUNCT_DIR/$f.part" "$BASE/ifreeking/$PN/resolve/main/$PN/$f" \
      && mv "$PUNCT_DIR/$f.part" "$PUNCT_DIR/$f"
  done
  if [[ ! -s "$PUNCT_DIR/model.int8.onnx" || ! -s "$PUNCT_DIR/tokens.json" ]]; then
    if curl -L -C - --fail --retry 3 --progress-bar -o "$TMP/punct.tar.bz2" \
         "https://github.com/k2-fsa/sherpa-onnx/releases/download/punctuation-models/$PN.tar.bz2" \
       && tar xjf "$TMP/punct.tar.bz2" -C "$TMP"; then
      cp "$TMP/$PN/model.int8.onnx" "$TMP/$PN/tokens.json" "$PUNCT_DIR/"
    else
      FAILED=1
    fi
  fi
  rm -rf "$TMP"
fi

echo
if (( FAILED )); then
  red "有文件没下完。在菜单栏图标里点“下载/卸载模型”再运行一次，会从断点继续。"
  finish 1
fi
green "✓ 全部下载好了：$MODELS/"
echo
green "回到任何 App，按 ⌃⌥Space（Control+Option+空格）开始说话，说完按 Enter。"
echo "第一次说话时，macOS 会问要不要允许麦克风和“辅助功能”（用来把字打进当前 App），都点允许。"
finish 0
