<div align="center">

# Recaf MCP

> *把 Recaf 4 变成 LLM 可以调用的 API*

[![Java](https://img.shields.io/badge/Java-25-ED8106)](https://adoptium.net/)
[![Python](https://img.shields.io/badge/Python-3.10+-3776AB)](https://www.python.org/)
[![Recaf](https://img.shields.io/badge/Recaf-4.x-2D9CDB)](https://www.coley.software/recaf4/)
[![MCP](https://img.shields.io/badge/MCP-stdio%20%7C%20HTTP-8B5CF6)](https://modelcontextprotocol.io/)
[![License](https://img.shields.io/badge/License-Apache--2.0-3DA639)](LICENSE)
[![QQ Group](https://img.shields.io/badge/QQ%20Group-Join-0099FF?logo=tencent-qq&logoColor=white)](https://qm.qq.com/q/KWcs2UBtYK)

[English](README.md) · [无头运行指南](docs/linux-headless.md) · [发布检查清单](PUBLISHING.md)

<br>

<img src="docs/recaf-mcp.svg" width="820" alt="MCP 客户端调用 Python MCP 服务，服务按需拉起无头 Recaf，空闲后再关掉">

</div>

Recaf MCP 让 AI 直接操作 [Recaf 4](https://github.com/Col-E/Recaf)：70 个工具，能列类、反编译、
搜字符串和指令、查引用、重命名、改字节码、导出 jar。常驻的只有一个小小的 Python 服务：
工具需要时它可以拉起一个无头 Recaf，空闲 5 分钟后再关掉（Windows 脚本默认就是这样）。

## 安装

需要 JDK 25、Python 3.10+，以及从 [Recaf releases](https://github.com/Col-E/Recaf/releases)
下载的对应系统版 Recaf 4。

**Windows**：把 Windows 版放到 `libs\recaf-windows.jar`，然后：

```powershell
.\scripts\windows\install.ps1               # 编译并安装插件，装 Python 依赖
.\scripts\windows\start_mcp_http.ps1 start  # MCP 服务地址 http://127.0.0.1:8751/mcp
```

**Linux**

```bash
./scripts/linux/install.sh
./scripts/linux/start_recaf_headless.sh start
./scripts/linux/start_mcp_http.sh start     # MCP 服务地址 http://127.0.0.1:8751/mcp
```

这些脚本都支持 `status`、`stop`、`restart`。

## 接入

```json
{
  "mcpServers": {
    "recaf-mcp": { "type": "http", "url": "http://127.0.0.1:8751/mcp" }
  }
}
```

Claude Code：`claude mcp add --transport http recaf-mcp http://127.0.0.1:8751/mcp`

## 使用

直接用大白话说：

> 在 Recaf 里打开 `D:\target.jar`，找到检查授权的地方，把那个方法反编译出来。

AI 会自己打开 jar，按需调用工具（`search_strings`、`get_xrefs_to_method`、`get_class_source`、
`rename_class`、`export_workspace` 等）。同时开着多个 Recaf 时，`list_recaf_windows` 会列出来，
每个工具都能用 `window="2"` 指定窗口。你自己打开的、装了插件的 GUI 版 Recaf 也会被识别。

## 许可

[Apache-2.0](LICENSE)。改写自 zinja-coder 的 [jadx-mcp-server](https://github.com/zinja-coder/jadx-mcp-server)；
Recaf 由 [Col-E](https://github.com/Col-E) 开发。
