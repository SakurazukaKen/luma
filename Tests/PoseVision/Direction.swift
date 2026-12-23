// Offline synthetic geometry. Compile with SubjectPose.swift and NormalizedBox.swift.
import Foundation
import CoreGraphics

@main enum DirectionCheck {
    static func main() throws {
        let a = CGRect(x: 0, y: 0, width: 30, height: 12)
        let b = CGRect(x: 70, y: 0, width: 30, height: 12)
        func read(_ nose: Double, _ pupils: (Double?,Double?), yaw: Double = 0,
                  roll: Double = 0) -> PoseDirection {
            PoseDirection(confidence: 0.95, yaw: yaw, roll: roll, nose: CGPoint(x: nose,y: -30),
                          eyes: [(a,pupils.0),(b,pupils.1)])
        }
        let right = read(50,(20,90))
        precondition(right.turn == .center && right.gaze == .right)
        precondition(read(50,(10,80)).gaze == .left)
        precondition(read(50,(20,80)).gaze == nil)
        precondition(read(50,(20,nil)).gaze == nil)
        precondition(read(50,(20,90),roll:0.5).gaze == nil)
        let side = read(28,(20,90),yaw:0.6)
        precondition(side.turn == .left && side.gaze == nil)
        precondition(side.reconciling(.right).turn == nil)
        precondition(side.reconciling(.left).turn == .left)
        precondition(PoseDirection().reconciling(.right).gaze == nil)
        precondition(PoseDirection().reconciling(.right).turn == .right)
        precondition(right.reconciling(.center).gaze == .right)
        precondition(read(72,(nil,nil),yaw:0.6).turn == .right)
        let tilted = PoseDirection(confidence: 0.95, yaw: 0, roll: 0, nose: CGPoint(x:64,y:-30),
                                    eyes: [(a,20),(b.offsetBy(dx: 0,dy: 21),90)])
        guard tilted.turn == .center && tilted.gaze == nil else { print("tilted head failed"); exit(1) }
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(right))
        precondition(json as? [String:String] == ["turn":"center","gaze":"right"])
        let nose = PosePoint(x:0.5,y:0.4,confidence:0.95)
        let body = PoseDetection(joints:["nose":nose])
        let box = CGRect(x:0.4,y:0.5,width:0.2,height:0.2)
        precondition(PoseDirection.matches([body], [box]) == [0])
        precondition(PoseDirection.matches([body,body], [box]) == [nil,nil])
        precondition(PoseDirection.matches([body], [box,box]) == [nil])
    }
}
