"""
Recaf MCP Server - Win32 process and socket queries

Windows counterparts of what Linux reads from /proc or gets from a signal:
process liveness, command line, termination, and the TCP listener table.
Everything goes through ctypes, so no call spawns PowerShell, taskkill or
netstat (each of those costs a process start, ~0.1-1s, on every use).

Only imported on Windows.
"""

import ctypes
import socket
from ctypes import wintypes
from typing import Dict, List, Optional

_kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
_ntdll = ctypes.WinDLL("ntdll")
_iphlpapi = ctypes.WinDLL("iphlpapi")
_shell32 = ctypes.WinDLL("shell32")

PROCESS_TERMINATE = 0x0001
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
SYNCHRONIZE = 0x00100000
WAIT_OBJECT_0 = 0x0
WAIT_TIMEOUT = 0x102
ERROR_ACCESS_DENIED = 5
ERROR_INVALID_PARAMETER = 87
ERROR_INSUFFICIENT_BUFFER = 122
PROCESS_COMMAND_LINE_INFORMATION = 60
TCP_TABLE_OWNER_PID_LISTENER = 3

_kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
_kernel32.OpenProcess.restype = wintypes.HANDLE
_kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
_kernel32.CloseHandle.restype = wintypes.BOOL
_kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
_kernel32.WaitForSingleObject.restype = wintypes.DWORD
_kernel32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
_kernel32.TerminateProcess.restype = wintypes.BOOL
_kernel32.LocalFree.argtypes = [ctypes.c_void_p]
_kernel32.LocalFree.restype = ctypes.c_void_p
_ntdll.NtQueryInformationProcess.argtypes = [wintypes.HANDLE, wintypes.ULONG, ctypes.c_void_p,
                                             wintypes.ULONG, ctypes.POINTER(wintypes.ULONG)]
_ntdll.NtQueryInformationProcess.restype = wintypes.LONG
_iphlpapi.GetExtendedTcpTable.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.DWORD), wintypes.BOOL,
                                          wintypes.ULONG, ctypes.c_int, wintypes.ULONG]
_iphlpapi.GetExtendedTcpTable.restype = wintypes.DWORD
_shell32.CommandLineToArgvW.argtypes = [wintypes.LPCWSTR, ctypes.POINTER(ctypes.c_int)]
_shell32.CommandLineToArgvW.restype = ctypes.POINTER(wintypes.LPWSTR)


class _UnicodeString(ctypes.Structure):
    _fields_ = [("Length", wintypes.USHORT), ("MaximumLength", wintypes.USHORT),
                ("Buffer", ctypes.c_void_p)]


class _Tcp4Row(ctypes.Structure):
    _fields_ = [("state", wintypes.DWORD), ("local_addr", wintypes.DWORD), ("local_port", wintypes.DWORD),
                ("remote_addr", wintypes.DWORD), ("remote_port", wintypes.DWORD), ("pid", wintypes.DWORD)]


class _Tcp6Row(ctypes.Structure):
    _fields_ = [("local_addr", ctypes.c_ubyte * 16), ("local_scope", wintypes.DWORD),
                ("local_port", wintypes.DWORD), ("remote_addr", ctypes.c_ubyte * 16),
                ("remote_scope", wintypes.DWORD), ("remote_port", wintypes.DWORD),
                ("state", wintypes.DWORD), ("pid", wintypes.DWORD)]


def _open(pid: int, access: int):
    if pid <= 0:
        return None, ERROR_INVALID_PARAMETER
    handle = _kernel32.OpenProcess(access, False, int(pid))
    return (handle, 0) if handle else (None, ctypes.get_last_error())


def alive(pid: int) -> bool:
    """True while the process runs. Unlike os.kill(pid, 0), which on Windows sends CTRL_C_EVENT."""
    handle, error = _open(pid, SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION)
    if handle is None:
        # Access denied: the process exists but belongs to another user/session.
        return error == ERROR_ACCESS_DENIED
    try:
        return _kernel32.WaitForSingleObject(handle, 0) == WAIT_TIMEOUT
    finally:
        _kernel32.CloseHandle(handle)


def terminate(pid: int, wait: float) -> bool:
    """Kill one process and wait for it. True when it is gone or never existed."""
    handle, error = _open(pid, PROCESS_TERMINATE | SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION)
    if handle is None:
        return error == ERROR_INVALID_PARAMETER
    try:
        if _kernel32.WaitForSingleObject(handle, 0) == WAIT_OBJECT_0:
            return True
        _kernel32.TerminateProcess(handle, 1)
        return _kernel32.WaitForSingleObject(handle, max(0, int(wait * 1000))) == WAIT_OBJECT_0
    finally:
        _kernel32.CloseHandle(handle)


def split_command_line(command_line: str) -> List[str]:
    argc = ctypes.c_int(0)
    argv = _shell32.CommandLineToArgvW(command_line, ctypes.byref(argc))
    if not argv:
        return []
    try:
        return [argv[i] for i in range(argc.value)]
    finally:
        _kernel32.LocalFree(ctypes.cast(argv, ctypes.c_void_p))


def command_line(pid: int) -> Optional[List[str]]:
    """argv of a process via NtQueryInformationProcess (Windows 8.1+), no WMI round trip."""
    handle, _ = _open(pid, PROCESS_QUERY_LIMITED_INFORMATION)
    if handle is None:
        return None
    try:
        size = wintypes.ULONG(0)
        _ntdll.NtQueryInformationProcess(handle, PROCESS_COMMAND_LINE_INFORMATION, None, 0, ctypes.byref(size))
        if size.value < ctypes.sizeof(_UnicodeString):
            return None
        buffer = ctypes.create_string_buffer(size.value)
        status = _ntdll.NtQueryInformationProcess(handle, PROCESS_COMMAND_LINE_INFORMATION, buffer,
                                                  size, ctypes.byref(size))
        if status < 0:
            return None
        text = _UnicodeString.from_buffer(buffer)
        if not text.Buffer or not text.Length:
            return None
        value = ctypes.wstring_at(text.Buffer, text.Length // 2)
    finally:
        _kernel32.CloseHandle(handle)
    return split_command_line(value) or None


def _table(family: int, row_type) -> Optional[Dict[int, int]]:
    size = wintypes.DWORD(0)
    error = ERROR_INSUFFICIENT_BUFFER
    buffer = None
    for _ in range(3):
        buffer = ctypes.create_string_buffer(size.value) if size.value else None
        error = _iphlpapi.GetExtendedTcpTable(buffer, ctypes.byref(size), False, family,
                                              TCP_TABLE_OWNER_PID_LISTENER, 0)
        if error != ERROR_INSUFFICIENT_BUFFER:
            break
    if error != 0:
        return None
    if buffer is None:
        return {}
    count = wintypes.DWORD.from_buffer(buffer).value
    # The rows start after dwNumEntries, aligned like the row's first member.
    offset = max(ctypes.sizeof(wintypes.DWORD), ctypes.alignment(row_type))
    rows = (row_type * count).from_buffer(buffer, offset)
    return {socket.ntohs(row.local_port & 0xFFFF): row.pid for row in rows}


def listening_ports() -> Optional[Dict[int, int]]:
    """Local TCP ports in LISTEN state (IPv4 and IPv6) mapped to the owning pid."""
    v4 = _table(socket.AF_INET, _Tcp4Row)
    if v4 is None:
        return None
    v6 = _table(socket.AF_INET6, _Tcp6Row) or {}
    return {**v6, **v4}
