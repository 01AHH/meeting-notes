import Foundation

struct CaptureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
