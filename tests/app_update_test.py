"""Run the shipped verifier in a disposable runtime with a fresh test signing key."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("app_update", ROOT / "scripts/build-app-update.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)

with tempfile.TemporaryDirectory() as tmp:
    runtime = Path(tmp)
    for name in ("luajit", "setupkoenv.lua", "bokopds.lua", "datastorage.lua", "defaults.lua",
                 "git-rev", "common", "frontend", "ffi", "libs", "plugins", "fonts", "resources", "data"):
        (runtime / name).symlink_to(Path.cwd() / name)
    (runtime / "VERSION").write_text("1.9.0")
    bundle = builder.package()
    base = bundle["base"]
    assert base == Path("APP_BASE").read_text().strip()
    (runtime / "APP_BASE").write_text(base)
    target = next(iter(bundle["targets"]))
    key = runtime / "test.pem"
    subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", key], check=True)
    public = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
    builder.OVERLAY = runtime
    (runtime / "app-update.pub").write_text(public[-32:].hex())

    def write(name, version="1.10.0", **kwargs):
        data = builder.sign({**bundle, "version": version, **kwargs}, key)
        (runtime / name).write_bytes(data)
        return data

    good = write("good")
    (runtime / "tampered").write_bytes(good[:-1] + bytes([good[-1] ^ 1]))
    write("old", "1.8.0")
    write("wrong-target", targets={})
    write("wrong-base", base="unknown")
    write("extra", modules={**bundle["modules"], "other": "return {}"})
    write("missing", modules={})
    write("syntax", modules={**bundle["modules"], "main": "invalid syntax!"})
    write("next", "1.11.0")
    env = {**os.environ, "KO_HOME": str(runtime / "state"), "BOKOPDS_COMPATIBILITY_TARGET": target,
           "SDL_VIDEODRIVER": "dummy", "BOKOPDS_SHELL": "1"}

    def run(test):
        bootstrap = """
require("setupkoenv")
local update = require("bokopds_update")
local function read(name)
    local file = assert(io.open(name, "rb"))
    local body = file:read("*a")
    file:close()
    return body
end
update.boot()
"""
        subprocess.run(["./luajit", "-e", bootstrap + test], cwd=runtime, env=env, timeout=15,
                       check=True, stdout=subprocess.DEVNULL)

    run("""
