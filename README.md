# Vela Launcher

使用 Zig 编写的轻量级跨平台 Minecraft 启动器，原生界面渲染、低资源占用，支持 Material 3 动态配色与毛玻璃视觉效果。

## 主要特性

- **多实例与加载器**：支持 Vanilla、Fabric、Quilt、Forge、NeoForge，提供存档管理、游戏选项同步、服务器列表与实时日志查看。
- **模组与整合包**：支持 Modrinth 与 CurseForge 资源搜索、下载、更新、收藏夹及整合包安装，搭配右侧后台任务抽屉管理下载与安装进度。
- **Java 管理**：自动扫描本地 Java 运行时，支持按实例指定版本或直接下载适配的 JDK。
- **账户与安全**：支持 Microsoft 正版登录与离线账户，凭据本地加密保存并与当前设备绑定。
- **个性化外观**：支持 Material 3 动态取色、自定义背景图、背景模糊、圆角及毛玻璃面板效果。
- **网络代理**：支持 HTTP / HTTPS / SOCKS5 代理配置。

> **注**：使用 CurseForge 资源需在启动器设置中填入个人 CurseForge API Key。

## 安装与运行

### 使用 Nix（Linux & macOS）

支持 `x86_64-linux`、`aarch64-linux`、`x86_64-darwin` 与 `aarch64-darwin`（需启用 `nix-command` 和 `flakes`）：

```sh
# 从源码构建并运行（默认）
nix run github:HumXC/vela-launcher

# 或使用官方预编译 Release 二进制
nix run github:HumXC/vela-launcher#vela-bin
```

在本地仓库中：

```sh
nix build .#vela      # 源码构建
nix build .#vela-bin  # 使用预编译 Release
nix develop           # 进入开发环境（含固定版本的 Zig 0.17 与工具链）
```

> **提示**：Vela 使用系统字体，Linux 下请确保已安装合适的中文字体（或通过 `VELA_FONT_PATH` 指定字体文件）；持久化凭据需要系统运行 Secret Service（如 GNOME Keyring / KWallet）。

### 从源码构建

前置依赖：**Zig 0.17.0+**、C 工具链及 SDL3 所需平台库（完整依赖说明、macOS SDK 参数、Nix 打包与测试目标请参考 [BUILDING.md](BUILDING.md)）。

```sh
# 编译启动器
zig build compile-app -j2

# 直接运行（可通过 -Ddata-dir 指定数据目录）
zig build run

# 运行完整本地测试与平台编译检查
zig build test-all -j2
```

## 启动参数与环境变量

| 名称 | 说明 |
| --- | --- |
| `--data-dir <path>` | 指定启动器数据目录（优先级最高） |
| `VELA_DATA_DIR` | 通过环境变量指定数据目录（Nix 下默认 `$XDG_DATA_HOME/vela`，macOS 默认 `~/Library/Application Support/vela`） |
| `VELA_FONT_PATH` | 手动指定字体文件路径（未设置时自动发现系统字体） |

## 技术栈

- **语言与构建**：Zig 0.17+
- **界面与图形**：[DVUI](https://github.com/david-vanderson/dvui)、[SDL3](https://github.com/libsdl-org/SDL)、FreeType、libwebp
- **主题配色**：[mcu-zig](https://github.com/Nalume-Desktop/mcu-zig)
- **网络与数据**：[zig-curl](https://github.com/jiacai2050/zig-curl)、[nbt-zig](https://github.com/Bedrock-Phanatics/nbt-zig)

## 开发与测试

常用构建与测试命令（详见 [BUILDING.md](BUILDING.md)）：

```sh
zig build test-unit -j2         # 单元测试
zig build test-ui -j2           # UI 与资源页面测试
zig build test-workflows -j2    # 业务流程测试
zig build test-integration -j2  # 本地回环网络与下载器集成测试
zig build check-platforms -j2   # 跨平台编译检查
```
