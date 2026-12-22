import Foundation

@main
struct FoldPositionTests {
    static func main() {
        // The numbers `VPhoneHingeStateForAngle` reports.
        let states: [VPhoneFoldPosition: Int32] = [.closed: 1, .book: 2, .open: 3]
        for step in 0 ... 1800 {
            let angle = Double(step) / 10
            let position = VPhoneFoldPosition(angle: angle)
            precondition(states[position] == VPhoneHingeStateForAngle(angle), "\(angle)° is \(position)")
        }
        // Each position's own angle is in it.
        for position in VPhoneFoldPosition.allCases {
            precondition(VPhoneFoldPosition(angle: position.angle) == position)
        }
        print("fold position: all tests passed")
    }
}
