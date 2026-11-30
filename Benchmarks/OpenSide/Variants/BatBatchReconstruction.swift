// The project generator adds this extension to the verified SwingReconstruction
// adapter for the four-frame experiment. Its detector and pose models stay serial.
extension SwingReconstruction {
    private struct PendingBatFrame {
        let pose: SwingObservation
        let input: MLFeatureProvider
    }

    func appendForBatBatch(uprightBGRA buffer: CVPixelBuffer,
                           presentationSeconds: Double) throws -> [SwingObservation] {
        do {
            let rgb = try packedRGB(from: buffer)
            try validateFrame(rgb: rgb, presentationSeconds: presentationSeconds)
            let hitter = try detector.trackHitter(rgb: rgb, width: width, height: height)
            let pose = try bodyObservation(rgb: rgb, presentationSeconds: presentationSeconds, hitter: hitter)
            let input = try detector.prepareBatInput(rgb: rgb, width: width, height: height)
            pendingBatFrames.append(PendingBatFrame(pose: pose, input: input))
            if pendingBatFrames.count == 4 { return try flushBatBatch() }
            return []
        } catch {
            cancel()
            throw error
        }
    }

    func flushBatBatch() throws -> [SwingObservation] {
        guard !pendingBatFrames.isEmpty else { return [] }
        do {
            let bats = try detector.trackBats(inputs: pendingBatFrames.map(\.input), width: width, height: height)
            guard bats.count == pendingBatFrames.count else { throw R2Error.invalidTensor }
            let observations = zip(pendingBatFrames, bats).map { frame, bat in commit(frame.pose, bat: bat) }
            pendingBatFrames.removeAll(keepingCapacity: true)
            return observations
        } catch {
            cancel()
            throw error
        }
    }

    private func commit(_ pose: SwingObservation, bat: R2BatPair?) -> SwingObservation {
        guard let bat else {
            observations.append(pose)
            return pose
        }
        var xy = pose.xy
        var valid = pose.valid
        xy[12] = [Double(bat.barrelTip.x) / Double(width), Double(bat.barrelTip.y) / Double(height)]
        valid[12] = true
        let observation = SwingObservation(presentationSeconds: pose.presentationSeconds, hitterBoxPixels: pose.hitterBoxPixels,
                                           batPixels: bat, xy: xy, valid: valid)
        observations.append(observation)
        return observation
    }
}
