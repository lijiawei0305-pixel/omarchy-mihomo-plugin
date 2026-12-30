#!/usr/bin/env bash
# Regression checks for the Omarchy 4.0.3+ service bridge and null-svc bindings.
# Static checks run anywhere. QML checks need qml6, a C++ compiler, and Qt 6 dev files.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "==> source contract"
rg -q 'singleton ServiceStore 1\.0 ServiceStore\.qml' "$ROOT/qmldir" || fail "qmldir does not register ServiceStore"
rg -q 'pragma Singleton' "$ROOT/ServiceStore.qml" || fail "ServiceStore is not a singleton"
rg -q 'ServiceStore\.instance = root' "$ROOT/Service.qml" || fail "Service does not publish itself"
rg -q 'if \(ServiceStore\.instance === root\) ServiceStore\.instance = null' "$ROOT/Service.qml" \
  || fail "Service destruction can clear a replacement instance"
rg -q 'if \(!ready \|\| readyWorkStarted\) return' "$ROOT/Service.qml" \
  || fail "startReadyWork can run twice on the initial ready=true"
rg -q 'Qt\.resolvedUrl\("\."\)' "$ROOT/Service.qml" || fail "pluginDir does not use Qt.resolvedUrl"
rg -q 'ready: runner !== ""' "$ROOT/Service.qml" || fail "ready is not gated on the runner path"
rg -q 'ServiceStore\.instance' "$ROOT/MihomoPanel.qml" || fail "panel does not read ServiceStore"
rg -q 'enabled: ServiceStore\.ipcOwner === root' "$ROOT/MihomoPanel.qml" \
  || fail "each monitor registers the same IPC target"
rg -q 'enabled: root\.svc \? !root\.svc\.isTesting\(card\.groupName\) : false' "$ROOT/ProxiesPage.qml" \
  || fail "group test button calls isTesting when svc is null"
rg -q 'onClicked: if \(root\.svc\) root\.svc\.testGroup\(card\.groupName\)' "$ROOT/ProxiesPage.qml" \
  || fail "group test click is not null-safe"
rg -q -U 'onClicked: function\(mouse\) \{\n[[:space:]]+if \(!root\.svc\) return\n' "$ROOT/ProxiesPage.qml" \
  || fail "node click is not null-safe"
rg -q -U 'text: root\.svc\n[[:space:]]+\? root\.svc\.t\(root\.filter\.trim\(\) === "" \? "noRules" : "noMatchRules"\)' "$ROOT/RulesPage.qml" \
  || fail "rules empty-state calls t() when svc is null"
rg -q 'No rules match\.' "$ROOT/RulesPage.qml" || fail "rules empty-state has no null fallback"
# The startup TypeError was the unguarded else branch.
rg -q ': \(root\.svc \? root\.svc\.t\("notConnected"\) : ""\)' "$ROOT/ProxiesPage.qml" \
  || fail "proxies empty-state calls t() when svc is null"
