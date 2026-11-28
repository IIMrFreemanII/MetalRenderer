import MLX

/// The learned rigid-body surrogate: features, networks and the runtime stepper.
package enum NeuralPhysics {
    /// A 64x64 matrix of ones times itself on the GPU, summed: 64 * 64 * 64 = 262144. Proves MLX and its metallib work.
    package static func selfTest() -> Float {
        let ones = MLXArray.ones([64, 64])
        let total = matmul(ones, ones).sum()
        eval(total)
        return total.item(Float.self)
    }
}