assert(update.version == "1.9.0")
local json = require("json")
local asset = "BokOPDS-app-" .. read("APP_BASE"):match("%x+") .. ".bin"
local release = {tag_name="v1.10.0", assets={{name=asset, state="uploaded", size=#read("good")}}}
package.loaded["apps/bokopds/secure_http"] = { request = function(opts)
    assert(opts.allowed_hosts and not opts.username and not opts.password)
    if opts.url == "https://api.github.com/repos/realcnbs/BokOPDS/releases/latest" then
        return { ok=true, body=json.encode(release) }
    end
    assert(opts.url == "https://github.com/realcnbs/BokOPDS/releases/download/v1.10.0/" .. asset)
    return { ok=true, body=read("good") }
end }
assert(update.check().version == "1.10.0")
for _, size in ipairs({64, 65, 1024 * 1024 - 1, 1024 * 1024, 1024 * 1024 + 1}) do
    release.assets[1].size = size
    assert((update.check().version ~= nil) == (size > 64 and size <= 1024 * 1024))
end
release.assets[1].size = #read("good")
release.tag_name = "v999999.999999.999999"
assert(update.check().version)
for _, tag in ipairs({"v1000000.0.0", "v1.010.0", "v1.10.0-beta"}) do
    release.tag_name = tag
    assert(update.check().error)
end
release.tag_name = "v1.9.0"
assert(not update.check().version)
release.tag_name = "v1.11.0"
release.assets[1].name = "KoboRoot.tgz"
assert(update.check().manual and update.check().message:find("manual USB"))
release.tag_name = "broken"
assert(update.check().error)
for _, name in ipairs({"tampered", "wrong-target", "wrong-base", "extra", "missing", "syntax"}) do
    assert(not update.stage(read(name), "1.10.0"), name)
end
assert(not update.stage(read("old"), "1.8.0"))
assert(not update.stage(read("good"), "1.11.0"))
assert(not update.stage(string.rep("x", 1024 * 1024 + 1), "1.10.0"))
local data = update.download("1.10.0").body
local available = 64 * 1024 * 1024 + #data - 1
require("util").diskUsage = function() return { available = available } end
local saved, err = update.stage(data, "1.10.0")
assert(not saved and err:find("free space"))
for _ = 1, 2 do
    available = available + 1
    assert(update.stage(data, "1.10.0"))
end
""")
    run("""
assert(update.testing and update.version == "1.10.0")
assert(package.preload["apps/bokopds/main"] and not package.preload["apps/bokopds/subprocess_guard"])
assert(update.confirmBoot())
""")
    run("""
assert(not update.testing and update.version == "1.10.0")
assert(not update.stage(read("good"), "1.10.0"))
assert(update.stage(read("next"), "1.11.0"))
""")
    # Kill the trial before it can confirm startup.
    run('assert(update.testing and update.version == "1.11.0"); os.exit(0)')
    run('assert(update.recovered and update.version == "1.10.0")')
    updates = runtime / "state/app-updates"
    (updates / "pending").write_bytes(good[:80])
    run('assert(update.recovered and update.version == "1.10.0")')
    (updates / "current").write_bytes((runtime / "tampered").read_bytes())
    run('assert(update.version == "1.9.0" and not package.preload["apps/bokopds/main"])')
    # Both explicit exits must keep a healthy trial even before the two-second check.
    for delay, action in [(0.2, 'shell:activate("quit")'),
                          (0.2, 'shell:activate("download-summary-finish")'),
                          (2.5, 'UIManager:quit(0)')]:
        main = bundle["modules"]["main"].replace(
            'UIManager:show(shell, "full")',
            f'UIManager:show(shell, "full"); UIManager:scheduleIn({delay}, function() {action} end)')
        trial = write("healthy", modules={**bundle["modules"], "main": main})
        (updates / "pending").write_bytes(trial)
        subprocess.run(["./luajit", "bokopds.lua"], cwd=runtime, env=env, timeout=14,
                       check=True, stdout=subprocess.DEVNULL)
        assert (updates / "current").read_bytes() == trial, action
        run('assert(update.version == "1.10.0" and not update.recovered)')
        (updates / "current").unlink()
    (updates / "current").write_bytes(good)
    # The UI must request an app restart only after the verified file is durable.
    run("""
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):wrap({language="en"})
require("document/canvascontext"):init(require("device"))
local ui = require("ui/uimanager")
local trap = require("ui/trapper")
local shell = require("apps/bokopds/shell"):new{
    settings = require("luasettings"):wrap({}),
    network_manager = { isConnected = function() return true end },
}
trap.confirm = function() return true end
shell.update_result = { version="1.11.0" }
update.download = function() return {ok=true, body=read("tampered")} end
ui:show(shell, "full")
shell:activate("install-update")
local function retry()
    if shell.busy then return ui:scheduleIn(0.1, retry) end
    assert(shell.status_error)
    shell:clearStatus()
    update.download = function() return {ok=true, body=read("next")} end
    shell:activate("install-update")
end
ui:scheduleIn(0.1, retry)
assert(ui:run() == 85 and not shell.status_error)
""")
    assert (updates / "pending").read_bytes() == (runtime / "next").read_bytes()
    (updates / "pending").write_bytes(good)
    # USB rollback keeps settings but moves both pending and installed overrides off the reader.
    backup = runtime / "backup"
    updates.rename(backup)
    run('assert(update.version == "1.9.0" and not update.testing and not update.recovered)')
    backup.rename(updates)
    (runtime / "VERSION").write_text("2.0.0")
    run('assert(update.version == "2.0.0" and not update.testing)')

print("app-update-test: ok")
