#if LUMA2
// A names-only snapshot has no authority to match a current original.
// Only an independently verified historical receipt can supply this pair.
extension RatingSnapshot {
    func previousProgress(for shot: Shot) -> (identity: String, rated: Bool)? {
        guard let key = corrections.previousIdentity(shot, historical: true) else { return nil }
        return (key, rating(identity: key).stars > 0)
    }
}
#endif
