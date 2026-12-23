import Foundation

// File extensions the library scanner and subtitle loader recognize.
// Kept in its own file so the subtitle core can be compiled and tested without the rest of the app.

let videoExtensions: Set<String> = [
    "mp4", "m4v", "mov", "mkv", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mts", "mpg", "mpeg",
    "vob", "3gp", "ogv", "rm", "rmvb", "asf", "divx", "f4v", "mxf",
]
let subtitleExtensions: Set<String> = ["srt", "vtt", "smi", "sami", "ass", "ssa"]