rg -q 'function showPage\(' "$ROOT/MihomoPanel.qml" || fail "panel page switcher is missing"
if rg -q 'function goto\b' "$ROOT"/*.qml; then
  fail "QML reserved word goto is used as a function name"
fi
echo "    source contract ok"

if ! command -v qml6 >/dev/null || ! command -v pkg-config >/dev/null || ! command -v c++ >/dev/null; then
  echo "UNVERIFIED: qml6, c++, or pkg-config is missing; skipped runtime QML checks" >&2
  exit 0
fi
pkg-config --exists Qt6Qml Qt6Gui || { echo "UNVERIFIED: Qt6Qml/Qt6Gui dev files missing" >&2; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> null-svc bindings"
cat > "$WORK/warnprobe.cpp" << 'EOF'
#include <QGuiApplication>
#include <QQmlEngine>
#include <QQmlComponent>
#include <QQmlError>
#include <QtGlobal>
#include <QTimer>
int main(int argc, char **argv) {
    qInstallMessageHandler([](QtMsgType, const QMessageLogContext &, const QString &msg) {
        fprintf(stderr, "MSG %s\n", qPrintable(msg));
    });
    QGuiApplication app(argc, argv);
    QQmlEngine engine;
    QObject::connect(&engine, &QQmlEngine::warnings, [](const QList<QQmlError> &warnings) {
        for (const QQmlError &w : warnings)
            fprintf(stderr, "WARN %s\n", qPrintable(w.toString()));
    });
    QQmlComponent component(&engine, QUrl::fromLocalFile(QString::fromUtf8(argv[1])));
    if (component.isError()) {
        fprintf(stderr, "LOAD %s\n", qPrintable(component.errorString()));
        return 2;
    }
    QObject *obj = component.create();
    if (!obj) {
        fprintf(stderr, "CREATE %s\n", qPrintable(component.errorString()));
        return 3;
    }
    QTimer::singleShot(0, &app, &QGuiApplication::quit);
    return app.exec();
}
EOF
c++ -fPIC -std=c++17 "$WORK/warnprobe.cpp" -o "$WORK/warnprobe" $(pkg-config --cflags --libs Qt6Qml Qt6Gui)

cat > "$WORK/guarded.qml" << 'EOF'
import QtQuick
Item {
    property var svc: null
    property string filter: "example.com"
    property string groupName: "PROXY"
    property bool groupEnabled: svc ? !svc.isTesting(groupName) : false
    property string rulesText: svc && svc.rulesLoading ? svc.t("loadingRules")
        : svc && !svc.connected ? svc.t("notConnected")
        : filter !== "" ? (svc ? svc.t("noMatchRules") : "")
        : (svc ? svc.t("noRules") : "")
    property string proxiesText: svc && svc.connected ? svc.t("noGroups")
        : (svc ? svc.t("notConnected") : "")
    Component.onCompleted: {
        var a = groupEnabled
        var b = rulesText
        var c = proxiesText
    }
}
EOF
cat > "$WORK/unguarded.qml" << 'EOF'
import QtQuick
Item {
    property var svc: null
    property string groupName: "PROXY"
    property bool groupEnabled: !svc.isTesting(groupName)
    Component.onCompleted: { var a = groupEnabled }
}
EOF

set +e
QT_QPA_PLATFORM=offscreen "$WORK/warnprobe" "$WORK/guarded.qml" >"$WORK/guarded.out" 2>"$WORK/guarded.err"
guarded_status=$?
QT_QPA_PLATFORM=offscreen "$WORK/warnprobe" "$WORK/unguarded.qml" >"$WORK/unguarded.out" 2>"$WORK/unguarded.err"
unguarded_status=$?
set -e
[[ $guarded_status -eq 0 ]] || fail "guarded probe exited $guarded_status"
if rg -q 'TypeError' "$WORK/guarded.err"; then
  cat "$WORK/guarded.err" >&2
  fail "guarded null svc bindings threw TypeError"
fi
rg -q 'TypeError: Cannot call method '"'"'isTesting'"'"' of null' "$WORK/unguarded.err" \
  || fail "probe did not detect the unguarded isTesting TypeError (status $unguarded_status)"
echo "    null-svc bindings ok"

echo "==> ServiceStore and pluginDir"
BASE="$WORK/My Plugins/测试"
mkdir -p "$BASE"
cp "$ROOT/qmldir" "$ROOT/ServiceStore.qml" "$BASE/"
cat > "$BASE/Sibling.qml" << 'EOF'
import QtQuick
QtObject { property string marker: "sibling-ok" }
EOF
cat > "$BASE/Probe.qml" << 'EOF'
import QtQuick
Item {
    id: root
    property string expected: ""
    property string marker: "probe"
    property string rawPath: ""
    property bool pathOk: false
    property bool siblingOk: false
    property bool storeOk: false
    Sibling { id: sib }
    Component.onCompleted: {
        var url = String(Qt.resolvedUrl("."))
        var raw = url.indexOf("file://") === 0 ? url.substring(7).replace(/\/$/, "") : ""
        rawPath = raw
        pathOk = raw === expected
        siblingOk = sib.marker === "sibling-ok"
        ServiceStore.instance = root
        storeOk = ServiceStore.instance === root
    }
    Component.onDestruction: {
        if (ServiceStore.instance === root) ServiceStore.instance = null
    }
}
EOF
cat > "$BASE/Watcher.qml" << 'EOF'
import QtQuick
Item {
    property var svc: ServiceStore.instance ? ServiceStore.instance : null
    property int updates: 0
    onSvcChanged: updates = updates + 1
}
EOF
cat > "$WORK/launch.qml" << EOF
import QtQuick
Item {
    Component.onCompleted: {
        var path = "$BASE"
        function fileUrl(name) {
            return "file://" + (path + "/" + name).split("/").map(encodeURIComponent).join("/")
        }
        var watcherComp = Qt.createComponent(fileUrl("Watcher.qml"))
        if (watcherComp.status !== Component.Ready) Qt.exit(2)
        var watcher = watcherComp.createObject(this)
        if (watcher.svc !== null) Qt.exit(3)
        var probeComp = Qt.createComponent(fileUrl("Probe.qml"))
        if (probeComp.status !== Component.Ready) Qt.exit(4)
        var probe = probeComp.createObject(this, { expected: path })
        if (!probe.pathOk || !probe.siblingOk || !probe.storeOk) Qt.exit(5)
        if (!watcher.svc || watcher.svc.marker !== "probe") Qt.exit(6)
        var replacement = probeComp.createObject(this, { expected: path })
        if (!replacement || watcher.svc !== replacement) Qt.exit(8)
        probe.destroy()
        Qt.callLater(function() {
            if (watcher.svc !== replacement) Qt.exit(9)
            replacement.destroy()
            Qt.callLater(function() {
                Qt.exit(watcher.svc === null ? 0 : 7)
            })
        })
    }
}
EOF
set +e
QT_QPA_PLATFORM=offscreen qml6 "$WORK/launch.qml" >"$WORK/launch.out" 2>"$WORK/launch.err"
launch_status=$?
set -e
if [[ $launch_status -ne 0 ]]; then
  echo "launch exit $launch_status" >&2
  cat "$WORK/launch.out" "$WORK/launch.err" >&2 || true
  fail "ServiceStore/pluginDir probe failed"
fi
echo "    ServiceStore and pluginDir ok"

echo "==> multi-monitor IPC and polling"
cat > "$BASE/Panels.qml" << 'EOF'
import QtQuick
Item {
    id: service
    property bool active: false
    property string page: "home"
    component PanelStub: QtObject {
        property var svc: service
        property bool opened: false
        property string page: "home"
    }
    PanelStub { id: first }
    PanelStub { id: second }

    function checkPanels() {
        ServiceStore.registerPanel(first)
        ServiceStore.registerPanel(second)
        if (ServiceStore.ipcOwner !== first || service.active) return 1
        second.opened = true
        second.page = "connections"
        first.page = "rules"
        if (ServiceStore.currentPanel !== second || !service.active || service.page !== "connections") return 2
        if (ServiceStore.ipcOwner !== first) return 3
        second.opened = false
        if (service.active || service.page !== "rules") return 4
        second.opened = true
        ServiceStore.unregisterPanel(first)
        if (ServiceStore.ipcOwner !== second || !service.active || service.page !== "connections") return 5
        ServiceStore.unregisterPanel(second)
        if (ServiceStore.ipcOwner !== null || service.active) return 6
        return 0
    }
    Component.onCompleted: Qt.callLater(function() { Qt.exit(checkPanels()) })
}
EOF
QT_QPA_PLATFORM=offscreen timeout 10s qml6 "$BASE/Panels.qml" || fail "multi-monitor check failed at step $?"
echo "    multi-monitor IPC and polling ok"

echo "==> ready startup runs once"
cat > "$WORK/ready-once.qml" << 'EOF'
import QtQuick
Item {
    property var manifest: null
    readonly property string pluginDir: manifest && manifest.__sourceDir ? String(manifest.__sourceDir) : "/plugins/demo"
    readonly property string runner: pluginDir + "/bin/mihomo-ctl"
    readonly property bool ready: runner !== ""
    property bool readyWorkStarted: false
    property int starts: 0
    function startReadyWork() {
        if (!ready || readyWorkStarted) return
        readyWorkStarted = true
        starts = starts + 1
    }
    onReadyChanged: {
        if (!ready) {
            readyWorkStarted = false
            return
        }
        startReadyWork()
    }
    Component.onCompleted: {
        if (ready) startReadyWork()
        manifest = ({ __sourceDir: "/from-host" })
        Qt.callLater(function() { Qt.exit(starts === 1 ? 0 : starts) })
    }
}
EOF
set +e
QT_QPA_PLATFORM=offscreen qml6 "$WORK/ready-once.qml" >"$WORK/ready-once.out" 2>"$WORK/ready-once.err"
ready_status=$?
set -e
if [[ $ready_status -ne 0 ]]; then
  echo "ready-once exit $ready_status" >&2
  cat "$WORK/ready-once.out" "$WORK/ready-once.err" >&2 || true
  fail "initial ready=true started work $ready_status times"
fi
echo "    ready startup ok"
echo "PASS"
