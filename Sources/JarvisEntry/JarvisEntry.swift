import Darwin
import Foundation
import JarvisCore

@main
struct JarvisEntry {
    static func main() {
        if CommandLine.arguments.contains("--mcp") {
            JarvisMCPServer.runStdio()
            exit(0)
        }
        JarvisApp.main()
    }
}
