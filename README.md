<div align="center">

# Recaf MCP

> *Turn Recaf 4 into an API that LLMs can call*

[![Java](https://img.shields.io/badge/Java-25-ED8106)](https://adoptium.net/)
[![Python](https://img.shields.io/badge/Python-3.10+-3776AB)](https://www.python.org/)
[![Recaf](https://img.shields.io/badge/Recaf-4.x-2D9CDB)](https://www.coley.software/recaf4/)
[![MCP](https://img.shields.io/badge/MCP-stdio%20%7C%20HTTP-8B5CF6)](https://modelcontextprotocol.io/)
[![License](https://img.shields.io/badge/License-Apache--2.0-3DA639)](LICENSE)
[![QQ Group](https://img.shields.io/badge/QQ%20Group-Join-0099FF?logo=tencent-qq&logoColor=white)](https://qm.qq.com/q/KWcs2UBtYK)

[中文](README_CN.md) · [Headless guide](docs/linux-headless.md) · [Publishing checklist](PUBLISHING.md)

<br>

<img src="docs/recaf-mcp.svg" width="820" alt="An MCP client calls the Python MCP server, which starts a headless Recaf on demand and stops it again when idle">

</div>

Recaf MCP lets an AI agent work in [Recaf 4](https://github.com/Col-E/Recaf): 70 tools to list
classes, decompile, search strings and instructions, follow cross-references, rename, edit
bytecode and export the jar. Only a small Python server has to stay running: it can start a
headless Recaf when a tool needs one and stop it again after 5 idle minutes (the Windows script
does this by default).

## Install

You need JDK 25, Python 3.10+ and the Recaf 4 build for your OS from
[Recaf releases](https://github.com/Col-E/Recaf/releases).

**Windows** — put the Windows build at `libs\recaf-windows.jar`, then:

```powershell
.\scripts\windows\install.ps1               # build and install the plugin, install Python packages
.\scripts\windows\start_mcp_http.ps1 start  # MCP server on http://127.0.0.1:8751/mcp
```

**Linux**

```bash
./scripts/linux/install.sh
./scripts/linux/start_recaf_headless.sh start
./scripts/linux/start_mcp_http.sh start     # MCP server on http://127.0.0.1:8751/mcp
```

Both scripts take `status`, `stop` and `restart`.

## Connect

```json
{
  "mcpServers": {
    "recaf-mcp": { "type": "http", "url": "http://127.0.0.1:8751/mcp" }
  }
}
```

Claude Code: `claude mcp add --transport http recaf-mcp http://127.0.0.1:8751/mcp`

## Use

Ask in plain words:

> Open `D:\target.jar` in Recaf, find where the license is checked and decompile that method.

The agent opens the jar and calls the tools it needs (`search_strings`, `get_xrefs_to_method`,
`get_class_source`, `rename_class`, `export_workspace`, …). With several Recaf windows open,
`list_recaf_windows` shows them and every tool takes `window="2"`. A GUI Recaf you start
yourself with the plugin installed is picked up too.

## License

[Apache-2.0](LICENSE). Adapted from [jadx-mcp-server](https://github.com/zinja-coder/jadx-mcp-server)
by zinja-coder; Recaf is by [Col-E](https://github.com/Col-E).
