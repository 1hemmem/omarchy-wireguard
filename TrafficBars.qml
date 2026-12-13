import QtQuick

// Mirrored traffic bars: download grows up from the center line, upload grows down.
// One bar per sample (oldest left). Each half scales to its own peak, so a small upload stays visible.
Item {
  id: root
  property var rx: []          // bytes/s, oldest first
  property var tx: []
  property color color: "white"
  property real gap: 1

  readonly property int count: Math.max(rx.length, tx.length, 1)
  readonly property real barWidth: Math.max(1, (width - gap * (count - 1)) / count)
  readonly property real half: Math.floor((height - 1) / 2)
  readonly property real rxPeak: Math.max.apply(null, rx.concat([1]))
  readonly property real txPeak: Math.max.apply(null, tx.concat([1]))

  implicitHeight: 44

  Rectangle {   // center line
    width: parent.width
    height: 1
    y: root.half
    color: root.color
    opacity: 0.25
  }

  Repeater {
    model: root.count
    Item {
      required property int index
      x: index * (root.barWidth + root.gap)
      width: root.barWidth
      height: root.height

      Rectangle {
        readonly property real v: root.rx[index] || 0
        width: parent.width
        height: v > 0 ? Math.max(2, Math.round(v / root.rxPeak * root.half)) : 0
        y: root.half - height
        radius: Math.min(width / 2, 2)
        color: root.color
      }
      Rectangle {
        readonly property real v: root.tx[index] || 0
        width: parent.width
        height: v > 0 ? Math.max(2, Math.round(v / root.txPeak * root.half)) : 0
        y: root.half + 1
        radius: Math.min(width / 2, 2)
        color: root.color
        opacity: 0.45
      }
    }
  }
}
