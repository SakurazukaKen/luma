// Compile independently with Sources/{NormalizedBox,SubjectPose}.swift.
import Foundation

@main enum Reconciliation {
    static func main() {
        func point(_ x: Double, _ y: Double, _ score: Double = 0.91) -> PosePoint {
            PosePoint(x: x, y: y, confidence: score)
        }
        let body = PoseDetection(joints: [
            "leftShoulder": point(0.6, 0.3), "rightShoulder": point(0.4, 0.3),
            "rightElbow": point(0.35, 0.5)
        ])
        var retry = body
        retry.joints["leftElbow"] = point(0.65, 0.5, 0.82)
        retry.joints["rightWrist"] = point(0.32, 0.65, 0.85)
        retry.joints["leftWrist"] = point(0.7, 0.7)
        let merge = PoseDetection.reconcileTemporaryBodies
        let result = merge([body], [retry])[0]
        precondition(result.joints["leftElbow"] == retry.joints["leftElbow"])
        precondition(result.joints["rightWrist"] == retry.joints["rightWrist"])
        precondition(result.joints["leftWrist"] == nil) // no original elbow anchor
        precondition(merge([body, body], [retry]) == [body, body])
        precondition(merge([body], [retry, retry]) == [body])
        var swapped = retry
        swapped.joints["leftShoulder"] = body.joints["rightShoulder"]
        swapped.joints["rightShoulder"] = body.joints["leftShoulder"]
        precondition(merge([body], [swapped]) == [body])
        retry.joints["leftElbow"] = point(0.65, 0.5, 0.69)
        retry.joints["rightWrist"] = point(0.99, 0.99)
        precondition(merge([body], [retry]) == [body])
        retry.joints["leftElbow"] = point(0.65, 0.5)
        retry.joints["leftShoulder"] = point(0.6, 0.3, 0.2)
        precondition(merge([body], [retry]) == [body])
    }
}
