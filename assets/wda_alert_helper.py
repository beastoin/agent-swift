#!/usr/bin/env python3
"""WDA alert helper for agent-swift. Handles alert accept/dismiss/text/check/buttons via WDA HTTP API.
Usage: wda_alert_helper.py <action> <udid> [output_file]
Writes JSON to output_file if provided, otherwise stdout. Uses os._exit() to avoid asyncio cleanup hang."""
import asyncio, json, sys, os

_outfile = sys.argv[3] if len(sys.argv) > 3 else None

def _out(obj, code):
    s = json.dumps(obj)
    if _outfile:
        with open(_outfile, 'w') as f:
            f.write(s)
            f.flush()
            os.fsync(f.fileno())
    else:
        sys.stdout.write(s + "\n")
        sys.stdout.flush()
    os._exit(code)

async def main():
    if len(sys.argv) < 3:
        _out({"error": "Usage: wda_alert_helper.py <action> <udid> [outfile]"}, 2)

    action = sys.argv[1]
    udid = sys.argv[2]

    from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd
    from pymobiledevice3.services.wda import WdaServiceClient, DEFAULT_WDA_PORT
    from pymobiledevice3.services.dvt.testmanaged.xcuitest import TestConfig, XCUITestService
    from pymobiledevice3 import usbmux
    from pymobiledevice3.exceptions import ConnectionFailedError

    rsd = await establish_userspace_rsd(serial=udid)

    wda_running = False
    try:
        dev = await usbmux.select_device(udid)
        probe = await dev.connect(DEFAULT_WDA_PORT)
        probe.close()
        wda_running = True
    except Exception:
        pass

    if not wda_running:
        cfg = await TestConfig.create_for(rsd, runner_bundle_id="com.facebook.WebDriverAgentRunner.xctrunner")
        ts = XCUITestService(rsd)
        xctrunner_task = asyncio.create_task(ts.run(cfg))

        deadline = asyncio.get_running_loop().time() + 30.0
        while True:
            if xctrunner_task.done():
                try:
                    xctrunner_task.result()
                except Exception as e:
                    _out({"error": f"XCTest runner failed: {e}"}, 2)
                break
            if asyncio.get_running_loop().time() >= deadline:
                _out({"error": "WDA startup timeout (30s)"}, 2)
            try:
                dev = await usbmux.select_device(udid)
                probe = await dev.connect(DEFAULT_WDA_PORT)
                probe.close()
                break
            except (ConnectionFailedError, ConnectionRefusedError, OSError):
                await asyncio.sleep(0.5)
        await asyncio.sleep(2)

    try:
        client = WdaServiceClient(service_provider=rsd, port=DEFAULT_WDA_PORT, timeout=15.0)
        sid = await client.start_session()
    except Exception as e:
        _out({"error": f"WDA session failed: {e}"}, 2)

    if action == "check":
        try:
            await client._request_json("GET", f"/session/{sid}/alert/text")
            _out({"alertPresent": True}, 0)
        except Exception:
            _out({"alertPresent": False}, 0)

    if action in ("accept", "dismiss", "text", "buttons"):
        try:
            await client._request_json("GET", f"/session/{sid}/alert/text")
        except Exception:
            _out({"error": "no_alert", "message": "No alert present"}, 1)

    try:
        if action == "accept":
            await client._request_json("POST", f"/session/{sid}/alert/accept")
            _out({"accepted": True}, 0)
        elif action == "dismiss":
            await client._request_json("POST", f"/session/{sid}/alert/dismiss")
            _out({"dismissed": True}, 0)
        elif action == "text":
            result = await client._request_json("GET", f"/session/{sid}/alert/text")
            text = result.get("value", "") if isinstance(result, dict) else str(result)
            _out({"text": text}, 0)
        elif action == "buttons":
            try:
                source = await client._request_json("GET", f"/session/{sid}/source")
                src_str = json.dumps(source) if isinstance(source, dict) else str(source)
                buttons = []
                import re
                for m in re.finditer(r'type="XCUIElementTypeButton"[^>]*name="([^"]*)"', src_str):
                    buttons.append(m.group(1))
                if not buttons:
                    for m in re.finditer(r'"name"\s*:\s*"([^"]*)".*?"type"\s*:\s*"XCUIElementTypeButton"', src_str):
                        buttons.append(m.group(1))
                _out({"buttons": buttons}, 0)
            except Exception as e:
                _out({"buttons": [], "note": str(e)}, 0)
        else:
            _out({"error": f"Unknown action: {action}"}, 2)
    except Exception as e:
        err_str = str(e)
        if "no alert" in err_str.lower() or "No such alert" in err_str:
            _out({"error": "no_alert", "message": "No alert present"}, 1)
        else:
            _out({"error": err_str}, 1)

asyncio.run(main())
