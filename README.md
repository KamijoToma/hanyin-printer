# hanyin-printer

macOS 下的汉印（HPRT）**HM-A300 / HM-A300E** 蓝牙热敏打印机驱动与流式打印工具。

通过 CoreBluetooth BLE 直连打印机（无需经典蓝牙配对、无需 Windows 驱动、无需刷机），支持：

- **原生中文高速流式日志打印**：直接驱动打印机内置 24×24 点阵中文字库（CPCL `TEXT` + GB18030），单条提交到发送完成 **<0.2 秒**，适合实时刷日志、做小票/纸条流。
- **常驻蓝牙连接 + 本机 TCP 队列**：蓝牙保持常驻、断线自动重连，多次独立提交按顺序接在同一卷纸上连续出纸。
- **自定义图像与图文混排**：本地 CoreText/CoreGraphics 渲染中文、图片、二维码和图形，Floyd–Steinberg 抖动后走 CPCL `EG` 位图打印。
- **单页刻度一键校准 + 照片分析工具**：自动计算“打印头到撕纸口/蓝挡条”的精确距离，给出 `tear` 与 `tail_feed` 推荐参数。
- **网友来信 API**：外部前端把信提交到本机 JSON API，按经典英文抬头信（发送人 / 右对齐接收人 / 正文）用**打印机原生点阵字体**排版后直接打印，自带校验、按 IP 与每日额度限流、离线排队与存档；用 `tailscale funnel` 即可对外。
- **实测定制的走纸控制**：解决了原厂默认“停止位置”回退叠字、`FORM` 换页多走空白纸、`POSTFEED` 不生效、空白页走纸不准等真机问题。

> 本仓库不隶属于汉印 / HPRT 官方。固件本身的指令行为基于实机验证和官方 CPCL 手册、SDK 逆向整理。

English summary: A macOS command-line driver and local streaming print server for HPRT (Hanin) HM-A300 / HM-A300E CPCL thermal label/receipt printers over BLE (`FF00` service / `FF02` write characteristic). Provides fast native GB18030 Chinese text streaming, raster image/QR/mixed-label printing, continuous-roll tear calibration, and an offline photo-based calibration analyzer.

---

## 目录

