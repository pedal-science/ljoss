"""Run ljoss against isolated pedal processes with delayed control and feedback."""

import asyncio
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PEDAL_LIB = ROOT.parent / "pedal.project/devices/common/rootfs/usr/local/lib"


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


async def wait_ready(engine, port):
    for _ in range(100):
        try:
            _, writer = await asyncio.open_connection("127.0.0.1", port)
            writer.close()
            await writer.wait_closed()
            return
        except OSError:
            if engine.poll() is not None:
                break
            await asyncio.sleep(0.025)
    raise RuntimeError("the isolated namchaind did not start")


async def copy_stream(source, sink, hold=None):
    while data := await source.read(65536):
        while hold and hold.exists():
            await asyncio.sleep(0.005)
        sink.write(data)
        await sink.drain()


def write_presets(directory):
    rigs = directory / "rigs"
    rigs.mkdir()
    for name in ("Clean", "Lead"):
        fields = {"name": name, "chains": [{
            "id": "main", "input_channel": 0, "output_channel": 0,
            "nodes": [{"id": "in", "type": "nc.input"},
                      {"id": "gain", "element": "09355950-8672-4ABA-8AC3-47DE60ABB816",
                       "type": "nc.gain", "gain_db": 0},
                      {"id": "out", "type": "nc.output"}],
            "connections": [{"from": "in", "from_port": 0, "to": "gain", "to_port": 0},
                            {"from": "gain", "from_port": 0, "to": "out", "to_port": 0}],
        }]}
        (rigs / f"{name}.json").write_text(json.dumps(fields))
    return rigs


async def test_selection(directory, engine_port, token, rigs):
    http_port = free_port()
    marker = directory / "hold-selection"
    service_config = directory / "pedald.json"
    engine_config = directory / "engine.json"
    service_config.write_text(json.dumps({"uart_device": str(directory / "no-pico"),
                                          "http_host": "127.0.0.1", "http_port": http_port,
                                          "state_root": str(directory / "state"),
                                          "cache_root": str(directory / "cache"), "autosave": True}))
    engine_config.write_text(json.dumps({"rigs_root": str(rigs), "models_root": str(directory / "models"),
                                         "irs_root": str(directory / "irs"), "tcp_port": engine_port,
                                         "tcp_token_file": str(token)}))
    fixture = """
import sys
import time
from pathlib import Path
from pedald import daemon

marker = Path(sys.argv[1])
original = daemon.Service.handle_running
def delay_delivery(self, request):
    if request.method == "PUT":
        until = time.monotonic() + 1
        while marker.exists() and time.monotonic() < until:
            time.sleep(0.005)
    return original(self, request)
daemon.Service.handle_running = delay_delivery
original_bypass = daemon.Service.handle_bypass
def delay_bypass_feedback(self, request):
    reply = original_bypass(self, request)
    if request.method == "GET":
        until = time.monotonic() + 1
        while marker.with_suffix(".bypass").exists() and time.monotonic() < until:
            time.sleep(0.005)
    return reply
daemon.Service.handle_bypass = delay_bypass_feedback
original_put = daemon.library_mod.RigLibrary.put
def delay_storage(self, name, body, **preconditions):
    if name == "Slow":
        until = time.monotonic() + 1
        while marker.exists() and time.monotonic() < until:
            time.sleep(0.005)
    return original_put(self, name, body, **preconditions)
daemon.library_mod.RigLibrary.put = delay_storage
sys.exit(daemon.main(sys.argv[2:]))
"""
    with (directory / "service.log").open("w") as log:
        service = subprocess.Popen(
            [sys.executable, "-c", fixture, str(marker), "run", "--config", str(service_config),
             "--engine-config", str(engine_config)], cwd=directory, stdout=log, stderr=log,
            env=dict(os.environ, PYTHONPATH=str(PEDAL_LIB)),
        )
        try:
            await wait_ready(service, http_port)
            test = await asyncio.create_subprocess_exec(
                "bash", str(ROOT / "Tools/check-streaming.sh"), "127.0.0.1", str(engine_port),
                str(token), "--managed-selection", str(http_port), str(marker),
                env=dict(os.environ, TMPDIR=str(directory)),
            )
            return await test.wait()
        finally:
            if service.poll() is None:
                service.terminate()
                service.wait(timeout=10)


@contextmanager
def renderer(executable, directory, rigs, token, port, *, retain):
    config = directory / "renderer.json"
    config.write_text(json.dumps({"retain_edit_outcomes": retain, "require_guarded_rig_writes": retain,
                                  "tcp_max_connections": 8}))
    log_path = directory / ("managed-engine.log" if retain else "engine.log")
    with log_path.open("w") as log:
        engine = subprocess.Popen(
            [str(executable), "--config", str(config), "--backend", "null", "--no-lock-memory", "--rt-priority", "0",
             "--capture-channels", "2", "--playback-channels", "2",
             "--rigs-root", str(rigs), "--rig", str(rigs / "Clean.json"),
             "--socket", "daemon.sock", "--tcp-listen", "--tcp-address", "127.0.0.1",
             "--tcp-port", str(port), "--tcp-token-file", str(token)],
            cwd=directory, stdout=log, stderr=log,
        )
        try:
            yield engine
        finally:
            if engine.poll() is None:
                engine.terminate()
                engine.wait(timeout=10)


async def run(executable, directory):
    direct = free_port()
    token = directory / "token"
    token.write_text("isolated-ljoss-live-test-token-0123456789\n")
    token.chmod(0o600)
    hold = directory / "hold-feedback"
    hold_requests = hold.with_suffix(".upstream")
    rigs = write_presets(directory)
    with renderer(executable, directory, rigs, token, direct, retain=True) as engine:
        await wait_ready(engine, direct)
        result = await test_selection(directory, direct, token, rigs)
        if result:
            return result

    async def connect(reader, writer):
        from_renderer, to_renderer = await asyncio.open_connection("127.0.0.1", direct)
        tasks = {asyncio.create_task(copy_stream(reader, to_renderer, hold_requests)),
                 asyncio.create_task(copy_stream(from_renderer, writer, hold))}
        try:
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            writer.close()
            to_renderer.close()

    with renderer(executable, directory, rigs, token, direct, retain=False) as engine:
        await wait_ready(engine, direct)
        server = await asyncio.start_server(connect, "127.0.0.1", 0)
        async with server:
            proxy = server.sockets[0].getsockname()[1]
            test = await asyncio.create_subprocess_exec(
                "bash", str(ROOT / "Tools/check-streaming.sh"), "127.0.0.1", str(proxy),
                str(token), "--guarded", str(direct), str(hold),
                env=dict(os.environ, TMPDIR=str(directory)),
            )
            return await test.wait()


if __name__ == "__main__":
    namchaind = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT.parent / "namchain/build/namchaind"
    with tempfile.TemporaryDirectory(prefix="ljoss-d17-") as location:
        directory = Path(location)
        try:
            result = asyncio.run(run(namchaind, directory))
        except (OSError, RuntimeError) as error:
            print(error, file=sys.stderr)
            result = 1
        if result:
            for name in ("managed-engine.log", "service.log", "engine.log"):
                log = directory / name
                if log.exists():
                    print(log.read_text(), file=sys.stderr)
        sys.exit(result)
