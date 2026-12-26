pragma Singleton
import QtQuick

QtObject {
  id: root
  property var instance: null

  // Omarchy creates one bar widget per monitor. Keep IPC on the first live
  // widget, but direct calls and polling to the panel the user has opened.
  property var panels: []
  readonly property var ipcOwner: panels.length ? panels[0] : null
  readonly property var currentPanel: {
    for (var i = 0; i < panels.length; i++) {
      if (panels[i] && panels[i].opened) return panels[i]
    }
    return ipcOwner
  }

  function registerPanel(panel) {
    if (panels.indexOf(panel) < 0) panels = panels.concat([panel])
  }

  function unregisterPanel(panel) {
    panels = panels.filter(function(item) { return item && item !== panel })
  }

  // A single pair of bindings keeps a closed monitor from overwriting the
  // active monitor's page or stopping its traffic streams.
  readonly property var panelService: currentPanel ? currentPanel.svc : null
  property Binding pageBinding: Binding {
    target: root.panelService
    property: "page"
    value: root.currentPanel ? root.currentPanel.page : "home"
    when: !!root.panelService
  }
  property Binding activeBinding: Binding {
    target: root.panelService
    property: "active"
    value: !!root.currentPanel && root.currentPanel.opened
    when: !!root.panelService
  }
}
