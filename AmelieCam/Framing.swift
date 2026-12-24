enum Framing: String {
    case scope = "2.39:1"
    case full = "4:3"

    var next: Framing { self == .scope ? .full : .scope }
}
