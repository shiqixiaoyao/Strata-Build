#!/usr/bin/env python3
"""Remove the floating-menu (Orbit bead) UI and its bootstrap call.

The 4.0 line ships an Orbit `LCFloatingMenu` module inside TweakLoader and a
"floating menu" section in the settings screen. Both are removed here:

  * LiveContainerSwiftUI/Views/Settings/LCSettingsView.swift
      - the Section with the switch, the diagnostics button, its footer copy
      - the @AppStorage("StrataFloatingMenuEnabled") property
      - floatingMenuStatusText() / floatingMenuDiagnostics()
  * Orbit/LCOrbitCore.m
      - the extern declaration and the LCFloatingMenuRegisterWithOrbit(core)
        call inside LCOrbitBootstrapIfNeeded(), so no module is ever registered
        and no overlay window is created

Idempotent: running it on an already-patched tree is a no-op.
"""
import io
import re
import sys

SETTINGS = "LiveContainerSwiftUI/Views/Settings/LCSettingsView.swift"
ORBIT = "Orbit/LCOrbitCore.m"

SECTION = re.compile(
    r'                Section\{\n'
    r'                    Toggle\(isOn: \$floatingMenu\) \{.*?'
    r'strata\.settings\.floatingMenuDesc"\.loc\)\n'
    r'                \}\n',
    re.S,
)

STORAGE = (
    '    @AppStorage("StrataFloatingMenuEnabled", store: LCUtils.appGroupUserDefault)'
    ' var floatingMenu = false\n'
)

HELPERS = re.compile(
    r'    /// 访客进程（LCOrbitCore）把启动判定结果写进 App Group，宿主这侧直接读出来。\n'
    r'    func floatingMenuStatusText\(\) -> String \{.*?'
    r'        return lines\.joined\(separator: "\\n"\)\n'
    r'    \}\n',
    re.S,
)

EXTERN = "extern void LCFloatingMenuRegisterWithOrbit(LCOrbitCore *core);\n"
CALL = "    LCFloatingMenuRegisterWithOrbit(core);\n"


def patch_settings(path):
    text = io.open(path, encoding="utf-8", newline="").read()
    if "$floatingMenu" not in text:
        print("settings: already clean")
        return
    for name, pattern, count in (
        ("section", SECTION, 1),
        ("helpers", HELPERS, 1),
    ):
        hits = len(pattern.findall(text))
        if hits != count:
            sys.exit("settings: %s matched %d time(s), expected %d" % (name, hits, count))
        text = pattern.sub("", text, count=1)
    if STORAGE not in text:
        sys.exit("settings: @AppStorage line not found")
    text = text.replace(STORAGE, "", 1)
    if "$floatingMenu" in text or "floatingMenuStatusText" in text:
        sys.exit("settings: leftovers after patch")
    if text.count("{") != text.count("}") or text.count("(") != text.count(")"):
        sys.exit("settings: brace balance broken")
    io.open(path, "w", encoding="utf-8", newline="").write(text)
    print("settings: floating-menu UI removed")


def patch_orbit(path):
    text = io.open(path, encoding="utf-8", newline="").read()
    if "LCFloatingMenuRegisterWithOrbit" not in text:
        print("orbit: already clean")
        return
    if EXTERN not in text or CALL not in text:
        sys.exit("orbit: expected declaration/call not found")
    text = text.replace(EXTERN, "", 1).replace(CALL, "", 1)
    if "LCFloatingMenuRegisterWithOrbit" in text:
        sys.exit("orbit: leftovers after patch")
    io.open(path, "w", encoding="utf-8", newline="").write(text)
    print("orbit: module registration removed")


def main():
    patch_settings(SETTINGS)
    patch_orbit(ORBIT)
    print("done")


if __name__ == "__main__":
    main()
