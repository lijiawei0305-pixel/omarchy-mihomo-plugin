import QtQuick
import qs.Ui
import qs.Commons
import qs.Commons as Commons

// System proxy and TUN are independent toggles. Clicking one must not
// change the other — the old exclusive mode turned TUN off when the user
// only wanted to clear the desktop proxy. Off still clears both.
Row {
  id: root

  property var svc: null
  property color foreground: Commons.Color.popups.text
  property string fontFamily: Style.font.family

  spacing: Style.space(8)

  readonly property bool sysOn: svc ? svc.sysproxyEnabled : false
  readonly property bool tunOn: !!svc && svc.configsAvailable && svc.tunEnabled

  Button {
    text: root.svc ? root.svc.t("captureSysproxy") : "System proxy"
    tooltipText: root.svc ? root.svc.t("captureSysproxyTip") : "Set the desktop / session proxy to the core mixed port"
    foreground: root.foreground
    fontFamily: root.fontFamily
    fontSize: Style.font.bodySmall
    bordered: true
    active: root.sysOn
    enabled: root.svc && !root.svc.sysproxyWritePending
      && (root.sysOn || (root.svc.configsAvailable && root.svc.systemProxyPort > 0))
    onClicked: root.svc.setSysproxy(!root.sysOn)
  }

  Button {
    text: root.svc ? root.svc.t("captureTun") : "TUN"
    tooltipText: root.svc ? root.svc.t("captureTunTip") : "Capture all traffic through a virtual NIC"
    foreground: root.foreground
    fontFamily: root.fontFamily
    fontSize: Style.font.bodySmall
    bordered: true
    active: root.tunOn
    enabled: root.svc && root.svc.configsAvailable && !root.svc.tunBusy
    onClicked: root.svc.setTun(!root.tunOn)
  }

  Button {
    text: root.svc ? root.svc.t("captureOff") : "Off"
    tooltipText: root.svc ? root.svc.t("captureOffTip") : "Do not capture traffic at the OS"
    foreground: root.foreground
    fontFamily: root.fontFamily
    fontSize: Style.font.bodySmall
    bordered: true
    active: !root.sysOn && !root.tunOn
    enabled: root.svc && !root.svc.sysproxyWritePending && !root.svc.tunWritePending
      && (root.sysOn || root.svc.sysproxyWanted || root.tunOn || root.svc.tunPreflightLoading || root.svc.tunFixLoading)
    onClicked: root.svc.setCaptureMode("off")
  }
}