- [硬件与协议规格](#硬件与协议规格)
- [仓库结构](#仓库结构)
- [构建](#构建)
- [使用前的关键设置（必读）](#使用前的关键设置必读)
- [快速开始](#快速开始)
- [命令参考](#命令参考)
- [本机 TCP 与 JSON 协议](#本机-tcp-与-json-协议)
- [网友来信 API](#网友来信-api)
- [校准打印头到撕纸口的距离](#校准打印头到撕纸口的距离)
- [原理与逆向笔记](#原理与逆向笔记)
- [常见问题](#常见问题)
- [致谢与参考](#致谢与参考)
- [许可证](#许可证)

---

## 硬件与协议规格

| 项目 | 实测参数 |
|---|---|
| 实测机型 | 汉印 **HM-A300E**（固件 CPCL 版），同系列 `HM-A300` 命名规则一致 |
| 蓝牙名称 | `HM-A300-XXXX`（实测设备名 `HM-A300-0604`），默认自动匹配 `HM-A300` / `A300E` / `HPRT` |
| 打印指令集 | **CPCL**（不是 ESC/POS；部分机器可刷汉印 TSPL 固件，本驱动针对原生 CPCL 固件） |
| BLE 服务 / 写入特征 | 服务 `FF00`，写入特征 `FF02`（支持 write 与 writeWithoutResponse） |
| BLE 通知特征 | `FF01`（返回数据与 `0xCC` 实时状态帧）、`FF03`（流控 credit 通知） |
| 协商 MTU | macOS CoreBluetooth 实测协商到写入最大 `512` 字节（驱动按 MTU 上限分片并做带响应流控） |
| 分辨率 / 纸宽 | 203 dpi；支持 **80mm 纸卷**，可打印宽度 **72mm = 576 点** |
| 中文原生编码 | `COUNTRY CHINA` + **GB18030 / GBK**（官方 SDK 对应 CFStringEncoding `0x0632`） |

---

## 仓库结构

```text
.
├── Package.swift                 # SwiftPM 包描述 (HanyinCore 库 + hanyin 可执行 + XCTest)
├── Makefile                      # make / make test / make serve 一键脚本
├── README.md
├── LICENSE                       # MIT
├── .gitignore
├── Sources/
│   ├── HanyinCore/               # 核心库
│   │   ├── Encoding.swift        # GB18030 编码 (CFStringEncoding 0x0632)
│   │   ├── Bitmap.swift          # 灰度渲染、Floyd–Steinberg 抖动、QR 码、图片绘制
│   │   ├── CPCL.swift            # 纯函数 CPCL 指令构造（不依赖蓝牙，可单测）
│   │   ├── BLEPrinter.swift      # CoreBluetooth 连接、自动重连、MTU 流控写入
│   │   ├── Server.swift          # 本机回环 TCP 流式服务 + 客户端（支持持久连接）
│   │   ├── Letter.swift          # 来信模型、校验、原生字体经典英文抬头排版（版式元素表 → CPCL / 预览）
│   │   └── LetterServer.swift    # 来信 JSON API：限流 / 每日额度 / 离线队列 / 存档
│   └── hanyin/
│       └── main.swift            # CLI 参数解析与子命令实现
└── Tests/
    └── HanyinCoreTests/
        ├── CPCLTests.swift       # 离线单元测试（不碰蓝牙、不走纸）
        └── LetterTests.swift     # 来信排版 / 校验 / HTTP 解析 / 限流规则
└── tools/
    └── calibrate_photo.py        # 校准尺照片分析脚本（纯标准库 + macOS sips）
```

---

## 构建

环境要求：

- macOS（在 macOS 26 / Apple Silicon 上开发与实机验证；代码使用 CoreBluetooth、Network、CoreText、CoreImage 等系统框架）
- Swift 5.9+ 工具链（Xcode 或 Command Line Tools 均可编译主程序）
- 运行 `tools/calibrate_photo.py` 只需要 Python 3 标准库和 macOS 自带的 `sips`（无需安装 Pillow）

构建并把可执行文件安装到仓库根目录 `./hanyin`：

```bash
make            # 等价于 make release：swift build -c release 并原子拷贝到 ./hanyin
```

也可以直接用 SwiftPM：

```bash
swift build -c release
.build/release/hanyin --help
```

运行单元测试（离线测试，不需要打印机；`XCTest` 需要完整 Xcode，`make test` 会自动带上 `/Applications/Xcode.app` 的 `DEVELOPER_DIR`）：

```bash
make test
# 或直接：
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

> 第一次运行可执行文件时，macOS 会弹出「蓝牙」权限请求，请允许终端 / 应用程序访问蓝牙。若使用 `nohup`、launchd 或其他守护方式启动，请确保宿主进程拥有蓝牙权限。

---

## 使用前的关键设置（必读）

在真机上踩坑确认过的两条打印机设置，**配错会导致叠字或乱走纸**：

1. **纸张类型设为「收据」（连续纸）**，不要设为「标签」。
   - 驱动在连接时也会下发 `ESC c '0' 0x00` 切到连续纸模式（`--label-paper` 除外）。
2. 把面板里的 **「停止位置」设为 `0`**（在 HM-A300E 的 LCD 设置项里调整，具体按键方法参考随机手册）。
   - 它对应 CPCL 的 **`PRESENT-AT`** 参数。非零（例如出厂/之前设置的 `40`）时，打印机每打完一段会向前送纸，并在**下一次打印开始前回退相同距离**，导致新内容全部叠在上一段上、且尾部缩在撕纸口内。
   - 本驱动已经在每个任务头里强制写入 `PRESENT-AT 0 0` 做双保险，但仍建议面板保持 `0`，避免面板状态与任务切换冲突。
   - 面板「停止位置」保持 `0` 时，LCD 待机界面底部显示 `HM-A300-XXXX` 或 `收据`。

另外注意：**原生蓝牙是独占的**。同一时间只能有一个客户端连接打印机 BLE。常驻服务 `serve` 运行时，请通过 `./hanyin send` 提交任务，不要同时跑 `./hanyin demo` 或 `./hanyin print` 直连模式。

---

## 快速开始

### 方式一：常驻流式日志打印（推荐）

适合 `tail -f` 刷日志、程序多次提交小纸条内容、持续接纸打印。

终端 1：启动常驻服务（默认监听 `127.0.0.1:19100`，仅绑定本机回环地址，不暴露到局域网）：

```bash
./hanyin serve
# 指定蓝牙名前缀 / 端口：
./hanyin serve --name HM-A300 --port 19100
```

终端 2：提交打印任务：

```bash
./hanyin send "第一条日志：服务启动成功"
./hanyin send "第二条日志：直接接在上一条下方出纸"

# 实时管道流（边产生边打印，不等 EOF）
tail -f app.log | ./hanyin pipe

# JSON 精细控制
./hanyin send '{"text":"大号标题 32x32","font":4,"timestamp":false}'
./hanyin send '{"text":"默认 24x24 中文字体","font":7,"timestamp":true}'
./hanyin send '{"text":"不带时间戳","timestamp":false}'
./hanyin send '{"image":"/path/to/pic.png","width":576}'

# 撕纸：把最后藏在打印头与蓝边之间的纸正送出来
./hanyin tear
```

用其他语言直接往 TCP 端口写一行也可以（每行返回一行 `OK ...` 或 `ERR ...`）：

```python
import socket

def print_log(msg: str):
    with socket.create_connection(("127.0.0.1", 19100), timeout=5) as s:
        s.sendall((msg + "\n").encode("utf-8"))
        print(s.recv(1024).decode().strip())

print_log("来自 Python 的日志")
```

### 方式二：单次直连打印图片 / 图文混排

服务未运行时（蓝牙未被占用），可以直接一次性连接 → 打印 → 断开：

```bash
# 内置演示标签：中文 + 图形 + 正弦波 + 二维码，并保存本地预览 PNG
./hanyin demo --preview demo.png

# 文字与图片混排（图片缩放到指定宽度并做 Floyd–Steinberg 抖动）
./hanyin print --text "发货单测试标题" --image ./logo.png --width 576

# 纯图片打印，固定阈值二值化（0-255，越小越浅）
./hanyin print --image ./photo.jpg --threshold 128

# 只生成预览图，不连接打印机
./hanyin preview --text "排版预览" --preview preview.png --preview-only
```

---

## 命令参考

| 子命令 | 说明 |
|---|---|
| `./hanyin serve` | 启动常驻流式服务（蓝牙常驻 + 断线自动重连 + 串行任务队列）。支持 `--port`、`--name`、`--width`、`--tail-feed`、`--tear-feed`、`--label-paper` |
| `./hanyin send <文本或JSON>` | 向运行中的服务提交一次打印/控制请求，打印返回的 `OK`/`ERR` |
| `./hanyin pipe` | 从 stdin **逐行实时读取**转发给服务；stdout 保持干净，错误写到 stderr；任一行失败退出码非 0 |
| `./hanyin tear [点数]` | 正送纸把尾部推出到撕纸位置（默认 `tear_feed = 94` 点）。服务未运行时自动退回直连蓝牙执行 |
| `./hanyin feed <点数>` | 正送纸指定点数（默认 120），同样支持无服务直连回退 |
| `./hanyin calibrate` | 打印单页 `1..12` 校准刻度（供照片分析算 `D`） |
| `./hanyin demo` | 直连打印内置图文混排测试标签 |
| `./hanyin print` | 直连打印自定义 `--text` / `--image` / `--native` 任务 |
| `./hanyin preview` | 仅本地渲染预览 PNG，不连接蓝牙 |
| `./hanyin letter` | 网友来信 API：蓝牙打印服务 + `127.0.0.1:8080` JSON API。支持 `--api-port`、`--to`、`--max-chars`、`--rate`、`--daily`、`--daily-ip`、`--archive`、`--cors`、`--no-print`、`--postmark-region`、`--postmark-office`、`--no-postmark`（见[网友来信 API](#网友来信-api)） |

通用选项：

- `--name <前缀>`：指定蓝牙名称前缀（默认匹配 `HM-A300` / `A300E` / `HPRT`）。
- `--width <点数>`：打印宽度点数（默认 `576`，80mm 纸卷的 72mm 可打印宽度）。字号/排版也以此宽度计算。
- `--port <端口>`：本机 TCP 服务端口（默认 `19100`）。
- `--label-paper`：标签纸模式（任务末尾使用 `FORM` 定位缝隙）；默认连续收据纸模式（仅 `PRINT`）。

常用可调参数（原生中文排版相关）：

- 字体编号 `--font` / JSON `"font"`（依据官方 SDK 头文件）：
  - `7`（默认）：中文 `24×24`、英文 `12×24`，实测汉字字距 `24` 点、ASCII `12` 点，80mm 纸单行约容纳 22 个汉字（含时间戳前缀）。
  - `4`：中文 `32×32`、英文 `16×32` 大字体（适合标题）。
  - `3`：中文 `20×20`、英文 `10×20` 小字体（适合更密集日志）。
- `tail_feed`：每条任务后额外正送纸的点数（通过在位图后补真实白行 / 增加页高实现，绝不回退）：
  - `0`（默认）：紧凑连续流，内容之间只留排版自身的小间距。
  - 设为 `tear_feed` 的值：每次打完自动送到可撕位置（适合每打一条撕一张的场景）。

---

## 本机 TCP 与 JSON 协议

地址：`127.0.0.1:19100`（仅本机回环）。协议为**换行分隔文本**：每发一行以 `\n` 结尾的请求，服务返回一行以 `\n` 结尾的响应。同一连接可以连续发送多行请求。

返回格式：

- 成功：`OK <描述>`（如 `OK log 12 chars`）
- 失败：`ERR <原因>`（如 `ERR printer not connected`、`ERR unsupported request`）
- 设置项：返回 `OK tail_feed=0` / `OK tear_feed=94`

### JSON 请求字段一览

| JSON 示例 | 作用 |
|---|---|
| `{"text":"日志内容"}` | 打印原生中文日志（默认字体 `7`、带行首时间戳） |
| `{"text":"内容","font":4,"timestamp":false}` | 指定字体、关闭行首时间戳 |
| `{"text":"自定义字体","raster":true,"font_size":24}` | 走位图渲染（本地 PingFang SC 字体 + 抖动） |
| `{"image":"/abs/path.png","width":576,"threshold":140}` | 打印图片位图（`threshold` 可选，默认 Floyd–Steinberg 抖动） |
| `{"tear":true}` | 正送纸默认 `tear_feed` 点数 |
| `{"tear":true,"dots":100}` | 正送纸指定点数 |
| `{"feed":120}` | 正送纸指定点数 |
| `{"set_tear_feed":94}` | 修改服务当前 `tear_feed` 默认值（立即生效，不打印） |
| `{"set_tail_feed":0}` | 修改服务当前 `tail_feed` 默认值（立即生效，不打印） |
| `{"cpcl_hex":"..."}` | 发送原始 CPCL 字节流（十六进制字符串；高级/调试用途） |

文本任务（包括 JSON 里的 `text`、`image`）支持通用可选键 `"tail_feed": <整数>` 来覆盖这一次任务的 `tail_feed`。

> 注意：`set_*` 只修改**当前进程内存中的默认值**。若希望服务重启后仍使用特定参数，请把参数写进启动命令，例如 `./hanyin serve --tail-feed 0 --tear-feed 94`。

---

## 网友来信 API

一个“棉花糖”式的小服务：网友通过任意独立前端（或 curl）把信提交到本机 API，服务端按**经典英文抬头信**排版——左上角发送人、其下右侧对齐的接收人、再往下是正文与署名——文字全部使用**打印机原生点阵字体**（`COUNTRY CHINA` + GB18030 `TEXT`），右上角再盖一枚按中国邮政日戳国标版式渲染的**邮戳**（唯一的位图元素），然后直接送到热敏打印机，每封信结尾自动送到撕纸口，撕下来就能读。一封信约 10 KB 指令，BLE 写入 1–4 秒。

前端完全独立（纯静态站即可，API 默认带 `Access-Control-Allow-Origin: *`），本仓库只负责**渲染、校验、限流和打印**。

### 启动

```bash
# 正式：同时拉起蓝牙打印服务 + API（API 默认只绑 127.0.0.1:8080）
./hanyin letter --to 你的名字          # 等价于 make letter --to 你的名字

# 试运行：不连打印机、不打印（也无需蓝牙权限），只走校验 / 限流 / 存档，方便先接前端
./hanyin letter --no-print --to 你的名字

# 暴露到公网。Funnel 会把客户端 IP 放进 X-Forwarded-For，按 IP 限流依赖它
tailscale funnel --bg 8080
```

启动后每封信同时存档为 `./letters/NNNN.json` 与 `NNNN.png`（已在 `.gitignore`），编号与“今日已寄数量”在重启后延续。打印机离线时提交的信进入内存邮筒，BLE 重连后按顺序补打。

### 接口

| 方法 | 路径 | 说明 |
|---|---|---|
| `GET` | `/`、`/llms.txt` | **给 Agent 看的说明书**：自包含的 Markdown——这是什么、怎么寄、字段、限额、礼节，限额与默认值从运行配置实时生成。把这个链接发给任何 Agent，它读完就能寄信 |
| `GET` | `/openapi.json` | OpenAPI 3 描述（servers 带公网地址） |
| `POST` | `/api/letter` | 提交一封信。请求体 `{"from":"发送人","to":"接收人","body":"正文","postmark":{"region":"…","office":"…","serial":"…"}}`，除 `body` 外均可省略 |
| `POST` | `/api/preview` | 用与打印**同一份版式元素表**（断行、坐标）模拟原生字体的 1-bit 预览 PNG；字形为近似，位置与断行与纸面一致。宽松模式：超长截断、空正文显示占位提示，适合前端边输入边预览 |
| `GET` | `/api/status` | 打印机在线状态、今日已寄 / 排队数、默认收件人、邮戳默认值、各项限额、文档链接 |
| `GET` | `/healthz` | 存活检查 |
| `OPTIONS` | 任意路径 | CORS 预检（204） |

`postmark` 对象可选：调用方（人或 Agent）可以指定邮戳里的文字——`region` 上环地名（≤ 6 字）、`office` 下环局所名（≤ 5 字，拉丁字母与数字同用压缩等线体）、`serial` 日戳序号（1–3 位字母数字）；省略的字段用 `--postmark-region` / `--postmark-office` 的默认值。服务端只做长度与字符校验，保证弧线不越过水平轴、渲染不出界。响应的 `letter.postmark` 回传实际使用的值。

`POST /api/letter` 成功响应，任务进入串行打印队列后**立即返回**（写入结果见服务日志与 `/api/status`）：

```json
{"ok":true,"id":42,"state":"printing","queued":0,
 "letter":{"from":"阿禾","to":"sky","body":"见字如面。","date":"2026-12-30T12:23:06Z"}}
```

- `200 state=printing`：打印机在线，正在打印；`202 state=queued`：打印机离线，已排队，上线后自动补打；`--no-print` 下为 `200 state=dry-run`。
- `letter` 回传的是**服务端规范化之后**的内容（去掉 emoji / 控制字符、补默认发送人与接收人），前端用它再调 `/api/preview` 即可显示与纸面一致的“已寄出”效果。
- 文档里的 Base URL 按请求头推导：经 Funnel 时取 `X-Forwarded-Host` / `X-Forwarded-Proto`（`*.ts.net` 一律按 https），本机直连就是 `http://127.0.0.1:8080`。

错误码：`400` 字段不合法（`{"ok":false,"error":"信件内容不能为空"}`，文案可直接展示）；`429` 触发限流（附 `retry_after` 秒数）；`405` / `404`。

### 校验与限额

| 规则 | 默认 | 参数 |
|---|---|---|
| 发送人 / 接收人长度 | 最多 16 字；发送人为空 → `匿名网友`，接收人为空 → `--to` | — |
| 正文长度 | 最多 500 字（约 23 行，≈14 cm 纸） | `--max-chars` |
| 同一访客两封最小间隔 | 60 秒 | `--rate` |
| 同一访客每天 | 3 封 | `--daily-ip` |
| 全天总量 | 50 封 | `--daily` |
| 全局最小间隔 | 3 秒 | — |

“每天”按本机时区的自然日计算；同一访客同时命中多条规则时，优先提示与其自身相关的那条。访客 IP 取 `CF-Connecting-IP` → `X-Forwarded-For` 第一跳 → 连接对端地址，因此请保持默认的回环绑定、只经 Funnel 暴露，避免直连伪造 `X-Forwarded-For` 绕过按 IP 的限额。

版式全部使用打印机原生字库（GB18030），因此彩色 emoji、GBK 以外的生僻字与符号（含 ZWJ 组合、肤色修饰、国旗）没有字形可用，会在校验时整段剔除；`①`、`♂` 这类 GBK 符号保留。预览与打印走同一套断行、坐标和剔除逻辑。

```bash
curl -s localhost:8080/api/status
curl -s -X POST localhost:8080/api/letter -H 'Content-Type: application/json' \
  -d '{"from":"阿禾","body":"见字如面。\n今天路过一家旧书店，想起你。"}'
curl -s -X POST localhost:8080/api/preview -H 'Content-Type: application/json' \
  -d '{"from":"阿禾","body":"预览"}' -o preview.png
```

### 排版（打印机原生字体）

| 元素 | 原生字体 | 位置 |
|---|---|---|
| `No. NNNN` | font 7（ASCII 12×24） | 左上首行 |
| 发送人 | font 4（CJK 32×32，放不下时用 font 7 折行） | 编号下方左对齐 |
| 英文长日期 | font 7（ASCII 12×24） | 发送人下方 |
| 邮戳 | 位图，见下节 | 右上角，Φ24 mm |
| `致 接收人` | font 7（CJK 24×24 / ASCII 12×24） | 邮戳下方，右对齐 |
| 正文 | font 7，行距 36 点，段距 / 空行 16 点 | 左边距 30 点 |
| `—— 发送人` | font 7 | 正文后右对齐 |
| 页脚「一封来自互联网的信」 | font 7 | 虚线下居中 |

断行按实测字宽（CJK 24 / ASCII 12）计算，中文避头尾、英文按词换行、超长单词按字拆分（`CPCL.wrapNative`，与日志打印共用）。左右边距各 30 点；每封信结尾追加 `tear_feed` 点白行走纸到撕纸口，默认即可逐封撕下。版式是一张 `LetterLayout` 元素表，`Letter.printJob` 把它编成 `TEXT` / `LINE` 指令，`Letter.render` 用同一张表画出预览。

### 邮戳

按现行国标 **YZ/T 0184—2022《邮政日戳技术条件》** 的普通日戳版式渲染，Φ24 mm（标准 25 ± 1 mm）；环线、字号、字距和文字带半径不是照抄国标刀口，而是用 `tools/postmark_compare.py` 对 5 枚真实日戳（Wikimedia Commons，CC0/CC BY/CC BY-SA）逐像素对齐量出来的：

| 戳面位置 | 内容 |
|---|---|
| 上环（弧排，长仿宋） | 地名 → 默认「中国邮政」，`--postmark-region`（最多 6 字） |
| 中部（压缩粗等线数字） | `YYYY.MM.DD.HH`，取信件寄出时间（本机时区） |
| 下环（弧排） | 局所名 → 默认「泰达MSD」（天津滨海泰达 MSD 那个所），`--postmark-office`（最多 5 字）；拉丁字母与数字同用压缩等线体 |
| 紧随局所名 | 日戳序号「1」 |

每个字沿圆弧单独旋转、字顶指向圆心或圆外，这是原生字体做不到的，所以邮戳是整封信唯一的位图（`EG` 局部贴图，约 9 KB）；中文用系统的华文仿宋纵向拉伸 1.33× 成长仿宋，数字用 DIN Condensed Bold 压缩成钢戳的窄等线（真实日戳的数字笔画约 1.75 点，低于热敏打印稳定输出的下限，压缩细体会按像素对齐随机断笔，因此数字略重于真戳），二值化阈值偏向出墨以保证中文细线连续。`--no-postmark` 不盖章。

复测：`make && ./hanyin letter --no-print --api-port 18090 &`，`POST /api/preview` 后裁出 (352, 12) 起的 192×192，跑 `python3 tools/postmark_compare.py ours.png 参考图…`，输出指标表与 overlay / xor 图到 `build/postmark-compare/`。

---

## 校准打印头到撕纸口的距离

### 为什么需要这个参数？

热敏打印头是装在机器内部的，撕纸刀（或蓝色挡条上沿）在打印头下游约 **10mm（约 80–100 点）** 的位置。打完一段内容后，最后几毫米的文字会停在这段“机内暗区”里，手够不着也撕不下来。

- **`tear` 的作用**：打印少量纯白色 `EG` 行把纸往前推，把最后一行送到蓝边/撕纸口。送太少（例如 `76` 点在 `D=78` 的机器上）最后一行还贴着蓝边内侧；送太多则尾部留白变大。
- **`tail_feed` 的作用**：在每次打印任务的位图末尾附带固定行数的白行，让每次任务结束就停在可撕位置（代价是任务之间多出这段白边）。

不同机器/固件/纸卷厚度下 `D` 略有差异，所以提供了一套可重复的校准流程。

### 校准步骤

前置条件：打印机面板「停止位置」为 `0`，纸类型为「收据」。如果服务正在运行也可以直接跑（会自动走常驻服务发送）。

1. 打印单页校准刻度：

   ```bash
   ./hanyin calibrate
   ```

   它会打印一列带数字编号的短刻度 `1` 到 `11`，最下面是贯通宽度的 **`12-END`** 粗黑标记，然后走纸停止。**这一页是同一个任务打出来的**，刻度之间严格间隔 `80` 点，页尾紧贴 `12` 号刻度、打印结束时停在热敏打印头上。

2. **不要撕纸**，把纸轻轻拉平，用手机正对纸面拍一张照片（HEIC/JPG/PNG 均可），要求画面里同时清楚看到：
   - 若干相邻的编号刻度线（最好能看清编号数字，例如 `5` 到 `11`）；
   - 底部**蓝色挡条**（蓝色上沿就是脚本的定位基准）。

3. 找出刻度短线的像素范围并运行分析脚本（也可以先用 `--list-bands` 查看横向暗线位置）：

   ```bash
   # 先查看某一段 x 区间里所有横向暗线的像素 y 坐标，方便确定参数
   python3 tools/calibrate_photo.py 照片.HEIC --list-bands 680 900

   # 正式计算（--tick-band 选刻度线上避开左竖脊和右侧数字的一段 x 区间；
   # --ks 对应这些刻度从上到下的真实编号；--y-range 上界避开蓝边上方阴影）
   python3 tools/calibrate_photo.py 照片.HEIC \
     --tick-band 680 900 \
     --ks 1,2,3,4,5,6,7,8,9,10,11 \
     --y-range 850 3312 \
     --margin 16
   ```

   参数说明：
   - `--tick-band X0 X1`：刻度短线覆盖的像素 x 区间。脚本只统计这一段里的横向暗线，因此选“刻度线中间的一段”，避开左侧竖线（约刻度左端）和右侧数字文字。
   - `--ks`：你框选范围内暗带从上到下对应的刻度编号（用图上印刷的数字核对，例如只框到了 `5..11` 就传 `5,6,7,8,9,10,11`）。数量必须与检测到的暗带数一致。
   - `--y-range Y0 Y1`：搜索刻度的 y 像素区间；建议把 `Y1` 停在蓝边上方阴影之前，避免纸弯折阴影被误识别成一条刻度。
   - `--margin <点数>`：在精确距离 `D` 之上再加多少“易撕余量”（约 8 点 ≈ 1mm）。想刚好到蓝边传 `0`，想多露 2mm 方便捏着撕传 `16`。
   - `--auto`：自动搜索刻度区域的便捷尝试；如果识别不对，用显式 `--tick-band` / `--ks` 最准确可靠。

   脚本会自动在靠近蓝边的平直刻度里挑选**线性拟合残差最小**的局部窗口（排除弯曲透视段），输出：

   - `D_打印头到蓝挡条上沿_点数`：精确距离 `D`
   - 拟合最大残差（正常应在 1 点以内）
   - 可直接复制执行的应用命令

4. 把算出的参数应用到正在运行的服务：

   ```bash
   ./hanyin send '{"set_tear_feed":94}'   # 换成脚本算出的点数
   ```

   下次启动服务时用 `--tear-feed` 固化即可。

---

## 原理与逆向笔记

本项目在实机上验证并固化了以下非显而易见的细节，供二次开发参考：

1. **不要刷固件也能打任意图像和中文**：HM-A300E 原生 CPCL 固件同时支持 `EG` 位图和 `COUNTRY CHINA` + GB18030 原生中文 `TEXT`。
2. **`PRESENT-AT` 与面板「停止位置」**：官方 `PTCommandCPCL` 有 `cpclTurnOnPrintStatusCallBack:`（`1B 1B 31 01`）、`cpclPaperTypeWithType:`（4 字节 `1B 63 30 <type>`）、自检页命令（`! UTILITIES` / `R-SELFPRINT` / `PRINT`）。面板“停止位置”对应 `PRESENT-AT length delay`：打印后前送 `length`，下一任务开始前回退 `length`。
3. **连续收据模式不要用 `FORM`**：CPCL 手册定义 `FORM` 为“切换到下一页顶部”，配合 `SETFF` 会做页顶对齐走纸，在卷纸上多吐一段空白纸。收据连续流只用 `PRINT` 作为任务结束即可按页高 `height` 走纸；标签纸模式保留 `FORM`。
4. **本机固件忽略 `POSTFEED`**：无论单独发还是放在 `FORM` 后都不走纸。所有额外送纸都通过**页高/位图真实行数**实现。
5. **纯空白非 `EG` 标签页走纸量不稳定**：用 `! 0 200 200 N 1 ... FORM PRINT` 发一个没有任何对象的空标签时，走纸量会偏离 `N`。改为发送 **`EG 1 N 0 0` + `2*N` 个 ASCII `'0'`**（1 字节宽全白位图，`height=N`）后，既精确走 `N` 点行，又只需约 200 字节负载。
6. **GB18030 编码常量**：macOS `CFStringConvertEncodingToNSStringEncoding` 对应 GB18030 的常量是 **`0x0632`**（`kCFStringEncodingGB_18030_2000`），不是 `0x0630`（后者无效、返回 `nil` 数据，会生成空 `TEXT` 指令打出白纸）。
7. **原生中文字体与字宽**：`TEXT font rotation x y <GBK>` 语法中 `font=7` 为中英 24×24/12×24 点阵（实测字步进汉字 `24` 点、ASCII `12` 点），`font=4` 为 32×32/16×32。字库为实心点阵，比本地抗锯齿+抖动位图更清晰，且单条负载从 ~13KB 降到 ~200B，速度快 30 倍以上。
8. **换行避头尾（kinsoku）**：换行时若下一个字符是 `。，、；：？！）】》,.;:!?` 等收尾标点，将它并回上一行末尾，避免单独标点掉行。
9. **状态上报**：发送 `1B 1B 31 01` 开启实时状态后，`FF01` 会收到 `0xCC` 开头的帧（例如 `cc 00 ...` 表示 `0xCC00` 正常/空闲）。
10. **CoreBluetooth 线程模型**：`CBCentralManager` 放在独立串行 `DispatchQueue` 上运行，主线程/任务队列阻塞等待带响应写入信号量时不会阻塞 `didWriteValueFor` 回调，避免死锁；连接初始化只发即时 ESC 指令，不发 `! UTILITIES ... PRINT`（后者会触发跨连接纸面重定位导致首条叠字）。

---

## 常见问题

**Q: `serve` 起来了，但 `send` 报 `ERR printer not connected`？**
打印机可能没开机、蓝牙未开启，或刚断线正在 1.5 秒重连窗口内。看服务终端日志确认 `[BLE] 打印机就绪` 后再提交。服务内部的任务队列只会在 `printer.connected == true` 时出队打印；如果在断线期间提交，当前实现会直接返回 `ERR printer not connected`，不会积压旧日志。

**Q: `./hanyin demo` 或 `./hanyin print` 提示连接失败？**
常驻服务 `serve` 正在占用 BLE 连接。要么改用 `./hanyin send` 走服务提交，要么先停止服务再直连。

**Q: 想打印标签纸（带缝隙不干胶）？**
给 `serve` 或 `print` 加 `--label-paper`（驱动切 `ESC c 0 1` 并在任务末尾用 `FORM` 定位缝隙），并按标签实际高度调整内容高度，必要时先用官方自检页校准纸张。

**Q: 我想切到 TSPL 指令集？**
本驱动面向原生 **CPCL** 固件。汉印官方可通过售后提供 TSPL 固件并刷机切换（见 `nadirvishun/printer-tspl-cpcl` 的实机说明）。刷机有风险，且需使用与型号严格匹配的固件（`A300` / `A300E` / `A300S` 不能混刷）。

---

## 致谢与参考

逆向和实现过程中参考了以下公开资料与开源项目，在此致谢：

- [HPRT HM-A300E 官方产品页](https://www.hprt.com/Product/Mobile-Receipt-Printer-HM-A300E.html) 与 [HPRT 下载中心（Windows 驱动 / Utility）](https://www.hprt.com/)
- [michaelrsweet/lprint](https://github.com/michaelrsweet/lprint)：其中的 `cpcl_hma300e-203dpi` 驱动确认了 HM-A300E 的 CPCL 指令集属性。
- [304164084/HM-A300-printerDemo](https://github.com/304164084/HM-A300-printerDemo)：内含汉印官方 `PrinterSDK.framework`（Mach-O 二进制与头文件），本项目从中核对了 `PTCommandCPCL` 指令格式、GB18030 编码、纸类型指令与 `0xCC` 状态回调。
- [nadirvishun/printer-tspl-cpcl](https://github.com/nadirvishun/printer-tspl-cpcl)：在 HM-A300E 上实测了 `FF00`/`FF02` 直连通道和 CPCL/TSPL 封装。
- [codyray2015/printer-driver-hprt-cpcl](https://github.com/codyray2015/printer-driver-hprt-cpcl)：针对 HM-A300 系列的 Linux CUPS CPCL 驱动，`EG` 位图方案参考了它的格式。
- [Zebra CPCL Programming Manual](https://www.zebra.com/content/dam/support-dam/en/documentation/unrestricted/guide/software/cpcl-pm-en.pdf)：CPCL 语言参考。

---

## 许可证

本项目以 [MIT License](LICENSE) 开源。
