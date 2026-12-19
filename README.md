# ffmpeg-live

面向 QHD Live Helper（SRT、RTMP 与离线导入转换）的纯 LGPL FFmpeg 动态库构建仓库，仅构建 macOS `arm64` 原生产物。

This software uses code of [FFmpeg](https://ffmpeg.org) licensed under the [LGPLv3](https://www.gnu.org/licenses/lgpl-3.0.html) (configurable to [LGPLv2.1](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html) via `versions.env`), and its corresponding source code can be downloaded from the [Releases](https://github.com/QHD-Lab/ffmpeg-live/releases) page (and each GitHub Actions build artifact) next to the binaries.

## 用途

QHD Live 需要随包分发不含 GPL 与 nonfree 组件的 FFmpeg 动态库，隔离运行于独立的 Helper 进程（绝不链接进主应用 `QHD Live.app` 或导播引擎 `qhd-live-engine`）。本仓库参考 [QHD-Lab/ffmpeg-min](https://github.com/QHD-Lab/ffmpeg-min) 的脚手架做法，但保持独立，不改变 `ffmpeg-min` 面向 iCrew 的最小静态构建定位。

当前版本仅开启 **SRT 最小验证** 所需的白名单分组（`ENABLED_GROUPS="core srt"`）。后续扩展 RTMP（含 Enhanced RTMP）、离线导入转换、RTSP、HLS / HTTP-FLV 等能力时，在 [versions.env](versions.env) 和 [scripts/lib.sh](scripts/lib.sh) 中按分组打开对应开关并升级版本。

## 产物与组件清单

构建产出位于 `out/darwin-arm64/`（同时打包为 `out/ffmpeg-live-darwin-arm64.tar.gz`）：

- **动态库**：`libavformat`、`libavcodec`、`libavutil`、`libswresample`（另含 `libavfilter`，因 `ffmpeg` 命令行工具依赖它；SRT Helper 仅需加载前四项），所有动态库的 `install_name` 均为 `@rpath/lib<name>.<major>.dylib`。
- **命令行工具**：链接上述动态库的 `ffmpeg` 与 `ffprobe`，`LC_RPATH` 设为 `@executable_path/../lib`。
- **头文件与 pkg-config**：`include/` 与可重定位的 `lib/pkgconfig/*.pc`。
- **外部依赖静态并入**：OpenSSL 3 LTS 与 `libsrt` 均静态编译并并入 `libavformat`；所有 `.dylib` 与可执行文件的 `otool -L` 仅依赖 `@rpath/lib*.dylib`、`/usr/lib/*` 与 `/System/Library/*`，不含任何 Homebrew 或非系统路径。
- **不签名**：本仓库产物保持未签名状态，由 QHD Live 在本地开发或正式打包时按对应团队证书同团队重签。

| 当前已启用（`core srt`） | 当前未启用 / 明确排除 |
|---|---|
| `libsrt` 协议（含 AES 加密，OpenSSL 3 LTS 后端） | 任何 GPL 或 `nonfree` 组件（不传 `--enable-gpl`、`--enable-nonfree`） |
| MPEG-TS 封装与解封装（`mpegts`）、`file` / `pipe` 协议、`null` 封装 | 自动探测到的宿主系统库（`--disable-autodetect`） |
| H.264 / HEVC / AAC / AAC-LATM 解析器与必要码流过滤器 | `x264`、`x265`、`Xvid`、`fdk-aac`、`DeckLink` |
| Apple 硬件编解码接入：`VideoToolbox`（`h264_videotoolbox`、`hevc_videotoolbox`、`h264` / `hevc` 硬件解码加速）与 `AudioToolbox`（`aac_at`） | `ffplay`、`libavdevice`、`libswscale`（待开启 `import` 组时按需启用） |
| 最小 `h264` / `hevc` / `aac` 解码器与基础滤镜（供回环测试与 `ffprobe` 校验） | 预留未启用分组：`rtmp`、`import`、`rtsp`、`hls_httpflv`、`rist`、`whip` |

完整的 FFmpeg `configure` 参数记录在产物目录的 `ffmpeg-live-darwin-arm64.configure.txt`（与 `ffmpeg -buildconf` 一致），构建脚本逻辑见 [scripts/lib.sh](scripts/lib.sh)。

## 版本、核对依据与暂定假设

全部上游源码版本、下载地址、SHA-256 校验值与暂定合规选项统一钉在 [versions.env](versions.env)：

| 组件 | 锁定版本 | 许可 | 核对依据 |
|---|---|---|---|
| FFmpeg | `9.0.2` | LGPLv3（暂定） | `ffmpeg.org` 官方源码包，SHA-256 与 GPG 验签记录（密钥 `FCF986EA15E6E293A5644F10B4322F04D67658D8`）及 `QHD-Lab/ffmpeg-min` 一致 |
| OpenSSL 3 LTS | `3.5.10` | Apache-2.0 | OpenSSL 3.5 LTS 分支官方 GitHub Release，SHA-256 与官方 `openssl-3.5.10.tar.gz.sha256` 一致 |
| libsrt | `1.5.7` | MPL-2.0 | `Haivision/srt` 官方 `v1.5.7` tag 归档（提交 `899348d8318eb9a3c5a5b6ec43c4a1114288773a`），记录对应源码包 SHA-256 |

**暂定假设（待用户与律师最终确认，已在 `versions.env` 中独立成项以便切换）：**

- `LICENSE_MODE=lgplv3`：构建时开启 `--enable-version3`（以兼容 Apache-2.0 许可的 OpenSSL 3）。若最终改为 LGPLv2.1，可在 `versions.env` 将其切为 `lgplv2.1` 并重编。
- `CRYPTO_BACKEND=openssl`：`libsrt` 的 AES 加密后端使用静态链接的 OpenSSL 3 LTS；后续如需切换加密库（例如 `mbedtls`），只需更新 `versions.env` 与 `scripts/lib.sh` 中的加密后端分支。

## LGPL 许可与源码获取

- 本仓库的构建脚本与测试代码采用 MIT 许可，见 [LICENSE](LICENSE)。
- 构建产出的 FFmpeg 动态库与可执行文件遵循 GNU LGPL（默认 LGPLv3，随构建产物与 Release 附上 `COPYING.LGPLv3` 与 `COPYING.GPLv3`；若切为 `lgplv2.1` 则附 `COPYING.LGPLv2.1`）。
- 静态并入的 OpenSSL 3 遵循 Apache License 2.0（`LICENSE-openssl.txt`），`libsrt` 遵循 Mozilla Public License 2.0（`LICENSE-libsrt.txt`）。
- 每次 GitHub Actions 构建 artifact 与正式 Release 均同处提供：动态库、头文件、`ffmpeg` / `ffprobe`、`ffmpeg-live-darwin-arm64.tar.gz`、`ffmpeg-live-darwin-arm64.configure.txt`、`SHA256SUMS`、三份对应版本的上游原始源码包、全部本地补丁（如有）以及完整许可证文本。
- 下游分发方（如 QHD Live）须按 FFmpeg 合规要求：与安装包同站提供对应源码、补丁和编译参数；在应用「关于」页、`NOTICE` 与 EULA 中声明使用 LGPL FFmpeg；不得禁止用户逆向或替换 LGPL 动态库。
- **专利说明**：LGPL 不包含音视频编解码专利授权，H.264、HEVC、AAC 等格式的专利合规需由法务在正式发布前独立评估。

## 本机复现构建（macOS arm64）

环境要求：Apple Silicon Mac、Xcode Command Line Tools（`clang`）、`cmake`、`pkg-config`（如 `brew install cmake pkgconf`）、`perl` 与 `curl`。

```sh
# 1. 下载校验源码包并原生构建 macOS arm64 动态库与命令行
./scripts/build-darwin-arm64.sh

# 2. 检查 otool -L 仅含系统库与 @rpath，并断言 configure 记录不含 gpl / nonfree
./scripts/check-linkage.sh out/darwin-arm64 out/ffmpeg-live-darwin-arm64.configure.txt

# 3. 运行带 AES-128 passphrase 的 127.0.0.1 SRT caller/listener 回环冒烟与错密钥拒绝测试
./scripts/smoke.sh out/darwin-arm64
```

如需应用补丁，将 `.patch` 文件放入 `patches/` 目录（构建时按文件名顺序执行 `patch -p1`）。如需更换源码版本，在 `versions.env` 中同步更新版本号、URL 与 SHA-256，删除 `build/dl/` 对应旧包后重新执行构建脚本。

## CI 与发布流程

[.github/workflows/build.yml](.github/workflows/build.yml) 仅使用 GitHub 托管的 macOS `arm64` runner（`macos-15`），顶层权限锁定为 `permissions: contents: read`，不使用任何 secret，不进行代码签名，不接入自托管 runner，全部 Action 固定到完整提交 SHA：

- **PR 与 `workflow_dispatch`**：执行构建、`check-linkage.sh`、`smoke.sh`（127.0.0.1 带 AES passphrase 的 SRT 回环），并将 `out/`（含动态库、头文件、`ffmpeg` / `ffprobe`、`configure.txt`、`SHA256SUMS`、三份源码包、补丁与许可证文本）上传为 artifact。
- **`v*` tag 发布**（需人工确认后推送 tag）：自动汇总 artifact、构建脚本归档与 `SHA256SUMS`，发布到 GitHub Release。
