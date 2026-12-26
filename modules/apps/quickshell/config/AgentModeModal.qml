import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Hyprland
import Quickshell.Wayland
import qs
import qs.components

PanelWindow {
    id: root

    function focusedScreen(): var {
        for (let index = 0; index < Quickshell.screens.length; index++) {
            const candidate = Quickshell.screens[index];
            if (Hyprland.monitorFor(candidate) === Hyprland.focusedMonitor)
                return candidate;
        }
        return Quickshell.screens.length > 0 ? Quickshell.screens[0] : null;
    }

    function open(targetScreen: var): void {
        if (visible)
            return;
        const chosen = targetScreen || focusedScreen();
        if (chosen === null)
            return;
        screen = chosen;
        visible = true;
        cancelButton.forceActiveFocus(Qt.ActiveWindowFocusReason);
    }

    function dismiss(): void {
        visible = false;
    }

    function confirm(): void {
        visible = false;
        Runtime.switchToAgentMode();
    }

    anchors {
        top: true
        right: true
        bottom: true
        left: true
    }

    visible: false
    exclusiveZone: 0
    focusable: true
    color: "transparent"

    WlrLayershell.namespace: "rgo-agent-mode"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive

    Rectangle {
        anchors.fill: parent
        color: Theme.bg0
        opacity: 0.82

        MouseArea {
            anchors.fill: parent
            onClicked: root.dismiss()
        }
    }

    Rectangle {
        id: dialog

        anchors.centerIn: parent
        width: Math.min(460, root.width - 32)
        implicitHeight: content.implicitHeight + 48
        height: implicitHeight
        color: Theme.bg1
        border.color: Theme.bg2
        border.width: 1
        radius: 4

        Accessible.role: Accessible.Dialog
        Accessible.name: "Switch to Agent Mode"
        Accessible.description: "Confirm switching from desktop mode to headless agent mode."

        MouseArea {
            anchors.fill: parent
        }

        Rectangle {
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            height: 2
            color: Theme.orangeBright
        }

        ColumnLayout {
            id: content

            anchors {
                top: parent.top
                left: parent.left
                right: parent.right
                margins: 24
            }
            spacing: 0

            Text {
                text: "Switch to Agent Mode"
                color: Theme.fg0
                font.family: Theme.uiFont
                font.pixelSize: 20
                font.weight: Font.DemiBold
                renderType: Text.NativeRendering
                Layout.fillWidth: true
            }

            Text {
                text: "Stops Hyprland, SDDM, and desktop GUI apps, keeps the machine awake, pins headless boot on crash or power loss, and runs T3 Code headlessly for remote coding."
                color: Theme.fg0
                font.family: Theme.uiFont
                font.pixelSize: 13
                lineHeight: 1.35
                wrapMode: Text.WordWrap
                renderType: Text.NativeRendering
                Layout.fillWidth: true
                Layout.topMargin: 12
            }

            Rectangle {
                color: Theme.bg0
                radius: Theme.cornerRadius
                implicitHeight: returnHint.implicitHeight + 20
                Layout.fillWidth: true
                Layout.topMargin: 14

                Text {
                    id: returnHint
                    anchors {
                        fill: parent
                        margins: 10
                    }
                    text: "Return later:  rgo-mode desktop  (SSH / TTY) or pick Desktop at boot"
                    color: Theme.fgMuted
                    font.family: Theme.monoFont
                    font.pixelSize: 11
                    wrapMode: Text.WordWrap
                    renderType: Text.NativeRendering
                }
            }

            RowLayout {
                spacing: 10
                Layout.alignment: Qt.AlignRight
                Layout.topMargin: 22

                DialogButton {
                    id: cancelButton
                    label: "Cancel"
                    onTriggered: root.dismiss()
                }

                DialogButton {
                    label: "Enter Agent"
                    primary: true
                    implicitWidth: 132
                    onTriggered: root.confirm()
                }
            }
        }
    }

    Shortcut {
        sequence: "Escape"
        enabled: root.visible
        onActivated: root.dismiss()
    }
}
