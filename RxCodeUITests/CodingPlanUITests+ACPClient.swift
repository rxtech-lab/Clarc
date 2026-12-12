extension CodingPlanUITests {
    static let acpClient = #"""
    import json, os, pathlib, subprocess, sys, time, uuid

    finish_draft = pathlib.Path(sys.argv[1])
    probe_gate = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else None
    model = os.environ.get("RXCODE_PLAN_FIXTURE_MODEL")
    effort = "quick"

    def emit(payload):
        print(json.dumps(dict(jsonrpc="2.0", **payload)), flush=True)

    def thinking_config():
        return [{"id": "depth", "category": "thought_level", "type": "select", "currentValue": effort,
                 "options": [{"value": "quick", "name": "Quick"}, {"value": "deep", "name": "Deep"}]}]

    def ask_user(servers):
        server = next(item for item in servers if item["name"] == "rxcode-ide")
        with subprocess.Popen([server["command"], *server["args"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as bridge:
            def rpc(i, method, params):
                bridge.stdin.write(json.dumps(dict(jsonrpc="2.0", id=i, method=method, params=params)) + "\n")
                bridge.stdin.flush()
                return json.loads(bridge.stdout.readline())
            try:
                rpc(1, "initialize", {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "fixture", "version": "1"}})
                tools = rpc(2, "tools/list", {})["result"]["tools"]
                assert {tool["name"] for tool in tools} == {"ide__ask_user", "ide__create_plan_storyboard"}
                assert "error" in rpc(3, "tools/call", {"name": "ide__get_projects", "arguments": {}})
                result = rpc(4, "tools/call", {"name": "ide__ask_user", "arguments": {
                    "question": "How many backups should be kept?", "options": ["One copy", "Two copies"]}})
                return result["result"]["content"][0]["text"]
            finally:
                bridge.stdin.close()

    for line in sys.stdin:
        call = json.loads(line)
        method = call.get("method")
        if method == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {}}
        elif method == "session/new":
            servers = call["params"]["mcpServers"]
            cwd = pathlib.Path(call["params"]["cwd"])
            result = {"sessionId": str(uuid.uuid4())}
            if probe_gate is not None and model == "alternate-model":
                if not servers:
                    probe_gate.with_suffix(".started").touch()
                    deadline = time.monotonic() + 14
                    while not probe_gate.exists() and time.monotonic() < deadline:
                        time.sleep(0.05)
                    assert probe_gate.exists(), "The UI did not release the reasoning probe"
                result["configOptions"] = thinking_config()
        elif method == "session/set_config_option" and probe_gate is not None:
            assert model == "alternate-model" and call["params"]["configId"] == "depth"
            effort = call["params"]["value"]
            result = {"configOptions": thinking_config()}
        elif method == "session/prompt":
            params = call["params"]
            prompt = params["prompt"][0]["text"]
            if "How should we back up settings?" in prompt:
                assert (cwd / ".git").is_file()
                (cwd / "settings.md").write_text(model)
                answer = {
                    "fixture-model": "## Local snapshots\n\nSave a timestamped copy before each change.\n\n- Keep the last five copies.\n- Offer **Restore** in Settings.",
                    "alternate-model": "## Versioned export\n\nExport a JSON file with a schema version.\n\nValidate the file before importing and keep a rollback copy."
                }[model]
            elif "Distill the requested work" in prompt:
                name = "Test story" if "project story with" in prompt else "Test task"
                answer = name + "\n\nSave settings and verify reopening."
            elif "Plan backup retention." in prompt:
                if "You are reviewer 1." in prompt:
                    assert ask_user(servers) == "User answered: Two copies"
                    answer = "Verified the retention choice with the user."
                elif "You are the host." in prompt:
                    assert "How many backups should be kept?\n\nTwo copies" in prompt
                    assert "Verified the retention choice with the user." in prompt
                    answer = "Keep two backup copies."
                else:
                    answer = "Review the retention period."
            elif "You are hosting" in prompt:
                answer = "Review storage and reopening."
            elif "As host, reply to the user's latest messages" in prompt:
                finish_draft.with_name("reply-prompt").write_text(prompt)
                answer = "A backup lets you recover settings." if "Why keep a backup?" in prompt and "Keep a local backup." in prompt else "Missing context."
            elif "You are reviewer 1." in prompt:
                answer = "<!-- Protect writes. -->\n```suggestion\nSave settings.\n---\nSave settings atomically.\n```"
            elif "You are reviewer 2." in prompt:
                finish_draft.with_name("reviewer-2-prompt").write_text(prompt)
                answer = "The acceptance check covers reopening."
            elif "You are the host." in prompt:
                answer = "## Implementation\n\nSave settings atomically and verify reopening."
            elif "Return the plan itself" in prompt:
                finish_draft.with_name("draft-prompt").write_text(prompt)
                emit({"method": "session/update", "params": {"sessionId": params["sessionId"],
                      "update": {"sessionUpdate": "tool_call", "toolCallId": "read-brief", "kind": "read",
                                 "title": "Read requirements", "status": "in_progress", "rawInput": {"path": "Plan requirements.md"}}}})
                emit({"method": "session/update", "params": {"sessionId": params["sessionId"],
                      "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "## Implementation\n\nPersist stable keys.\n\n"}}}})
                deadline = time.monotonic() + 90
                while not finish_draft.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                emit({"method": "session/update", "params": {"sessionId": params["sessionId"],
                      "update": {"sessionUpdate": "tool_call_update", "toolCallId": "read-brief",
                                 "status": "completed", "rawOutput": "Support reopening."}}})
                answer = "Save settings."
            elif probe_gate is not None and "Implement this approved plan and verify the result." in prompt:
                assert "Save settings atomically and verify reopening." in prompt
                answer = f"Implementation complete using {model} with {effort} effort."
            else:
                answer = "Implementation complete."
            emit({"method": "session/update", "params": {"sessionId": params["sessionId"],
                  "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": answer}}}})
            result = {"stopReason": "end_turn"}
        else:
            result = {}
        if "id" in call:
            emit({"id": call["id"], "result": result})
    """#
}
