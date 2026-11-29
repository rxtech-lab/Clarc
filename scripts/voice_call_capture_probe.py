"""Xcode LLDB commands for measuring WebRTC microphone I/O on a signed arm64 iPhone."""

import json
import time
import uuid

import lldb


_run = None


def _register(frame, name):
    return frame.FindRegister(name).GetValueAsUnsigned()


def _entry(frame, location, _internal):
    run = _run
    if run is None:
        return False
    thread = frame.GetThread()
    callers = [thread.GetFrameAtIndex(i) for i in range(1, min(12, thread.GetNumFrames()))]
    if not any(f.GetModule().GetFileSpec().GetFilename() == "WebRTC" for f in callers):
        return False
    action = run["entries"][location.GetBreakpoint().GetID()]
    if action == "read" and _register(frame, "x3") != 1:
        return False
    # AudioUnitRender's input bus is 1. Its fifth argument is the sample-frame count.
    count = _register(frame, "x4") if action == "read" else 0
    address = callers[0].GetPC()
    if address not in run["returns"]:
        bp = thread.GetProcess().GetTarget().BreakpointCreateByAddress(address)
        bp.SetScriptCallbackFunction(__name__ + "._returned")
        run["returns"][address] = bp.GetID()
    run["pending"].setdefault((thread.GetThreadID(), address), []).append((action, count))
    return False


def _returned(frame, _location, _internal):
    run = _run
    if run is None:
        return False
    pending = run["pending"].get((frame.GetThread().GetThreadID(), frame.GetPC()))
    if not pending:
        return False
    action, count = pending.pop()
    data = run["counts"]
    if _register(frame, "w0") != 0:
        data["ioErrors"] += 1
    elif action == "read":
        data["microphoneFrames"] += count
    else:
        data[action] += 1
        data["transitions"].append({"event": action, "seconds": round(time.monotonic() - run["start"], 3),
                                    "microphoneFrames": data["microphoneFrames"]})
    return False


def command(debugger, args, result, _internal):
    global _run
    parts = args.split()
    target = debugger.GetSelectedTarget()
    if len(parts) == 2 and parts[0] == "arm" and _run is None:
        try:
            call_id = str(uuid.UUID(parts[1]))
        except ValueError:
            result.SetError("Use the call UUID from the Mac.")
            return
        if not target.GetTriple().startswith("arm64"):
            result.SetError("Attach to the arm64 iPhone app first.")
            return
        run = {"start": time.monotonic(), "entries": {}, "returns": {}, "pending": {},
               "counts": {"callID": call_id, "starts": 0, "stops": 0, "microphoneFrames": 0,
                          "ioErrors": 0, "transitions": []}}
        for symbol, action in (("AudioOutputUnitStart", "starts"), ("AudioOutputUnitStop", "stops"),
                               ("AudioUnitRender", "read")):
            bp = target.BreakpointCreateByName(symbol)
            run["entries"][bp.GetID()] = action
            if not bp.GetNumLocations():
                for identifier in run["entries"]:
                    target.BreakpointDelete(identifier)
                result.SetError("Unresolved audio symbol " + symbol)
                return
            bp.SetScriptCallbackFunction(__name__ + "._entry")
        _run = run
        result.PutCString("Armed for " + call_id)
        return
    if parts in (["show"], ["finish"]) and _run is not None:
        output = dict(_run["counts"], seconds=round(time.monotonic() - _run["start"], 3),
                      pendingReturns=sum(map(len, _run["pending"].values())))
        result.PutCString(json.dumps(output))
        if parts == ["finish"]:
            for identifier in list(_run["entries"]) + list(_run["returns"].values()):
                target.BreakpointDelete(identifier)
            _run = None
        return
    result.SetError("Use voice-call-probe arm <call-uuid>, show, or finish.")


def __lldb_init_module(debugger, _internal):
    debugger.HandleCommand("command script add -f " + __name__ + ".command voice-call-probe")
