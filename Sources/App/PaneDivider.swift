import SwiftUI
import AppKit

/// 끌어서 옆 영역의 크기를 바꾸는 경계선. 두 번 클릭하면 기본 크기로 돌아갑니다.
struct PaneDivider: View {
    enum Placement {
        case trailingEdge   // 왼쪽 영역의 안쪽 경계 (아랍어처럼 좌우가 뒤집힌 화면에서는 오른쪽 영역)
        case topEdge        // 아래쪽 영역의 위쪽 경계: 위로 끌면 커짐
    }

    let pane: PaneSize
    let placement: Placement
    /// 창에서 두 영역이 나눠 쓰는 전체 길이
    let total: CGFloat
    @Binding var length: CGFloat
    @Environment(\.layoutDirection) private var layoutDirection
    /// 끌기를 시작할 때의 위치 · 마우스 위치 · 크기. 시작 위치가 다르면 새 끌기로 봅니다.
    @State private var anchor: (location: CGPoint, mouse: NSPoint, length: CGFloat)?

    var body: some View {
        Divider()
            .overlay {
                // 선은 1pt라 잡기 어려우므로 양옆으로 넓힌 투명 영역에서 끌기를 받습니다.
                Color.clear
                    .frame(width: placement == .trailingEdge ? 9 : nil, height: placement == .topEdge ? 9 : nil)
                    .contentShape(Rectangle())
                    .pointerStyle(placement == .trailingEdge ? .columnResize : .rowResize)
                    .gesture(drag)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
            }
            .zIndex(1)
            .accessibilityHidden(true)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                // 끄는 동안 경계선이 움직이고 화면 좌우가 뒤집힐 수도 있으므로, 이동량은 모니터 기준 마우스 위치로 잽니다.
                let mouse = NSEvent.mouseLocation
                guard let anchor, anchor.location == value.startLocation else {
                    self.anchor = (value.startLocation, mouse, pane.fitted(length, in: total))
                    return
                }
                let delta: CGFloat
                switch placement {
                case .trailingEdge:
                    let moved = mouse.x - anchor.mouse.x
                    delta = layoutDirection == .rightToLeft ? -moved : moved
                case .topEdge:
                    delta = mouse.y - anchor.mouse.y   // 모니터 좌표는 위로 갈수록 커집니다
                }
                length = pane.fitted(anchor.length + delta, in: total)
            }
            .onEnded { _ in
                anchor = nil
                pane.save(length)
            }
    }

    private func reset() {
        length = pane.standard
        pane.save(length)
    }
}
