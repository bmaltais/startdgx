// A model's make-room card, over the manager: the question before `startdgx start HOST MODEL --make-room`, which stops
// the running models the start needs the memory of. The panel only predicts which (DgxModel.makeRoomPlan); the engine
// picks under its lock, from what it measures then. The card says who would stop, and warns when one is shared on the
// tailnet: it may be serving another machine, and the engine has no in-use check. Enter confirms (stopping is
// reversible: the model starts again), Esc, Cancel or a click outside close it and nothing happens.
import QtQuick
import QtQuick.Layouts
import qs.Commons
import "DgxModel.js" as Model

FocusScope {
  id: card

  property var svc
  property string host: ""
  property string model: ""

  readonly property var dgx: card.svc.dgx
  readonly property var entry: card.dgx.entry(card.host, card.model)
  // Read live: when the machine's answer no longer calls for it (memory came free, the model started or went), the card closes.
  readonly property var plan: card.dgx.makeRoomPlan(card.host, card.model)
  property var shownPlan: null
  readonly property var words: card.shownPlan && card.entry ? Model.makeRoomWords(card.shownPlan, card.entry)
    : ({ title: "", need: "", stopping: "", shared: "", button: "Stop and start", cancel: "Cancel" })

  // What the person read stays on the card until it closes; a plan that changed under it is read again, not acted on blind.
  Component.onCompleted: card.shownPlan = card.plan
  onPlanChanged: Qt.callLater(card.follow)
  function follow() {
    if (!card.plan) { card.svc.closeCard(); return }
    if (JSON.stringify(card.plan) !== JSON.stringify(card.shownPlan)) card.shownPlan = card.plan
  }

  function confirm() {
    if (card.plan) card.svc.dispatch({ type: "startRoomNow", host: card.host, id: card.model })
  }

  implicitHeight: col.implicitHeight + Style.spacing.panelPadding * 2

  Keys.onPressed: event => {
    if (event.key === Qt.Key_Escape) { card.svc.closeCard(); event.accepted = true }
    else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      // The Enter that opened the card, held, must not answer it.
      if (!event.isAutoRepeat) card.confirm()
      event.accepted = true
    }
  }

  ColumnLayout {
    id: col
    anchors.fill: parent
    anchors.margins: Style.spacing.panelPadding
    spacing: Style.spacing.panelGap

    ColumnLayout {
      Layout.fillWidth: true
      Layout.rightMargin: Style.space(32)
      spacing: 0
      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        wrapMode: Text.Wrap
        text: card.words.title
        color: Color.foreground
        font.family: Style.font.family
        font.pixelSize: Style.font.heading
        font.bold: true
      }
      Text {
        Layout.fillWidth: true
        elide: Text.ElideRight
        text: "WHAT STARTING IT STOPS"
        color: Tones.muted
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        font.letterSpacing: 1
      }
    }

    Text {
      Layout.fillWidth: true
      textFormat: Text.PlainText
      wrapMode: Text.Wrap
      text: card.words.need
      color: Color.foreground
      font.family: Style.font.family
      font.pixelSize: Style.font.body
    }
    Text {
      Layout.fillWidth: true
      textFormat: Text.PlainText
      wrapMode: Text.Wrap
      text: card.words.stopping
      color: Color.foreground
      font.family: Style.font.family
      font.pixelSize: Style.font.body
    }
    // A model that serves the tailnet: someone else may be using it.
    Text {
      Layout.fillWidth: true
      visible: card.words.shared !== ""
      textFormat: Text.PlainText
      wrapMode: Text.Wrap
      text: card.words.shared
      color: Color.urgent
      font.family: Style.font.family
      font.pixelSize: Style.font.bodySmall
    }

    Item { Layout.fillHeight: true }

    RowLayout {
      Layout.fillWidth: true
      spacing: Style.spacing.lg
      Text {
        Layout.fillWidth: true
        text: "Enter to " + card.words.button.toLowerCase() + " · Esc to cancel"
        color: Tones.muted
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
        elide: Text.ElideRight
      }
      SettingsPill {
        text: card.words.cancel
        onClicked: card.svc.closeCard()
      }
      SettingsPill {
        text: card.words.button
        onClicked: card.confirm()
      }
    }
  }
}
