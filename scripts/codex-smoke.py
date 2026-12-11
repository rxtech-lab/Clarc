#!/usr/bin/env python3
"""End-to-end smoke test for RxCode's Codex app-server startup sequence.

Mirrors CodexAppServer (RxCode/Services/CodexAppServer+MCP.swift and +Turn.swift)
against the real `codex` binary:

  1. Discovery app-server: initialize -> config/read -> plugin/installed -> plugin/read
     and build the same isolation `-c` overrides RxCode builds.
  2. Turn app-server: initialize -> config/read -> thread/start (with bridged config)
     -> mcpServerStatus/list polling until `rxcode-ide` connects -> turn/start.
  3. Resume an empty thread (no turn ran, so no rollout) and fall back to thread/start.
  4. Resume app-server: thread/resume on the thread from step 2 and run a second turn.

The `rxcode-ide` bridge is a stub stdio MCP server (scripts/mcp_echo_server.py) by
default. Pass --port to bridge to a running RxCode IDE MCP listener instead.

Usage:
  scripts/codex-smoke.py [--cwd DIR] [--codex PATH] [--port N] [--no-turn] [--verbose]
Exits non-zero on the first step that RxCode would treat as a failure.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import threading
import time
import queue

HERE = os.path.dirname(os.path.abspath(__file__))
REMOTE_FEATURE_DISABLES = ["-c", "features.apps=false", "-c", "features.remote_plugin=false"]
PERL_BRIDGE = (
    'use IO::Socket::INET;use IO::Select;$|=1;'
    'my($h,$p)=@ARGV;my $s=IO::Socket::INET->new(PeerAddr=>$h,PeerPort=>$p,Proto=>"tcp")or die $!;'
    '$s->autoflush(1);binmode STDIN;binmode STDOUT;binmode $s;'
    'my $sel=IO::Select->new($s,\\*STDIN);'
    'while(my @r=$sel->can_read){for my $fh(@r){my $buf;my $n=sysread($fh,$buf,4096);exit 0 unless $n;'
    'if($fh==$s){syswrite(STDOUT,$buf);}else{syswrite($s,$buf);}}}'
)
BRIDGE_WAIT_SECONDS = 20
VERBOSE = False
T0 = time.time()


class SmokeFailure(Exception):
    pass


def log(step, message):
    print(f"[{time.time() - T0:6.2f}s] {step:<10} {message}", flush=True)


def toml_scalar(value):
    return json.dumps(value, ensure_ascii=False)


def inline_toml(value):
    if isinstance(value, dict):
        fields = [f"{toml_scalar(k)}={inline_toml(value[k])}" for k in sorted(value) if value[k] is not None]
        return "{" + ",".join(fields) + "}"
    if isinstance(value, list):
        return "[" + ",".join(inline_toml(v) for v in value) + "]"
    return toml_scalar(value)


def without_nulls(value):
    if isinstance(value, dict):
        return {k: without_nulls(v) for k, v in value.items() if v is not None}
    return value


class AppServer:
    """A codex app-server process speaking newline-delimited JSON-RPC."""

    def __init__(self, label, codex, cwd, overrides):
        self.label = label
        args = [codex, "app-server", "--listen", "stdio://"] + overrides
        if VERBOSE:
            log(label, "spawn " + " ".join(args))
        self.proc = subprocess.Popen(args, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True, bufsize=1)
        self.lines = queue.Queue()
        self.stderr = []
        self.replies = {}
        self.next_id = 0
        threading.Thread(target=self._pump, args=(self.proc.stdout, self.lines), daemon=True).start()
        threading.Thread(target=self._drain_stderr, daemon=True).start()

    @staticmethod
    def _pump(stream, sink):
        for line in stream:
            sink.put(line)
        sink.put(None)

    def _drain_stderr(self):
        for line in self.proc.stderr:
            self.stderr.append(line.rstrip())

    def send(self, payload):
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()

    def notify(self, method, params):
        self.send({"method": method, "params": params})

    def request(self, method, params, timeout=30, on_notification=None):
        self.next_id += 1
        rid = self.next_id
        self.send({"id": rid, "method": method, "params": params})
        return self.wait_reply(rid, method, timeout, on_notification)

    def wait_reply(self, rid, method, timeout, on_notification=None):
        deadline = time.time() + timeout
        while True:
            if str(rid) in self.replies:
                return self._result(self.replies.pop(str(rid)), method)
            remaining = deadline - time.time()
            if remaining <= 0:
                raise SmokeFailure(f"{method}: timed out after {timeout}s")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty:
                continue
            if line is None:
                tail = "\n".join(self.stderr[-15:])
                raise SmokeFailure(f"{method}: codex exited (code {self.proc.poll()})\n{tail}")
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            if "method" in obj:
                if "id" in obj:
                    self._answer_server_request(obj)
                elif on_notification:
                    on_notification(obj)
                elif VERBOSE:
                    log(self.label, f"notify {obj['method']}")
                continue
            self.replies[str(obj.get("id"))] = obj

    @staticmethod
    def _result(obj, method):
        if obj.get("error"):
            raise SmokeFailure(f"{method}: {obj['error'].get('message', obj['error'])}")
        if obj.get("result") is None:
            raise SmokeFailure(f"{method}: returned no result")
        return obj["result"]

    def _answer_server_request(self, obj):
        # Approve everything so the smoke turn never blocks on a prompt.
        log(self.label, f"server request {obj['method']} -> accept")
        self.send({"id": obj["id"], "result": {"decision": "accept"}})

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait(timeout=5)


def initialize(server):
    server.request("initialize", {
        "clientInfo": {"name": "RxCode", "title": "RxCode", "version": "smoke"},
        "capabilities": {},
    })
    server.notify("initialized", {})


def discover_isolation(codex, cwd, overrides):
    """CodexAppServer.mcpLaunchOverrides"""
    server = AppServer("discovery", codex, cwd, overrides + REMOTE_FEATURE_DISABLES)
    try:
        start = time.time()
        initialize(server)
        config = server.request("config/read", {"cwd": cwd}).get("config")
        if not isinstance(config, dict):
            raise SmokeFailure("config/read returned no effective configuration")
        configured = config.get("mcp_servers") or {}
        log("discovery", f"configured MCP servers: {sorted(configured)}")
        launch = {}
        for name, entry in configured.items():
            transport = {"command": "/usr/bin/false"} if not entry.get("url") else {"url": "http://127.0.0.1:1/"}
            launch[name] = {**transport, "enabled": False, "required": False}
        bridge = configured.get("rxcode-ide")
        if not bridge or not bridge.get("command"):
            raise SmokeFailure("Codex did not load the rxcode-ide bridge from the -c overrides")
        launch["rxcode-ide"] = without_nulls(bridge)
        pairs = ["-c", f"mcp_servers={inline_toml(launch)}"] + REMOTE_FEATURE_DISABLES
        if (config.get("features") or {}).get("plugins") is False:
            return pairs
        installed = server.request("plugin/installed", {"cwds": [cwd]})
        if installed.get("marketplaceLoadErrors"):
            raise SmokeFailure(f"plugin/installed marketplace errors: {installed['marketplaceLoadErrors']}")
        plugins = {}
        pending = {}
        for marketplace in installed.get("marketplaces") or []:
            for plugin in marketplace.get("plugins") or []:
                if not plugin.get("enabled"):
                    continue
                params = {"pluginName": plugin["name"]}
                if marketplace.get("path"):
                    params["marketplacePath"] = marketplace["path"]
                else:
                    params["remoteMarketplaceName"] = marketplace.get("name")
                server.next_id += 1
                server.send({"id": server.next_id, "method": "plugin/read", "params": params})
                pending[server.next_id] = plugin["id"]
        for rid, plugin_id in pending.items():
            detail = server.wait_reply(rid, f"plugin/read {plugin_id}", 15)
            servers = (detail.get("plugin") or {}).get("mcpServers")
            if not isinstance(servers, list):
                raise SmokeFailure(f"plugin/read {plugin_id}: no mcpServers array")
            if servers:
                plugins[plugin_id] = {"mcp_servers": {name: {"enabled": False} for name in servers}}
        if plugins:
            pairs += ["-c", f"plugins={inline_toml(plugins)}"]
        elapsed = time.time() - start
        log("discovery", f"ok in {elapsed:.2f}s ({len(pending)} plugins read, {len(plugins)} with MCP servers)")
        if elapsed > 15:
            raise SmokeFailure(f"discovery took {elapsed:.1f}s; RxCode times out at 15s")
        return pairs
    finally:
        server.close()


def bridged_thread_config(config):
    """CodexAppServer.bridgedThreadConfig"""
    effective = config.get("mcp_servers") or {}
    if not (effective.get("rxcode-ide") or {}).get("command"):
        return None
    servers = {}
    for name, entry in effective.items():
        fields = {k: v for k, v in entry.items() if v is not None}
        if name != "rxcode-ide":
            fields["enabled"] = False
        servers[name] = fields
    overrides = {"mcp_servers": servers}
    if config.get("plugins"):
        overrides["plugins"] = {k: without_nulls(v) for k, v in config["plugins"].items()}
    return overrides


def wait_for_bridge(server, thread_id):
    """CodexAppServer.BridgedMCPInventory polling"""
    deadline = time.time() + BRIDGE_WAIT_SECONDS
    polls = 0
    while True:
        polls += 1
        cursor, cursors, connected, pending = None, set(), False, False
        while True:
            params = {"threadId": thread_id, "detail": "toolsAndAuthOnly"}
            if cursor:
                params["cursor"] = cursor
            page = server.request("mcpServerStatus/list", params)
            data = page.get("data")
            if not isinstance(data, list):
                raise SmokeFailure("mcpServerStatus/list: missing data array")
            for entry in data:
                summary = {k: entry.get(k) for k in ("name", "runtimeStatus", "pluginId", "environmentId", "authStatus")}
                if VERBOSE or polls == 1:
                    log("inventory", json.dumps(summary))
                name, status = entry.get("name"), entry.get("runtimeStatus")
                is_bridge = name == "rxcode-ide" and entry.get("pluginId") is None
                if is_bridge and status == "connected":
                    connected = True
                elif is_bridge and status in ("starting", "notStarted"):
                    pending = True
                elif status != "disabled":
                    raise SmokeFailure(f"Unexpected MCP connection state for {name}: {status} (entry {json.dumps(summary)})")
            cursor = page.get("nextCursor")
            if not cursor:
                break
            if cursor in cursors:
                raise SmokeFailure("mcpServerStatus/list: repeated cursor")
            cursors.add(cursor)
        if connected:
            log("inventory", f"rxcode-ide connected after {polls} poll(s)")
            return
        if not pending:
            raise SmokeFailure("rxcode-ide is missing from the MCP inventory")
        if time.time() > deadline:
            raise SmokeFailure(f"rxcode-ide still starting after {BRIDGE_WAIT_SECONDS}s")
        time.sleep(0.25)


def run_turn(server, thread_id, cwd, prompt):
    log("turn", f"turn/start: {prompt!r}")
    done = threading.Event()
    outcome = {}
    text = []

    def on_notification(obj):
        method = obj["method"]
        params = obj.get("params") or {}
        if method in ("item/agentMessage/delta", "item/agent_message/delta"):
            text.append(params.get("delta") or params.get("text") or "")
        elif method in ("turn/completed", "turn/failed"):
            outcome["method"] = method
            outcome["params"] = params
            done.set()
        elif method == "error" or method.endswith("/error"):
            log("turn", f"{method}: {json.dumps(params)[:300]}")
        elif VERBOSE:
            log("turn", f"notify {method}")

    server.request("turn/start", {
        "threadId": thread_id, "cwd": cwd,
        "input": [{"type": "text", "text": prompt}],
        "approvalPolicy": "never",
    }, on_notification=on_notification)
    deadline = time.time() + 180
    while not done.is_set():
        if time.time() > deadline:
            raise SmokeFailure("turn did not complete within 180s")
        try:
            server.wait_reply(-1, "turn", 1, on_notification)
        except SmokeFailure as error:
            if "timed out" not in str(error):
                raise
    reply = "".join(text).strip()
    turn = outcome["params"].get("turn") or {}
    if outcome["method"] != "turn/completed" or turn.get("status") == "failed":
        raise SmokeFailure(f"turn failed: {json.dumps(outcome['params'])[:500]}")
    log("turn", f"completed; reply={reply[:120]!r}")


def open_turn_server(codex, cwd, overrides, isolation, thread_id, prompt):
    """CodexAppServer.runTurn"""
    label = "resume" if thread_id else "start"
    server = AppServer(label, codex, cwd, overrides + isolation)
    try:
        initialize(server)
        effective = server.request("config/read", {"cwd": cwd})
        servers = (effective.get("config") or {}).get("mcp_servers") or {}
        leaked = [n for n, e in servers.items() if n != "rxcode-ide" and e.get("enabled") is not False]
        if leaked:
            raise SmokeFailure(f"isolation left MCP servers enabled: {leaked}")
        config = bridged_thread_config(effective.get("config") or {})
        if config is None:
            raise SmokeFailure("The RxCode tool configuration is unavailable")
        reply = None
        if thread_id:
            try:
                reply = server.request("thread/resume", {"cwd": cwd, "threadId": thread_id, "config": config})
            except SmokeFailure as error:
                if "no rollout found" not in str(error).lower():
                    raise
                # RxCode falls back to thread/start when the thread never ran a turn.
                log(label, f"{error}; falling back to thread/start")
                thread_id = None
        if reply is None:
            reply = server.request("thread/start", {
                "cwd": cwd, "approvalPolicy": "never", "sandbox": "read-only", "config": config,
            })
        resolved = (reply.get("thread") or {}).get("id") or thread_id
        if not resolved:
            raise SmokeFailure("thread/start returned no thread id")
        log(label, f"thread {resolved}")
        wait_for_bridge(server, resolved)
        if prompt:
            run_turn(server, resolved, cwd, prompt)
        return resolved
    finally:
        server.close()


def main():
    global VERBOSE
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--cwd", default=os.path.dirname(HERE), help="project directory (default: repo root)")
    parser.add_argument("--codex", default=shutil.which("codex"), help="codex binary (default: PATH)")
    parser.add_argument("--port", type=int, help="bridge to a running RxCode IDE MCP port instead of the stub")
    parser.add_argument("--no-turn", action="store_true", help="skip model turns (no tokens used)")
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()
    VERBOSE = args.verbose
    if not args.codex:
        sys.exit("codex not found on PATH; pass --codex")
    version = subprocess.run([args.codex, "--version"], capture_output=True, text=True).stdout.strip()
    log("setup", f"{version} at {args.codex}; cwd={args.cwd}")

    if args.port:
        command, bridge_args = "/usr/bin/perl", ["-e", PERL_BRIDGE, "127.0.0.1", str(args.port)]
    else:
        command, bridge_args = sys.executable, [os.path.join(HERE, "mcp_echo_server.py")]
    table = f"{{enabled=true,command={toml_scalar(command)},args={inline_toml(bridge_args)}}}"
    overrides = ["-c", f"mcp_servers.rxcode-ide={table}"]

    prompt = None if args.no_turn else "Reply with exactly: SMOKE-OK"
    try:
        isolation = discover_isolation(args.codex, args.cwd, overrides)
        # A failed first turn leaves a thread id with no rollout; resuming it must recover.
        empty_thread = open_turn_server(args.codex, args.cwd, overrides, isolation, None, None)
        open_turn_server(args.codex, args.cwd, overrides, isolation, empty_thread, None)
        thread_id = open_turn_server(args.codex, args.cwd, overrides, isolation, None, prompt)
        if not args.no_turn:
            open_turn_server(args.codex, args.cwd, overrides, isolation, thread_id, "Reply with exactly: RESUME-OK")
    except SmokeFailure as error:
        log("FAIL", str(error))
        sys.exit(1)
    log("PASS", "Codex startup, MCP isolation, bridge inventory, empty-thread resume"
        + ("" if args.no_turn else ", turns and resume"))


if __name__ == "__main__":
    main()
