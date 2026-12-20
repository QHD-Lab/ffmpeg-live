# ffmpeg-live

面向 QHD Live Helper（SRT、RTMP、RTSP 网络流输入与离线导入转换）的纯 LGPL FFmpeg 动态库构建仓库，仅构建 macOS `arm64` 原生产物。

This software uses code of [FFmpeg](https://ffmpeg.org) licensed under the [LGPLv3](https://www.gnu.org/licenses/lgpl-3.0.html) (configurable to [LGPLv2.1](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html) via `versions.env`), and its corresponding source code can be downloaded from the [Releases](https://github.com/QHD-Lab/ffmpeg-live/releases) page (and each GitHub Actions build artifact) next to the binaries.

## 用途

QHD Live 需要随包分发不含 GPL 与 nonfree 组件的 FFmpeg 动态库，隔离运行于独立的 Helper 进程（绝不链接进主应用 `QHD Live.app` 或导播引擎 `qhd-live-engine`）。本仓库参考 [QHD-Lab/ffmpeg-min](https://github.com/QHD-Lab/ffmpeg-min) 的脚手架做法，但保持独立，不改变 `ffmpeg-min` 面向 iCrew 的最小静态构建定位。

当前版本启用了 V1 所需的白名单分组（`ENABLED_GROUPS="core srt rtmp rtsp import"`，`FFMPEG_EXTRA_VERSION=qhd.3`）：

- 网络流输入（供 `qhd-live-stream-input`，QHD Live PRD 4.2A）：SRT（含 AES 加密）、RTMP/RTMPS（含 Enhanced RTMP，如 HEVC）、RTSP/RTSPS 拉流（TCP 交错与 UDP，支持 URL 内 Basic/Digest 鉴权）。三者共用静态 OpenSSL 3 LTS。
- 离线导入转换（供 `qhd-live-importer`，PRD IN-09）：只做解封装与解码，覆盖 MKV、WebM、WMV、WMA、FLV、MXF、AVI、DNxHD/DNxHR 与旧式带透明通道视频；VP8/VP9 用静态 `libvpx`（只开解码），AV1 用静态 `dav1d`。

FFmpeg 只负责网络传输、封装与解码，**不开任何软件编码器，也不为导入开任何封装器**；推流与转码编码由 Helper 调用 Apple VideoToolbox / AudioToolbox 完成。HLS / HTTP-FLV 保持在 V2，未启用。

## 产物与组件清单

构建产出位于 `out/darwin-arm64/`（同时打包为 `out/ffmpeg-live-darwin-arm64.tar.gz`）：

- **动态库**：`libavformat`、`libavcodec`、`libavutil`、`libswresample`、`libswscale`（导入转换做像素格式转换用；网络流 Helper 只需前四项），另含 `libavfilter`（仅因 `ffmpeg` 命令行工具依赖它），所有动态库的 `install_name` 均为 `@rpath/lib<name>.<major>.dylib`，首条 `LC_RPATH` 为 `@loader_path`（支持 Hardened Runtime 下从任意目录 `dlopen` 解析同目录依赖库）。
- **命令行工具**：链接上述动态库的 `ffmpeg` 与 `ffprobe`，`LC_RPATH` 设为 `@executable_path/../lib`。
- **头文件与 pkg-config**：`include/` 与完全可重定位的 `lib/pkgconfig/*.pc`（不含构建机路径）。
- **外部依赖静态并入**：OpenSSL 3 LTS 与 `libsrt` 静态并入 `libavformat`，`libvpx` 与 `dav1d` 静态并入 `libavcodec`；`zlib` 使用 macOS 系统自带的 `/usr/lib/libz.1.dylib`。所有 `.dylib` 与可执行文件的 `otool -L` 仅依赖 `@rpath/lib*.dylib`、`/usr/lib/*` 与 `/System/Library/*`，不含任何 Homebrew 或非系统路径。
- **不签名**：本仓库产物保持未签名状态，由 QHD Live 在本地开发或正式打包时按对应团队证书同团队重签。

| 当前已启用（`core srt rtmp rtsp import`） | 当前未启用 / 明确排除 |
|---|---|
| `core`：`file` / `pipe` 协议、`null` 封装、`VideoToolbox`（`h264_videotoolbox`、`hevc_videotoolbox`、`h264` / `hevc` 硬件解码加速）、`AudioToolbox`（`aac_at`）、最小 `h264` / `hevc` / `aac` 解码器与解析器、`h264_mp4toannexb` / `hevc_mp4toannexb` / `extract_extradata` 码流过滤器与基础滤镜 | 任何 GPL 或 `nonfree` 组件（不传 `--enable-gpl`、`--enable-nonfree`） |
| `srt`：`libsrt` 协议（含 AES 加密，OpenSSL 3 LTS 后端）、`mpegts` 封装与解封装、`aac_latm` 解析器、`h264_metadata` / `hevc_metadata` 码流过滤器 | 除 `core` 三个 VideoToolbox / AudioToolbox 编码器外的**任何编码器**（含 `libvpx` 编码、`x264`、`x265`、`Xvid`、`fdk-aac`） |
| `rtmp`：`--enable-openssl`（复用静态 OpenSSL 3 LTS）、`tcp` / `tls` / `rtmp` / `rtmps` 协议、`flv` 封装与解封装（支持 H.264 + AAC 及 Enhanced RTMP `hvc1` HEVC）、`aac_adtstoasc` 码流过滤器（供 MPEG-TS ADTS AAC 直接 `-c copy` 进入 FLV） | 过时 RTMP 变体（`rtmpt`、`rtmpts`、`rtmpe`、`rtmpte`）、`DeckLink` |
| `rtsp`：`tcp` / `udp` / `rtp` / `tls` 协议，`rtsp` / `sdp` / `rtp` 解封装（RTSP 客户端拉流，TCP 交错或 UDP，`rtsps://` 复用静态 OpenSSL，URL 内 `user:password@` 走 Basic / Digest 鉴权）；H.264 / HEVC / AAC 的 RTP 解包在 `rtpdec` 内，解析器与解码器复用 `core` | `rtsp` / `rtp` 封装（不推 RTSP、不做 RTSP 服务端）、HLS / HTTP-FLV（V2，预留分组 `hls_httpflv`） |
| `import`：`matroska`（MKV / WebM）、`asf`（WMV / WMA）、`flv`、`mxf`、`avi`、`mov` 解封装；视频解码 `libvpx`（VP8 / VP9，含 WebM 透明通道）、`libdav1d`（AV1）、`wmv1` / `wmv2` / `wmv3` / `vc1`、`dnxhd`（DNxHD / DNxHR）、`prores`、`mpeg4` / `msmpeg4v2` / `msmpeg4`（v3）、`mpeg2video`、`mjpeg`、`dvvideo`、`flv`（Sorenson H.263），旧式透明通道 `qtrle` / `png` / `rawvideo` / `vp6` / `vp6f` / `vp6a`；音频解码 `wmav1` / `wmav2` / `wmapro`、`vorbis`、`opus`、`flac`、`ac3` / `eac3`、`mp3float` / `mp2float` 与常见 PCM；对应解析器；`libswscale`；系统 `zlib`（PNG 解码与压缩 Matroska / MOV 头需要） | 导入分组不开任何编码器与封装器（转码由 VideoToolbox / AudioToolbox 负责，写文件由 Helper 负责）；FFmpeg 原生 `vp8` / `vp9` / `av1` 解码器（统一走 `libvpx` / `dav1d`） |
| 配置自动带入（`configure` 依赖，不可单独关闭）：`rtsp` 解封装带入 `http` 协议（RTSP over HTTP 隧道）与 `rtpdec` 所需的 `asf` / `mov` / `mpegts` / `rm` 解封装；`mpegts` 封装带入 `adts` / `latm` 封装；开启 `zlib` 后 `rtmp` 会编入可选的 SWF 校验解压（Helper 不使用 `rtmp_swfverify`） | `ffplay`、`libavdevice`；预留未启用分组：`hls_httpflv`、`rist`、`whip` |

完整的 FFmpeg `configure` 参数记录在产物目录的 `ffmpeg-live-darwin-arm64.configure.txt`（与 `ffmpeg -buildconf` 一致），构建脚本逻辑见 [scripts/lib.sh](scripts/lib.sh)。

**组件白名单（唯一来源 [scripts/components.allow](scripts/components.allow)）**：按分组列出每类组件（开关与外部库、协议、封装、解封装、编码器、解码器、解析器、码流过滤器、滤镜、硬件加速）的允许集合，分「显式请求」和「configure 自动带入」两种。`check-linkage.sh` 要求 `configure.txt` 的显式请求与之**完全一致**，出现其他 `--enable-<类别>=` 列表也判失败；`smoke.sh` 要求构建出的 `ffmpeg` 实际注册的协议、封装、解封装、编解码器、码流过滤器与滤镜与「显式 + 自动」集合完全一致，并对 `-buildconf` 做同样的显式核对。`scripts/test-components.sh` 对每一类各注入一个违规组件做回归测试（CI 每次运行）。改 `scripts/lib.sh` 的组件开关时须同步改白名单。

### 下游 Helper 集成要点（RTSP 与导入）

- **RTSP 协议白名单与输入格式**：打开 RTSP 流时显式指定输入格式 `rtsp`，并设置 `protocol_whitelist=rtsp,rtp,tcp,udp,tls`（PRD 4.2A），使配置自动带入的 `http` 与本地 `file` 协议在运行期不可达；传输方式用 `rtsp_transport`（`tcp` 推荐，或 `udp`），读写超时用 `timeout`（微秒）。
- **RTSP 凭据只在内存里**：用户名与密码随 URL（`rtsp://user:password@host/...`）或选项在内存中交给 `avformat_open_input`，FFmpeg 按服务端质询自动选 Basic 或 Digest。注意 `av_dump_format()`（以及 `ffmpeg` 命令行的 `Input #0 ... from '<URL>'` 输出）会原样打印 URL 中的凭据，Helper 不得调用它，也不得把输入 URL 写入日志、心跳或诊断包。
- **RTSPS**：与 RTMPS 相同，静态 OpenSSL 不读系统钥匙串，须显式传入 `tls_verify=1` 与 `ca_file`（见下文）。
- **导入解码器选择**：VP8 / VP9 只编入 `libvpx` 解码器（名称 `libvpx` / `libvpx-vp9`），AV1 只编入 `libdav1d`，按编码 ID 查找解码器时会自动选中；`libvpx` 会把 WebM 透明通道解成 `yuva420p`。像素格式转换可用 `libswscale`，再交给 VideoToolbox 编码。

## RTMPS TLS 校验、根证书与构建路径说明

以下结论均基于本仓库锁定的 FFmpeg `9.0.2` 与 OpenSSL `3.5.10` 源码核查及本机实测得出，供后续 QHD Live RTMP Helper 集成时直接遵循。

### 1. FFmpeg 9.0.2 的 `tls` / `rtmps` 默认校验行为

- **默认开启证书与主机名校验**：核查 FFmpeg `9.0.2` 的 `libavformat/tls.h`（`FF_TLS_CLIENT_OPTIONS`），`tls_verify`（及其别名 `verify`）的默认值为 `1`（`{ .i64 = 1 }`），而非早期版本中的 `0`。
- **实际校验内容**：`libavformat/rtmpproto.c` 打开 `rtmps://` 时会将 `AVDictionary` 选项原样交给底层 `tls` 协议；`libavformat/tls_openssl.c` 在 `verify=1` 时启用 `SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT`，并在非监听客户端模式下通过 `SSL_set1_host`（域名，附加 `X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS`）或 `X509_VERIFY_PARAM_set1_ip`（字面 IP）校验服务端证书 SAN，且对非字面 IP 发送 SNI（`SSL_set_tlsext_host_name`）。（注：FFmpeg `9.0.2` 自带的 `doc/protocols.texi` 仍残留「OpenSSL 后端不校验主机名」的旧说明，以源码和本仓库冒烟实测为准。）
- **Helper 集成要求**：尽管 `9.0.2` 默认 `tls_verify=1`，但由于静态 OpenSSL 不会读取 macOS 系统钥匙串，不提供 `ca_file` 时连接公网 RTMPS 会直接以 `certificate verify failed` 失败。QHD Live RTMP Helper **必须显式传入 `tls_verify=1` 与有效的 `ca_file`**（既消除跨版本默认值变化风险，也确保根证书信任源明确受控）。

### 2. 静态 OpenSSL 3 在用户机器上的根证书查找路径与建议

- **查找逻辑**：核查 OpenSSL `3.5.10` 源码（`crypto/x509/x509_d2.c`、`by_file.c`、`by_dir.c`、`x509_def.c`），当未指定 `ca_file` 时，`SSL_CTX_set_default_verify_paths` 仅按以下顺序查找 PEM 格式根证书：
  1. 环境变量 `SSL_CERT_FILE` 与 `SSL_CERT_DIR`；
  2. 未设置环境变量时，回退至编译期写入的 `OPENSSLDIR/cert.pem` 与 `OPENSSLDIR/certs`（本仓库构建为 `/opt/ffmpeg-live/ssl/cert.pem` 与 `/opt/ffmpeg-live/ssl/certs`，普通用户机器上不存在）。
- 静态 OpenSSL **不会**调用 macOS `Security.framework` 或读取系统钥匙串，因此未传 `ca_file` 时默认安全失败（fail-closed）。
- **可行方案对比与建议**：
  - **方案 A（推荐）：Helper 通过 macOS `Security.framework` 导出系统根证书并传给 `ca_file`**。Helper 启动（或建连前按需刷新）时，使用 `SecTrustCopyAnchorCertificates`（按需结合管理员/用户信任域 `SecTrustSettingsCopyCertificates`）将系统信任的根证书导出为 PEM，写入应用私有临时目录（权限 `0600`，退出时清理），将该文件路径传给 FFmpeg 的 `ca_file` 选项。优点是自动跟随 macOS 系统根证书更新与企业私有 CA 信任配置，无需随应用手动维护 CA 包。
  - **方案 B（备选）：随 Helper 应用包分发固定根证书集合（如 Mozilla / curl `cacert.pem`）并传给 `ca_file`**。实现最简单、不依赖宿主机状态，但需要随发版持续更新 CA 列表，且无法识别用户在 macOS 钥匙串中手动信任的私有或企业 CA。
  - **不推荐将 `--openssldir` 指向 macOS `/etc/ssl`**：macOS `/etc/ssl/cert.pem` 由系统 LibreSSL 维护且滞后于钥匙串信任策略，`/etc/ssl/openssl.cnf` 也是面向 LibreSSL 的配置，OpenSSL 3.5 自动加载存在兼容与信任漂移风险。
  - **结论**：QHD Live RTMP Helper 优先采用**方案 A**；如需连接使用私有 CA 的内部推流服务器，可在导出 PEM 时追加或按推流目标单独指定对应 CA 文件。

### 3. 构建机路径写入产物的风险与本仓库处理

- 若编译 OpenSSL 时把 `--prefix` / `--openssldir` 设为构建机临时目录，OpenSSL 会把构建机绝对路径写入 `libcrypto.a` 并最终带入 `libavformat.dylib`（`OPENSSLDIR`、`ENGINESDIR`、`MODULESDIR` 及 `buildinf.h` 中的 `compiler_flags`）；同时 CMake 编译 `libsrt` 的源码路径及 FFmpeg `pkgconfig/*.pc` 中的 `Libs.private` 也会残留构建机路径。这会导致两类问题：
  1. **信息泄露**：发布产物暴露构建机用户名、本地目录结构或 CI runner 工作区路径。
  2. **运行时访问异常路径**：OpenSSL 在未传 `ca_file` 或加载默认配置时会尝试访问 `<构建机路径>/ssl/{cert.pem,certs,openssl.cnf}`；普通用户机器上路径不存在导致校验失败，若目标机器恰好存在同名可写目录，甚至可能被本地非预期文件劫持。
- **本仓库处理**：OpenSSL 统一使用固定中性路径 `--prefix=/opt/ffmpeg-live --openssldir=/opt/ffmpeg-live/ssl`（与 FFmpeg `--prefix=/opt/ffmpeg-live` 一致，且已启用 `no-dso no-module` 禁止动态模块加载），通过 `DESTDIR` 安装并改写内部 `.pc` 文件；`libsrt` 传入 `-ffile-prefix-map` 抹除源码绝对路径；产物 `lib/pkgconfig/*.pc` 清理 `Libs.private` 并完全相对化。`scripts/check-linkage.sh` 会自动扫描 `configure.txt`、`lib/pkgconfig/*.pc` 与全部 Mach-O 产物，禁止任何 `/Users/`、`/opt/homebrew/` 或 `/usr/local/Cellar/` 路径残留。

## 版本、核对依据与暂定假设

全部上游源码版本、下载地址、SHA-256 校验值与暂定合规选项统一钉在 [versions.env](versions.env)：

| 组件 | 锁定版本 | 许可 | 核对依据 |
|---|---|---|---|
| FFmpeg | `9.0.2`（`-qhd.3`） | LGPLv3（暂定） | `ffmpeg.org` 官方源码包，SHA-256 与 GPG 验签记录（密钥 `FCF986EA15E6E293A5644F10B4322F04D67658D8`）及 `QHD-Lab/ffmpeg-min` 一致 |
| OpenSSL 3 LTS | `3.5.10` | Apache-2.0 | OpenSSL 3.5 LTS 分支官方 GitHub Release，SHA-256 与官方 `openssl-3.5.10.tar.gz.sha256` 一致 |
| libsrt | `1.5.7` | MPL-2.0 | `Haivision/srt` 官方 `v1.5.7` tag 归档（提交 `899348d8318eb9a3c5a5b6ec43c4a1114288773a`），记录对应源码包 SHA-256 |
| libvpx | `1.17.0` | BSD-3-Clause（附 WebM 专利授权 `PATENTS`） | `webmproject/libvpx` 官方 `v1.17.0` tag 归档（提交 `6df3ec34557879fff673706f4a1d9fbd0f3a6f0e`），上游不发布单独校验文件，记录对应源码包 SHA-256；只编 VP8 / VP9 解码器 |
| dav1d | `1.5.5` | BSD-2-Clause | VideoLAN 官方源码包，SHA-256 与官方 `dav1d-1.5.5.tar.xz.sha256` 一致 |

**暂定假设（待用户与律师最终确认，已在 `versions.env` 中独立成项以便切换）：**

- `LICENSE_MODE=lgplv3`：构建时开启 `--enable-version3`（以兼容 Apache-2.0 许可的 OpenSSL 3）。若最终改为 LGPLv2.1，可在 `versions.env` 将其切为 `lgplv2.1` 并重编。
- `CRYPTO_BACKEND=openssl`：`libsrt` 的 AES 加密与 FFmpeg `tls` / `rtmps` / `rtsps` 共用同一份静态链接的 OpenSSL 3 LTS；后续如需切换加密库（例如 `mbedtls`），只需更新 `versions.env` 与 `scripts/lib.sh` 中的加密后端分支。

## LGPL 许可与源码获取

- 本仓库的构建脚本与测试代码采用 MIT 许可，见 [LICENSE](LICENSE)。
- 构建产出的 FFmpeg 动态库与可执行文件遵循 GNU LGPL（默认 LGPLv3，随构建产物与 Release 附上 `COPYING.LGPLv3` 与 `COPYING.GPLv3`；若切为 `lgplv2.1` 则附 `COPYING.LGPLv2.1`）。
- 静态并入的 OpenSSL 3 遵循 Apache License 2.0（`LICENSE-openssl.txt`），`libsrt` 遵循 Mozilla Public License 2.0（`LICENSE-libsrt.txt`），`libvpx` 遵循 BSD-3-Clause 并附 WebM 专利授权（`LICENSE-libvpx.txt`、`PATENTS-libvpx.txt`），`dav1d` 遵循 BSD-2-Clause（`LICENSE-dav1d.txt`）。下游 `NOTICE` 须一并列出这四项的版权与许可声明。
- 每次 GitHub Actions 构建 artifact 与正式 Release 均同处提供：动态库、头文件、`ffmpeg` / `ffprobe`、`ffmpeg-live-darwin-arm64.tar.gz`、`ffmpeg-live-darwin-arm64.configure.txt`、`SHA256SUMS`、五份对应版本的上游原始源码包（FFmpeg、OpenSSL、libsrt、libvpx、dav1d）、全部本地补丁（如有）以及完整许可证文本。
- 下游分发方（如 QHD Live）须按 FFmpeg 合规要求：与安装包同站提供对应源码、补丁和编译参数；在应用「关于」页、`NOTICE` 与 EULA 中声明使用 LGPL FFmpeg；不得禁止用户逆向或替换 LGPL 动态库。
- **专利说明**：LGPL 不包含音视频编解码专利授权，H.264、HEVC、AAC 等格式的专利合规需由法务在正式发布前独立评估。

## 本机复现构建（macOS arm64）

环境要求：Apple Silicon Mac、Xcode Command Line Tools（`clang`）、`cmake`、`pkg-config`、`meson`、`ninja`（如 `brew install cmake pkgconf meson ninja`；`meson` / `ninja` 仅 `dav1d` 需要）、`perl`、`curl`，以及冒烟测试所需的 `openssl` 与 `python3`。

```sh
# 1. 下载校验源码包并原生构建 macOS arm64 动态库与命令行
./scripts/build-darwin-arm64.sh

# 2. 检查 otool -L 仅含系统库与 @rpath，断言无构建机路径残留、configure 记录不含 gpl / nonfree，
#    且全部组件与 scripts/components.allow 完全一致；再对白名单逐类注入违规做回归测试
./scripts/check-linkage.sh out/darwin-arm64 out/ffmpeg-live-darwin-arm64.configure.txt
./scripts/test-components.sh out/darwin-arm64 out/ffmpeg-live-darwin-arm64.configure.txt

# 3. 运行全量 127.0.0.1 冒烟测试（许可与组件白名单、AES-128 SRT 回环与错密钥拒绝、
#    RTMP 回环、RTMPS 可信/不可信证书与主机名校验、尽力而为 Enhanced RTMP HEVC、
#    RTSP TCP / UDP 拉流与 Digest 鉴权正反例、导入分组逐个 fixture 解码与透明通道核对）
./scripts/smoke.sh out/darwin-arm64
```

**关于 RTMPS 冒烟收端说明**：FFmpeg `9.0.2` 的 `libavformat/rtmpproto.c` 明确拒绝在 `rtmps` 上使用监听模式（`rtmp_listen not available for rtmps`）。因此 `scripts/smoke.sh` 仅在测试阶段临时启动一段基于 Python 3 标准库 `ssl` 的 `127.0.0.1` TLS 终结转发脚本，将解密后的流量转给 `ffmpeg -listen 1 rtmp://127.0.0.1:<port>`；临时测试 CA 与服务端证书在临时目录现做现删，绝不入库也不打印私钥，且不向发布产物引入任何额外依赖。

**关于 RTSP 冒烟服务端说明**：发布产物只开 RTSP 客户端（不开 `rtsp` / `rtp` 封装），而 FFmpeg 的 `-rtsp_flags listen` 只能测服务端收流且需要推流端的 RTSP 封装。因此 `scripts/smoke.sh` 使用仅测试用的 [test/rtsp-server.py](test/rtsp-server.py)（Python 3 标准库，只绑 `127.0.0.1`）：读取 `test/fixtures/h264-aac.ts`，按 RFC 6184 / RFC 3640 打 RTP 包，响应 `DESCRIBE` / `SETUP` / `PLAY`，按客户端请求走 TCP 交错或 UDP，可要求 Digest 鉴权，发完后每路发 RTCP BYE 让客户端正常结束。测试用户名与密码每次随机生成、只存在于权限 `0700` 的临时目录，打印日志前会把密码替换为 `***`。

**关于导入冒烟素材说明**：发布产物没有编码器，无法现场生成 MKV / WMV / MXF 等素材，因此 `test/fixtures/import/` 入库了 16 段极小素材（每段不超过 0.5 秒，合计约 284 KB），由 `test/make-fixtures.sh import` 用完整版 `ffmpeg`（如 Homebrew，仅测试工具）重新生成。冒烟用 `ffprobe -count_frames` 实际解码并核对编码名与帧数（`ffmpeg -f null` 需要 `wrapped_avframe` / PCM 编码器，本构建刻意不开）。没有可用测试编码器的解码器（`wmv3`、`vc1`、`vp6` / `vp6f` / `vp6a`、`dvvideo`、`wmapro`、`msmpeg4v2`、部分 PCM 变体）只核对已编入，未做解码实测。

如需应用补丁，将 `.patch` 文件放入 `patches/` 目录（构建时按文件名顺序执行 `patch -p1`）。如需更换源码版本，在 `versions.env` 中同步更新版本号、URL 与 SHA-256，删除 `build/dl/` 对应旧包后重新执行构建脚本。

## CI 与发布流程

[.github/workflows/build.yml](.github/workflows/build.yml) 仅使用 GitHub 托管的 macOS `arm64` runner（`macos-15`），顶层权限锁定为 `permissions: contents: read`，不使用任何 secret，不进行代码签名，不接入自托管 runner，全部 Action 固定到完整提交 SHA：

- **PR 与 `workflow_dispatch`**：执行构建、`check-linkage.sh`、`smoke.sh`（全部仅绑定 `127.0.0.1`；若虚拟化 CI runner 不支持 `hevc_videotoolbox`，Enhanced RTMP 用例会打印具体原因并跳过），并将 `out/`（含动态库、头文件、`ffmpeg` / `ffprobe`、`configure.txt`、`SHA256SUMS`、五份源码包、补丁与许可证文本）上传为 artifact。
- **`v*` tag 发布**（需人工确认后推送 tag）：自动汇总 artifact、构建脚本归档与 `SHA256SUMS`，发布到 GitHub Release。
