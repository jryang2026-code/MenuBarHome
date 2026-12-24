#!/usr/bin/env bash
# Installs a throwaway Home Assistant with its official demo devices. Runs in WSL on the smoke runner.
# The demo entities keep Home Assistant's own service code; they only gain device registry entries,
# which MenuBarHome needs to show a card, and two of them lose a feature bit (see patch below).
set -euo pipefail
version=2025.12.0
root="${1:?usage: ha-setup.sh <dir>}"
mkdir -p "$root/config/custom_components"
# pyspeex-noise ships no Linux wheel.
command -v c++ >/dev/null || { apt-get -qq update && apt-get -qq install -y g++ >/dev/null; }
command -v uv >/dev/null || { curl -LsSf https://astral.sh/uv/0.9.17/install.sh | sh; export PATH="$HOME/.local/bin:$PATH"; }
curl -fsSL "https://raw.githubusercontent.com/home-assistant/core/$version/homeassistant/package_constraints.txt" -o "$root/constraints.txt"
[ -x "$root/venv/bin/python" ] || uv venv -q -p 3.13 "$root/venv"
uv pip install -q -p "$root/venv/bin/python" -c "$root/constraints.txt" "homeassistant==$version" "pycares<5" \
  numpy PyTurboJPEG av hassil home-assistant-intents home-assistant-frontend mutagen \
  pymicro-vad pyspeex-noise ha-ffmpeg paho-mqtt
cat > "$root/config/configuration.yaml" <<'Y'
homeassistant:
  name: Smoke
  country: CN
  time_zone: Asia/Shanghai
http:
  server_port: 8123
api:
websocket_api:
config:
auth:
demo:
logger:
  default: warning
Y
"$root/venv/bin/python" - "$root/config/custom_components" <<'P'
import json, pathlib, shutil, sys
import homeassistant.components.demo as demo
src = pathlib.Path(demo.__file__).parent
dst = pathlib.Path(sys.argv[1]) / "demo"
shutil.rmtree(dst, ignore_errors=True)
shutil.copytree(src, dst, ignore=shutil.ignore_patterns("__pycache__"))
manifest = json.loads((dst / "manifest.json").read_text())
manifest["version"] = "0.0.1"
(dst / "manifest.json").write_text(json.dumps(manifest))
# Class name, and the feature bits to clear for entities whose name matches.
for module, base, name, clear in [
    ("humidifier", "DemoHumidifier", "", 0),
    ("water_heater", "DemoWaterHeater", "Celsius", 8),
    ("camera", "DemoCamera", "png", 1),
    ("fan", "BaseDemoFan", "", 0),
]:
    path = dst / f"{module}.py"
    text = path.read_text()
    assert f"class {base}(" in text, (module, base)
    path.write_text(text + f'''

def _with_device(cls):
    original = cls.__init__

    def init(self, *args, **kwargs):
        original(self, *args, **kwargs)
        uid = "smoke-{module}-" + str(self._attr_name).lower().replace(" ", "-")
        if getattr(self, "_attr_unique_id", None) is None:
            self._attr_unique_id = uid
        self._attr_device_info = {{"identifiers": {{("demo", uid)}}, "name": self._attr_name}}
        if {clear} and "{name}".lower() in str(self._attr_name).lower():
            features = type(self._attr_supported_features)
            self._attr_supported_features = features(int(self._attr_supported_features) & ~{clear})

    cls.__init__ = init


_with_device({base})
''')
P
