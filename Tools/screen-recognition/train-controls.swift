// SPDX-License-Identifier: GPL-3.0-or-later
import CreateML
import Foundation

setvbuf(stdout, nil, _IONBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 4, let iterations = Int(arguments[3]), iterations > 0 else {
    FileHandle.standardError.write(Data("Usage: train-controls <training directory> <validation directory> <output.mlmodel> <iterations>\n".utf8))
    exit(64)
}

func source(_ path: String) -> MLObjectDetector.DataSource {
    .directoryWithImagesAndJsonAnnotation(at: URL(fileURLWithPath: path, isDirectory: true))
}

let validation = source(arguments[1])
let parameters = MLObjectDetector.ModelParameters(
    validation: .dataSource(validation), batchSize: 16, maxIterations: iterations,
    gridSize: CGSize(width: 13, height: 13), algorithm: .transferLearning(.objectPrint())
)
let detector = try MLObjectDetector(trainingData: source(arguments[0]), parameters: parameters, annotationType: .boundingBox())
try detector.write(to: URL(fileURLWithPath: arguments[2]), metadata: MLModelMetadata(
    author: "TurnOver contributors", shortDescription: "Visual control proposals for desktop screen recognition",
    license: "GPL-3.0-or-later", version: "1"
))
print(detector.evaluation(on: validation).meanAveragePrecision)
