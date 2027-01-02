import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import qs.Commons as Commons

// Bar widget + control panel for the mihomo core.
//
// Layout mirrors the desktop clients people already know: a fixed nav rail on
// the left, one page on the right. The panel keeps a constant size across
// pages so switching tabs never resizes the window under the cursor.
Panel {
  id: root

  moduleName: "io.github.lijiawei0305-pixel.mihomo"
  ipcTarget: "io.github.lijiawei0305-pixel.mihomo"
  manageIpc: false

  readonly property var svc: ServiceStore.instance
    ? ServiceStore.instance
    : (bar && bar.shell && typeof bar.shell.serviceFor === "function" ? bar.shell.serviceFor(root.moduleName) : null)

  readonly property color fg: bar ? bar.foreground : Commons.Color.popups.text
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  property string page: "home"
  readonly property var pageOrder: ["home", "profiles", "proxies", "connections", "rules", "config"]

  readonly property bool connected: svc ? svc.connected : false
  readonly property string modeLabel: svc ? svc.modeLabel : "--"

  property var visitedPages: ({ home: true })
  property string pendingRuleDomain: ""
  property string pendingRuleMatch: "domain-suffix"

  readonly property var currentPage: page === "profiles" ? profilesLoader.item
    : page === "proxies" ? proxiesLoader.item
    : page === "config" ? configLoader.item
    : page === "connections" ? connectionsLoader.item
    : page === "rules" ? rulesLoader.item
    : page === "diagnostics" ? diagnosticsLoader.item
    : homePage

  function showPage(target) {
    if (target !== "diagnostics" && pageOrder.indexOf(target) < 0) return
    if (visitedPages[target] !== true) {
      var next = {}
      for (var key in visitedPages) next[key] = visitedPages[key]
      next[target] = true
      visitedPages = next
    }
    if (page !== target) page = target
  }

  function openRulesForDomain(domain, matchType) {
    pendingRuleDomain = String(domain || "")
    pendingRuleMatch = String(matchType || "domain-suffix")
    showPage("rules")
    if (rulesLoader.item) {
      rulesLoader.item.openAddForDomain(pendingRuleDomain, pendingRuleMatch)
      pendingRuleDomain = ""
    }
  }

  function scrollCurrent(amount) {
    if (currentPage && typeof currentPage.scrollBy === "function") currentPage.scrollBy(amount)
  }

  function cyclePage(direction) {
    var index = pageOrder.indexOf(page)
    if (index < 0) index = 0
    showPage(pageOrder[(index + direction + pageOrder.length) % pageOrder.length])
  }

  onOpenedChanged: {
    if (!opened) {
      // Drop lazily created pages while the panel is closed so a later open
      // only rebuilds Home until the user visits another tab again.
      visitedPages = ({ home: true })
    } else if (page !== "home") {
      showPage(page)
    }
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Component.onCompleted: ServiceStore.registerPanel(root)
  Component.onDestruction: ServiceStore.unregisterPanel(root)

  IpcHandler {
    target: root.ipcTarget
    enabled: ServiceStore.ipcOwner === root

    function open(): void { ServiceStore.currentPanel.open() }
    function close(): void { ServiceStore.currentPanel.close() }
    function show(): void { ServiceStore.currentPanel.open() }
    function hide(): void { ServiceStore.currentPanel.close() }
    function toggle(): void { ServiceStore.currentPanel.toggle() }

    function page(name: string): void { ServiceStore.currentPanel.showPage(name) }

    function state(): string {
      var service = ServiceStore.panelService
      if (!service) return "{}"
      return JSON.stringify({
        connected: service.connected,
        mode: service.mode,
        version: service.version,
        endpoint: service.endpointTarget,
        page: ServiceStore.currentPanel.page,
        activeProfile: service.activeProfile,
        configPath: service.configPath,
        configSize: service.configSize,
        configMtime: service.configMtime,
        nodeCount: service.nodeCount
      })
    }
  }

  // --- bar button ----------------------------------------------------------

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: ""
    labelVisible: false
    hasVisualContent: true
    horizontalMargin: 5
    // Bar.qml paints tooltipText with AutoText. Keep this string to plugin
    // labels and numeric speeds — never the controller version.
    tooltipText: root.svc && root.svc.connected
      ? ("mihomo · " + root.modeLabel
         + "\n↑ " + root.svc.fmtSpeed(root.svc.upSpeed) + "  ↓ " + root.svc.fmtSpeed(root.svc.downSpeed))
      : (root.svc ? root.svc.t("barDisconnected") : "mihomo · disconnected")
    fixedWidth: vertical ? -1 : barContent.implicitWidth + Style.spaceReal(10)
    fixedHeight: vertical ? Style.bar.iconSlot : -1
    onPressed: function(mouseButton) { root.toggle() }

    Row {
      id: barContent
      visible: !button.vertical
      anchors.centerIn: parent
      spacing: Style.spaceReal(3)

      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: "󰖂"
        color: root.connected ? button.foreground : Commons.Color.urgent
        font.family: button.fontFamily
        font.pixelSize: Style.bar.iconFont
        renderType: Text.NativeRendering
      }

      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: root.connected ? root.modeLabel : "--"
        textFormat: Text.PlainText
        color: button.foreground
        font.family: button.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
        renderType: Text.NativeRendering
      }
    }

    Text {
      visible: button.vertical
      anchors.centerIn: parent
      text: "󰖂"
      color: root.connected ? button.foreground : Commons.Color.urgent
      font.family: button.fontFamily
      font.pixelSize: Style.bar.iconFont
      renderType: Text.NativeRendering
    }
  }

  // --- panel ---------------------------------------------------------------

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(660))
    // Passing the same value as height and cap pins the panel: pages differ
    // wildly in length, and a popup that resizes per tab is unusable.
    contentHeight: panel.fittedContentHeight(Style.space(600), Style.space(600))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent

      // A focused filter field owns every key, including j/k/1-6.
      blocked: root.currentPage !== null && root.currentPage.editing === true

      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (dy !== 0) root.scrollCurrent(dy * Style.space(64))
        else if (dx !== 0) root.cyclePage(dx)
      }
      onTextKey: function(text) {
        if (text === "1") root.showPage("home")
        else if (text === "2") root.showPage("profiles")
        else if (text === "3") root.showPage("proxies")
        else if (text === "4") root.showPage("connections")
        else if (text === "5") root.showPage("rules")
        else if (text === "6") root.showPage("config")
        else if (text === "r" && root.svc) root.svc.refreshPage()
        else if (text === "/" && root.currentPage
                 && typeof root.currentPage.focusFilter === "function")
          root.currentPage.focusFilter()
      }

      // --- nav rail --------------------------------------------------------

      Item {
        id: sidebar
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: Style.space(136)

        Column {
          id: navColumn
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.rightMargin: Style.space(12)
          spacing: Style.space(4)

          Item {
            width: parent.width
            implicitHeight: Math.max(brandIcon.implicitHeight, brandLabels.implicitHeight)
              + Style.space(10)

            Text {
              id: brandIcon
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: "󰖂"
              color: root.connected ? Commons.Color.accent : Commons.Color.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.heading
              renderType: Text.NativeRendering
            }

            Column {
              id: brandLabels
              anchors.left: brandIcon.right
              anchors.leftMargin: Style.space(8)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(1)

              Text {
                width: parent.width
                text: "MIHOMO"
                textFormat: Text.PlainText
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                font.bold: true
                font.letterSpacing: 1.2
                elide: Text.ElideRight
                renderType: Text.NativeRendering
              }

              Text {
                width: parent.width
                text: root.svc && root.svc.version !== "" ? root.svc.version
                  : (root.svc ? root.svc.t("offline") : "Offline")
                textFormat: Text.PlainText
                color: Util.alpha(root.fg, 0.45)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
                renderType: Text.NativeRendering
              }
            }
          }

          NavButton { width: parent.width; pageId: "home";        glyph: "󰋜"; title: root.svc ? root.svc.t("navHome") : "Home" }
          NavButton { width: parent.width; pageId: "profiles";    glyph: "󰈙"; title: root.svc ? root.svc.t("navProfiles") : "Profiles" }
          NavButton { width: parent.width; pageId: "proxies";     glyph: "󰖟"; title: root.svc ? root.svc.t("navProxies") : "Proxies" }
          NavButton { width: parent.width; pageId: "connections"; glyph: "󰇧"; title: root.svc ? root.svc.t("navConnections") : "Connections" }
          NavButton { width: parent.width; pageId: "rules";       glyph: "󰘬"; title: root.svc ? root.svc.t("navRules") : "Rules" }
          NavButton { width: parent.width; pageId: "config";      glyph: "󰘚"; title: root.svc ? root.svc.t("navConfig") : "Config" }
        }

        Column {
          id: sideFooter
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          anchors.rightMargin: Style.space(12)
          spacing: Style.space(5)

          Rectangle {
            width: parent.width
            height: 1
            color: Util.alpha(root.fg, 0.12)
          }

          Item { width: 1; height: Style.space(3) }

          LanguageSwitch {
            width: parent.width
            compact: true
            svc: root.svc
            foreground: root.fg
            fontFamily: root.fontFamily
          }

          MiniStat { width: parent.width; glyph: "󰁝"; value: root.svc ? root.svc.fmtSpeed(root.svc.upSpeed) : "--" }
          MiniStat { width: parent.width; glyph: "󰁅"; value: root.svc ? root.svc.fmtSpeed(root.svc.downSpeed) : "--" }
          MiniStat { width: parent.width; glyph: "󰍛"; value: root.svc ? root.svc.fmtBytes(root.svc.memInuse) : "--" }

          Item { width: 1; height: Style.space(4) }
        }
      }

      Rectangle {
        id: railRule
        anchors.left: sidebar.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: Util.alpha(root.fg, 0.12)
      }

      // --- page host -------------------------------------------------------

      Item {
        id: pageHost
        anchors.left: railRule.right
        anchors.leftMargin: Style.space(14)
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom

        HomePage {
          id: homePage
          anchors.fill: parent
          visible: root.page === "home"
          svc: root.svc
          openProfiles: function() { root.showPage("profiles") }
          openDiagnostics: function() { root.showPage("diagnostics") }
          fg: root.fg
          fontFamily: root.fontFamily
        }

        Loader {
          id: profilesLoader
          anchors.fill: parent
          active: root.visitedPages.profiles === true
          visible: root.page === "profiles"
          sourceComponent: Component {
            ProfilesPage {
              anchors.fill: parent
              svc: root.svc
              openRules: function() { root.showPage("rules") }
              fg: root.fg
              fontFamily: root.fontFamily
            }
          }
        }

        Loader {
          id: proxiesLoader
          anchors.fill: parent
          active: root.visitedPages.proxies === true
          visible: root.page === "proxies"
          sourceComponent: Component {
            ProxiesPage {
              anchors.fill: parent
              svc: root.svc
              fg: root.fg
              fontFamily: root.fontFamily
            }
          }
        }

        Loader {
          id: configLoader
          anchors.fill: parent
          active: root.visitedPages.config === true
          visible: root.page === "config"
          sourceComponent: Component {
            ConfigPage {
              anchors.fill: parent
              svc: root.svc
              fg: root.fg
              fontFamily: root.fontFamily
            }
          }
        }

        Loader {
          id: connectionsLoader
          anchors.fill: parent
          active: root.visitedPages.connections === true
          visible: root.page === "connections"
          sourceComponent: Component {
            ConnectionsPage {
              anchors.fill: parent
              svc: root.svc
              addRuleForDomain: function(domain) { root.openRulesForDomain(domain, "domain-suffix") }
              fg: root.fg
              fontFamily: root.fontFamily
            }
          }
        }

        Loader {
          id: diagnosticsLoader
          anchors.fill: parent
          active: root.visitedPages.diagnostics === true
          visible: root.page === "diagnostics"
          sourceComponent: Component {
            DiagnosticsPage {
              anchors.fill: parent
              svc: root.svc
              fg: root.fg
              fontFamily: root.fontFamily
            }
          }
        }

        Loader {
          id: rulesLoader
          anchors.fill: parent
          active: root.visitedPages.rules === true
          visible: root.page === "rules"
          sourceComponent: Component {
            RulesPage {
              anchors.fill: parent
              svc: root.svc
              fg: root.fg
              fontFamily: root.fontFamily
            }
          }
          onLoaded: {
            if (root.pendingRuleDomain !== "" && item) {
              item.openAddForDomain(root.pendingRuleDomain, root.pendingRuleMatch)
              root.pendingRuleDomain = ""
            }
          }
        }

        // This popup must live in the KeyboardPanel window. Keeping it on the
        // bar-widget root makes Qt Quick Controls attach its overlay to the bar
        // window, so binding_required would update the state without showing the
        // choice dialog over the open Mihomo panel.
        BindingDialog {
          id: bindingDialog
          svc: root.svc
          foreground: root.fg
          fontFamily: root.fontFamily
        }

        // Transient confirmation for writes, so a node switch or a reload
        // is visibly acknowledged without a modal.
        Rectangle {
          id: toast
          anchors.horizontalCenter: parent.horizontalCenter
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Style.space(10)
          width: Math.min(toastText.implicitWidth + Style.space(24), pageHost.width)
          height: toastText.implicitHeight + Style.space(12)
          radius: Style.cornerRadius
          color: Commons.Color.popups.background
          border.width: 1
          border.color: Util.alpha(Commons.Color.accent, 0.5)
          opacity: root.svc && root.svc.notice !== "" ? 1.0 : 0
          visible: opacity > 0

          Behavior on opacity { NumberAnimation { duration: 140 } }

          Text {
            id: toastText
            anchors.centerIn: parent
            width: Math.min(implicitWidth, pageHost.width - Style.space(24))
            text: root.svc ? root.svc.notice : ""
            textFormat: Text.PlainText
            color: root.fg
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            renderType: Text.NativeRendering
          }
        }
      }
    }
  }

  Timer {
    id: noticeTimer
    interval: 2600
    onTriggered: if (root.svc) root.svc.notice = ""
  }

  Connections {
    target: root.svc
    ignoreUnknownSignals: true
    function onNoticeChanged() {
      if (root.svc && root.svc.notice !== "") noticeTimer.restart()
    }
  }

  // --- inline components ---------------------------------------------------

  component NavButton: Rectangle {
    id: nav
    required property string pageId
    required property string glyph
    required property string title

    readonly property bool selected: root.page === pageId

    height: Style.space(34)
    radius: Style.cornerRadius
    color: selected ? Util.alpha(Commons.Color.accent, 0.16)
      : navMouse.containsMouse ? Util.alpha(root.fg, 0.07)
      : "transparent"

    Behavior on color { ColorAnimation { duration: 100 } }

    MouseArea {
      id: navMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.showPage(nav.pageId)
    }

    Rectangle {
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(2)
      height: parent.height * 0.55
      radius: width
      color: Commons.Color.accent
      visible: nav.selected
    }

    Text {
      id: navGlyph
      anchors.left: parent.left
      anchors.leftMargin: Style.space(12)
      anchors.verticalCenter: parent.verticalCenter
      text: nav.glyph
      color: nav.selected ? Commons.Color.accent : Util.alpha(root.fg, 0.7)
      font.family: root.fontFamily
      font.pixelSize: Style.font.icon
      renderType: Text.NativeRendering
    }

    Text {
      anchors.left: navGlyph.right
      anchors.leftMargin: Style.space(9)
      anchors.right: parent.right
      anchors.rightMargin: Style.space(6)
      anchors.verticalCenter: parent.verticalCenter
      text: nav.title
      textFormat: Text.PlainText
      color: nav.selected ? Commons.Color.accent : Util.alpha(root.fg, 0.85)
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      font.bold: nav.selected
      elide: Text.ElideRight
      renderType: Text.NativeRendering
    }
  }

  component MiniStat: Item {
    id: stat
    required property string glyph
    required property string value

    implicitHeight: statValue.implicitHeight

    Text {
      id: statGlyph
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: stat.glyph
      color: Util.alpha(root.fg, 0.45)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      renderType: Text.NativeRendering
    }

    Text {
      id: statValue
      anchors.left: statGlyph.right
      anchors.leftMargin: Style.space(5)
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: stat.value
      textFormat: Text.PlainText
      color: Util.alpha(root.fg, 0.7)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      horizontalAlignment: Text.AlignRight
      elide: Text.ElideRight
      renderType: Text.NativeRendering
    }
  }
}
