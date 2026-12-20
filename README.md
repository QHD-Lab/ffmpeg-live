# ffmpeg-live

面向 QHD Live Helper（SRT、RTMP 与离线导入转换）的纯 LGPL FFmpeg 动态库构建仓库，仅构建 macOS `arm64` 原生产物。

This software uses code of [FFmpeg](https://ffmpeg.org) licensed under the [LGPLv3](https://www.gnu.org/licenses/lgpl-3.0.html) (configurable to [LGPLv2.1](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html) via `versions.env`), and its corresponding source code can be downloaded from the [Releases](https://github.com/QHD-Lab/ffmpeg-live/releases) page (and each GitHub Actions build artifact) next to the binaries.

## 用途

QHD Live 需要随包分发不含 GPL 与 nonfree 组件的 FFmpeg 动态库，隔离运行于独立的 Helper 进程（绝不链接进主应用 `QHD Live.app` 或导播引擎 `qhd-live-engine`）。本仓库参考 [QHD-Lab/ffmpeg-min](https://github.com/QHD-Lab/ffmpeg-min) 的脚手架做法，但保持独立，不改变 `ffmpeg-min` 面向 iCrew 的最小静态构建定位。

当前版本启用了 V1 传输所需的白名单分组（`ENABLED_GROUPS="core srt rtmp"`，`FFMPEG_EXTRA_VERSION=qhd.2`），覆盖 SRT（含 AES 加密）、RTMP/RTMPS（共用静态 OpenSSL 3 LTS，不新增第三方库）以及 FLV 封装对 Enhanced RTMP（如 HEVC）的支持；实际推流编码由 Helper 调用 Apple VideoToolbox / AudioToolbox，FFmpeg 仅负责封装与网络传输。后续扩展离线导入转换、RTSP、HLS / HTTP-FLV 等能力时，在 [versions.env](versions.env) 和 [scripts/lib.sh](scripts/lib.sh) 中按分组打开对应开关并升级版本。

## 产物与组件清单

构建产出位于 `out/darwin-arm64/`（同时打包为 `out/ffmpeg-live-darwin-arm64.tar.gz`）：

- **动态库**：`libavformat`、`libavcodec`、`libavutil`、`libswresample`（另含 `libavfilter`，因 `ffmpeg` 命令行工具依赖它；SRT / RTMP Helper 仅需加载前四项），所有动态库的 `install_name` 均为 `@rpath/lib<name>.<major>.dylib`，首条 `LC_RPATH` 为 `@loader_path`（支持 Hardened Runtime 下从任意目录 `dlopen` 解析同目录依赖库）。
- **命令行工具**：链接上述动态库的 `ffmpeg` 与 `ffprobe`，`LC_RPATH` 设为 `@executable_path/../lib`。
- **头文件与 pkg-config**：`include/` 与完全可重定位的 `lib/pkgconfig/*.pc`（不含构建机路径）。
- **外部依赖静态并入**：OpenSSL 3 LTS 与 `libsrt` 均静态编译并并入 `libavformat`；所有 `.dylib` 与可执行文件的 `otool -L` 仅依赖 `@rpath/lib*.dylib`、`/usr/lib/*` 与 `/System/Library/*`，不含任何 Homebrew 或非系统路径。
- **不签名**：本仓库产物保持未签名状态，由 QHD Live 在本地开发或正式打包时按对应团队证书同团队重签。

| 当前已启用（`core srt rtmp`） | 当前未启用 / 明确排除 |
|---|---|
| `core`：`file` / `pipe` 协议、`null` 封装、`VideoToolbox`（`h264_videotoolbox`、`hevc_videotoolbox`、`h264` / `hevc` 硬件解码加速）、`AudioToolbox`（`aac_at`）、最小 `h264` / `hevc` / `aac` 解码器与解析器、`h264_mp4toannexb` / `hevc_mp4toannexb` / `extract_extradata` 码流过滤器与基础滤镜 | 任何 GPL 或 `nonfree` 组件（不传 `--enable-gpl`、`--enable-nonfree`） |
| `srt`：`libsrt` 协议（含 AES 加密，OpenSSL 3 LTS 后端）、`mpegts` 封装与解封装、`aac_latm` 解析器、`h264_metadata` / `hevc_metadata` 码流过滤器 | 自动探测到的宿主系统库（`--disable-autodetect`）与外部 `zlib`（SWF 解压不需要） |
| `rtmp`：`--enable-openssl`（复用静态 OpenSSL 3 LTS）、`tcp` / `tls` / `rtmp` / `rtmps` 协议、`flv` 封装与解封装（支持 H.264 + AAC 及 Enhanced RTMP `hvc1` HEVC）、`aac_adtstoasc` 码流过滤器（供 MPEG-TS ADTS AAC 直接 `-c copy` 进入 FLV） | 过时 RTMP 变体（`rtmpt`、`rtmpts`、`rtmpe`、`rtmpte`）、`x264`、`x265`、`Xvid`、`fdk-aac`、`DeckLink` |
| 复用说明：`flv` 解封装的 `AVSTREAM_PARSE_HEADERS` 直接使用 `core` 组的 `h264` / `hevc` 解析器；`flv` 封装提取 Annex-B 序列头直接使用 `core` 组的 `extract_extradata` 码流过滤器 | `ffplay`、`libavdevice`、`libswscale`（待开启 `import` 组时按需启用）；预留未启用分组：`import`、`rtsp`、`hls_httpflv`、`rist`、`whip` |

完整的 FFmpeg `configure` 参数记录在产物目录的 `ffmpeg-live-darwin-arm64.configure.txt`（与 `ffmpeg -buildconf` 一致），构建脚本逻辑见 [scripts/lib.sh](scripts/lib.sh)。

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
| FFmpeg | `9.0.2`（`-qhd.2`） | LGPLv3（暂定） | `ffmpeg.org` 官方源码包，SHA-256 与 GPG 验签记录（密钥 `FCF986EA15E6E293A5644F10B4322F04D67658D8`）及 `QHD-Lab/ffmpeg-min` 一致 |
| OpenSSL 3 LTS | `3.5.10` | Apache-2.0 | OpenSSL 3.5 LTS 分支官方 GitHub Release，SHA-256 与官方 `openssl-3.5.10.tar.gz.sha256` 一致 |
| libsrt | `1.5.7` | MPL-2.0 | `Haivision/srt` 官方 `v1.5.7` tag 归档（提交 `899348d8318eb9a3c5a5b6ec43c4a1114288773a`），记录对应源码包 SHA-256 |

**暂定假设（待用户与律师最终确认，已在 `versions.env` 中独立成项以便切换）：**

- `LICENSE_MODE=lgplv3`：构建时开启 `--enable-version3`（以兼容 Apache-2.0 许可的 OpenSSL 3）。若最终改为 LGPLv2.1，可在 `versions.env` 将其切为 `lgplv2.1` 并重编。
- `CRYPTO_BACKEND=openssl`：`libsrt` 的 AES 加密与 FFmpeg `tls` / `rtmps` 共用同一份静态链接的 OpenSSL 3 LTS；后续如需切换加密库（例如 `mbedtls`），只需更新 `versions.env` 与 `scripts/lib.sh` 中的加密后端分支。

## LGPL 许可与源码获取

- 本仓库的构建脚本与测试代码采用 MIT 许可，见 [LICENSE](LICENSE)。
- 构建产出的 FFmpeg 动态库与可执行文件遵循 GNU LGPL（默认 LGPLv3，随构建产物与 Release 附上 `COPYING.LGPLv3` 与 `COPYING.GPLv3`；若切为 `lgplv2.1` 则附 `COPYING.LGPLv2.1`）。
- 静态并入的 OpenSSL 3 遵循 Apache License 2.0（`LICENSE-openssl.txt`），`libsrt` 遵循 Mozilla Public License 2.0（`LICENSE-libsrt.txt`）。
- 每次 GitHub Actions 构建 artifact 与正式 Release 均同处提供：动态库、头文件、`ffmpeg` / `ffprobe`、`ffmpeg-live-darwin-arm64.tar.gz`、`ffmpeg-live-darwin-arm64.configure.txt`、`SHA256SUMS`、三份对应版本的上游原始源码包、全部本地补丁（如有）以及完整许可证文本。
- 下游分发方（如 QHD Live）须按 FFmpeg 合规要求：与安装包同站提供对应源码、补丁和编译参数；在应用「关于」页、`NOTICE` 与 EULA 中声明使用 LGPL FFmpeg；不得禁止用户逆向或替换 LGPL 动态库。
- **专利说明**：LGPL 不包含音视频编解码专利授权，H.264、HEVC、AAC 等格式的专利合规需由法务在正式发布前独立评估。

## 本机复现构建（macOS arm64）

环境要求：Apple Silicon Mac、Xcode Command Line Tools（`clang`）、`cmake`、`pkg-config`（如 `brew install cmake pkgconf`）、`perl`、`curl`，以及冒烟测试所需的 macOS 自带 `openssl` 与 `python3`。

```sh
# 1. 下载校验源码包并原生构建 macOS arm64 动态库与命令行
./scripts/build-darwin-arm64.sh

# 2. 检查 otool -L 仅含系统库与 @rpath，断言无构建机路径残留且 configure 记录不含 gpl / nonfree
./scripts/check-linkage.sh out/darwin-arm64 out/ffmpeg-live-darwin-arm64.configure.txt

# 3. 运行全量 127.0.0.1 冒烟测试（许可与组件白名单、AES-128 SRT 回环与错密钥拒绝、
#    RTMP 回环、RTMPS 可信/不可信证书与主机名校验、尽力而为 Enhanced RTMP HEVC）
./scripts/smoke.sh out/darwin-arm64
```

**关于 RTMPS 冒烟收端说明**：FFmpeg `9.0.2` 的 `libavformat/rtmpproto.c` 明确拒绝在 `rtmps` 上使用监听模式（`rtmp_listen not available for rtmps`）。因此 `scripts/smoke.sh` 仅在测试阶段临时启动一段基于 Python 3 标准库 `ssl` 的 `127.0.0.1` TLS 终结转发脚本，将解密后的流量转给 `ffmpeg -listen 1 rtmp://127.0.0.1:<port>`；临时测试 CA 与服务端证书在临时目录现做现删，绝不入库也不打印私钥，且不向发布产物引入任何额外依赖。

如需应用补丁，将 `.patch` 文件放入 `patches/` 目录（构建时按文件名顺序执行 `patch -p1`）。如需更换源码版本，在 `versions.env` 中同步更新版本号、URL 与 SHA-256，删除 `build/dl/` 对应旧包后重新执行构建脚本。

## CI 与发布流程

[.github/workflows/build.yml](.github/workflows/build.yml) 仅使用 GitHub 托管的 macOS `arm64` runner（`macos-15`），顶层权限锁定为 `permissions: contents: read`，不使用任何 secret，不进行代码签名，不接入自托管 runner，全部 Action 固定到完整提交 SHA：

- **PR 与 `workflow_dispatch`**：执行构建、`check-linkage.sh`、`smoke.sh`（全部仅绑定 `127.0.0.1`；若虚拟化 CI runner 不支持 `hevc_videotoolbox`，Enhanced RTMP 用例会打印具体原因并跳过），并将 `out/`（含动态库、头文件、`ffmpeg` / `ffprobe`、`configure.txt`、`SHA256SUMS`、三份源码包、补丁与许可证文本）上传为 artifact。
- **`v*` tag 发布**（需人工确认后推送 tag）：自动汇总 artifact、构建脚本归档与 `SHA256SUMS`，发布到 GitHub Release。
