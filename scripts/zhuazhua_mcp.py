#!/usr/bin/env python3
"""Local, write-only MCP for 爪爪. Run with /usr/bin/python3 -I -B via stdio."""

import json
import os
from pathlib import Path
import re
import stat
import sys
import time
import uuid


VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
MAX_LINE = 512 * 1024
LIMITS = {"title": 200, "quote": 20000, "note": 4000}
KINDS = {"zhuazhua_highlight": "quote", "zhuazhua_discussion": "discussion"}


def tool(name):
    original = KINDS[name] == "quote"
    purpose = (
        "仅在用户明确要求划线或摘录原文时调用。逐字保存指定片段，范围不清楚时先询问，不自行改写或补上下文。"
        if original else
        "仅在用户明确要求提炼并留下这段讨论时调用。保存 AI 提炼，区分用户判断、AI 建议和未决问题，不把建议写成决定。"
    )
    fields = {
        "quote": "用户指定的逐字原文。" if original else "本次讨论的 AI 提炼，非逐字引用。",
        "title": "简短标题，可省略。",
        "note": "只填用户明确提供的个人批注，否则省略。不要填 AI 补充内容。",
    }
    properties = {
        k: {"type": "string", "maxLength": LIMITS[k], "description": v}
        for k, v in fields.items()
    }
    properties["quote"]["minLength"] = 1
    return {
        "name": name,
        "description": purpose + "仅写入本机爪爪。不得自动采集或附带整段聊天记录。",
        "inputSchema": {
            "type": "object", "properties": properties,
            "required": ["quote"], "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": False, "destructiveHint": False,
            "idempotentHint": True, "openWorldHint": False,
        },
    }


def record_for(name, args):
    if not isinstance(args, dict) or args.keys() - LIMITS.keys():
        raise ValueError("只接受 quote、title 和 note 三个参数。")
    for key, limit in LIMITS.items():
        value = args.get(key, "")
        if not isinstance(value, str) or len(value) > limit or "\0" in value:
            raise ValueError(f"{key} 必须是长度不超过 {limit} 的文本，不能包含空字符。")
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            raise ValueError(f"{key} 含有无效 Unicode 字符。") from None
    if not args.get("quote", "").strip():
        raise ValueError("quote 不能为空或只有空白字符。")
    record = {
        "source": "Codex", "fromMCP": True, "kind": KINDS[name],
        "text": args["quote"], "title": args.get("title", ""), "note": args.get("note", ""),
    }
    thread = os.environ.get("CODEX_THREAD_ID", "")
    if re.fullmatch(r"[A-Za-z0-9_-]{1,128}", thread):
        record["threadID"] = thread
    # A retry maps to the same filename without listing any other highlights.
    identity = json.dumps(record, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    record["id"] = str(uuid.uuid5(uuid.NAMESPACE_URL, "zhuazhua:codex:" + identity))
    record["createdAt"] = time.time()
    return record


def same_record(directory, filename, record):
    # An existing malformed file must never be replaced or reported as success.
    fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_mode & 0o077 or info.st_size > MAX_LINE):
            return False
        try:
            old = json.load(stream)
        except (ValueError, RecursionError):
            return False
    return (isinstance(old, dict) and isinstance(old.get("createdAt"), (int, float))
            and all(old.get(k) == v for k, v in record.items() if k != "createdAt"))


def save(record):
    default = Path.home() / "Library/Application Support/QiuyiwuCapture/Highlights"
    path = Path(os.environ.get("ZHUAZHUA_HIGHLIGHTS_DIR", default))
    if not path.is_absolute():
        raise OSError("Expected an absolute highlights directory")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if os.fstat(directory).st_uid != os.getuid():
            raise OSError("Unexpected directory owner")
        filename = record["id"] + ".json"
        temp = "." + uuid.uuid4().hex + ".tmp"
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                json.dump(record, stream, ensure_ascii=False, allow_nan=False)
                stream.flush()
                os.fsync(fd)
            # link(2) atomically publishes a complete file and never overwrites.
            try:
                os.link(temp, filename, src_dir_fd=directory, dst_dir_fd=directory)
                return True
            except FileExistsError:
                if not same_record(directory, filename, record):
                    raise OSError("Conflicting entry") from None
                return False
        finally:
            os.unlink(temp, dir_fd=directory)
    finally:
        os.close(directory)


def tool_result(text, failed=False):
    return {"content": [{"type": "text", "text": text}], "isError": failed}


def call(name, args):
    try:
        record = record_for(name, args)
    except ValueError as exc:
        return tool_result(str(exc), True)
    try:
        created = save(record)
    except OSError:
        return tool_result("未能确认写入。请检查爪爪本机目录的权限、空间和同名文件。", True)
    kind = "原文划线" if record["kind"] == "quote" else "讨论提炼（AI）"
    status = "已保存到本机爪爪" if created else "本机爪爪已有相同记录，未重复保存"
    return tool_result(f"{kind}，{status}。ID {record['id']}")


def error(request_id, code, message):
    return {"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}}


def respond(request):
    if (not isinstance(request, dict) or request.get("jsonrpc") != "2.0"
            or not isinstance(request.get("method"), str)):
        return error(None, -32600, "Invalid request")
    if "id" not in request:  # Notifications never trigger writes.
        return None
    request_id = request["id"]
    if type(request_id) not in (str, int):
        return error(None, -32600, "Invalid request id")
    method = request["method"]
    params = request.get("params", {})
    if not isinstance(params, dict):
        return error(request_id, -32602, "Invalid params")
    if method == "initialize":
        version = params.get("protocolVersion")
        result = {
            "protocolVersion": version if version in VERSIONS else VERSIONS[0],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "zhuazhua", "version": "1.0.0"},
            "instructions": "只在用户明确要求时写入本机爪爪。划线保留原话，讨论提炼另存为 AI 摘要。",
        }
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": [tool(name) for name in KINDS]}
    elif method == "tools/call":
        name = params.get("name")
        if not isinstance(name, str) or name not in KINDS:
            return error(request_id, -32602, "Unknown tool")
        result = call(name, params.get("arguments", {}))
    else:
        return error(request_id, -32601, "Method not found")
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def main():
    os.umask(0o077)
    stdin = sys.stdin.buffer
    while True:
        line = stdin.readline(MAX_LINE + 1)
        if not line:
            return
        if len(line) > MAX_LINE:
            while line and not line.endswith(b"\n"):
                line = stdin.readline(MAX_LINE + 1)
            response = error(None, -32600, "Request too large")
        else:
            try:
                response = respond(json.loads(line.decode("utf-8")))
            except (ValueError, RecursionError):
                response = error(None, -32700, "Parse error")
        if response is not None:
            sys.stdout.buffer.write(json.dumps(response, ensure_ascii=True).encode("ascii") + b"\n")
            sys.stdout.buffer.flush()


if __name__ == "__main__":
    main()
