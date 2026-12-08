#!/usr/bin/env python3
"""Call one Recaf MCP tool from a shell and print its JSON result.

    python scripts/mcp_call.py list_recaf_windows
    python scripts/mcp_call.py get_class_source '{"class_name": "a.b.C"}'
    python scripts/mcp_call.py get_all_classes offset=0 count=5
    python scripts/mcp_call.py --url http://127.0.0.1:8798/mcp get_workspace_info

Arguments are one JSON object or key=value pairs (values parsed as JSON when they
can be, else taken as text). Use key=value from Windows PowerShell 5.1, which drops
the double quotes of arguments passed to native programs.

Exit code 1 when the tool answers with {"error": ...}. Used by the Windows smoke test.
"""

import argparse
import asyncio
import json
import sys

from fastmcp import Client


async def call(url: str, tool: str, arguments: dict, timeout: float):
    async with Client(url, timeout=timeout) as client:
        result = await client.call_tool(tool, arguments, raise_on_error=False)
    data = getattr(result, "data", None)
    if data is None:
        data = getattr(result, "structured_content", None) or getattr(result, "structuredContent", None)
    if data is None:
        text = "\n".join(getattr(block, "text", "") for block in (result.content or [])).strip()
        try:
            data = json.loads(text)
        except json.JSONDecodeError:
            data = {"error": text} if getattr(result, "is_error", False) else text
    return data


def parse_arguments(items: list) -> dict:
    if len(items) == 1 and items[0].lstrip().startswith("{"):
        return json.loads(items[0])
    arguments = {}
    for item in items:
        key, sep, value = item.partition("=")
        if not sep:
            raise SystemExit(f"expected key=value, got {item!r}")
        try:
            arguments[key] = json.loads(value)
        except json.JSONDecodeError:
            arguments[key] = value
    return arguments


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("tool")
    parser.add_argument("arguments", nargs="*", help="one JSON object, or key=value pairs")
    parser.add_argument("--url", default="http://127.0.0.1:8751/mcp")
    parser.add_argument("--timeout", type=float, default=300.0)
    args = parser.parse_args()

    data = asyncio.run(call(args.url, args.tool, parse_arguments(args.arguments), args.timeout))
    sys.stdout.reconfigure(encoding="utf-8")
    print(json.dumps(data, ensure_ascii=False, indent=2))
    return 1 if isinstance(data, dict) and data.get("error") else 0


if __name__ == "__main__":
    raise SystemExit(main())
