# DriveDroid Fix — Magisk 模块

让 **DriveDroid** 在新版 Android 上重新可以挂载 ISO/IMG 的 Magisk 模块。

> 本仓库是 [overzero-git/DriveDroid-fix-Magisk-module](https://github.com/overzero-git/DriveDroid-fix-Magisk-module) 的优化分支（fork），
> 由 `lopinnn56` 重写脚本逻辑、补上构建与测试流水线。原版思路与版权归原作者所有，遵循 GPLv3。

[![Build](https://github.com/lopinnn56/DriveDroid-fix-Magisk-module/actions/workflows/build.yml/badge.svg)](https://github.com/lopinnn56/DriveDroid-fix-Magisk-module/actions/workflows/build.yml)
[![Latest release](https://img.shields.io/github/v/release/lopinnn56/DriveDroid-fix-Magisk-module)](https://github.com/lopinnn56/DriveDroid-fix-Magisk-module/releases/latest)
[![License: GPLv3](https://img.shields.io/badge/license-GPLv3-blue.svg)](LICENSE)

---

## 它解决什么问题

DriveDroid 通过把镜像挂到 USB gadget 的 `mass_storage` 功能上，让手机在电脑眼里变成 U 盘 / 光驱。
Android 10 之后系统默认只构建 MTP / ADB 功能，`mass_storage` 不在活动配置里，于是 App 里点「挂载」看起来成功、电脑那边却没有盘。

这个模块用一个常驻服务盯着 DriveDroid 进程：

- App 起来 → 把 `mass_storage` 链接进当前 USB 配置，并重新枚举，让电脑立刻看到新盘；
- App 退出 → 摘掉链接，把**进入前的 USB 配置原样还原**（MTP/ADB 照旧）；
- 全程只动自己创建的那个链接，不删系统已有的功能。

## 本分支做了什么优化

原版能用，但在不少机型上会「挂载后 USB 全废」「拔线重启」「MTP 没了要重启手机」。这一版逐条修：

| 问题 | 原版 | 现在 |
| --- | --- | --- |
| 路径写死 | `/config/usb_gadget/g1/configs/b.1/f1` | 运行时发现 gadget 目录、配置目录、链接前缀 |
| 恢复逻辑 | 删掉所有 `f*`，再硬编码重建 `f1 -> ffs.mtp` | 退出时把原来的 `sys.usb.config` 重新设回去，MTP/ADB 自动回来 |
| 三星等机型 | `mass_storage.0` 不适用 | 自动识别 `mass_storage.usb0` 等命名 |
| 功能号 | 固定 `f1` | 自动取下一个可用编号，不覆盖已有功能 |
| 多函数 | 未考虑 | 同时存在 `mass_storage.0/.1` 时固定选 `.0` |

| 失败排查 | 静默失败 | 日志写到 `/data/adb/fixdd/fixdd.log`，可调级别 |
| 资源占用 | 每 0.5 秒 fork 4 个子进程 | 稳态零 fork，仅按间隔读一次进程表 |
| 开机等待 | `boot_completed` 死等 | 最多等 300 秒后继续 |
| 卸载 | 无 | `uninstall.sh` 清理链接并恢复 USB |
| 配置 | 改脚本 | `/data/adb/fixdd/config.sh`，升级模块不覆盖 |
| 发布 | 手动打 zip | GitHub Actions 自动测试 + 打包 + 发版 |

## 安装

1. 从 [Releases](https://github.com/lopinnn56/DriveDroid-fix-Magisk-module/releases/latest) 下载 `DriveDroid-Fix-vX.Y.Z.zip`；
2. 在 Magisk / KernelSU 里「从本地安装」这个 zip；
3. 重启手机；
4. 装好 DriveDroid，在 hosting 选项里选 **Standard Android (Kernel)**。

模块安装时会自动检查：Android 版本 ≥ 10、内核有 configfs USB gadget、UDC 控制器是否存在、`mass_storage` 函数名是哪种，并把结果打印在安装日志里。

### 要求

- Android 10+（API 29+），最好是 AOSP 系；
- Magisk 25+（或 KernelSU / APatch 等兼容 Magisk 模块格式的方案）；
- 内核需要 `CONFIG_USB_CONFIGFS` 与 `CONFIG_USB_CONFIGFS_MASS_STORAGE`。

## 配置

模块首次安装会把模板写到 `/data/adb/fixdd/config.sh`（升级不会覆盖）。常用项：

```sh
# 检测间隔（秒），想更快响应就调小
#POLL_INTERVAL=1

# 日志级别：0 只记错误，1 记状态变化，2 全量
#LOG_LEVEL=1

# App 退出后是否还原 USB 配置。只有还原在你机器上出问题时才关掉
#AUTO_RESTORE=1

# 配置目录被系统清空时，用哪个 sys.usb.config 重建 gadget（"" = 不用兜底）
#FALLBACK_CONFIG=cdrom

# 是否把当前状态写进 Magisk 模块卡片的描述
#UPDATE_DESCRIPTION=1
```

改完重启生效。模块卡片上的 **Action** 按钮可以随时打印状态报告和最近 15 行日志。

## 排查

```sh
# 服务日志
adb shell su -c 'tail -n 50 /data/adb/fixdd/fixdd.log'

# 当前 USB 配置里挂了哪些功能
adb shell su -c 'ls -l /config/usb_gadget/g1/configs/b.1/'

# 状态报告（也可以直接点 Magisk 里的 Action 按钮）
adb shell su -c 'sh /data/adb/modules/fixdd/action.sh'
```

常见现象：

- **电脑看不到盘**：日志里没有 `attached`，说明没检测到 App 进程 → 检查 `APP_PATTERN`，或在配置里调大 `LOG_LEVEL=2` 再看。
- **挂载后 MTP 断开不恢复**：日志里看退出时走的是 `restored` 还是 `left untouched`；把 `LOG_LEVEL=2` 的日志提 issue。
- **拔线后手机重启**（个别三星）：把 `AUTO_RESTORE=0` 试一下，并把日志发上来。

## 自行构建

构建全部在 GitHub 上完成，推送到 `main` 或打 `v*` 标签即可：

- 推 `main`：跑 shellcheck + 离线测试 + 打包，产物在 Actions 的 artifact 里；
- 推 `v1.2.0` 标签：额外自动创建 Release、上传 zip、更新 `update.json`（Magisk 的模块更新检查就靠它）。

本地也能打（需要 `zip`）：

```sh
./build.sh              # 版本号取自 module.prop
./build.sh v1.2.0 120   # 指定版本号与 versionCode
bash tests/run-tests.sh # 离线跑逻辑测试，不需要手机
```

`tests/run-tests.sh` 用假的 configfs 目录树、桩掉的 `getprop`/`pgrep`/`sleep` 跑真实脚本，覆盖挂载、还原、命名前缀、三星函数名、多 mass_storage 函数优选、相对符号链接、重启残留、空配置重建、日志轮转等场景。

## 已验证机型

见 [tested_hardware](tested_hardware)。欢迎提 PR 补充你的机型与 Android 版本。

## 许可

GPLv3，见 [LICENSE](LICENSE)。原项目作者：mmtrt、Danil Vyazikov（overzero-git）、barsikus007。
