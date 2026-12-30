# Mihomo

[English](README.md) · [简体中文](README.zh-CN.md)

![Mihomo 控制面板](preview.png)

Omarchy 栏插件，为 mihomo 核心提供控制面板。界面采用左侧导航栏和右侧页面布局，包含 **Home / Profiles / Proxies / Config / Connections / Rules**，并在需要时提供设置和网络诊断。

插件直接调用 mihomo 的 external controller REST API，不依赖 Clash Verge 或其他图形客户端。只要有核心即可运行。

界面默认使用**英文**。你可以通过侧边栏或 Config 页面中的 EN / 中文按钮切换语言。

许可证为 MIT，详见 [LICENSE](LICENSE)。

## 安装

```sh
omarchy plugin add https://github.com/lijiawei0305-pixel/omarchy-mihomo-plugin.git --enable
omarchy bar move io.github.lijiawei0305-pixel.mihomo --section right
```

上述命令会克隆仓库、校验 `manifest.json` 并启用插件。安装插件不会运行安装器、下载核心或请求提升权限。如果没有检测到 Mihomo 核心，首次设置卡片会提供明确的 **Install Mihomo** 操作。配置文件管理是可选功能。设置流程可以复用可访问的核心，也可以围绕已经安装的二进制启动插件托管服务。

## 卸载

```sh
omarchy plugin remove io.github.lijiawei0305-pixel.mihomo
```

上述命令会禁用组件并删除插件目录。`~/.config/omarchy-mihomo/ui` 中的语言偏好会保留。如果希望删除语言偏好，请手动删除该文件。

## 依赖

