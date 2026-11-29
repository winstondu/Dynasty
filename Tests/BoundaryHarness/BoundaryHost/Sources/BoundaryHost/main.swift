import Dynasty
import Foundation
import GreeterInterface

// Loads each plugin named on the command line through the current `Greeter`
// interface and prints one line per plugin: what it said, or why the loader
// refused it. `run.sh` checks the lines.

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

for name in CommandLine.arguments.dropFirst(2) {
    let path = directory.appendingPathComponent("lib\(name).dylib").path
    do {
        let greeter = try GreeterPluginSpec.load(from: path)
        print("\(name): loaded: \(greeter.greet()), \(greeter.farewell())")
    } catch let error as DyLibError {
        switch error {
        case .interfaceMismatch(let interface, _, _, _):
            print("\(name): refused: interfaceMismatch(\(interface)): \(error.localizedDescription)")
        case .abiMismatch(let expected, let found):
            print("\(name): refused: abiMismatch(expected: \(expected), found: \(found))")
        default:
            print("\(name): refused: \(error)")
        }
    }
}
