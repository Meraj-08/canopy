/// The floating face's current pose. It keeps only a bounded animation target.
struct CompanionFacePose: Equatable {
    let expression: PipExpression
    let strength: Double

    init(model: CompanionModel, reduceMotion: Bool) {
        let expression = model.expression
        self.expression = reduceMotion && expression == .micActivity ? .listening : expression
        let level = model.audioLevel
        // The model's hysteresis decides when sound is present.
        strength = self.expression == .micActivity && level.isFinite
            ? min(1, max(0, level))
            : 0
    }
}