- `bash`、`curl`、`gzip`、`sha256sum` 和 `awk` 用于 controller 通信和显式安装核心，系统代理变更还需要 `flock`（util-linux）
- 一个正在运行且启用了 external controller（默认已启用）的 [mihomo](https://github.com/MetaCubeX/mihomo) 核心，或者在首次设置时点击 **Install Mihomo** 安装官方核心。受管 TUN 默认设置和 `mips` 栈、`dns-mode`、`congestion-controller`、`fake-ip-disable-mapping` 选项均使用 Mihomo **v1.19.36** 进行测试。较旧的核心仍可在 Raw Config 模式下使用。如果运行中的核心不支持 `mips`，请将 TUN 的 `stack` 设置为 `gvisor`。

Raw Config 模式不会写入你的 yaml 文件。受管配置文件会将源 YAML 与生成的运行时配置分开保存。你可以从 Home 页面切换**系统代理**（桌面代理和会话环境）以及 **TUN**。这两个开关相互独立，关闭其中一个不会改变另一个。

### 核心安装与已有核心

面板始终优先使用可访问的 controller，以及通过 `MIHOMO_BIN` 或常规系统 `PATH` 提供的二进制。已有的系统二进制、服务、配置文件、API secret 和 TUN capability 都会保留。只有在找不到受支持的核心时，界面才会提供安装操作。

通过插件明确安装的核心会保存到 `${XDG_DATA_HOME:-~/.local/share}/omarchy-mihomo/core/bin/mihomo`，旁边会有一个简短的 metadata 文件。安装器通过 HTTPS 下载官方 MetaCubeX release，校验 GitHub asset 的 SHA-256 digest，检查架构和版本，然后以原子方式安装。安装器不会写入 `/usr/bin`，不会使用 `sudo`，也不会在已有核心旁边启动第二个服务。再次执行安装操作时会复用插件自己的二进制。已有的外部核心不会被自动升级。

## 受管配置文件

受管配置文件是可选功能。已经自行运行 Mihomo 核心的用户可以继续使用插件，无需安装或启用 manager。在 Raw Config 工作流中，Config 页面仍然使用用户手写的 YAML，已有的 controller 操作也会继续可用。

选择受管模式后，订阅和本地配置文件会保存在插件的私有数据目录中。源 YAML、生成的运行时 YAML，以及全局和配置文件覆盖项会分别保存。manager 按以下顺序编译候选配置：

```text
source → global override → profile override → custom rules → managed settings
```

候选配置会在替换当前运行时配置前完成校验。应用和更新操作使用原子写入与回滚，因此校验失败或 controller 应用失败时，不会丢弃最近一次有效配置。

**Set up Mihomo** 会请求匹配的 manager release 并校验 `SHA256SUMS`。如果 release asset 不存在，可以选择 **Build manager locally**，使用 Go 1.22 或更高版本编译当前检出的源代码。Go 可能会下载模块。

如果要在更新插件的同时更新已有 manager，请在已安装的插件目录中执行以下命令。构建会把辅助程序安装到 `$XDG_DATA_HOME/omarchy-mihomo/bin`，通常是 `~/.local/share/omarchy-mihomo/bin`。

```sh
omarchy plugin update io.github.lijiawei0305-pixel.mihomo
bin/install-manager --from-source
omarchy restart shell
```

## 页面

| 页面 | 内容 | API |
|------|------|-----|
| Home | 当前节点、系统代理 / TUN 捕获、核心连接方式、网络概览、代理模式、流量 | `/version` `/configs` `/proxies` `/traffic` `/memory` 以及操作系统代理 |
| Profiles | 添加或导入配置文件、切换和更新配置文件，并查看源配置、运行时配置和覆盖项 | `mihomo-manager` |
| Proxies | 代理组、展开节点、切换节点、测试代理组或单个节点的延迟 | `/proxies` `/proxies/{name}` `/group/{name}/delay` |
| Config | 手写 yaml 路径和统计信息、重新加载核心、打开编辑器，也可以刷新规则提供器 | `configinfo` `PUT /configs` `/providers/rules` |
| Connections | 活跃连接、上下行、链路和匹配规则，可筛选、关闭单个连接或关闭全部连接 | `/connections` |
| Rules | 配置中的所有规则，可按域名、类型或目标筛选 | `/rules` |
| Diagnostics | 核心设置、TUN / 网络检查和恢复提示 | `mihomo-manager` / `mihomo-setup` |

Home 和 Proxies 页面都会显示 `proxy-providers` 中的节点以及静态 `proxies` 节点。提供器探测历史会提供延迟标记。测试单个提供器节点时，会使用该提供器的 healthcheck endpoint。名称冲突时，代理组、内置节点和静态节点保持优先级。
在 Mihomo v1.19.36 及更高版本中，代理组延迟测试会在带有 `keep-fixed=true` 的自动代理组中保留固定选择。

切换节点、切换模式、延迟测试、关闭连接、更新提供器和启用 TUN 等写操作都会发送到正在运行的核心。配置文件和受管设置的写操作使用 `bin/mihomo-manager`，它会在应用前校验生成的配置。其他前端看到的状态与本插件相同。系统代理会写入操作系统，Linux 上的行为与 [Clash Verge Rev](https://github.com/clash-verge-rev/clash-verge-rev) 相同，使用 `gsettings` / `dconf`，并写入 Hyprland 读取的 systemd user 环境。

## 语言

本文档可以使用顶部的 **English / 简体中文** 链接切换语言。插件界面默认使用英文。你可以通过侧边栏底部和 Config 页面中的 EN / 中文开关切换界面语言。选择会保存到 `~/.config/omarchy-mihomo/ui`，重启后仍然保留：

```text
language = en
sysproxy = off
```

中文界面使用 `zh`。`sysproxy = on` 表示最近一次由本插件打开了操作系统代理，因此修改 mixed-port 时可以重新写入系统代理设置。

## 连接核心

面板直接与正在运行的 mihomo 核心通信。在 Raw Config 模式下，请先自行运行核心并暴露 API。配置文件模式也可以通过一次性设置操作，围绕已安装的二进制启动插件托管服务。

在核心 yaml 中写入：

```yaml
external-controller: 127.0.0.1:9090
# secret: your-secret
```

**9090**（或你在 `external-controller` 中设置的端口）只供本面板使用。应用程序应使用 **mixed-port** 或 TUN。Home 页面会显示实时 API、yaml 路径和 mixed-port，并给出一行 yaml 示例。

面板不会硬编码地址。每次 `bin/mihomo-ctl` 调用都会按以下顺序探测，并使用第一个可用地址：

1. `~/.config/omarchy-mihomo/config`，手动覆盖
2. 正在运行的核心参数，`-ext-ctl` / `-ext-ctl-unix` / `-secret`
3. 启动核心时使用的 yaml，`external-controller` / `external-controller-unix` / `secret`
4. `127.0.0.1:9090`，不使用 secret，这是 mihomo 的默认值

因此，无论核心监听 TCP 端口还是 Unix socket，也无论是否设置 secret，面板都能找到核心。

如果端口或 secret 不是默认值，请创建 `~/.config/omarchy-mihomo/config`：

```text
endpoint = 127.0.0.1:9090
# 或使用 Unix socket：
# socket = /run/mihomo/mihomo.sock
secret = your-secret
```

其中的 yaml `secret:` 必须和这个文件中的值一致。可以使用以下命令检查解析出的设置：

```sh
~/.config/omarchy/plugins/io.github.lijiawei0305-pixel.mihomo/bin/mihomo-ctl endpoint
```

## 键盘操作

打开面板后，按 `Esc` 关闭，按 `Tab` 移动到下一个面板：

| 按键 | 操作 |
|-----|------|
| `1` – `6` | 跳转到 Home / Profiles / Proxies / Connections / Rules / Config |
| `←` `→` `h` `l` | 上一页 / 下一页 |
| `↑` `↓` `j` `k` | 滚动当前页面 |
| `/` | 聚焦筛选框（Connections、Rules） |
| `r` | 刷新当前页面 |

在 Proxies 页面中，左键点击节点即可切换，右键点击节点可以测试延迟。

## 说明

- 在 Home 页面中，**System proxy** 和 **TUN** 分别独立切换。在受管配置文件模式中，TUN 默认关闭，启用时使用 `mips`。仍然可以选择 `gvisor`、`system` 和 `mixed`。关闭时会同时清除两者。
  TUN 会捕获所有流量，系统代理只影响遵循系统代理设置的应用。端口、LAN 和 IPv6 设为只读。若要修改，请编辑 yaml 并重新加载。
- 系统代理会将 HTTP、HTTPS 和 SOCKS 指向 mixed-port，并且需要该端口上存在真实监听器。它会绕过 `localhost`、`127.0.0.1`、RFC1918 网段和 `::1`，与 Clash Verge 在 Linux 上的默认行为一致。
  插件启用系统代理时，会把此前的桌面代理和会话环境值保存到 `${XDG_STATE_HOME:-$HOME/.local/state}/omarchy-mihomo/sysproxy`。关闭时会恢复插件仍在控制的设置并删除该文件，即使核心处于离线状态也能恢复。对于只记录过开关的旧版本安装，它会清除匹配的插件设置。
- TUN 预检会检查运行中进程是否拥有 `cap_net_admin` 和 `cap_net_raw`。如果核心启动后才为其二进制添加 capability，请重启 Mihomo。
  在 Raw Config 模式下，开关只修改 `tun.enable`，保留当前的路由、DNS 和 stack 设置。写入后，两种模式都会检查 controller 的实时状态。受管配置文件会在 TUN 修改失败时回滚。
- Proxies 页面支持手动选择 `Selector` 代理组。Mihomo 通常会为 `URLTest`、`Fallback` 和 `LoadBalance` 代理组自动选择节点。
- 在 Raw Config 模式下，Config 页面对应手写的 yaml。节点位于 `proxies:` 下，该页面不会获取订阅。订阅和受管配置请使用 Profiles 页面。规则提供器仍然可以手动刷新。保存文件后使用 **Reload config**，无需重启服务。
- 面板关闭时只进行轻量轮询，每 30 秒一次。打开面板后，会启动 `/traffic` 和 `/memory` 流，并获取当前页面所需的数据。

## 开发

仓库是唯一事实来源。修改后执行：

```sh
./deploy
cd manager && go test ./...
```

上述命令会校验 manifest，将文件同步到
`~/.config/omarchy/plugins/io.github.lijiawei0305-pixel.mihomo/`，并重启 shell。热重载不可靠，重启是更稳妥的方式。

```sh
omarchy plugin validate .
omarchy-shell io.github.lijiawei0305-pixel.mihomo open
```

## 测试

CI 检查依赖较少，尽可能使用临时目录和虚拟 controller / 核心程序：

```sh
go -C manager test ./...
go -C manager vet ./...
./tests/integration.sh
./tests/bootstrap.sh
./tests/mihomo-install.sh
./tests/sysproxy.sh
./tests/provider-nodes.sh
./tests/security-regressions.sh
./tests/config-path.sh
./tests/validate-plugin.sh
for script in deploy bin/* tests/*.sh; do bash -n "$script" || exit 1; done
omarchy plugin validate .
```

如需进行本地 UI 冒烟测试，请在 Omarchy 机器上运行 `./deploy`，然后使用 `omarchy-shell io.github.lijiawei0305-pixel.mihomo open` 打开组件。请分别检查以下两条路径：

1. Raw Config 模式，使用独立运行的 Mihomo 核心，验证核心发现、节点切换、Config reload、Proxies、Connections、Rules 和系统代理。
2. 受管模式，构建或安装 manager，然后验证配置文件导入、启用、更新、覆盖项、自定义规则、Diagnostics、使用 `mips` 栈的 TUN，以及应用失败后的回滚。

`tests/reset_mihomo_plugin_test.sh` 是可选的 Arch / Omarchy 全新环境测试。它具有破坏性，会请求确认、停止指定的 Mihomo 服务和进程、清除插件状态与代理状态、删除已知的 Mihomo 软件包、安装本地检出版本，并安装指定的 Arch 软件包。它不会删除 `~/.config/mihomo`，也不会在 CI 中运行。

```sh
./tests/reset_mihomo_plugin_test.sh --package /path/to/mihomo.pkg.tar.zst
```

脚本会让机器停留在首次运行状态，并提示测试人员打开组件后点击 **Set up Mihomo**。如果设置失败，请保留 UI 提示和 `journalctl --user -f` 输出。必须存在包含 manager asset 的 release 才能进行最终安装器路径测试。在此之前，请只使用临时测试仓库设置 `OMARCHY_MIHOMO_MANAGER_REPO`。
