import Darwin
import Foundation

@main
enum PCM2TextEntry {
    static func main() {
        let code = PCM2TextCLI.run(arguments: CommandLine.arguments) {
            return MLXBackend()
        }
        Darwin.exit(code)
    }
}
